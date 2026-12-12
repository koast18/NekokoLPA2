import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:logging/logging.dart';
import 'package:nlpa2/vowifi_sms/vowifi_sms_plugin.dart';

import '../adapter/euicc_adapter.dart';
import '../models/euicc_profile.dart';
import 'operator_icon_service.dart';
import 'local_notification_service.dart';
import 'vowifi_sim_service.dart';
import '../settings/app_settings.dart';
import '../vowifi/call_store.dart';
import '../vowifi/message_store.dart';
import '../vowifi/privacy_redaction.dart';
import '../vowifi/settings_store.dart';
import '../utils/imei_codec.dart';
import '../utils/vowifi_reader_support.dart';

typedef VowifiSmsClientFactory =
    VowifiSmsClient Function({
      required Adapter adapter,
      required Reader reader,
      required VowifiCardInfo info,
      required VowifiSmsConfig config,
      void Function(String line)? onLog,
    });

class _VowifiOperationCancelled extends UnsupportedError {
  _VowifiOperationCancelled()
    : super('VoWiFi was disabled during this operation.');
}

class _PendingMultipartGroup {
  _PendingMultipartGroup({
    required this.session,
    required this.createdAt,
  });

  final VowifiSessionInfo session;
  final DateTime createdAt;
  final Map<int, VowifiSmsMessage> parts = <int, VowifiSmsMessage>{};
  Timer? fallbackTimer;
}

class VowifiSessionInfo {
  VowifiSessionInfo({
    required this.id,
    required this.adapter,
    required this.reader,
    required this.readerId,
    required this.readerName,
    required this.iccid,
    required this.profileName,
    this.profileIcon,
    this.profileCustomIcon = '',
    this.profileResolvedIcon = '',
    required this.client,
  });

  final String id;
  final Adapter adapter;
  final Reader reader;
  final String readerId;
  final String readerName;
  final String iccid;
  final String profileName;
  final Uint8List? profileIcon;
  final String profileCustomIcon;
  final String profileResolvedIcon;
  VowifiSmsClient client;
  final List<VowifiSmsMessage> messages = <VowifiSmsMessage>[];
  StreamSubscription<VowifiSmsEvent>? subscription;
  VowifiSmsConnectionState state = VowifiSmsConnectionState.connecting;
  String? lastInfo;
  String? lastError;
  String associatedIdentity = '';
  List<String> associatedIdentities = <String>[];
  String selectedIdentity = '';
  DateTime? expiresAt;
  Duration? totalDuration;
  DateTime? lastRenewalAttempt;
  VowifiCallInfo? activeCall;

  Duration get remaining {
    final expiresAt = this.expiresAt;
    if (expiresAt == null) {
      return Duration.zero;
    }
    final diff = expiresAt.difference(DateTime.now());
    return diff.isNegative ? Duration.zero : diff;
  }

  bool get needsAutoRenew {
    if (state != VowifiSmsConnectionState.registered || expiresAt == null) {
      return false;
    }
    final total = totalDuration ?? const Duration(seconds: 3600);
    if (total <= Duration.zero) {
      return false;
    }
    return remaining.inMicroseconds * 10 < total.inMicroseconds;
  }

  Future<void> dispose() async {
    await subscription?.cancel();
    await client.disconnect();
  }
}

class VowifiSmsService extends ChangeNotifier {
  VowifiSmsService._()
    : _simService = VowifiSimService(),
      _notificationService = LocalNotificationService(),
      _messageStore = VoWifiMessageStore(),
      _callStore = VoWifiCallStore(),
      _clientFactory = null;

  @visibleForTesting
  VowifiSmsService.forTesting({
    required VowifiSimService simService,
    LocalNotificationService? notificationService,
    VoWifiMessageStore? messageStore,
    VoWifiCallStore? callStore,
    VowifiSmsClientFactory? clientFactory,
    bool startTimer = false,
  }) : _simService = simService,
       _notificationService = notificationService ?? LocalNotificationService(),
       _messageStore = messageStore ?? VoWifiMessageStore(),
       _callStore = callStore ?? VoWifiCallStore(),
       _clientFactory = clientFactory {
    if (startTimer) {
      _startAutoRenewTimer();
    }
  }

  static final VowifiSmsService _instance = VowifiSmsService._();
  factory VowifiSmsService() => _instance;

  static final Logger _log = Logger('VowifiSmsService');

  final VowifiSimService _simService;
  final LocalNotificationService _notificationService;
  final VoWifiMessageStore _messageStore;
  final VoWifiCallStore _callStore;
  final VowifiSmsClientFactory? _clientFactory;
  final Map<String, VowifiSessionInfo> _sessions =
      <String, VowifiSessionInfo>{};
  final Map<String, ({String callId, String state, bool started})>
  _lastCallSnapshot = <String, ({String callId, String state, bool started})>{};
  final Map<String, _PendingMultipartGroup> _pendingMultipart =
      <String, _PendingMultipartGroup>{};
  Future<void> _historyTail = Future<void>.value();
  Timer? _autoRenewTimer;
  // A count, not a flag: a reader action and an auto-renew can overlap, and the
  // first to finish must not report the service idle.
  int _busyDepth = 0;
  int _operationEpoch = 0;
  String? _lastInfo;
  String? _lastError;

