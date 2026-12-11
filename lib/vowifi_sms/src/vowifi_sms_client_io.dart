import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'epdg_tunnel.dart';
import 'ims_digest.dart';
import 'models.dart';
import 'sms_codec.dart';
import 'voice_media.dart';

const String _iphoneUserAgent = 'iPhone14,5 iOS/17.6 IMS/8.0';
// Synthetic fallback using the app's default TAC; normal sessions pass the
// configured device identity from AppSettings.
const String _defaultDeviceIdentity = '3538374100000000';

class VowifiSmsClient {
  VowifiSmsClient({
    required this.config,
    this.authSecretProvider,
    this.digestAkaProvider,
    this.akaProvider,
    this.onLog,
  });

  final VowifiSmsConfig config;
  final Future<String?> Function(VowifiDigestChallenge challenge)?
  authSecretProvider;
  final Future<VowifiAkaResponse?> Function(VowifiDigestChallenge challenge)?
  digestAkaProvider;
  final VowifiAkaProvider? akaProvider;
  final void Function(String line)? onLog;
  final StreamController<VowifiSmsEvent> _events =
      StreamController<VowifiSmsEvent>.broadcast();

  Stream<VowifiSmsEvent> get events => _events.stream;

  _SipConnection? _connection;
  StreamSubscription<Object?>? _socketSubscription;
  BytesBuilder _buffer = BytesBuilder(copy: false);
  Completer<_SipMessage>? _pendingResponse;
  _SipMessage? _pendingRequest;
  final _digest = ImsDigestAuth();
  List<String> _serviceRoutes = const [];
  int? _registrationExpires;
  int _cseq = 1;
  int _smsMr = 0;
  final String _fromTag = _randomToken(10);
  String _registerCallId = _randomToken(16);
  final String _sipInstanceUuid = _randomUuidV4();
  final String _localToTag = _randomToken(8);
  late final int _secSpiC = _randomNonZeroU32();
  late final int _secSpiS = _randomNonZeroU32(exclude: _secSpiC);
  int _secPortC = 0;
  int _secPortS = 0;
  String _securityVerify = '';
  /// Cleared when the P-CSCF rejects the security agreement and plain SIP over
  /// the ePDG tunnel has to be used instead.
  bool _useSecAgree = true;
  int _srvSpiC = 0;
  int _srvSpiS = 0;
  int _srvPortC = 0;
  int _srvPortS = 0;
  String _srvAlg = 'hmac-sha-1-96';
  String _srvEalg = 'null';
  bool _activeInboundViaServerFlow = false;
  String _imsPreferredProfile = '';
  String _imsPreferredKey = '';
  VowifiAkaResponse? _lastDigestAka;
  VowifiSmsConnectionState _state = VowifiSmsConnectionState.disconnected;
  DateTime? _registeredUntil;
  Duration? _registeredDuration;
  String _publicIdentity = '';
  List<String> _associatedIdentities = const <String>[];
  String _preferredIdentityOverride = '';
  final Queue<VowifiSmsMessage> _smsReportQueue = Queue<VowifiSmsMessage>();
  Completer<void>? _smsReportNotifier;
  final Queue<String> _recentIncomingKeys = Queue<String>();
  final Set<String> _recentIncomingKeySet = <String>{};
  _CallDialog? _activeCall;

  DateTime? get registeredUntil => _registeredUntil;
  Duration? get registeredDuration => _registeredDuration;
  String get publicIdentity => _publicIdentity;
  List<String> get associatedIdentities =>
      List<String>.unmodifiable(_associatedIdentities);
  String get preferredIdentity => _preferredIdentityOverride.trim().isNotEmpty
      ? _preferredIdentityOverride.trim()
      : _publicIdentity.trim();
  VowifiCallInfo? get activeCall => _activeCall?.toInfo();

  void setPreferredIdentity(String identity) {
    final trimmed = identity.trim();
    if (trimmed.isEmpty) {
      _preferredIdentityOverride = '';
      return;
    }
    if (_associatedIdentities.any((value) => value == trimmed) ||
        trimmed == _publicIdentity.trim()) {
      _preferredIdentityOverride = trimmed;
    }
  }

  Future<void> connectAndRegister() async {
    if (Platform.isAndroid) {
      throw UnsupportedError('VoWiFi is disabled on Android.');
    }
    _requireConfig();
    if (_state == VowifiSmsConnectionState.registered) {
      return;
    }
    _log(
      'normalized from SIM imsi=${config.imsi} mcc=${config.mcc} mnc=${config.mnc} mnc_length=${config.mncLength} smsc=${config.smsc} domain=${config.domain} epdg=${config.epdgServer} apn=${config.apn} private_identity=${config.privateIdentity}',
    );
    _emitState(VowifiSmsConnectionState.connecting, info: 'Connecting');
    try {
      _connection = await _openConnection();
      final conn = _connection!;
      if (conn is _TunnelSipConnection) {
        if (_vPcscfIdx >= 0) {
          if (conn.tunnel.selectPcscf(_vPcscfIdx)) {
            _log('selected P-CSCF #$_vPcscfIdx: ${conn.remoteHost}');
          }
        }
        if (_vEffectiveTransport == 'tcp' || _vEffectiveTransport == 'auto') {
          final tcpOk = await conn.tunnel.connectTcp(
            remotePort: 5060,
            innerIpsec: false,
            timeout: Duration(
              milliseconds: _vEffectiveTransport == 'tcp' ? 4000 : 2500,
            ),
          );
          if (tcpOk) {
            conn.useTcp = true;
            _log('SIP transport: TCP ${conn.remoteHost}:5060');
          } else if (_vEffectiveTransport == 'tcp') {
            throw StateError(
              'TCP 5060 connect failed to ${conn.remoteHost}:5060',
            );
          } else {
            _log('TCP 5060 unreachable/timeout; falling back to UDP');
          }
        }
        _socketSubscription = conn.tunnel.packetEvents.listen(
          (event) {
            _activeInboundViaServerFlow = event.viaServerFlow;
            try {
              _onData(event.data);
            } finally {
              _activeInboundViaServerFlow = false;
            }
          },
          onDone: _handleSocketDone,
          onError: _handleSocketError,
          cancelOnError: false,
        );
        _secPortC = conn.tunnel.localPort;
        _secPortS = _vSamePort ? conn.tunnel.localPort : conn.tunnel.localServerPort;
      } else {
        _socketSubscription = conn.listen(
          _onData,
          onDone: _handleSocketDone,
          onError: _handleSocketError,
          cancelOnError: false,
        );
        _secPortC = conn.localPort;
        _secPortS = _vSamePort ? conn.localPort : conn.localPort + 1;
      }
      if (!_vCallIdNoHost && conn.localHost.isNotEmpty) {
        _registerCallId = '${_randomToken(16)}@${conn.localHost}';
      }
      _emitState(
        VowifiSmsConnectionState.connected,
        info:
            'Connected to ${conn.remoteHost}:${conn.remotePort} (${conn.sipTransport})',
      );

      await _performRegister();
    } catch (error) {
      // Leave no tunnel socket or keepalive timer behind a failed attempt.
      // Cancelled first, so closing does not report a second state change.
      await _socketSubscription?.cancel();
      _socketSubscription = null;
      try {
        await _connection?.close();
      } catch (_) {}
      _connection = null;
      _emitState(VowifiSmsConnectionState.error, error: error.toString());
      rethrow;
    }
  }

  Future<void> refreshRegistration() async {
    if (_connection == null) {
      throw StateError('Socket is not connected');
    }
    await _performRegister();
  }