  bool get busy => _busyDepth > 0;
  String? get lastInfo => _lastInfo;
  String? get lastError => _lastError;
  List<VowifiSessionInfo> get sessions =>
      _sessions.values.toList(growable: false)
        ..sort((left, right) => left.readerName.compareTo(right.readerName));

  Future<VowifiSessionInfo> connectCurrentCard({
    required Adapter adapter,
    required Reader reader,
    EuiccProfile? activeProfile,
    String sipServerOverride = '',
    String epdgServerOverride = '',
    void Function(String line)? onLog,
  }) async {
    final operationEpoch = _beginOperation();
    requireVowifiReader(adapter, reader);
    return _runBusy(() async {
      await _notificationService.requestDesktopNotificationPermission();
      _ensureOperationActive(operationEpoch);
      onLog?.call('Loading current SIM from ${reader.name}');
      _log.info('Loading current SIM to VoWiFi reader=${reader.name}');
      final info = await _simService.probe(adapter, reader, onLog: onLog);
      _ensureOperationActive(operationEpoch);
      // Identities go to the connect dialog below, not to the app log.
      _log.info('VoWiFi SIM data loaded reader=${reader.name}');
      onLog?.call(
        'Derived SIM info: iccid=${info.iccid} imsi=${info.imsi} smsc=${info.smsc}',
      );
      // Fall back to the ePDG saved for this line in the main VoWiFi page
      // (keyed by ICCID) so the existing override field actually takes effect.
      var effectiveEpdg = epdgServerOverride.trim();
      if (effectiveEpdg.isEmpty && info.iccid.trim().isNotEmpty) {
        try {
          final stored = await VoWifiSettingsStore().load(info.iccid);
          effectiveEpdg = (stored['epdg'] ?? '').trim();
        } catch (_) {}
      }
      final config = await _deriveSmsConfig(
        info,
        transport: VowifiTransport.udp,
        tlsSkipVerify: false,
        sipServerOverride: sipServerOverride,
        epdgServerOverride: effectiveEpdg,
      );
      _ensureOperationActive(operationEpoch);
      onLog?.call(
        'Built IMS config: domain=${config.domain} epdg=${config.epdgServer} sip=${config.sipServer}',
      );
      final sessionId = '${reader.id}:${info.iccid}';
      final existing = _sessions.remove(sessionId);
      if (existing != null) {
        onLog?.call('Replacing existing session for ${info.iccid}');
        await existing.dispose();
        _ensureOperationActive(operationEpoch);
      }

      if (AppSettings().variant != 'qitta' && _sessions.length >= 3) {
        throw StateError(
          'VoWiFi limit: Only 3 active sessions are allowed in this version.',
        );
      }

      final profileResolvedIcon = await _resolveDisplayIcon(
        activeProfile,
        info: info,
      );
      _ensureOperationActive(operationEpoch);

      final client = _buildClient(
        adapter: adapter,
        reader: reader,
        info: info,
        config: config,
        onLog: onLog,
      );

      final session = VowifiSessionInfo(
        id: sessionId,
        adapter: adapter,
        reader: reader,
        readerId: reader.id,
        readerName: reader.name,
        iccid: info.iccid,
        profileName: _displayProfileName(activeProfile, info.iccid),
        profileIcon: activeProfile?.icon,
        profileCustomIcon: activeProfile?.customIcon ?? '',
        profileResolvedIcon: profileResolvedIcon,
        client: client,
      );
      session.subscription = client.events.listen(
        (event) => _handleEvent(session, event),
      );
      _sessions[sessionId] = session;

      _lastError = null;
      _lastInfo = 'Loading ${reader.name} (${info.iccid})';
      onLog?.call('Starting VoWiFi register');
      notifyListeners();

      try {
        _ensureOperationActive(operationEpoch);
        await client.connectAndRegister();
        _ensureOperationActive(operationEpoch);
      } catch (_) {
        await _discardSession(sessionId, session);
        rethrow;
      }
      await _restoreSessionMessages(session);
      _ensureOperationActive(operationEpoch);
      session.state = VowifiSmsConnectionState.registered;
      session.expiresAt = client.registeredUntil;
      session.totalDuration =
          client.registeredDuration ??
          session.expiresAt?.difference(DateTime.now()) ??
          const Duration(seconds: 3600);
      _startAutoRenewTimer();
      session.associatedIdentity = client.publicIdentity;
      session.associatedIdentities = client.associatedIdentities;
      session.selectedIdentity = client.preferredIdentity;
      session.lastInfo = 'Registered';
      _lastInfo = 'VoWiFi loaded from ${reader.name}';
      onLog?.call('REGISTER succeeded, session added');
      notifyListeners();
      return session;
    });
  }