  Future<void> disconnect() async {
    try {
      await hangupOrRejectCall(reason: 'Disconnected');
    } catch (_) {}
    await _socketSubscription?.cancel();
    _socketSubscription = null;
    await _connection?.close();
    _connection = null;
    _buffer = BytesBuilder(copy: false);
    final pending = _pendingResponse;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(StateError('Disconnected'));
    }
    _pendingResponse = null;
    _pendingRequest = null;
    _serviceRoutes = const [];
    _securityVerify = '';
    _srvSpiC = 0;
    _srvSpiS = 0;
    _srvPortC = 0;
    _srvPortS = 0;
    _srvAlg = 'hmac-sha-1-96';
    _srvEalg = 'null';
    _registrationExpires = null;
    _registeredDuration = null;
    _digest.clear();
    _smsReportQueue.clear();
    _smsReportNotifier = null;
    _recentIncomingKeys.clear();
    _recentIncomingKeySet.clear();
    _emitState(VowifiSmsConnectionState.disconnected, info: 'Disconnected');
  }

  Future<void> _ensureTransportReady() async {
    final conn = _connection;
    if (conn is! _TunnelSipConnection ||
        !conn.useTcp ||
        conn.tunnel.isTcpConnected) {
      return;
    }
    final reconnected = await conn.tunnel.connectTcp(
      remotePort: conn.remotePort,
      innerIpsec: _securityVerify.isNotEmpty,
      timeout: const Duration(seconds: 3),
    );
    if (!reconnected) {
      _log('TCP reconnect failed; falling back to UDP');
      conn.useTcp = false;
    }
  }

  Future<void> sendTextSms(String to, String text) async {
    if (_state != VowifiSmsConnectionState.registered) {
      throw StateError('Not registered');
    }
    await _ensureTransportReady();
    _smsReportQueue.clear();
    _smsReportNotifier = null;
    final rpdu = SmsCodec.encodeSubmitRpdu(
      config.smsc,
      to,
      text,
      _smsMr++ & 0xFF,
    );
    final requestUri = _smsRequestUri();
    final toUri = _smscToUri();
    _log(
      'SMS submit to=$to smsc=${config.smsc} req-uri=$requestUri to-uri=$toUri mr=${_smsMr - 1} rpdu=${_hex(rpdu)}',
    );
    final reqMsg = _buildMessageRequest(
      requestUri: requestUri,
      toUri: toUri,
      body: rpdu,
      contentType: 'application/vnd.3gpp.sms',
    );
    _logRequest('SMS MESSAGE send', reqMsg);
    var response = await _sendRequestAwaitResponse(reqMsg);
    if (response.statusCode == 494) {
      final securityServer = response.header('security-server');
      if (securityServer.isNotEmpty) {
        _applySecurityServerSelection(securityServer);
      }
      response = await _sendRequestAwaitResponse(
        _buildMessageRequest(
          requestUri: requestUri,
          toUri: toUri,
          body: rpdu,
          contentType: 'application/vnd.3gpp.sms',
        ),
      );
    }
    if (_isDigestChallenge(response)) {
      final authHeader = await _authorizationHeader(
        method: 'MESSAGE',
        uri: requestUri,
        rawHeader: _challengeHeader(response),
        body: rpdu,
      );
      response = await _sendRequestAwaitResponse(
        _buildMessageRequest(
          requestUri: requestUri,
          toUri: toUri,
          body: rpdu,
          contentType: 'application/vnd.3gpp.sms',
          authHeaderName: response.statusCode == 407
              ? 'Proxy-Authorization'
              : 'Authorization',
          authHeaderValue: authHeader,
        ),
      );
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      _log(
        'SMS send rejected: status=${response.startLine} warning="${response.header('warning')}" unsupported="${response.header('unsupported')}"',
      );
      throw StateError('MESSAGE failed: ${response.startLine}');
    }
    _log('SMS send accepted: ${response.startLine} to=$to');

    _events.add(
      VowifiSmsEvent.message(
        VowifiSmsMessage(
          direction: VowifiSmsDirection.outbound,
          peer: to,
          text: text,
          timestamp: DateTime.now(),
          status: response.startLine,
        ),
      ),
    );
    final deadline = DateTime.now().add(const Duration(seconds: 6));
    while (true) {
      final remaining = deadline.difference(DateTime.now());
      if (remaining <= Duration.zero) {
        break;
      }
      final report = await _waitForSmsReport(remaining);
      if (report == null) {
        break;
      }
      final upper = report.text.toUpperCase();
      if (upper.contains('SMS-SUBMIT-REPORT FAILURE') ||
          upper.contains('SMS-RP-ERROR')) {
        throw StateError('MESSAGE failed: ${report.text}');
      }
      if (upper.contains('SMS-SUBMIT-REPORT ACCEPTED') ||
          upper.contains('SMS-STATUS-REPORT') ||
          upper.contains('SMS-RP-ACK')) {
        _log('SMS report: ${report.text}');
        return;
      }
      _log('Ignoring intermediate SMS report: ${report.text}');
    }
  }

  Future<void> _performRegister() async {
    await _ensureTransportReady();
    _log(
      'trying REGISTER via P-CSCF ${_connection!.remoteHost}:${_connection!.remotePort}',
    );
    final step1 = _buildRegister();
    // _log('DEBUG REGISTER size: ${step1.length} bytes');
    _logRequest('REGISTER step1 send', step1);
    var response = await _sendRequestAwaitResponse(step1);
    _logVisible('REGISTER step1 status=${response.startLine}');
    var authRound = 0;
    var expiryRetried = false;
    while (true) {
      if (response.statusCode == 423 && !expiryRetried) {
        final minimum = int.tryParse(response.header('min-expires'));
        if (minimum == null || minimum <= 0 || minimum > 0x7fffffff) {
          throw const FormatException('Invalid IMS Min-Expires');
        }
        _registrationExpires = minimum > config.registerExpires
            ? minimum
            : config.registerExpires;
        expiryRetried = true;
        response = await _sendRequestAwaitResponse(_buildRegister());
        continue;
      }
      if (!_isDigestChallenge(response) || authRound >= 3) break;
      _log('REGISTER authentication challenge round=${authRound + 1}');
      final securityServer = (response.headers['security-server'] ??
              const <String>[])
          .map((value) => value.trim())
          .where((value) => value.isNotEmpty)
          .join(', ');
      final authHeaderRaw = await _authorizationHeader(
        method: 'REGISTER',
        uri: 'sip:${config.requestRealm}',
        rawHeader: _challengeHeader(response),
      );
      final isResync =
          _lastDigestAka != null && _lastDigestAka!.auts.isNotEmpty;
      final connection = _connection;
      final hasNewSecurityServer =
          !isResync && securityServer.isNotEmpty && _useSecAgree;
      if (hasNewSecurityServer) {
        _applySecurityServerSelection(securityServer);
      }
      var authHeader = authHeaderRaw;
      if (!isResync &&
          _securityVerify.isNotEmpty &&
          !_vNoIntegProt &&
          !authHeader.toLowerCase().contains('integrity-protected=')) {
        authHeader = '$authHeader, integrity-protected=yes';
      }
      if (hasNewSecurityServer &&
          connection is _TunnelSipConnection &&
          _lastDigestAka != null &&
          _lastDigestAka!.ik.isNotEmpty &&
          _lastDigestAka!.ck.isNotEmpty) {
        final ik = Uint8List.fromList(_lastDigestAka!.ik);
        final ck = Uint8List.fromList(_lastDigestAka!.ck);
        if (connection.useTcp) {
          final targetPort = _srvPortS > 0 ? _srvPortS : 5060;
          connection.tunnel.configureImsIpSec(
            spiIn: _secSpiC,
            spiOut: _srvSpiS,
            portC: _secPortC,
            portIn: _secPortC,
            peerPortIn: targetPort,
            ik: ik,
            ck: ck,
            alg: _srvAlg,
            ealg: _srvEalg,
            serverSpiIn: _secSpiS,
            serverSpiOut: _srvSpiC,
            portS: _secPortS,
            peerServerPortC: _srvPortC > 0 ? _srvPortC : 5060,
          );
          await connection.tunnel.closeTcp();
          _buffer = BytesBuilder(copy: false);
          final protTcpOk = await connection.tunnel.connectTcp(
            remotePort: targetPort,
            innerIpsec: true,
            timeout: const Duration(seconds: 4),
          );
          if (protTcpOk) {
            _log('inner IPsec TCP established to ${connection.remoteHost}:$targetPort');
            final step2 = _buildRegister(
              authHeaderName: response.statusCode == 407
                  ? 'Proxy-Authorization'
                  : 'Authorization',
              authHeaderValue: authHeader,
            );
            _logRequest('REGISTER step2 send round=$authRound', step2);
            response = await _sendRequestAwaitResponse(step2);
          } else {
            _log('inner IPsec TCP failed; falling back to inner IPsec UDP');
            connection.useTcp = false;
            final step2 = _buildRegister(
              authHeaderName: response.statusCode == 407
                  ? 'Proxy-Authorization'
                  : 'Authorization',
              authHeaderValue: authHeader,
            );
            _logRequest('REGISTER step2 send round=$authRound', step2);
            response = await _sendAuthWithImsFallback(
              connection,
              step2,
              _lastDigestAka!.ik,
              _lastDigestAka!.ck,
            );
          }
        } else {
          final step2 = _buildRegister(
            authHeaderName: response.statusCode == 407
                ? 'Proxy-Authorization'
                : 'Authorization',
            authHeaderValue: authHeader,
          );
          _logRequest('REGISTER step2 send round=$authRound', step2);
          response = await _sendAuthWithImsFallback(
            connection,
            step2,
            _lastDigestAka!.ik,
            _lastDigestAka!.ck,
          );
        }
      } else {
        final step2 = _buildRegister(
          authHeaderName: response.statusCode == 407
              ? 'Proxy-Authorization'
              : 'Authorization',
          authHeaderValue: authHeader,
        );
        _logRequest('REGISTER step2 send round=$authRound', step2);
        response = await _sendRequestAwaitResponse(step2);
      }
      _logVisible('REGISTER step2 status round=$authRound: ${response.startLine}');
      authRound++;
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      _logVisible(
        'REGISTER rejected status=${response.startLine} require="${response.header('require')}" proxy-require="${response.header('proxy-require')}" unsupported="${response.header('unsupported')}" warning="${response.header('warning')}"',
      );
      // Full response dump: a 400 from a P-CSCF rarely says why in one header.
      _logVisible('REGISTER rejected headers: ${response.headers}');
      if (response.body.isNotEmpty) {
        _logVisible(
          'REGISTER rejected body: '
          '${String.fromCharCodes(response.body).replaceAll(RegExp(r'\s+'), ' ')}',
        );
      }
      _serviceRoutes = const [];
      throw StateError('REGISTER failed: ${response.startLine}');
    }

    final routes = <String>[
      for (final value in response.headers['service-route'] ?? const <String>[])
        ...splitSipHeaderValues(value),
    ];
    if (routes.length > 32 ||
        routes.any(
          (route) => !RegExp(
            r'<sips?:[^<>\s]+;lr(?:[;?][^<>\s]*)?>',
            caseSensitive: false,
          ).hasMatch(route),
        )) {
      throw const FormatException('Invalid IMS Service-Route');
    }
    _serviceRoutes = routes;
    _registeredUntil = _extractRegistrationExpiry(response);
    _associatedIdentities = _extractAssociatedIdentities(response);
    _publicIdentity = _extractAssociatedIdentity(response);
    if (_preferredIdentityOverride.trim().isNotEmpty &&
        !_associatedIdentities.contains(_preferredIdentityOverride.trim())) {
      _preferredIdentityOverride = '';
    }
    if (_publicIdentity.isNotEmpty) {
      _log('selected public identity from register: $_publicIdentity');
    }
    if (_associatedIdentities.isNotEmpty) {
      for (final identity in _associatedIdentities) {
        _log('P-Associated-URI: <$identity>');
      }
    }
    _log('registered: ${response.startLine}');
    _emitState(VowifiSmsConnectionState.registered, info: response.startLine);
  }

  void _requireConfig() {
    if (config.sipServer.trim().isEmpty ||
        config.domain.trim().isEmpty ||
        config.username.trim().isEmpty ||
        config.smsc.trim().isEmpty) {
      throw ArgumentError('Missing SIP server, domain, username, or SMSC.');
    }
  }

  Future<_SipConnection> _openConnection() async {
    if (config.useEpdg) {
      final provider = akaProvider;
      if (provider == null) {
        throw StateError('AKA provider required for ePDG attach');
      }
      final tunnel = await VowifiEpdgTunnel.attach(
        config: config,
        akaProvider: provider,
        onInfo: (info) {
          _log(info);
          _events.add(VowifiSmsEvent.info(info));
        },
      );
      return _TunnelSipConnection(tunnel);
    }
    final endpoint = _parseEndpoint(config.sipServer, config.transport);
    return _SocketSipConnection(await switch (config.transport) {
      VowifiTransport.udp => throw UnsupportedError(
        'Direct UDP SIP is not implemented',
      ),
      VowifiTransport.tcp => Socket.connect(
        endpoint.host,
        endpoint.port,
        timeout: const Duration(seconds: 10),
      ),
      VowifiTransport.tls => SecureSocket.connect(
        endpoint.host,
        endpoint.port,
        timeout: const Duration(seconds: 10),
        onBadCertificate: (_) => config.tlsSkipVerify,
      ),
    });
  }

  Future<_SipMessage> _sendRequestAwaitResponse(
    List<int> request, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    if (_connection == null) {
      throw StateError('Socket is not connected');
    }
    if (_pendingResponse != null) {
      throw StateError('Another SIP request is already in flight');
    }
    final completer = Completer<_SipMessage>();
    _pendingResponse = completer;
    _pendingRequest = _SipMessage.parse(request);
    final deadline = Timer(timeout, () {
      if (!completer.isCompleted) {
        completer.completeError(
          TimeoutException('IMS SIP transaction timed out', timeout),
        );
      }
    });
    try {
      final results = await Future.wait<Object?>([
        completer.future,
        _connection!.send(Uint8List.fromList(request)),
      ], eagerError: true);
      final response = results.first as _SipMessage;
      _logResponse(response);
      return response;
    } finally {
      deadline.cancel();
      if (identical(_pendingResponse, completer)) {
        _pendingResponse = null;
        _pendingRequest = null;
      }
    }
  }

  void _onData(Uint8List data) {
    try {
      _buffer.add(data);
      while (true) {
        final message = _tryParseMessage(_buffer.takeBytes());
        if (message.remaining.isNotEmpty) _buffer.add(message.remaining);
        if (message.message == null) break;
        _handleMessage(message.message!);
      }
    } on FormatException catch (error) {
      _buffer = BytesBuilder(copy: false);
      _handleSocketError(error);
      unawaited(_connection?.close());
    }
  }

  void _handleMessage(_SipMessage message) {
    if (message.isResponse) {
      final dlg = _activeCall;
      if (dlg != null && message.header('call-id') == dlg.callId) {
        _handleCallResponse(dlg, message);
        return;
      }
      final pending = _pendingResponse;
      final request = _pendingRequest;
      if (pending != null &&
          !pending.isCompleted &&
          request != null &&
          message.statusCode >= 200 &&
          message.statusCode <= 699 &&
          message.header('call-id') == request.header('call-id') &&
          _cseqKey(message) == _cseqKey(request) &&
          _viaBranch(message) == _viaBranch(request) &&
          _viaBranch(request).isNotEmpty) {
        pending.complete(message);
      } else {
        _logResponse(message);
      }
      return;
    }

    switch (message.method) {
      case 'INVITE':
        _handleIncomingInvite(
          message,
          viaServerFlow: _activeInboundViaServerFlow,
        );
        break;
      case 'ACK':
      case 'PRACK':
      case 'UPDATE':
      case 'INFO':
      case 'CANCEL':
      case 'BYE':
        _handleIncomingCallControl(
          message,
          viaServerFlow: _activeInboundViaServerFlow,
        );
        break;
      case 'MESSAGE':
        _log(
          'MESSAGE received content-type="${message.header('content-type')}" from="${message.header('from')}" pai="${message.header('p-asserted-identity')}" body=${_hex(message.body)}',
        );
        _sendResponse(message, 200, 'OK');
        final contentType = message.header('content-type');
        final ack = contentType.contains('application/vnd.3gpp.sms')
            ? SmsCodec.buildRpAck(message.body)
            : null;
        if (ack != null) {
          final destination = _extractUri(
            _firstNonEmpty(
              message.header('p-asserted-identity'),
              message.header('from'),
            ),
          );
          if (destination.isNotEmpty) {
            _sendUntracked(
              Uint8List.fromList(
                _buildSmsRpAckRequest(
                  destination: destination,
                  inReplyTo: _firstNonEmpty(
                    message.header('call-id'),
                    message.header('callid'),
                  ),
                  body: ack,
                ),
              ),
            );
            _log('SMS RP-ACK sent to=$destination');
          }
        }
        final incomingKey = _incomingMessageKey(message);
        if (_recentIncomingKeySet.contains(incomingKey)) {
          _log(
            'Duplicate inbound MESSAGE ignored call-id="${message.header('call-id')}" cseq="${message.header('cseq')}"',
          );
          break;
        }
        _rememberIncomingKey(incomingKey);
        try {
          final decoded = SmsCodec.decode(contentType, message.body);
          _log('SMS report/message: ${decoded.text}');
          if (_isSmsReport(decoded)) {
            _smsReportQueue.add(decoded);
            _smsReportNotifier?.complete();
            _smsReportNotifier = null;
          }
          _events.add(VowifiSmsEvent.message(decoded));
        } catch (error) {
          _events.add(VowifiSmsEvent.error('SMS decode failed: $error'));
        }
        break;
      case 'OPTIONS':
      case 'NOTIFY':
        _sendResponse(message, 200, 'OK');
        break;
      default:
        _sendResponse(message, 405, 'Method Not Allowed');
        break;
    }
  }

  void _sendResponse(_SipMessage request, int statusCode, String reason) {
    if (_connection == null) {
      return;
    }
    final to = request.header('to').contains(';tag=')
        ? request.header('to')
        : '${request.header('to')};tag=$_localToTag';
    final lines = <String>[
      'SIP/2.0 $statusCode $reason',
      for (final via in request.headers['via'] ?? const <String>[]) 'Via: $via',
      'From: ${request.header('from')}',
      'To: $to',
      'Call-ID: ${request.header('call-id')}',
      'CSeq: ${request.header('cseq')}',
      'Content-Length: 0',
      '',
      '',
    ];
    _log('SIP response tx: SIP/2.0 $statusCode $reason for ${request.method}');
    _sendUntracked(
      Uint8List.fromList(ascii.encode(lines.join('\r\n'))),
      viaServerFlow: _activeInboundViaServerFlow,
    );
  }

  void _sendUntracked(Uint8List data, {bool viaServerFlow = false}) {
    final connection = _connection;
    if (connection == null) return;
    final sendFuture =
        (viaServerFlow && connection is _TunnelSipConnection)
            ? connection.tunnel.sendOnServerFlow(data)
            : connection.send(data);
    unawaited(
      sendFuture.catchError((Object error, StackTrace stack) {
        if (identical(connection, _connection)) {
          _handleSocketError(error, stack);
        }
      }),
    );
  }

  void _handleSocketDone() {
    _failPending(StateError('IMS SIP connection closed'));
    _emitState(VowifiSmsConnectionState.disconnected, info: 'Socket closed');
  }

  void _handleSocketError(Object error, [StackTrace? _]) {
    _failPending(error);
    _emitState(VowifiSmsConnectionState.error, error: error.toString());
  }

  void _failPending(Object error) {
    final pending = _pendingResponse;
    if (pending != null && !pending.isCompleted) pending.completeError(error);
  }

  bool _isSmsReport(VowifiSmsMessage message) {
    final upper = message.text.toUpperCase();
    return message.direction == VowifiSmsDirection.system &&
        (upper.contains('SMS-SUBMIT-REPORT') ||
            upper.contains('SMS-STATUS-REPORT') ||
            upper.contains('SMS-RP-ACK') ||
            upper.contains('SMS-RP-ERROR') ||
            upper.contains('SMS-RPDU'));
  }

  Future<VowifiSmsMessage?> _waitForSmsReport(Duration timeout) async {
    if (_smsReportQueue.isNotEmpty) {
      return _smsReportQueue.removeFirst();
    }
    final notifier = Completer<void>();
    _smsReportNotifier = notifier;
    try {
      await notifier.future.timeout(timeout);
    } on TimeoutException {
      return null;
    } finally {
      if (identical(_smsReportNotifier, notifier)) {
        _smsReportNotifier = null;
      }
    }
    return _smsReportQueue.isEmpty ? null : _smsReportQueue.removeFirst();
  }

  String _incomingMessageKey(_SipMessage message) {
    return [
      message.method,
      message.header('call-id'),
      message.header('cseq'),
      message.header('from'),
      _hex(message.body),
    ].join('|');
  }

  void _rememberIncomingKey(String key) {
    if (_recentIncomingKeySet.add(key)) {
      _recentIncomingKeys.addLast(key);
    }
    while (_recentIncomingKeys.length > 256) {
      final removed = _recentIncomingKeys.removeFirst();
      _recentIncomingKeySet.remove(removed);
    }
  }

  void _emitState(
    VowifiSmsConnectionState state, {
    String? info,
    String? error,
  }) {
    _state = state;
    _events.add(VowifiSmsEvent.state(state, info: info, error: error));
  }

  List<int> _buildRegister({String? authHeaderName, String? authHeaderValue}) {
    final endpoint = _connection!;
    final viaTransport = endpoint.sipTransport;
    final initial = authHeaderName == null || authHeaderValue == null;
    final viaPort = _secPortC > 0 ? _secPortC : endpoint.localPort;
    final contactPort = (_useSecAgree && _secPortS > 0 && !_vSamePort)
        ? _secPortS
        : viaPort;
    final contact = _registerContact(endpoint, contactPort);
    final sentBy = _sipHostPort(endpoint.localHost, viaPort);
    final branch = 'z9hG4bK${_randomToken(8)}';
    final viaValue = _vViaBranchFirst
        ? 'SIP/2.0/$viaTransport $sentBy;branch=$branch;rport'
        : 'SIP/2.0/$viaTransport $sentBy;rport;branch=$branch';
    final routePort =
        (_securityVerify.isNotEmpty && _srvPortS > 0) ? _srvPortS : endpoint.remotePort;
    final routeTransport =
        viaTransport == 'TCP' ? ';transport=tcp' : '';
    final headers = <List<String>>[
      ['Via', viaValue],
      ['Max-Forwards', '70'],
      if (_vRoute)
        [
          'Route',
          '<sip:${_sipUriHost(endpoint.remoteHost)}:$routePort$routeTransport;lr>',
        ],
      ['From', '<${_identityUri()}>;tag=$_fromTag'],
      ['To', '<${_identityUri()}>'],
      ['Call-ID', _registerCallId],
      ['CSeq', '${_cseq++} REGISTER'],
      if (_useSecAgree && !_vNoRequire) ...<List<String>>[
        ['Require', 'sec-agree'],
        ['Proxy-Require', 'sec-agree'],
      ],
      ['Contact', contact],
      ['Expires', (_registrationExpires ?? config.registerExpires).toString()],
      ['Allow', 'INVITE, ACK, CANCEL, BYE, UPDATE, PRACK, MESSAGE, NOTIFY, OPTIONS'],
      [
        'Supported',
        _useSecAgree
            ? (_vSupportedGruu ? 'path, sec-agree, gruu' : 'path, sec-agree')
            : 'path',
      ],
      if (_vVisited) ['P-Visited-Network-ID', '"${config.requestRealm}"'],
      if (!_vNoPani)
        [
          'P-Access-Network-Info',
          _vPaniAuth
              ? 'IEEE-802.11;i-wlan-node-id=000000000000;network-provided'
              : 'IEEE-802.11;i-wlan-node-id=000000000000',
        ],
      if (_vCell)
        [
          'Cellular-Network-Info',
          '3GPP-E-UTRAN-FDD;utran-cell-id-3gpp=${config.mcc}${config.mnc.replaceFirst(RegExp(r'^0+'), '')}0000000;cell-info-age=0',
        ],
      if (_vPrefId) ['P-Preferred-Identity', '<${_identityUri()}>'],
      if (_vAcceptContact) ...<List<String>>[
        ['Accept-Contact', '*;+g.3gpp.smsip'],
        ['Accept-Contact', '*;+g.3gpp.icsi-ref="urn%3Aurn-7%3A3gpp-service.ims.icsi.mmtel"'],
      ],
      ['User-Agent', _vUserAgent.isNotEmpty ? _vUserAgent : _iphoneUserAgent],
      if (_useSecAgree) ['Security-Client', _securityClient()],
    ];
    if (_securityVerify.isNotEmpty) {
      headers.add(['Security-Verify', _securityVerify]);
    }
    if (!initial) {
      headers.add([authHeaderName, authHeaderValue]);
    } else if (_vAuthMode != 'none') {
      headers.add(['Authorization', _initialRegisterAuthorization(_vAuthMode)]);
    }
    return _buildRequest(
      'REGISTER sip:${config.requestRealm} SIP/2.0',
      headers,
      const <int>[],
    );
  }

  List<int> _buildMessageRequest({
    required String requestUri,
    required String toUri,
    required List<int> body,
    required String contentType,
    String? authHeaderName,
    String? authHeaderValue,
    List<List<String>> extraHeaders = const <List<String>>[],
  }) {
    final endpoint = _connection!;
    final viaTransport = endpoint.sipTransport;
    final sentBy = _sipHostPort(endpoint.localHost, endpoint.localPort);
    final contactPort =
        (_useSecAgree && _secPortS > 0 && !_vSamePort) ? _secPortS : endpoint.localPort;
    final routeTransport = viaTransport == 'TCP' ? ';transport=tcp' : '';
    final headers = <List<String>>[
      [
        'Via',
        'SIP/2.0/$viaTransport $sentBy;rport;branch=z9hG4bK${_randomToken(8)}',
      ],
      ['Max-Forwards', '70'],
      ['From', '<${_identityUri()}>;tag=$_fromTag'],
      ['To', '<$toUri>'],
      ['Call-ID', '${_randomToken(16)}@${endpoint.localHost}'],
      ['CSeq', '${_cseq++} MESSAGE'],
      ['Contact', _registerContact(endpoint, contactPort)],
      ['P-Preferred-Identity', '<${_identityUri()}>'],
      if (_useSecAgree) ...<List<String>>[
        ['Require', 'sec-agree'],
        ['Proxy-Require', 'sec-agree'],
      ],
      if (endpoint is _TunnelSipConnection)
        [
          'P-Access-Network-Info',
          'IEEE-802.11;i-wlan-node-id=000000000000',
        ],
      ['User-Agent', _vUserAgent.isNotEmpty ? _vUserAgent : _iphoneUserAgent],
      ['Content-Type', contentType],
      if (endpoint is _TunnelSipConnection)
        [
          'Route',
          '<sip:${_sipUriHost(endpoint.remoteHost)}:${endpoint.remotePort}$routeTransport;lr>',
        ],
      for (final route in _serviceRoutes) ['Route', route],
    ];
    if (contentType.contains('application/vnd.3gpp.sms')) {
      headers.addAll(<List<String>>[
        ['Content-Transfer-Encoding', 'binary'],
        [
          'Supported',
          _useSecAgree ? 'path, gruu, sec-agree' : 'path, gruu',
        ],
        ['Allow', 'MESSAGE'],
        ['Accept-Contact', '*;+g.3gpp.smsip'],
        ['Request-Disposition', 'no-fork'],
      ]);
    }
    if (_useSecAgree) {
      final securityClient = _securityClient();
      if (securityClient.isNotEmpty) {
        headers.add(['Security-Client', securityClient]);
      }
      if (_securityVerify.isNotEmpty) {
        headers.add(['Security-Verify', _securityVerify]);
      }
    }
    if (authHeaderName != null && authHeaderValue != null) {
      headers.add([authHeaderName, authHeaderValue]);
    }
    if (extraHeaders.isNotEmpty) {
      headers.addAll(extraHeaders);
    }
    return _buildRequest('MESSAGE $requestUri SIP/2.0', headers, body);
  }

  List<int> _buildSmsRpAckRequest({
    required String destination,
    required String inReplyTo,
    required List<int> body,
  }) {
    final extraHeaders = <List<String>>[];
    final trimmedReplyTo = inReplyTo.trim();
    if (trimmedReplyTo.isNotEmpty) {
      extraHeaders.add(['In-Reply-To', trimmedReplyTo]);
    }
    return _buildMessageRequest(
      requestUri: destination,
      toUri: destination,
      body: body,
      contentType: 'application/vnd.3gpp.sms',
      extraHeaders: extraHeaders,
    );
  }

  List<int> _buildRequest(
    String startLine,
    List<List<String>> headers,
    List<int> body,
  ) {
    final builder = StringBuffer('$startLine\r\n');
    for (final header in headers) {
      builder.write('${header[0]}: ${header[1]}\r\n');
    }
    builder.write('Content-Length: ${body.length}\r\n\r\n');
    return <int>[...ascii.encode(builder.toString()), ...body];
  }

  _ParsedMessage _tryParseMessage(Uint8List bytes) {
    // RFC 5626 flow keepalives can precede the next stream message.
    while (bytes.length >= 2 && bytes[0] == 13 && bytes[1] == 10) {
      bytes = Uint8List.sublistView(bytes, 2);
    }
    final separator = _indexOf(bytes, const <int>[13, 10, 13, 10]);
    if (separator < 0) {
      if (bytes.length > 65536) {
        throw const FormatException('SIP headers too large');
      }
      return _ParsedMessage(null, bytes);
    }
    if (separator > 65536) throw const FormatException('SIP headers too large');
    final headerText = latin1.decode(
      bytes.sublist(0, separator),
      allowInvalid: true,
    );
    final lines = headerText.split('\r\n');
    if (lines.isEmpty) {
      return _ParsedMessage(null, bytes);
    }
    var contentLength = 0;
    var hasContentLength = false;
    for (final line in lines.skip(1)) {
      final index = line.indexOf(':');
      if (index <= 0) {
        continue;
      }
      final key = line.substring(0, index).trim().toLowerCase();
      if (key == 'content-length' || key == 'l') {
        final parsed = int.tryParse(line.substring(index + 1).trim());
        if (parsed == null || parsed < 0 || parsed > 1024 * 1024) {
          throw const FormatException('Invalid SIP Content-Length');
        }
        if (hasContentLength && parsed != contentLength) {
          throw const FormatException('Conflicting SIP Content-Length');
        }
        contentLength = parsed;
        hasContentLength = true;
      }
    }
    final messageLength = separator + 4 + contentLength;
    if (bytes.length < messageLength) {
      return _ParsedMessage(null, bytes);
    }

    final message = _SipMessage.parse(bytes.sublist(0, messageLength));
    final remaining = bytes.sublist(messageLength);
    return _ParsedMessage(message, remaining);
  }

  bool _isDigestChallenge(_SipMessage message) {
    return message.statusCode == 401 ||
        message.statusCode == 407 ||
        _challengeHeader(message).isNotEmpty;
  }

  String _contactUser() {
    final id = _identityUri().trim();
    final lower = id.toLowerCase();
    if (lower.startsWith('sip:') || lower.startsWith('sips:')) {
      final rest = id.substring(id.indexOf(':') + 1);
      final at = rest.indexOf('@');
      if (at > 0) {
        return rest.substring(0, at);
      }
    }
    return config.username;
  }

  /// Formats a 14..16 digit IMEI/IMEISV into RFC 7254 `TAC-SNR-spare` form.
  static String _formatGsmaImeiUrn(String raw, {bool keep15thDigit = false}) {
    final digits = raw.replaceAll(RegExp(r'\D'), '');
    if (digits.length < 14) {
      return raw.trim();
    }
    final tac = digits.substring(0, 8);
    final snr = digits.substring(8, 14);
    final spare = (keep15thDigit && digits.length >= 15) ? digits[14] : '0';
    return '$tac-$snr-$spare';
  }

  String _sipInstanceUrn() {
    final configuredIdentity = config.deviceIdentity.trim();
    final deviceIdentity = configuredIdentity.isEmpty
        ? _defaultDeviceIdentity
        : configuredIdentity;
    switch (_vInstanceMode) {
      case 'uuid':
        return '<urn:uuid:$_sipInstanceUuid>';
      case 'rawimei':
        return '<urn:gsma:imei:$deviceIdentity>';
      case 'imei15':
        return '<urn:gsma:imei:${_formatGsmaImeiUrn(deviceIdentity, keep15thDigit: true)}>';
      case 'imei':
      default:
        return '<urn:gsma:imei:${_formatGsmaImeiUrn(deviceIdentity)}>';
    }
  }

  String _registerContact(_SipConnection endpoint, int port) {
    final instance = _sipInstanceUrn();
    final host = _sipUriHost(endpoint.localHost);
    final expires = _registrationExpires ?? config.registerExpires;
    final transportParam = _vContactNoTransport
        ? ''
        : ';transport=${endpoint.sipTransport.toLowerCase()}';
    final userPhoneParam = _vContactUserPhone ? ';user=phone' : '';
    final uriPart = '<sip:${_contactUser()}@$host:$port$userPhoneParam$transportParam>';
    if (_vContactVf) {
      return '$uriPart'
          ';audio'
          ';+g.3gpp.mid-call'
          ';+g.3gpp.srvcc-alerting'
          ';+g.3gpp.ps2cs-srvcc-orig-pre-alerting'
          '${_vNoContactIcsi ? '' : ';+g.3gpp.icsi-ref="urn%3Aurn-7%3A3gpp-service.ims.icsi.mmtel"'}'
          ';+g.3gpp.smsip'
          ';+sip.instance="$instance"'
          ';+g.3gpp.accesstype="IEEE-802.11"'
          ';expires=$expires';
    }
    return '$uriPart'
        '${_vNoContactIcsi ? '' : ';+g.3gpp.icsi-ref="urn%3Aurn-7%3A3gpp-service.ims.icsi.mmtel"'}'
        ';+g.3gpp.smsip'
        '${_vContactGsma ? ';+g.3gpp.iari-ref="urn%3Aurn-7%3A3gpp-application.ims.iari.gsma-is"' : ''}'
        ';+sip.instance="$instance"'
        ';expires=$expires';
  }

  String _firstNonEmpty(String a, String b) {
    final first = a.trim();
    if (first.isNotEmpty) {
      return first;
    }
    return b.trim();
  }

  String _securityClient() {
    final portC = _secPortC > 0 ? _secPortC : (_connection?.localPort ?? 0);
    final portS = _secPortS > 0
        ? _secPortS
        : (_vSamePort ? portC : portC + 1);
    String mech(String alg, String ealg, {String sep = '; '}) =>
        'ipsec-3gpp${sep}alg=$alg${sep}ealg=$ealg${sep}prot=esp${sep}mod=trans'
        '${sep}spi-c=$_secSpiC${sep}spi-s=$_secSpiS${sep}port-c=$portC${sep}port-s=$portS';
    switch (_vSecClientMode) {
      case 'sha1_null':
        return mech('hmac-sha-1-96', 'null');
      case 'md5_null':
        return mech('hmac-md5-96', 'null');
      case 'md5_aes_null':
        return '${mech('hmac-md5-96', 'aes-cbc')}, ${mech('hmac-md5-96', 'null')}';
      case 'all4':
        return '${mech('hmac-sha-1-96', 'aes-cbc')}, '
            '${mech('hmac-sha-1-96', 'null')}, '
            '${mech('hmac-md5-96', 'aes-cbc')}, '
            '${mech('hmac-md5-96', 'null')}';
      case 'nospace':
        return '${mech('hmac-sha-1-96', 'aes-cbc', sep: ';')}, '
            '${mech('hmac-sha-1-96', 'null', sep: ';')}';
      case 'sha1_aes_null':
      default:
        return '${mech('hmac-sha-1-96', 'aes-cbc')}, ${mech('hmac-sha-1-96', 'null')}';
    }
  }

  String _initialRegisterAuthorization(String mode) {
    final privateIdentity = config.privateIdentity.trim().isNotEmpty
        ? config.privateIdentity.trim()
        : '${config.username}@${config.requestRealm}';
    switch (mode) {
      case 'aka':
        return 'Digest uri="sip:${config.requestRealm}",username="$privateIdentity",response="",realm="${config.requestRealm}",nonce="",algorithm=AKAv1-MD5';
      case 'aka_user_first':
      case 'aka_uri_first':
        return 'Digest username="$privateIdentity", realm="${config.requestRealm}", uri="sip:${config.requestRealm}", nonce="", response="", algorithm=AKAv1-MD5';
      case 'digest':
      default:
        return 'Digest username="$privateIdentity", realm="${config.requestRealm}", nonce="", uri="sip:${config.requestRealm}", response=""';
    }
  }

  void _applySecurityServerSelection(String header) {
    _securityVerify = header.trim();
    final offers = splitSipHeaderValues(header);
    Map<String, String>? bestFields;
    double bestQ = -1;
    int bestPref = -1;
    for (final offer in offers) {
      final fields = _parseParameterHeader(offer);
      final mech = offer.split(';').first.trim().toLowerCase();
      if (!mech.startsWith('ipsec-3gpp')) {
        continue;
      }
      final prot = (fields['prot'] ?? 'esp').toLowerCase();
      final mod = (fields['mod'] ?? 'trans').toLowerCase();
      if (prot != 'esp' || mod != 'trans') {
        continue;
      }
      final alg = (fields['alg'] ?? 'hmac-md5-96').toLowerCase();
      final ealg = (fields['ealg'] ?? 'null').toLowerCase();
      if (alg != 'hmac-sha-1-96' && alg != 'hmac-md5-96') {
        continue;
      }
      if (ealg != 'aes-cbc' && ealg != 'null') {
        continue;
      }
      final spiC = int.tryParse(fields['spi-c'] ?? '') ?? 0;
      final spiS = int.tryParse(fields['spi-s'] ?? '') ?? 0;
      if (spiC <= 0 || spiS <= 0) {
        continue;
      }
      final q = double.tryParse(fields['q'] ?? '') ?? 0.0;
      final pref =
          (ealg == 'aes-cbc' ? 2 : 1) + (alg == 'hmac-sha-1-96' ? 4 : 0);
      if (bestFields == null ||
          q > bestQ ||
          (q == bestQ && pref > bestPref)) {
        bestFields = fields;
        bestQ = q;
        bestPref = pref;
      }
    }
    final selected = bestFields ?? _parseParameterHeader(header);
    _srvSpiC = int.tryParse(selected['spi-c'] ?? '') ?? 0;
    _srvSpiS = int.tryParse(selected['spi-s'] ?? '') ?? 0;
    _srvPortC = int.tryParse(selected['port-c'] ?? '') ?? 0;
    _srvPortS = int.tryParse(selected['port-s'] ?? '') ?? 0;
    _srvAlg = (selected['alg'] ?? 'hmac-sha-1-96').toLowerCase();
    _srvEalg = (selected['ealg'] ?? 'null').toLowerCase();
    _log(
      'Security-Server selected alg=$_srvAlg ealg=$_srvEalg spi-c=$_srvSpiC spi-s=$_srvSpiS port-c=$_srvPortC port-s=$_srvPortS (client offer spi-c=$_secSpiC spi-s=$_secSpiS port-c=$_secPortC port-s=$_secPortS)',
    );
    final connection = _connection;
    if (connection is _TunnelSipConnection) {
      if (_srvPortS > 0) {
        connection.tunnel.setRemotePort(_srvPortS);
      }
    }
  }

  Future<_SipMessage> _sendAuthWithImsFallback(
    _TunnelSipConnection connection,
    List<int> request,
    List<int> ik,
    List<int> ck,
  ) async {
    final profiles = _imsProfiles(
      localPort: connection.localPort,
      ik: ik,
      ck: ck,
    );
    if (profiles.isEmpty) {
      return _sendRequestAwaitResponse(
        request,
        timeout: const Duration(milliseconds: 2500),
      );
    }
    final ordered = _prioritizeImsProfiles(profiles);
    final serverPortC = _srvPortC > 0 ? _srvPortC : 5060;
    Object? lastError;
    for (var i = 0; i < ordered.length; i++) {
      final profile = ordered[i];
      _log(
        'REGISTER step2 ims profile=${i + 1}/${ordered.length} name=${profile.name} alg=${profile.alg} ealg=${profile.ealg} key=${profile.keyName} spi-in=0x${profile.spiIn.toRadixString(16).padLeft(8, '0')} spi-out=0x${profile.spiOut.toRadixString(16).padLeft(8, '0')} out-port=${profile.portC} in-port=${profile.portIn} peer-in=${profile.peerPortIn}',
      );
      connection.tunnel.configureImsIpSec(
        spiIn: profile.spiIn,
        spiOut: profile.spiOut,
        portC: profile.portC,
        portIn: profile.portIn,
        peerPortIn: profile.peerPortIn,
        ik: profile.ik,
        ck: profile.ck,
        alg: profile.alg,
        ealg: profile.ealg,
        serverSpiIn: _secSpiS,
        serverSpiOut: _srvSpiC,
        portS: _secPortS,
        peerServerPortC: serverPortC,
      );
      try {
        final response = await _sendRequestAwaitResponse(
          request,
          timeout: const Duration(milliseconds: 2500),
        );
        _imsPreferredProfile = profile.name;
        _imsPreferredKey = profile.keyName;
        return response;
      } on TimeoutException catch (error) {
        lastError = error;
        _log('REGISTER step2 ims profile timeout name=${profile.name}');
      }
    }
    throw lastError ?? TimeoutException('IMS fallback exhausted');
  }

  List<_ImsProfile> _prioritizeImsProfiles(List<_ImsProfile> profiles) {
    if (_imsPreferredProfile.isEmpty || _imsPreferredKey.isEmpty) {
      return profiles;
    }
    final preferred = <_ImsProfile>[];
    final rest = <_ImsProfile>[];
    for (final profile in profiles) {
      if (profile.name == _imsPreferredProfile &&
          profile.keyName == _imsPreferredKey) {
        preferred.add(profile);
      } else {
        rest.add(profile);
      }
    }
    return <_ImsProfile>[...preferred, ...rest];
  }

  List<_ImsProfile> _imsProfiles({
    required int localPort,
    required List<int> ik,
    required List<int> ck,
  }) {
    if (ik.isEmpty) {
      return const <_ImsProfile>[];
    }
    final shapes =
        <
          ({
            String name,
            int spiIn,
            int spiOut,
            int portC,
            int portIn,
            int peerPortIn,
          })
        >[
          (
            name: '3gpp-exact',
            spiIn: _secSpiC,
            spiOut: _srvSpiS,
            portC: _secPortC,
            portIn: _secPortC,
            peerPortIn: _srvPortS,
          ),
          (
            name: '3gpp-ports',
            spiIn: _secSpiC,
            spiOut: _srvSpiS,
            portC: _secPortC,
            portIn: _secPortS,
            peerPortIn: _srvPortS,
          ),
          (
            name: '3gpp-swap-spi',
            spiIn: _secSpiS,
            spiOut: _srvSpiC,
            portC: _secPortC,
            portIn: _secPortC,
            peerPortIn: _srvPortC,
          ),
          (
            name: '3gpp-ss',
            spiIn: _secSpiS,
            spiOut: _srvSpiS,
            portC: _secPortC,
            portIn: _secPortC,
            peerPortIn: _srvPortS,
          ),
        ];
    final ikBytes = Uint8List.fromList(ik);
    final ckBytes = Uint8List.fromList(ck);
    final out = <_ImsProfile>[];
    final seen = <String>{};
    for (final shape in shapes) {
      if (shape.spiIn == 0 || shape.spiOut == 0) {
        continue;
      }
      final portC = shape.portC > 0 ? shape.portC : localPort;
      final portIn = shape.portIn > 0 ? shape.portIn : portC;
      var peerPortIn = shape.peerPortIn;
      if (peerPortIn <= 0) {
        peerPortIn = _srvPortS > 0 ? _srvPortS : 5060;
      }
      final id =
          '${shape.name}|${shape.spiIn}|${shape.spiOut}|$portC|$portIn|$peerPortIn|$_srvAlg|$_srvEalg';
      if (!seen.add(id)) {
        continue;
      }
      out.add(
        _ImsProfile(
          name: shape.name,
          spiIn: shape.spiIn,
          spiOut: shape.spiOut,
          portC: portC,
          portIn: portIn,
          peerPortIn: peerPortIn,
          ik: ikBytes,
          ck: ckBytes,
          alg: _srvAlg,
          ealg: _srvEalg,
          keyName: 'IK/CK',
        ),
      );
    }
    return out;
  }

  Map<String, String> _parseParameterHeader(String raw) {
    final out = <String, String>{};
    for (final part in raw.split(',')) {
      for (final piece in part.split(';')) {
        final trimmed = piece.trim();
        final index = trimmed.indexOf('=');
        if (index <= 0) {
          continue;
        }
        out[trimmed.substring(0, index).trim().toLowerCase()] = trimmed
            .substring(index + 1)
            .trim()
            .replaceAll('"', '');
      }
    }
    return out;
  }

  String _challengeHeader(_SipMessage message) {
    final proxy = message.header('proxy-authenticate');
    if (proxy.isNotEmpty) {
      return proxy;
    }
    return message.header('www-authenticate');
  }

  Future<String> _authorizationHeader({
    required String method,
    required String uri,
    required String rawHeader,
    List<int> body = const [],
  }) async {
    final challenge = _parseAuthHeader(rawHeader);
    final realm = challenge['realm'] ?? config.requestRealm;
    final nonce = challenge['nonce'] ?? '';
    final algorithm = challenge['algorithm'] ?? 'MD5';
    if (!ImsDigestAuth.supportsAlgorithm(algorithm)) {
      throw UnsupportedError('Unsupported IMS digest algorithm: $algorithm');
    }
    var secret = config.password;
    Uint8List? secretBytes;
    String? auts;
    if (_looksLikeAkaChallenge(algorithm, nonce) &&
        (digestAkaProvider != null || authSecretProvider != null)) {
      _log(
        '${method.toUpperCase()} challenge looks like AKA algorithm=$algorithm nonce_len=${nonce.length}',
      );
      if (digestAkaProvider != null) {
        _lastDigestAka = await digestAkaProvider!(
          VowifiDigestChallenge(
            method: method,
            uri: uri,
            rawHeader: rawHeader,
            fields: challenge,
          ),
        );
        if (_lastDigestAka == null) {
          throw StateError('No AKA response available for SIP digest');
        }
        if (_lastDigestAka!.auts.isNotEmpty) {
          auts = base64.encode(_lastDigestAka!.auts);
          secretBytes = Uint8List(0);
          _log('SIP Digest AKA synchronization failure; sending AUTS');
        } else {
          if (_lastDigestAka!.res.isEmpty) {
            throw StateError('No AKA RES available for SIP digest');
          }
          secretBytes = Uint8List.fromList(_lastDigestAka!.res);
        }
      }
      if (secretBytes == null && secret.isEmpty && authSecretProvider != null) {
        final provided = await authSecretProvider!(
          VowifiDigestChallenge(
            method: method,
            uri: uri,
            rawHeader: rawHeader,
            fields: challenge,
          ),
        );
        if (provided != null && provided.isNotEmpty) {
          secret = provided;
        }
      }
    }
    if (secretBytes == null && secret.isEmpty) {
      throw StateError('No digest secret available for $method');
    }
    final authUser = config.privateIdentity.trim().isNotEmpty
        ? config.privateIdentity.trim()
        : (config.username.contains('@')
              ? config.username
              : '${config.username}@${config.requestRealm}');
    return _digest.authorization(
      username: authUser,
      realm: realm,
      nonce: nonce,
      method: method,
      uri: uri,
      cnonce: _randomToken(16),
      password: secretBytes ?? utf8.encode(secret),
      challenge: challenge,
      body: body,
      auts: auts == null ? const [] : base64.decode(auts),
    );
  }

  // Interoperability switches, set from the environment so one build can probe
  // several REGISTER shapes against a live P-CSCF.
  static bool _env(String key) => (Platform.environment[key] ?? '') == '1';
  static String _envStr(String key, [String fallback = '']) {
    final val = (Platform.environment[key] ?? '').trim();
    return val.isEmpty ? fallback : val;
  }

  static final String _vEffectiveTransport = _env('NK_V_TCP')
      ? 'tcp'
      : _envStr('NK_V_TRANSPORT', 'auto').toLowerCase();
  static final int _vPcscfIdx =
      int.tryParse(Platform.environment['NK_V_PCSCF_IDX'] ?? '') ?? -1;
  static final String _vAuthMode = _envStr('NK_V_AUTH', 'digest').toLowerCase();
  static final String _vInstanceMode =
      _envStr('NK_V_INSTANCE', 'imei').toLowerCase();
  static final String _vSecClientMode = _envStr(
    'NK_V_SECCLIENT',
    'sha1_aes_null',
  ).toLowerCase();
  static final bool _vSamePort = _env('NK_V_SAMEPORT');
  static final bool _vRoute = _env('NK_V_ROUTE');
  static final bool _vPrefId = _env('NK_V_PREFID');
  static final bool _vAcceptContact = _env('NK_V_ACCEPT');
  static final bool _vVisited = _env('NK_V_VISITED');
  static final bool _vNoPani = _env('NK_V_NOPANI');
  static final bool _vPaniAuth = _env('NK_V_PANI_AUTH');
  static final bool _vCell = _env('NK_V_CELL');
  static final bool _vNoContactIcsi = _env('NK_V_NOCONTACTICSI');
  static final bool _vContactNoTransport = _env('NK_V_CONTACT_NOTRANSPORT');
  static final bool _vContactVf = _env('NK_V_CONTACT_VF');
  static final bool _vContactGsma = _env('NK_V_CONTACT_GSMA');
  static final bool _vContactUserPhone = _env('NK_V_CONTACT_USERPHONE');
  static final bool _vNoRequire = _env('NK_V_NOREQUIRE');
  static final bool _vNoIntegProt = _env('NK_V_NO_INTEG_PROT');
  static final bool _vViaBranchFirst = _env('NK_V_VIA_BRANCH_FIRST');
  static final bool _vCallIdNoHost = _env('NK_V_CALLID_NOHOST');
  static final bool _vSupportedGruu = _env('NK_V_SUPPORTED_GRUU');
  static final String _vUserAgent = _envStr('NK_V_UA');
  static final String _vImpu = Platform.environment['NK_V_IMPU'] ?? '';

  void _log(String line) {
    onLog?.call(line);
  }

  /// Diagnostics that must reach the application log, not only the dialog that
  /// started the operation.
  void _logVisible(String line) {
    onLog?.call(line);
    _events.add(VowifiSmsEvent.info(line));
  }

  void _logRequest(String prefix, List<int> raw) {
    final wire = latin1.decode(raw, allowInvalid: true);
    final lines = wire
        .split('\r\n')
        .where((line) => line.isNotEmpty)
        .join(' | ');
    _log('$prefix $lines');
  }

  void _logResponse(_SipMessage msg) {
    _log('SIP response: ${msg.startLine}');
  }

  // ignore: unused_element -- kept for debugging the exchange
  void _logPacket(String dir, List<int> raw) {
    final preview = raw.length > 160 ? raw.sublist(0, 160) : raw;
    _log(
      'sip $dir len=${raw.length} dump=${latin1.decode(preview, allowInvalid: true).replaceAll('\r', '\\r').replaceAll('\n', '\\n')}',
    );
  }

  String _hex(List<int> bytes) => bytes
      .map((value) => value.toRadixString(16).padLeft(2, '0'))
      .join()
      .toUpperCase();

  bool _looksLikeAkaChallenge(String algorithm, String nonce) {
    if (algorithm.toUpperCase().startsWith('AKAV1')) {
      return true;
    }
    if (algorithm.toUpperCase() != 'MD5') return false;
    if (nonce.isEmpty) {
      return false;
    }
    try {
      final decoded = base64.decode(base64.normalize(nonce));
      return decoded.length >= 32;
    } catch (_) {
      return false;
    }
  }

  DateTime _extractRegistrationExpiry(_SipMessage response) {
    final directExpires = int.tryParse(response.header('expires'));
    final contact = response.header('contact');
    final contactMatch = RegExp(
      r'expires=([0-9]+)',
      caseSensitive: false,
    ).firstMatch(contact);
    final contactExpires = int.tryParse(contactMatch?.group(1) ?? '');
    final seconds = contactExpires ?? directExpires ?? config.registerExpires;
    _registeredDuration = Duration(seconds: seconds);
    return DateTime.now().add(_registeredDuration!);
  }

  String _extractAssociatedIdentity(_SipMessage response) {
    final identities = _extractAssociatedIdentities(response);
    if (identities.isEmpty) {
      return config.publicIdentity.trim();
    }
    for (final uri in identities) {
      if (uri.toLowerCase().startsWith('sip:+')) {
        return uri;
      }
    }
    for (final uri in identities) {
      if (uri.toLowerCase().startsWith('sip:')) {
        return uri;
      }
    }
    for (final uri in identities) {
      if (uri.toLowerCase().startsWith('tel:')) {
        return uri;
      }
    }
    return identities.first;
  }

  List<String> _extractAssociatedIdentities(_SipMessage response) {
    final values = response.headers['p-associated-uri'] ?? const <String>[];
    if (values.isEmpty) {
      final fallback = config.publicIdentity.trim();
      return fallback.isEmpty ? const <String>[] : <String>[fallback];
    }
    final identities = <String>[];
    for (final value in values) {
      for (final item in splitSipHeaderValues(value)) {
        final uri = _extractUri(item);
        if ((uri.startsWith('sip:') ||
                uri.startsWith('sips:') ||
                uri.startsWith('tel:')) &&
            !identities.contains(uri)) {
          identities.add(uri);
        }
      }
    }
    return identities;
  }

  Map<String, String> _parseAuthHeader(String raw) =>
      parseImsDigestChallenge(raw);

  String _viaBranch(_SipMessage message) =>
      RegExp(
        r'(?:^|;)\s*branch=([^;,\s]+)',
        caseSensitive: false,
      ).firstMatch(message.header('via'))?.group(1) ??
      '';

  String _cseqKey(_SipMessage message) =>
      message.header('cseq').trim().split(RegExp(r'\s+')).join(' ');

  String _identityUri() {
    if (_vImpu.trim().isNotEmpty) {
      return _vImpu.trim();
    }
    if (_preferredIdentityOverride.trim().isNotEmpty) {
      return _preferredIdentityOverride.trim();
    }
    if (_publicIdentity.trim().isNotEmpty) {
      return _publicIdentity.trim();
    }
    final identity = config.identityUri;
    if (identity.isNotEmpty) {
      return identity;
    }
    return 'sip:${config.username}@${config.requestRealm}';
  }

  String _smsRequestUri() => _smscPsiUri();

  String _smscToUri() => _smscPsiUri();

  String _smscPsiUri() {
    var smsc = config.smsc.trim().replaceFirst(RegExp(r'^(sip:|tel:)'), '');
    smsc = smsc.replaceFirst('+', '');
    var domain = config.requestRealm;
    final privateIdentity = config.privateIdentity.trim();
    final at = privateIdentity.indexOf('@');
    if (at > 0 && at + 1 < privateIdentity.length) {
      domain = privateIdentity.substring(at + 1).trim();
    }
    if (smsc.isEmpty) {
      return 'sip:$domain';
    }
    return 'sip:+$smsc@$domain;user=phone';
  }

  String _sipHostPort(String host, int port) {
    final formattedHost = _sipUriHost(host);
    return '$formattedHost:$port';
  }

  String _sipUriHost(String host) {
    if (host.contains(':') && !host.startsWith('[') && !host.endsWith(']')) {
      return '[$host]';
    }
    return host;
  }

  static String _extractUri(String value) {
    final trimmed = value.trim();
    final start = trimmed.indexOf('<');
    if (start >= 0) {
      final end = trimmed.indexOf('>', start + 1);
      if (end > start) {
        return trimmed.substring(start + 1, end).trim();
      }
    }
    final semicolon = trimmed.indexOf(';');
    return semicolon >= 0 ? trimmed.substring(0, semicolon).trim() : trimmed;
  }

  static _Endpoint _parseEndpoint(String value, VowifiTransport transport) {
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError('Empty SIP server');
    }
    final uri = trimmed.contains('://')
        ? Uri.parse(trimmed)
        : Uri.parse(
            '${switch (transport) {
              VowifiTransport.udp => 'udp',
              VowifiTransport.tcp => 'tcp',
              VowifiTransport.tls => 'tls',
            }}://$trimmed',
          );
    final port = uri.hasPort
        ? uri.port
        : (transport == VowifiTransport.tls ? 5061 : 5060);
    return _Endpoint(uri.host, port);
  }

  static int _indexOf(Uint8List source, List<int> pattern) {
    if (pattern.isEmpty || source.length < pattern.length) {
      return -1;
    }
    for (var index = 0; index <= source.length - pattern.length; index++) {
      var matched = true;
      for (var inner = 0; inner < pattern.length; inner++) {
        if (source[index + inner] != pattern[inner]) {
          matched = false;
          break;
        }
      }
      if (matched) {
        return index;
      }
    }
    return -1;
  }

  static String _randomToken(int length) {
    const alphabet = 'abcdefghijklmnopqrstuvwxyz0123456789';
    return List<String>.generate(
      length,
      (_) => alphabet[_secureRandom.nextInt(alphabet.length)],
      growable: false,
    ).join();
  }

  Future<void> placeCall(String to) async {
    if (_state != VowifiSmsConnectionState.registered) {
      throw StateError('Not registered');
    }
    final conn = _connection;
    if (conn is! _TunnelSipConnection) {
      throw UnsupportedError('Voice calls require ePDG tunnel transport');
    }
    final cleanDest = to.trim().replaceAll(RegExp(r'[\s()-]'), '');
    if (cleanDest.isEmpty) {
      throw ArgumentError('Call target is required');
    }
    if (_activeCall != null) {
      throw StateError('Another call is already active');
    }
    await _ensureTransportReady();
    final endpoint = _connection!;
    final localRtpPort = conn.tunnel.allocateUdpPortPair();
    final callId = 'call-${_randomToken(14)}@${endpoint.localHost}';
    final localTag = _randomToken(10);
    final branch = 'z9hG4bK${_randomToken(12)}';
    final invCseq = _cseq++;
    final localUri = _callLocalSipUri();
    final targetUri = _callTargetUri(cleanDest);
    final routeTransport = endpoint.sipTransport == 'TCP' ? ';transport=tcp' : '';
    final pcscfRoute =
        '<sip:${_sipUriHost(endpoint.remoteHost)}:${endpoint.remotePort}$routeTransport;lr>';
    final initialRoutes = <String>[
      pcscfRoute,
      for (final r in _serviceRoutes)
        if (r.toLowerCase() != pcscfRoute.toLowerCase()) r,
    ];
    final amrAvailable = VowifiCallMediaEngine.isAmrAvailable;
    final media = VowifiCallMediaEngine(
      tunnel: conn.tunnel,
      localRtpPort: localRtpPort,
      onLog: _log,
      onStatsUpdated: _emitCallState,
      onFirstRtpReceived: () {
        final current = _activeCall;
        if (current != null && current.callId == callId) {
          current.earlyMedia = true;
          _log('Early/downlink RTP audio stream started');
          _emitCallState();
        }
      },
    );
    final dlg = _CallDialog(
      callId: callId,
      peer: cleanDest,
      isOutgoing: true,
      localTag: localTag,
      localUri: localUri,
      remoteUri: targetUri,
      remoteTarget: targetUri,
      routeSet: initialRoutes,
      inviteCseq: invCseq,
      inviteBranch: branch,
      localRtpPort: localRtpPort,
      state: VowifiCallState.dialing,
      media: media,
    );
    dlg.inviteTimeoutTimer = Timer(const Duration(seconds: 90), () {
      if (identical(_activeCall, dlg) &&
          dlg.state != VowifiCallState.active) {
        _log('Call INVITE timed out');
        unawaited(hangupOrRejectCall(reason: 'INVITE timed out'));
      }
    });
    _activeCall = dlg;
    _emitCallState();

    final offerSdp = SdpCodec.buildOffer(
      endpoint.localHost,
      localRtpPort,
      amrSupported: amrAvailable,
    );
    final inviteBytes = _buildInviteRequest(dlg, offerSdp);
    _log(
      'CALL outgoing INVITE to=$cleanDest uri=$targetUri call-id=$callId rtp=$localRtpPort amr=$amrAvailable',
    );
    _logRequest('CALL INVITE send', inviteBytes);
    _sendUntracked(Uint8List.fromList(inviteBytes));
  }

  Future<void> answerCall() async {
    final dlg = _activeCall;
    final conn = _connection;
    if (dlg == null ||
        dlg.isOutgoing ||
        dlg.state != VowifiCallState.incoming ||
        dlg.incomingInvite == null ||
        conn is! _TunnelSipConnection) {
      return;
    }
    dlg.decisionTimer?.cancel();
    dlg.decisionTimer = null;
    final amrAvailable = VowifiCallMediaEngine.isAmrAvailable;
    final media = VowifiCallMediaEngine(
      tunnel: conn.tunnel,
      localRtpPort: dlg.localRtpPort,
      onLog: _log,
      onStatsUpdated: _emitCallState,
      onFirstRtpReceived: () {
        if (identical(_activeCall, dlg)) {
          dlg.earlyMedia = true;
          _emitCallState();
        }
      },
    );
    dlg.media = media;

    final remoteOffer = dlg.parsedRemoteOffer;
    final String answerSdp;
    if (remoteOffer != null && remoteOffer.chosenCodec != null) {
      final chosen = remoteOffer.chosenCodec!;
      dlg.codec = chosen.type.displayName;
      final mediaIp = InternetAddress.tryParse(remoteOffer.remoteIp) ??
          conn.tunnel.pcscfAddresses.first;
      await media.startOrUpdate(
        remoteIp: mediaIp,
        remotePort: remoteOffer.remotePort,
        codec: chosen,
        dtmfPayloadType: remoteOffer.dtmfPayloadType,
      );
      answerSdp = SdpCodec.buildAnswer(
        conn.localHost,
        dlg.localRtpPort,
        remoteOffer,
      );
    } else {
      answerSdp = SdpCodec.buildOffer(
        conn.localHost,
        dlg.localRtpPort,
        amrSupported: amrAvailable,
      );
    }
    dlg.lastAnswerSdp = answerSdp;
    dlg.state = VowifiCallState.active;
    dlg.startedAt = DateTime.now();
    _log(
      'CALL answer incoming 200 OK rtp=${dlg.localRtpPort} codec=${dlg.codec}',
    );
    _sendInviteResponse(
      dlg.incomingInvite!,
      200,
      'OK',
      localTag: dlg.localTag,
      sdpBody: answerSdp,
      viaServerFlow: dlg.incomingViaServerFlow,
    );
    _emitCallState();
  }

  Future<void> hangupOrRejectCall({String reason = 'Call ended'}) async {
    final dlg = _activeCall;
    if (dlg == null) {
      return;
    }
    if (!dlg.isOutgoing && dlg.state == VowifiCallState.incoming) {
      final inv = dlg.incomingInvite;
      if (inv != null) {
        _log('CALL reject incoming 603 Decline');
        _sendInviteResponse(
          inv,
          603,
          'Decline',
          localTag: dlg.localTag,
          viaServerFlow: dlg.incomingViaServerFlow,
        );
      }
      _closeActiveCall(reason: reason);
      return;
    }
    if (dlg.isOutgoing &&
        (dlg.state == VowifiCallState.dialing ||
            dlg.state == VowifiCallState.ringing)) {
      if (!dlg.cancelRequested) {
        dlg.cancelRequested = true;
        dlg.state = VowifiCallState.ending;
        _emitCallState();
        _log('CALL cancel outgoing CANCEL peer=${dlg.peer}');
        _sendUntracked(Uint8List.fromList(_buildCancelRequest(dlg)));
        Timer(const Duration(seconds: 2), () {
          if (identical(_activeCall, dlg)) {
            _closeActiveCall(reason: reason);
          }
        });
      }
      return;
    }
    _log('CALL hangup BYE peer=${dlg.peer}');
    _sendUntracked(
      Uint8List.fromList(
        _buildInDialogCallRequest(dlg, method: 'BYE', cseq: _cseq++),
      ),
    );
    _closeActiveCall(reason: reason);
  }

  Future<void> sendDtmf(String digit) async {
    await _activeCall?.media?.sendDtmf(digit);
  }

  void setCallMuted(bool muted) {
    _activeCall?.media?.setMuted(muted);
  }

  void setCallSpeaker(bool enabled) {
    _activeCall?.media?.setSpeaker(enabled);
  }

  void _emitCallState() {
    _events.add(VowifiSmsEvent.call(_activeCall?.toInfo()));
  }

  void _closeActiveCall({String? reason, String? error}) {
    final dlg = _activeCall;
    _activeCall = null;
    if (dlg != null) {
      dlg.decisionTimer?.cancel();
      dlg.inviteTimeoutTimer?.cancel();
      dlg.media?.close();
    }
    _events.add(VowifiSmsEvent.call(null, info: reason, error: error));
  }

  void _handleCallResponse(_CallDialog dlg, _SipMessage msg) {
    final method = _cseqMethod(msg);
    final code = msg.statusCode;
    _log('CALL response ${msg.startLine} (cseq=${msg.header('cseq')})');
    if (method != 'INVITE') {
      return;
    }
    final toTag = _extractTag(msg.header('to'));
    if (toTag.isNotEmpty) {
      dlg.remoteTag = toTag;
    }
    final contactUri = _extractUri(msg.header('contact'));
    if (contactUri.startsWith('sip:') || contactUri.startsWith('sips:')) {
      dlg.remoteTarget = contactUri;
    }
    final rrHeaders = msg.headers['record-route'] ?? const <String>[];
    if (rrHeaders.isNotEmpty) {
      final routes = <String>[
        for (final value in rrHeaders) ...splitSipHeaderValues(value),
      ];
      if (routes.isNotEmpty) {
        dlg.routeSet = routes.reversed.toList(growable: false);
      }
    }
    final contentType = msg.header('content-type').toLowerCase();
    final sdpText = (msg.body.isNotEmpty && contentType.contains('sdp'))
        ? utf8.decode(msg.body, allowMalformed: true)
        : null;

    if (code == 100) {
      return;
    }
    if (code >= 180 && code <= 199) {
      final rseq = msg.header('rseq').trim();
      if (rseq.isNotEmpty) {
        final key = '$rseq|${msg.header('cseq')}';
        if (dlg.rseqPracked.add(key)) {
          final rack = '$rseq ${dlg.inviteCseq} INVITE';
          _log('CALL 100rel sending PRACK RAck=$rack');
          _sendUntracked(
            Uint8List.fromList(
              _buildInDialogCallRequest(
                dlg,
                method: 'PRACK',
                cseq: _cseq++,
                extraHeaders: <List<String>>[
                  ['RAck', rack],
                ],
              ),
            ),
          );
        }
      }
      if (sdpText != null && !dlg.cancelRequested) {
        unawaited(_startOrUpdateCallMedia(dlg, sdpText));
      }
      if (!dlg.cancelRequested && dlg.state == VowifiCallState.dialing) {
        dlg.state = VowifiCallState.ringing;
      }
      _emitCallState();
      return;
    }
    if (code >= 200 && code < 300) {
      dlg.inviteTimeoutTimer?.cancel();
      dlg.inviteTimeoutTimer = null;
      _sendUntracked(
        Uint8List.fromList(_buildCallAckRequest(dlg, sameBranchAsInvite: false)),
      );
      if (dlg.cancelRequested) {
        _sendUntracked(
          Uint8List.fromList(
            _buildInDialogCallRequest(dlg, method: 'BYE', cseq: _cseq++),
          ),
        );
        _closeActiveCall(reason: 'Call cancelled');
        return;
      }
      if (sdpText != null) {
        unawaited(_startOrUpdateCallMedia(dlg, sdpText));
      }
      dlg.state = VowifiCallState.active;
      dlg.startedAt ??= DateTime.now();
      _emitCallState();
      return;
    }
    if (code >= 300) {
      _sendUntracked(
        Uint8List.fromList(_buildCallAckRequest(dlg, sameBranchAsInvite: true)),
      );
      final sipReason = msg.startLine.replaceFirst('SIP/2.0 ', '').trim();
      final q850 = msg.header('reason');
      final warning = msg.header('warning');
      final fullReason = [
        sipReason,
        if (q850.isNotEmpty) '($q850)',
        if (warning.isNotEmpty) '[$warning]',
      ].join(' ');
      _log('CALL failed/rejected: $fullReason');
      _closeActiveCall(
        reason: dlg.cancelRequested ? 'Call cancelled' : fullReason,
        error: dlg.cancelRequested ? null : fullReason,
      );
    }
  }

  Future<void> _startOrUpdateCallMedia(_CallDialog dlg, String sdpText) async {
    final parsed = SdpCodec.parseRemoteSdp(
      sdpText,
      amrSupported: VowifiCallMediaEngine.isAmrAvailable,
    );
    if (parsed == null || parsed.chosenCodec == null) {
      _log('CALL SDP contains no supported codec: $sdpText');
      return;
    }
    final ip = await _resolveSdpMediaIp(parsed.remoteIp);
    if (ip == null || !identical(_activeCall, dlg)) {
      return;
    }
    dlg.codec = parsed.chosenCodec!.type.displayName;
    await dlg.media?.startOrUpdate(
      remoteIp: ip,
      remotePort: parsed.remotePort,
      codec: parsed.chosenCodec!,
      dtmfPayloadType: parsed.dtmfPayloadType,
    );
    _emitCallState();
  }

  Future<InternetAddress?> _resolveSdpMediaIp(String host) async {
    final parsed = InternetAddress.tryParse(host);
    if (parsed != null) {
      return parsed;
    }
    try {
      final list = await InternetAddress.lookup(host);
      if (list.isNotEmpty) {
        return list.first;
      }
    } catch (_) {}
    return null;
  }

  void _handleIncomingInvite(
    _SipMessage msg, {
    required bool viaServerFlow,
  }) {
    final callId = msg.header('call-id');
    final invCseq = _cseqNumber(msg);
    final existing = _activeCall;
    if (existing != null) {
      final sameTxn =
          callId.isNotEmpty &&
          callId == existing.callId &&
          invCseq == existing.inviteCseq;
      if (sameTxn) {
        if (existing.lastAnswerSdp != null) {
          _sendInviteResponse(
            msg,
            200,
            'OK',
            localTag: existing.localTag,
            sdpBody: existing.lastAnswerSdp,
            viaServerFlow: viaServerFlow,
          );
        } else if (existing.state == VowifiCallState.incoming) {
          _sendInviteResponse(
            msg,
            180,
            'Ringing',
            localTag: existing.localTag,
            viaServerFlow: viaServerFlow,
          );
        }
        return;
      }
      _log('CALL incoming rejected 486 Busy Here');
      _sendInviteResponse(
        msg,
        486,
        'Busy Here',
        localTag: _randomToken(8),
        viaServerFlow: viaServerFlow,
      );
      return;
    }

    final conn = _connection;
    if (conn is! _TunnelSipConnection) {
      _sendResponse(msg, 488, 'Not Acceptable Here');
      return;
    }

    final amrAvailable = VowifiCallMediaEngine.isAmrAvailable;
    final parsedOffer = msg.body.isNotEmpty
        ? SdpCodec.parseRemoteSdp(
            utf8.decode(msg.body, allowMalformed: true),
            amrSupported: amrAvailable,
          )
        : null;
    if (msg.body.isNotEmpty &&
        (parsedOffer == null || parsedOffer.chosenCodec == null)) {
      _log('CALL incoming SDP rejected 488');
      _sendResponse(msg, 488, 'Not Acceptable Here');
      return;
    }

    final localTag = _randomToken(10);
    _sendInviteResponse(
      msg,
      100,
      'Trying',
      localTag: localTag,
      viaServerFlow: viaServerFlow,
    );

    final fromHdr = msg.header('from');
    final paiHdr = msg.header('p-asserted-identity');
    final peerDisplay = _extractCallerDisplay(paiHdr.isNotEmpty ? paiHdr : fromHdr);
    final remoteTag = _extractTag(fromHdr);
    final remoteUri = _extractUri(fromHdr);
    final contactUri = _extractUri(msg.header('contact'));
    final remoteTarget = contactUri.isNotEmpty ? contactUri : remoteUri;
    final rrHeaders = msg.headers['record-route'] ?? const <String>[];
    final routeTransport = conn.sipTransport == 'TCP' ? ';transport=tcp' : '';
    final routes = <String>[
      for (final value in rrHeaders) ...splitSipHeaderValues(value),
    ];
    final effectiveRoutes = routes.isNotEmpty
        ? routes
        : <String>[
            '<sip:${_sipUriHost(conn.remoteHost)}:${conn.remotePort}$routeTransport;lr>',
          ];

    final dlg = _CallDialog(
      callId: callId.isNotEmpty ? callId : _randomToken(16),
      peer: peerDisplay,
      isOutgoing: false,
      localTag: localTag,
      remoteTag: remoteTag,
      localUri: _callLocalSipUri(),
      remoteUri: remoteUri,
      remoteTarget: remoteTarget,
      routeSet: effectiveRoutes,
      inviteCseq: invCseq,
      inviteBranch: '',
      localRtpPort: conn.tunnel.allocateUdpPortPair(),
      state: VowifiCallState.incoming,
      codec: parsedOffer?.chosenCodec?.type.displayName ?? '',
      incomingInvite: msg,
      incomingViaServerFlow: viaServerFlow,
      parsedRemoteOffer: parsedOffer,
    );
    dlg.decisionTimer = Timer(const Duration(seconds: 90), () {
      if (identical(_activeCall, dlg) && dlg.state == VowifiCallState.incoming) {
        _sendInviteResponse(
          msg,
          408,
          'Request Timeout',
          localTag: dlg.localTag,
          viaServerFlow: dlg.incomingViaServerFlow,
        );
        _closeActiveCall(reason: 'Missed call');
      }
    });
    _activeCall = dlg;
    final require100Rel = msg.header('require').toLowerCase().contains('100rel');
    _sendInviteResponse(
      msg,
      180,
      'Ringing',
      localTag: localTag,
      extraHeaders: require100Rel
          ? const <List<String>>[
              ['Require', '100rel'],
              ['RSeq', '1'],
            ]
          : const <List<String>>[],
      viaServerFlow: viaServerFlow,
    );
    _log('CALL incoming ringing from=$peerDisplay codec=${dlg.codec}');
    _emitCallState();
  }

  void _handleIncomingCallControl(
    _SipMessage msg, {
    required bool viaServerFlow,
  }) {
    final method = msg.method.toUpperCase();
    final callId = msg.header('call-id');
    final dlg = _activeCall;
    switch (method) {
      case 'ACK':
        if (dlg != null && dlg.callId == callId) {
          dlg.state = VowifiCallState.active;
          dlg.startedAt ??= DateTime.now();
          _emitCallState();
        }
        break;
      case 'PRACK':
      case 'INFO':
        _sendResponse(msg, 200, 'OK');
        break;
      case 'UPDATE':
        if (dlg != null &&
            dlg.callId == callId &&
            msg.body.isNotEmpty &&
            dlg.lastAnswerSdp != null) {
          _sendInviteResponse(
            msg,
            200,
            'OK',
            localTag: dlg.localTag,
            sdpBody: dlg.lastAnswerSdp,
            viaServerFlow: viaServerFlow,
          );
        } else {
          _sendResponse(msg, 200, 'OK');
        }
        break;
      case 'CANCEL':
        _sendResponse(msg, 200, 'OK');
        if (dlg != null && dlg.callId == callId) {
          final inv = dlg.incomingInvite;
          if (inv != null) {
            _sendInviteResponse(
              inv,
              487,
              'Request Terminated',
              localTag: dlg.localTag,
              viaServerFlow: dlg.incomingViaServerFlow,
            );
          }
          _closeActiveCall(reason: 'Caller cancelled');
        }
        break;
      case 'BYE':
        if (dlg == null || dlg.callId != callId) {
          _sendResponse(msg, 481, 'Call/Transaction Does Not Exist');
          return;
        }
        _sendResponse(msg, 200, 'OK');
        _closeActiveCall(reason: 'Remote hangup');
        break;
    }
  }

  List<int> _buildInviteRequest(_CallDialog dlg, String sdp) {
    final endpoint = _connection!;
    final viaTransport = endpoint.sipTransport;
    final routeTransport = viaTransport == 'TCP' ? ';transport=tcp' : '';
    final contactPort =
        (_useSecAgree && _secPortS > 0 && !_vSamePort)
            ? _secPortS
            : endpoint.localPort;
    final sentBy = _sipHostPort(endpoint.localHost, endpoint.localPort);
    final contactHost = _sipUriHost(endpoint.localHost);
    final instance = _sipInstanceUrn();
    final headers = <List<String>>[
      ['Via', 'SIP/2.0/$viaTransport $sentBy;branch=${dlg.inviteBranch};rport'],
      ['Max-Forwards', '70'],
      for (final route in dlg.routeSet) ['Route', route],
      ['From', '<${dlg.localUri}>;tag=${dlg.localTag}'],
      ['To', '<${dlg.remoteUri}>'],
      ['Call-ID', dlg.callId],
      ['CSeq', '${dlg.inviteCseq} INVITE'],
      [
        'Contact',
        '<sip:${_contactUser()}@$contactHost:$contactPort${viaTransport == 'TCP' ? ';transport=tcp' : ''}>;+g.3gpp.icsi-ref="urn%3Aurn-7%3A3gpp-service.ims.icsi.mmtel";+sip.instance="$instance"',
      ],
      ['P-Preferred-Identity', '<${dlg.localUri}>'],
      ['P-Preferred-Service', 'urn:urn-7:3gpp-service.ims.icsi.mmtel'],
      ['P-Early-Media', 'supported'],
      [
        'Accept-Contact',
        '*;+g.3gpp.icsi-ref="urn%3Aurn-7%3A3gpp-service.ims.icsi.mmtel"',
      ],
      ['Allow', 'INVITE, ACK, CANCEL, BYE, UPDATE, PRACK, MESSAGE, NOTIFY, OPTIONS'],
      [
        'Supported',
        _useSecAgree ? '100rel, timer, sec-agree' : '100rel, timer',
      ],
      if (_useSecAgree && _securityVerify.isNotEmpty) ...<List<String>>[
        ['Require', 'sec-agree'],
        ['Proxy-Require', 'sec-agree'],
        ['Security-Verify', _securityVerify],
      ],
      ['P-Access-Network-Info', 'IEEE-802.11;i-wlan-node-id=000000000000'],
      ['User-Agent', _vUserAgent.isNotEmpty ? _vUserAgent : _iphoneUserAgent],
      ['Content-Type', 'application/sdp'],
    ];
    if (dlg.routeSet.isEmpty && endpoint is _TunnelSipConnection) {
      headers.insert(2, [
        'Route',
        '<sip:${_sipUriHost(endpoint.remoteHost)}:${endpoint.remotePort}$routeTransport;lr>',
      ]);
    }
    return _buildRequest(
      'INVITE ${dlg.remoteTarget} SIP/2.0',
      headers,
      utf8.encode(sdp),
    );
  }

  List<int> _buildCallAckRequest(
    _CallDialog dlg, {
    required bool sameBranchAsInvite,
  }) {
    final endpoint = _connection!;
    final viaTransport = endpoint.sipTransport;
    final sentBy = _sipHostPort(endpoint.localHost, endpoint.localPort);
    final branch = sameBranchAsInvite
        ? dlg.inviteBranch
        : 'z9hG4bK${_randomToken(12)}';
    final to = dlg.remoteTag.isNotEmpty
        ? '<${dlg.remoteUri}>;tag=${dlg.remoteTag}'
        : '<${dlg.remoteUri}>';
    final headers = <List<String>>[
      ['Via', 'SIP/2.0/$viaTransport $sentBy;branch=$branch;rport'],
      ['Max-Forwards', '70'],
      for (final route in dlg.routeSet) ['Route', route],
      ['From', '<${dlg.localUri}>;tag=${dlg.localTag}'],
      ['To', to],
      ['Call-ID', dlg.callId],
      ['CSeq', '${dlg.inviteCseq} ACK'],
      if (_useSecAgree && _securityVerify.isNotEmpty)
        ['Security-Verify', _securityVerify],
    ];
    return _buildRequest('ACK ${dlg.remoteTarget} SIP/2.0', headers, const []);
  }

  List<int> _buildCancelRequest(_CallDialog dlg) {
    final endpoint = _connection!;
    final viaTransport = endpoint.sipTransport;
    final routeTransport = viaTransport == 'TCP' ? ';transport=tcp' : '';
    final sentBy = _sipHostPort(endpoint.localHost, endpoint.localPort);
    final pcscfRoute =
        '<sip:${_sipUriHost(endpoint.remoteHost)}:${endpoint.remotePort}$routeTransport;lr>';
    final headers = <List<String>>[
      ['Via', 'SIP/2.0/$viaTransport $sentBy;branch=${dlg.inviteBranch};rport'],
      ['Max-Forwards', '70'],
      ['Route', pcscfRoute],
      for (final route in _serviceRoutes)
        if (route.toLowerCase() != pcscfRoute.toLowerCase()) ['Route', route],
      ['From', '<${dlg.localUri}>;tag=${dlg.localTag}'],
      ['To', '<${dlg.remoteUri}>'],
      ['Call-ID', dlg.callId],
      ['CSeq', '${dlg.inviteCseq} CANCEL'],
      if (_useSecAgree && _securityVerify.isNotEmpty)
        ['Security-Verify', _securityVerify],
    ];
    return _buildRequest('CANCEL ${dlg.remoteUri} SIP/2.0', headers, const []);
  }

  List<int> _buildInDialogCallRequest(
    _CallDialog dlg, {
    required String method,
    required int cseq,
    List<List<String>> extraHeaders = const <List<String>>[],
  }) {
    final endpoint = _connection!;
    final viaTransport = endpoint.sipTransport;
    final sentBy = _sipHostPort(endpoint.localHost, endpoint.localPort);
    final branch = 'z9hG4bK${_randomToken(12)}';
    final to = dlg.remoteTag.isNotEmpty
        ? '<${dlg.remoteUri}>;tag=${dlg.remoteTag}'
        : '<${dlg.remoteUri}>';
    final headers = <List<String>>[
      ['Via', 'SIP/2.0/$viaTransport $sentBy;branch=$branch;rport'],
      ['Max-Forwards', '70'],
      for (final route in dlg.routeSet) ['Route', route],
      ['From', '<${dlg.localUri}>;tag=${dlg.localTag}'],
      ['To', to],
      ['Call-ID', dlg.callId],
      ['CSeq', '$cseq $method'],
      if (_useSecAgree && _securityVerify.isNotEmpty) ...<List<String>>[
        ['Require', 'sec-agree'],
        ['Proxy-Require', 'sec-agree'],
        ['Security-Verify', _securityVerify],
      ],
      ['P-Access-Network-Info', 'IEEE-802.11;i-wlan-node-id=000000000000'],
      ...extraHeaders,
    ];
    return _buildRequest('$method ${dlg.remoteTarget} SIP/2.0', headers, const []);
  }

  void _sendInviteResponse(
    _SipMessage req,
    int code,
    String reason, {
    required String localTag,
    String? sdpBody,
    List<List<String>> extraHeaders = const <List<String>>[],
    bool viaServerFlow = false,
  }) {
    final endpoint = _connection;
    if (endpoint == null) {
      return;
    }
    final viaTransport = endpoint.sipTransport;
    final contactPort =
        (_useSecAgree && _secPortS > 0 && !_vSamePort)
            ? _secPortS
            : endpoint.localPort;
    final contactHost = _sipUriHost(endpoint.localHost);
    final transportParam = viaTransport == 'TCP' ? ';transport=tcp' : '';
    final toRaw = req.header('to');
    final to = (code == 100 || toRaw.contains(';tag='))
        ? toRaw
        : '$toRaw;tag=$localTag';
    final bodyBytes = sdpBody != null ? utf8.encode(sdpBody) : const <int>[];
    final headers = <List<String>>[
      for (final via in req.headers['via'] ?? const <String>[]) ['Via', via],
      for (final rr in req.headers['record-route'] ?? const <String>[])
        ['Record-Route', rr],
      ['From', req.header('from')],
      ['To', to],
      ['Call-ID', req.header('call-id')],
      ['CSeq', req.header('cseq')],
      [
        'Contact',
        '<sip:${_contactUser()}@$contactHost:$contactPort$transportParam>;+g.3gpp.icsi-ref="urn%3Aurn-7%3A3gpp-service.ims.icsi.mmtel";+sip.instance="${_sipInstanceUrn()}"',
      ],
      ['Allow', 'INVITE, ACK, CANCEL, BYE, UPDATE, PRACK, MESSAGE, NOTIFY, OPTIONS'],
      ...extraHeaders,
      if (bodyBytes.isNotEmpty) ['Content-Type', 'application/sdp'],
    ];
    final pkt = _buildRequest('SIP/2.0 $code $reason', headers, bodyBytes);
    _sendUntracked(Uint8List.fromList(pkt), viaServerFlow: viaServerFlow);
  }

  String _callLocalSipUri() {
    for (final id in _associatedIdentities) {
      if (id.toLowerCase().startsWith('sip:+')) {
        return id;
      }
    }
    for (final id in _associatedIdentities) {
      if (id.toLowerCase().startsWith('sip:')) {
        return id;
      }
    }
    return _identityUri();
  }

  String _callTargetUri(String destNumber) {
    final cleanDest = destNumber.trim().replaceAll(RegExp(r'[\s()-]'), '');
    final domain = _imsRealmDomain();
    final lower = cleanDest.toLowerCase();
    if (lower.startsWith('sip:') || lower.startsWith('tel:')) {
      return cleanDest;
    }
    if (cleanDest.startsWith('+')) {
      return 'sip:$cleanDest@$domain;user=phone';
    }
    return 'sip:$cleanDest;phone-context=$domain@$domain;user=phone';
  }

  String _imsRealmDomain() {
    var domain = config.requestRealm;
    final privateIdentity = config.privateIdentity.trim();
    final at = privateIdentity.indexOf('@');
    if (at > 0 && at + 1 < privateIdentity.length) {
      domain = privateIdentity.substring(at + 1).trim();
    }
    return domain;
  }

  static String _cseqMethod(_SipMessage message) {
    final parts = message.header('cseq').trim().split(RegExp(r'\s+'));
    return parts.length > 1 ? parts[1].toUpperCase() : '';
  }

  static int _cseqNumber(_SipMessage message) {
    final parts = message.header('cseq').trim().split(RegExp(r'\s+'));
    return parts.isNotEmpty ? (int.tryParse(parts.first) ?? 0) : 0;
  }

  static String _extractTag(String header) =>
      RegExp(r';\s*tag=([^;\s,]+)', caseSensitive: false)
          .firstMatch(header)
          ?.group(1) ??
      '';

  static String _extractCallerDisplay(String hdr) {
    final uri = _extractUri(hdr);
    var cleaned = uri.replaceFirst(RegExp(r'^(sip:|sips:|tel:)', caseSensitive: false), '');
    final at = cleaned.indexOf('@');
    if (at >= 0) {
      cleaned = cleaned.substring(0, at);
    }
    final semi = cleaned.indexOf(';');
    if (semi >= 0) {
      cleaned = cleaned.substring(0, semi);
    }
    cleaned = cleaned.trim();
    return cleaned.isNotEmpty ? cleaned : hdr.trim();
  }

  static final Random _secureRandom = Random.secure();

  static int _randomNonZeroU32({int exclude = 0}) {
    while (true) {
      final candidate = 256 + _secureRandom.nextInt(0x7FFFFF00);
      if (candidate != exclude) {
        return candidate;
      }
    }
  }

  static String _randomUuidV4() {
    final bytes = List<int>.generate(16, (_) => _secureRandom.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    String hexByte(int b) => b.toRadixString(16).padLeft(2, '0');
    return '${bytes.sublist(0, 4).map(hexByte).join()}-'
        '${bytes.sublist(4, 6).map(hexByte).join()}-'
        '${bytes.sublist(6, 8).map(hexByte).join()}-'
        '${bytes.sublist(8, 10).map(hexByte).join()}-'
        '${bytes.sublist(10, 16).map(hexByte).join()}';
  }
}

class _CallDialog {
  _CallDialog({
    required this.callId,
    required this.peer,
    required this.isOutgoing,
    required this.localTag,
    this.remoteTag = '',
    required this.localUri,
    required this.remoteUri,
    required this.remoteTarget,
    required this.routeSet,
    required this.inviteCseq,
    required this.inviteBranch,
    required this.localRtpPort,
    required this.state,
    this.codec = '',
    this.startedAt,
    this.earlyMedia = false,
    this.media,
    this.incomingInvite,
    this.incomingViaServerFlow = false,
    this.parsedRemoteOffer,
  });

  final String callId;
  final String peer;
  final bool isOutgoing;
  final String localTag;
  String remoteTag;
  final String localUri;
  final String remoteUri;
  String remoteTarget;
  List<String> routeSet;
  final int inviteCseq;
  final String inviteBranch;
  final int localRtpPort;
  VowifiCallState state;
  String codec;
  DateTime? startedAt;
  bool earlyMedia;
  VowifiCallMediaEngine? media;
  _SipMessage? incomingInvite;
  bool incomingViaServerFlow;
  ParsedRemoteSdp? parsedRemoteOffer;
  String? lastAnswerSdp;
  bool cancelRequested = false;
  final Set<String> rseqPracked = <String>{};
  Timer? decisionTimer;
  Timer? inviteTimeoutTimer;