  Future<void> refreshSession(String sessionId) async {
    final operationEpoch = _beginOperation();
    final session = _sessions[sessionId];
    if (session == null) {
      return;
    }
    try {
      await _runBusy(() async {
        final adapter = session.adapter;
        final reader = session.reader;
        await adapter.connect(reader);
        _ensureOperationActive(operationEpoch);
        await adapter.cleanupChannels();
        _ensureOperationActive(operationEpoch);
        var info = await _simService.probe(adapter, reader);
        _ensureOperationActive(operationEpoch);
        var switchedProfile = false;
        if (info.iccid != session.iccid) {
          _lastInfo =
              'Switching ${reader.name} to ${session.iccid} before refresh';
          notifyListeners();
          await _simService.enableProfileBasic(
            adapter,
            reader,
            iccid: session.iccid,
          );
          _ensureOperationActive(operationEpoch);
          await adapter.reconnect();
          _ensureOperationActive(operationEpoch);
          await adapter.cleanupChannels();
          _ensureOperationActive(operationEpoch);
          info = await _simService.probe(adapter, reader);
          _ensureOperationActive(operationEpoch);
          switchedProfile = true;
          if (info.iccid != session.iccid) {
            throw StateError(
              'Current ICCID ${info.iccid} does not match session ${session.iccid}',
            );
          }
        }
        if (!switchedProfile &&
            session.state == VowifiSmsConnectionState.registered) {
          try {
            await session.client.refreshRegistration();
            _ensureOperationActive(operationEpoch);
            session.expiresAt = session.client.registeredUntil;
            session.totalDuration =
                session.client.registeredDuration ??
                session.totalDuration ??
                const Duration(seconds: 3600);
            session.lastInfo = 'Registration refreshed';
            notifyListeners();
            return;
          } catch (_) {
            _ensureOperationActive(operationEpoch);
          }
        }
        await session.subscription?.cancel();
        _ensureOperationActive(operationEpoch);
        await session.client.disconnect();
        _ensureOperationActive(operationEpoch);
        final config = await _deriveSmsConfig(
          info,
          transport: VowifiTransport.udp,
          tlsSkipVerify: false,
        );
        _ensureOperationActive(operationEpoch);
        session.client = _buildClient(
          adapter: adapter,
          reader: reader,
          info: info,
          config: config,
        );
        session.subscription = session.client.events.listen(
          (event) => _handleEvent(session, event),
        );
        session.lastInfo = switchedProfile
            ? 'Profile switched, re-authenticating'
            : 'Re-authenticating';
        notifyListeners();
        await session.client.connectAndRegister();
        _ensureOperationActive(operationEpoch);
        session.state = VowifiSmsConnectionState.registered;
        session.expiresAt = session.client.registeredUntil;
        session.totalDuration =
            session.client.registeredDuration ??
            session.totalDuration ??
            const Duration(seconds: 3600);
        session.associatedIdentity = session.client.publicIdentity;
        session.associatedIdentities = session.client.associatedIdentities;
        session.selectedIdentity = session.client.preferredIdentity;
        session.lastInfo = switchedProfile
            ? 'Profile switched and registration refreshed'
            : 'Registration refreshed';
        notifyListeners();
      });
    } on _VowifiOperationCancelled {
      await _discardSession(sessionId, session);
      rethrow;
    }
  }

  Future<void> disconnectSession(String sessionId) async {
    final session = _sessions.remove(sessionId);
    if (session == null) {
      return;
    }
    _finalizeActiveCallOnTeardown(session);
    _clearPendingMultipartForSession(session.id);
    await session.dispose();
    await _finishSessionCalls(session);
    if (_sessions.isEmpty) {
      _autoRenewTimer?.cancel();
      _autoRenewTimer = null;
    }
    _lastInfo = 'Disconnected ${session.profileName}';
    notifyListeners();
  }

  Future<void> disconnectAll() async {
    final ids = _sessions.keys.toList(growable: false);
    for (final id in ids) {
      await disconnectSession(id);
    }
  }

  Future<void> disableAndDisconnect() async {
    _autoRenewTimer?.cancel();
    _autoRenewTimer = null;
    _operationEpoch++;
    final sessions = _sessions.values.toList(growable: false);
    _sessions.clear();
    if (sessions.isNotEmpty) notifyListeners();
    for (final session in sessions) {
      try {
        _finalizeActiveCallOnTeardown(session);
        _clearPendingMultipartForSession(session.id);
        await session.dispose();
        await _finishSessionCalls(session);
      } catch (error, stackTrace) {
        _log.warning(
          'Failed to disconnect VoWiFi session ${session.id} while disabling: $error',
          error,
          stackTrace,
        );
      }
    }
  }