  VowifiCallInfo toInfo() => VowifiCallInfo(
    callId: callId,
    peer: peer,
    isOutgoing: isOutgoing,
    state: state,
    codec: codec,
    startedAt: startedAt,
    earlyMedia: earlyMedia,
    muted: media?.isMuted ?? false,
    speaker: media?.isSpeakerOn ?? false,
    rtpTx: media?.rtpTxCount ?? 0,
    rtpRx: media?.rtpRxCount ?? 0,
    audioRxFrames: media?.audioRxFrames ?? 0,
    audioMaxPeak: media?.audioMaxPeak ?? 0,
  );
}

class _Endpoint {
  const _Endpoint(this.host, this.port);

  final String host;
  final int port;
}

abstract class _SipConnection {
  String get localHost;
  int get localPort;
  String get remoteHost;
  int get remotePort;
  String get sipTransport;

  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  });

  Future<void> send(Uint8List data);
  Future<void> close();
}

class _SocketSipConnection implements _SipConnection {
  _SocketSipConnection(this.socket);

  final Socket socket;
  Future<void> _writeTail = Future<void>.value();

  @override
  String get localHost => socket.address.address;

  @override
  int get localPort => socket.port;

  @override
  String get remoteHost => socket.remoteAddress.address;

  @override
  int get remotePort => socket.remotePort;

  @override
  String get sipTransport => socket is SecureSocket ? 'TLS' : 'TCP';

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return socket.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  Future<void> send(Uint8List data) {
    // Inbound SMS acknowledgements can overlap a new REGISTER/MESSAGE. A Dart
    // socket cannot accept add() while another flush() has bound its sink.
    final write = _writeTail.then((_) async {
      socket.add(data);
      await socket.flush();
    });
    _writeTail = write.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return write;
  }

  @override
  Future<void> close() => _writeTail.then((_) async {
    await socket.close();
  });
}

class _TunnelSipConnection implements _SipConnection {
  _TunnelSipConnection(this.tunnel);

  final VowifiEpdgTunnel tunnel;
  bool useTcp = false;

  @override
  String get localHost => tunnel.localAddress.address;

  @override
  int get localPort => tunnel.localPort;

  @override
  String get remoteHost => tunnel.pcscfHost;

  @override
  int get remotePort => tunnel.pcscfPort;

  @override
  String get sipTransport => useTcp ? 'TCP' : 'UDP';

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return tunnel.packets.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  Future<void> send(Uint8List data) => tunnel.send(data);

  @override
  Future<void> close() => tunnel.close();
}

class _ImsProfile {
  _ImsProfile({
    required this.name,
    required this.spiIn,
    required this.spiOut,
    required this.portC,
    required this.portIn,
    required this.peerPortIn,
    required this.ik,
    required this.ck,
    required this.alg,
    required this.ealg,
    required this.keyName,
  });