  Future<void> sendTextSms(
    String sessionId, {
    required String to,
    required String text,
  }) async {
    final operationEpoch = _beginOperation();
    final session = _sessions[sessionId];
    if (session == null) {
      throw StateError('Unknown VoWiFi session');
    }
    await _runBusy(() async {
      final beforeOutbound = session.messages
          .where((message) => message.direction == VowifiSmsDirection.outbound)
          .length;
      try {
        await session.client.sendTextSms(to, text);
      } catch (_) {
        final afterOutbound = session.messages
            .where((message) => message.direction == VowifiSmsDirection.outbound)
            .length;
        if (afterOutbound == beforeOutbound) {
          _persistMessage(
            session,
            VowifiSmsMessage(
              direction: VowifiSmsDirection.outbound,
              peer: to,
              text: text,
              timestamp: DateTime.now(),
              status: 'failed',
            ),
            state: 'failed',
          );
        }
        rethrow;
      }
      _ensureOperationActive(operationEpoch);
      session.expiresAt = session.client.registeredUntil;
      notifyListeners();
    });
  }

  Future<void> placeCall(String sessionId, {required String to}) async {
    _ensureAvailable();
    final session = _sessions[sessionId];
    if (session == null) {
      throw StateError('Unknown VoWiFi session');
    }
    await session.client.placeCall(to);
    session.activeCall = session.client.activeCall;
    notifyListeners();
  }

  Future<void> answerCall(String sessionId) async {
    _ensureAvailable();
    final session = _sessions[sessionId];
    if (session == null) {
      throw StateError('Unknown VoWiFi session');
    }
    await session.client.answerCall();
    session.activeCall = session.client.activeCall;
    notifyListeners();
  }

  Future<void> hangupCall(String sessionId) async {
    final session = _sessions[sessionId];
    if (session == null) {
      return;
    }
    await session.client.hangupOrRejectCall();
    session.activeCall = session.client.activeCall;
    notifyListeners();
  }

  Future<void> sendDtmf(String sessionId, String digit) async {
    final session = _sessions[sessionId];
    if (session == null) {
      return;
    }
    await session.client.sendDtmf(digit);
  }

  void setCallMuted(String sessionId, bool muted) {
    final session = _sessions[sessionId];
    if (session == null) {
      return;
    }
    session.client.setCallMuted(muted);
    session.activeCall = session.client.activeCall;
    notifyListeners();
  }

  void setCallSpeaker(String sessionId, bool enabled) {
    final session = _sessions[sessionId];
    if (session == null) {
      return;
    }
    session.client.setCallSpeaker(enabled);
    session.activeCall = session.client.activeCall;
    notifyListeners();
  }

  void _ensureAvailable() {
    if (!AppSettings().vowifiEnabled) {
      throw UnsupportedError(
        'VoWiFi is disabled or unavailable on this platform or build.',
      );
    }
  }

  int _beginOperation() {
    _ensureAvailable();
    return _operationEpoch;
  }

  void _ensureOperationActive(int operationEpoch) {
    if (!AppSettings().vowifiEnabled || operationEpoch != _operationEpoch) {
      throw _VowifiOperationCancelled();
    }
  }

  Future<void> _discardSession(
    String sessionId,
    VowifiSessionInfo session,
  ) async {
    _clearPendingMultipartForSession(sessionId);
    if (identical(_sessions[sessionId], session)) {
      _sessions.remove(sessionId);
    }
    if (_sessions.isEmpty) {
      _autoRenewTimer?.cancel();
      _autoRenewTimer = null;
    }
    try {
      await session.dispose();
    } catch (error, stackTrace) {
      _log.warning(
        'Failed to dispose aborted VoWiFi session $sessionId: $error',
        error,
        stackTrace,
      );
    }
  }

  void selectSessionIdentity(String sessionId, String identity) {
    final session = _sessions[sessionId];
    if (session == null) {
      return;
    }
    session.client.setPreferredIdentity(identity);
    session.selectedIdentity = session.client.preferredIdentity;
    if (session.selectedIdentity.isNotEmpty) {
      session.associatedIdentity = session.selectedIdentity;
    }
    notifyListeners();
  }

  void _startAutoRenewTimer() {
    _autoRenewTimer?.cancel();
    _autoRenewTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => _checkAutoRenew(),
    );
  }

  Future<void> _checkAutoRenew() async {
    if (!AppSettings().vowifiEnabled || !AppSettings().vowifiAutoRenew) {
      return;
    }
    if (busy) {
      return;
    }
    final now = DateTime.now();
    for (final session in sessions) {
      if (!session.needsAutoRenew) {
        continue;
      }
      final lastAttempt = session.lastRenewalAttempt;
      if (lastAttempt != null &&
          now.difference(lastAttempt) < const Duration(seconds: 30)) {
        continue;
      }
      session.lastRenewalAttempt = now;
      _log.info(
        'Auto-renewing VoWiFi session ${session.id} (${session.profileName}): '
        'remaining=${session.remaining.inSeconds}s '
        'threshold=${((session.totalDuration ?? const Duration(seconds: 3600)).inSeconds * 0.1).round()}s',
      );
      try {
        await refreshSession(session.id);
      } catch (error, stackTrace) {
        _log.warning(
          'Auto-renewal failed for VoWiFi session ${session.id}: $error',
          error,
          stackTrace,
        );
      }
      break;
    }
  }

  @visibleForTesting
  Future<void> checkAutoRenewForTesting() => _checkAutoRenew();

  @visibleForTesting
  Future<void> flushHistoryForTesting() async {
    // Allow queued broadcast stream events to enter _handleEvent before
    // draining the serialized persistence tail.
    await Future<void>.delayed(Duration.zero);
    while (true) {
      final tail = _historyTail;
      await tail;
      if (identical(tail, _historyTail)) {
        break;
      }
    }
  }

  void _handleEvent(VowifiSessionInfo session, VowifiSmsEvent event) {
    if (event.state != null) {
      session.state = event.state!;
      if (event.state == VowifiSmsConnectionState.registered) {
        session.expiresAt = session.client.registeredUntil;
        session.totalDuration =
            session.client.registeredDuration ??
            session.totalDuration ??
            const Duration(seconds: 3600);
        session.associatedIdentity = session.client.publicIdentity;
        session.associatedIdentities = session.client.associatedIdentities;
        session.selectedIdentity = session.client.preferredIdentity;
      }
      if (event.state == VowifiSmsConnectionState.error) {
        session.expiresAt = null;
      }
    }
    if (event.info != null && event.info!.isNotEmpty) {
      session.lastInfo = event.info;
      _lastInfo = event.info;
      _log.info(event.info!);
    }
    if (event.error != null && event.error!.isNotEmpty) {
      session.lastError = event.error;
      _lastError = event.error;
      _log.warning(event.error!);
    }
    if (event.message != null) {
      final message = event.message!;
      if (message.direction == VowifiSmsDirection.inbound) {
        _handleIncomingSmsMessage(session, message);
      } else {
        session.messages.add(message);
        if (message.direction == VowifiSmsDirection.outbound) {
          _persistMessage(session, message, state: 'submitted');
        }
      }
    }
    if (event.call != null || event.callCleared) {
      final previousCall = session.activeCall;
      session.activeCall = event.call;
      if (event.call != null) {
        _persistActiveCall(session, event.call!);
      } else {
        final endedCall = event.endedCall ?? previousCall;
        if (endedCall != null) {
          _persistEndedCall(
            session,
            endedCall,
            stateOverride: event.endedState,
            errorOverride: event.error,
          );
        } else {
          _lastCallSnapshot.remove(session.id);
        }
      }
    }
    notifyListeners();
  }

  String _lineKeyFor(VowifiSessionInfo session) {
    final iccid = session.iccid.trim();
    return iccid.isNotEmpty ? iccid : session.id;
  }

  Future<void> _enqueueHistory(Future<void> Function() action) {
    final next = _historyTail.then((_) async {
      try {
        await action();
      } catch (error, stackTrace) {
        _log.warning(
          'VoWiFi history persistence skipped: $error',
          error,
          stackTrace,
        );
      }
    });
    _historyTail = next;
    return next;
  }

  Future<void> _restoreSessionMessages(VowifiSessionInfo session) async {
    final lineKey = _lineKeyFor(session);
    try {
      await _historyTail;
      final rows = await _messageStore.list(lineKey);
      if (rows.isEmpty) {
        return;
      }
      final multipartIds = <int>[
        for (final row in rows)
          if (row['id'] is int &&
              (row['message_id'] as String? ?? '').startsWith('multipart:'))
            row['id'] as int,
      ];
      final multipartCounts = multipartIds.isEmpty
          ? const <int, int>{}
          : await _messageStore.multipartCounts(multipartIds);
      final history = <VowifiSmsMessage>[];
      // list() returns newest-first (id DESC); reverse for chronological order.
      for (final row in rows.reversed) {
        final rawDirection = (row['direction'] as String? ?? '').toLowerCase();
        final direction = switch (rawDirection) {
          'outgoing' => VowifiSmsDirection.outbound,
          'incoming' => VowifiSmsDirection.inbound,
          _ => null,
        };
        if (direction == null) {
          continue;
        }
        final timestamp =
            DateTime.tryParse(row['at'] as String? ?? '')?.toLocal() ??
            DateTime.now();
        final rowId = row['id'];
        final messageId = (row['message_id'] as String? ?? '').trim();
        final mergedCount = rowId is int
            ? multipartCounts[rowId] ??
                  (messageId.startsWith('multipart:') ? 2 : null)
            : (messageId.startsWith('multipart:') ? 2 : null);
        history.add(
          VowifiSmsMessage(
            direction: direction,
            peer: row['peer'] as String? ?? '',
            text: row['content'] as String? ?? '',
            timestamp: timestamp,
            status: (row['state'] as String? ?? '').trim(),
            mergedPartCount: mergedCount,
          ),
        );
      }
      if (history.isNotEmpty) {
        session.messages.insertAll(0, history);
      }
    } catch (error, stackTrace) {
      _log.warning(
        'Could not restore VoWiFi messages for $lineKey: $error',
        error,
        stackTrace,
      );
    }
  }

  void _handleIncomingSmsMessage(
    VowifiSessionInfo session,
    VowifiSmsMessage message,
  ) {
    final total = message.concatTotal;
    final seq = message.concatSequence;
    final ref = message.concatReference;
    if (total == null ||
        seq == null ||
        ref == null ||
        total < 2 ||
        seq < 1 ||
        seq > total) {
      _deliverResolvedIncomingMessage(session, message, persistSingle: true);
      return;
    }

    final canUseMultipartStore = message.peer.trim().isNotEmpty;
    if (canUseMultipartStore) {
      _persistIncomingSegment(session, message);
    }

    final peer = message.peer.trim();
    final baseKey = '${session.id}|$peer|$ref|$total';
    var entry = _pendingMultipart[baseKey];
    if (entry != null &&
        message.timestamp.difference(entry.createdAt).abs() >
            const Duration(minutes: 5)) {
      _flushPendingMultipart(baseKey, persistIfNeeded: !canUseMultipartStore);
      entry = null;
    }
    entry ??= _pendingMultipart[baseKey] = _PendingMultipartGroup(
      session: session,
      createdAt: message.timestamp,
    );
    entry.parts[seq] = message;

    if (entry.parts.length >= total) {
      final complete = _pendingMultipart.remove(baseKey)!;
      complete.fallbackTimer?.cancel();
      final ordered = <VowifiSmsMessage>[
        for (var i = 1; i <= total; i++) complete.parts[i]!,
      ];
      final earliest = ordered
          .map((part) => part.timestamp)
          .reduce((a, b) => a.isBefore(b) ? a : b);
      final merged = VowifiSmsMessage(
        direction: VowifiSmsDirection.inbound,
        peer: ordered.first.peer,
        text: ordered.map((part) => part.text).join(),
        timestamp: earliest,
        raw: ordered.first.raw,
        concatReference: ref,
        concatTotal: total,
        mergedPartCount: total,
      );
      _deliverResolvedIncomingMessage(
        session,
        merged,
        persistSingle: !canUseMultipartStore,
      );
      return;
    }

    entry.fallbackTimer?.cancel();
    entry.fallbackTimer = Timer(
      const Duration(seconds: 12),
      () => _flushPendingMultipart(
        baseKey,
        persistIfNeeded: true,
        notifyUi: true,
      ),
    );
  }

  void _deliverResolvedIncomingMessage(
    VowifiSessionInfo session,
    VowifiSmsMessage message, {
    required bool persistSingle,
  }) {
    session.messages.add(message);
    if (persistSingle) {
      _persistMessage(session, message, state: 'received');
    }
    unawaited(_notifyIncomingSms(session, message));
  }

  void _flushPendingMultipart(
    String baseKey, {
    required bool persistIfNeeded,
    bool notifyUi = false,
  }) {
    final entry = _pendingMultipart.remove(baseKey);
    if (entry == null) {
      return;
    }
    entry.fallbackTimer?.cancel();
    if (!identical(_sessions[entry.session.id], entry.session) ||
        entry.parts.isEmpty) {
      return;
    }
    final sequences = entry.parts.keys.toList()..sort();
    final ordered = <VowifiSmsMessage>[
      for (final seq in sequences) entry.parts[seq]!,
    ];
    final earliest = ordered
        .map((part) => part.timestamp)
        .reduce((a, b) => a.isBefore(b) ? a : b);
    final resolved = ordered.length == 1
        ? ordered.first
        : VowifiSmsMessage(
            direction: VowifiSmsDirection.inbound,
            peer: ordered.first.peer,
            text: ordered.map((part) => part.text).join(),
            timestamp: earliest,
            raw: ordered.first.raw,
            concatReference: ordered.first.concatReference,
            concatTotal: ordered.first.concatTotal,
            mergedPartCount: ordered.length,
          );
    _deliverResolvedIncomingMessage(
      entry.session,
      resolved,
      persistSingle: persistIfNeeded,
    );
    if (notifyUi) {
      notifyListeners();
    }
  }

  void _clearPendingMultipartForSession(String sessionId) {
    final prefix = '$sessionId|';
    final keys = _pendingMultipart.keys
        .where((key) => key.startsWith(prefix))
        .toList(growable: false);
    for (final key in keys) {
      _pendingMultipart.remove(key)?.fallbackTimer?.cancel();
    }
  }

  void _persistIncomingSegment(
    VowifiSessionInfo session,
    VowifiSmsMessage message,
  ) {
    final lineKey = _lineKeyFor(session);
    final peer = message.peer.trim();
    final ref = message.concatReference!;
    final total = message.concatTotal!;
    final seq = message.concatSequence!;
    final at = message.timestamp.toUtc().toIso8601String();
    final simId = sha256.convert(utf8.encode(lineKey)).toString();
    final digest = sha256
        .convert(<int>[
          ...utf8.encode('$lineKey|$peer|$ref|$total|$seq|$at|'),
          ...(message.raw.isNotEmpty
              ? message.raw
              : utf8.encode(message.text)),
        ])
        .toString();
    unawaited(
      _enqueueHistory(
        () => _messageStore.addIncomingSegment(
          lineKey: lineKey,
          peer: peer,
          content: message.text,
          messageId: 'desktop-seg:$digest',
          simId: simId,
          concatReference: ref,
          concatTotal: total,
          concatSequence: seq,
          at: at,
        ),
      ),
    );
  }

  void _persistMessage(
    VowifiSessionInfo session,
    VowifiSmsMessage message, {
    required String state,
  }) {
    final lineKey = _lineKeyFor(session);
    final direction = message.direction == VowifiSmsDirection.outbound
        ? 'outgoing'
        : 'incoming';
    final at = message.timestamp.toUtc().toIso8601String();
    unawaited(
      _enqueueHistory(
        () => _messageStore.add(
          lineKey: lineKey,
          peer: message.peer.trim(),
          content: message.text,
          direction: direction,
          state: state,
          at: at,
        ),
      ),
    );
  }

  void _persistActiveCall(VowifiSessionInfo session, VowifiCallInfo call) {
    final snapshot = (
      callId: call.callId,
      state: call.state.name,
      started: call.startedAt != null,
    );
    if (_lastCallSnapshot[session.id] == snapshot) {
      return;
    }
    _lastCallSnapshot[session.id] = snapshot;
    final lineKey = _lineKeyFor(session);
    unawaited(
      _enqueueHistory(
        () => _callStore.record(
          lineKey: lineKey,
          call: <String, dynamic>{
            'call_id': call.callId,
            'peer': call.peer,
            'direction': call.isOutgoing ? 'outgoing' : 'incoming',
            'state': call.state.name,
            if (call.startedAt != null)
              'started_at': call.startedAt!.toUtc().toIso8601String(),
            if (call.lastError.isNotEmpty) 'last_error': call.lastError,
          },
        ),
      ),
    );
  }

  void _persistEndedCall(
    VowifiSessionInfo session,
    VowifiCallInfo call, {
    String? stateOverride,
    String? errorOverride,
  }) {
    _lastCallSnapshot.remove(session.id);
    final effectiveError = (errorOverride ?? '').isNotEmpty
        ? errorOverride!
        : call.lastError;
    final effectiveState = (stateOverride != null && stateOverride.isNotEmpty)
        ? stateOverride
        : (effectiveError.isNotEmpty ? 'failed' : 'ended');
    final lineKey = _lineKeyFor(session);
    unawaited(
      _enqueueHistory(
        () => _callStore.record(
          lineKey: lineKey,
          call: <String, dynamic>{
            'call_id': call.callId,
            'peer': call.peer,
            'direction': call.isOutgoing ? 'outgoing' : 'incoming',
            'state': effectiveState,
            if (call.startedAt != null)
              'started_at': call.startedAt!.toUtc().toIso8601String(),
            if (effectiveError.isNotEmpty) 'last_error': effectiveError,
          },
        ),
      ),
    );
  }

  void _finalizeActiveCallOnTeardown(VowifiSessionInfo session) {
    final active = session.activeCall;
    session.activeCall = null;
    if (active != null) {
      _persistEndedCall(session, active, stateOverride: 'interrupted');
    } else {
      _lastCallSnapshot.remove(session.id);
    }
  }

  Future<void> _finishSessionCalls(VowifiSessionInfo session) {
    final lineKey = _lineKeyFor(session);
    return _enqueueHistory(() => _callStore.finishActive(lineKey: lineKey));
  }

  Future<void> _notifyIncomingSms(
    VowifiSessionInfo session,
    VowifiSmsMessage message,
  ) async {
    try {
      final rawSender = message.peer.trim();
      final rawText = message.text.trim();
      final displaySender = VoWifiPrivacy.isEnabled
          ? (rawSender.isNotEmpty
                ? VoWifiPrivacy.phoneNumber(rawSender)
                : 'SMS')
          : (rawSender.isNotEmpty ? rawSender : 'SMS');
      final displayText = VoWifiPrivacy.isEnabled
          ? VoWifiPrivacy.privateText(rawText, '••••••')
          : rawText;
      await _notificationService.showVoWifiSmsNotification(
        sender: displaySender,
        body: displayText,
        subtitle: session.profileName.isNotEmpty
            ? VoWifiPrivacy.identifiers(session.profileName)
            : null,
        lineKey: session.id,
      );
    } catch (error, stackTrace) {
      _log.warning(
        'Failed to show SMS notification: $error',
        error,
        stackTrace,
      );
    }
  }

  @override
  void dispose() {
    _autoRenewTimer?.cancel();
    for (final pending in _pendingMultipart.values) {
      pending.fallbackTimer?.cancel();
    }
    _pendingMultipart.clear();
    super.dispose();
  }

  Future<T> _runBusy<T>(Future<T> Function() action) async {
    _busyDepth++;
    notifyListeners();
    try {
      return await action();
    } catch (error) {
      _lastError = error.toString();
      _log.severe('VoWiFi action failed: $error');
      notifyListeners();
      rethrow;
    } finally {
      _busyDepth--;
      notifyListeners();
    }
  }

  String _displayProfileName(EuiccProfile? profile, String iccid) {
    return profile?.nickname ??
        profile?.name ??
        profile?.serviceProviderName ??
        iccid;
  }

  VowifiSmsClient _buildClient({
    required Adapter adapter,
    required Reader reader,
    required VowifiCardInfo info,
    required VowifiSmsConfig config,
    void Function(String line)? onLog,
  }) {
    final clientFactory = _clientFactory;
    if (clientFactory != null) {
      return clientFactory(
        adapter: adapter,
        reader: reader,
        info: info,
        config: config,
        onLog: onLog,
      );
    }

    Future<VowifiAkaResponse> runDigestAka(
      VowifiDigestChallenge challenge,
    ) async {
      onLog?.call('SIP digest AKA challenge received');
      return _simService.authenticateDigestChallenge(
        adapter,
        reader,
        challenge: challenge,
        onLog: onLog,
      );
    }

    return VowifiSmsClient(
      config: config,
      onLog: onLog,
      akaProvider: (challenge) async {
        onLog?.call('IKE/EAP AKA challenge received');
        final aka = await _simService.authenticateIms(
          adapter,
          reader,
          rand: challenge.rand,
          autn: challenge.autn,
          onLog: onLog,
        );
        return VowifiAkaResponse(
          res: aka.res,
          ck: aka.ck,
          ik: aka.ik,
          auts: aka.auts,
        );
      },
      digestAkaProvider: runDigestAka,
      authSecretProvider: (challenge) async {
        final digestAka = await runDigestAka(challenge);
        onLog?.call('Derived AKA RES for SIP digest');
        return _hex(digestAka.res);
      },
    );
  }

  Future<VowifiSmsConfig> _deriveSmsConfig(
    VowifiCardInfo info, {
    required VowifiTransport transport,
    required bool tlsSkipVerify,
    String sipServerOverride = '',
    String epdgServerOverride = '',
  }) async {
    final imei = imeiDigitsFromStoredBytes(await AppSettings().getImei());
    final imeisv = '${imei.substring(0, 14)}00';
    return _simService.deriveSmsConfig(
      info,
      transport: transport,
      tlsSkipVerify: tlsSkipVerify,
      sipServerOverride: sipServerOverride,
      deviceIdentity: imeisv,
      epdgServerOverride: epdgServerOverride,
    );
  }

  Future<String> _resolveDisplayIcon(
    EuiccProfile? profile, {
    required VowifiCardInfo info,
  }) async {
    final custom = profile?.customIcon?.trim() ?? '';
    if (custom.isNotEmpty) {
      return custom;
    }
    String mcc = profile?.mcc?.trim() ?? '';
    String mnc = profile?.mnc?.trim() ?? '';
    if ((mcc.isEmpty || mnc.isEmpty) && info.imsi.length >= 5) {
      final mncLength = info.mncLength == 3 ? 3 : 2;
      mcc = info.imsi.substring(0, 3);
      mnc = info.imsi.substring(3, 3 + mncLength);
    }
    if (mcc.isNotEmpty && mnc.isNotEmpty) {
      final resolved = await OperatorIconService().getIcon(
        mcc: mcc,
        mnc: mnc,
        gid1: profile?.gid1,
        gid2: profile?.gid2,
      );
      if ((resolved ?? '').trim().isNotEmpty) {
        return resolved!.trim();
      }
    }
    return '';
  }

  String _hex(List<int> bytes) =>
      bytes.map((value) => value.toRadixString(16).padLeft(2, '0')).join();
}