  final String name;
  final int spiIn;
  final int spiOut;
  final int portC;
  final int portIn;
  final int peerPortIn;
  final Uint8List ik;
  final Uint8List ck;
  final String alg;
  final String ealg;
  final String keyName;
}

class _ParsedMessage {
  const _ParsedMessage(this.message, this.remaining);

  final _SipMessage? message;
  final Uint8List remaining;
}

class _SipMessage {
  const _SipMessage({
    required this.startLine,
    required this.headers,
    required this.body,
  });

  final String startLine;
  final Map<String, List<String>> headers;
  final List<int> body;

  bool get isResponse => startLine.startsWith('SIP/2.0 ');

  String get method => isResponse ? '' : startLine.split(' ').first;

  int get statusCode {
    if (!isResponse) {
      return 0;
    }
    final parts = startLine.split(' ');
    return parts.length > 1 ? int.tryParse(parts[1]) ?? 0 : 0;
  }

  String header(String key) {
    final values = headers[key.toLowerCase()];
    if (values == null || values.isEmpty) {
      return '';
    }
    return values.first;
  }

  static _SipMessage parse(List<int> raw) {
    final split = VowifiSmsClient._indexOf(Uint8List.fromList(raw), const <int>[
      13,
      10,
      13,
      10,
    ]);
    final headerText = latin1.decode(raw.sublist(0, split), allowInvalid: true);
    final body = raw.sublist(split + 4);
    final lines = headerText.split('\r\n');
    final headers = <String, List<String>>{};
    String? lastKey;
    for (final line in lines.skip(1)) {
      if ((line.startsWith(' ') || line.startsWith('\t')) && lastKey != null) {
        headers[lastKey]![headers[lastKey]!.length - 1] =
            '${headers[lastKey]!.last} ${line.trim()}';
        continue;
      }
      final index = line.indexOf(':');
      if (index <= 0) {
        continue;
      }
      final rawKey = line.substring(0, index).trim().toLowerCase();
      final key =
          const {
            'v': 'via',
            'i': 'call-id',
            'l': 'content-length',
            'f': 'from',
            't': 'to',
            'm': 'contact',
            'c': 'content-type',
          }[rawKey] ??
          rawKey;
      lastKey = key;
      headers
          .putIfAbsent(key, () => <String>[])
          .add(line.substring(index + 1).trim());
    }
    return _SipMessage(startLine: lines.first, headers: headers, body: body);
  }
}
