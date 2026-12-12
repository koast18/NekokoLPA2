import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';
import 'package:nlpa2/adapter/euicc_adapter.dart';
import 'package:nlpa2/services/local_notification_service.dart';
import 'package:nlpa2/services/vowifi_sim_service.dart';
import 'package:nlpa2/services/vowifi_sms_service.dart';
import 'package:nlpa2/settings/app_settings.dart';
import 'package:nlpa2/vowifi/call_store.dart';
import 'package:nlpa2/vowifi/message_store.dart';
import 'package:nlpa2/vowifi_sms/vowifi_sms_plugin.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  const channel = MethodChannel('dexterous.com/flutter/local_notifications');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late Database database;
  late VoWifiMessageStore messageStore;
  late _CountingCallStore callStore;
  late DateTime now;

  setUpAll(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    IOSFlutterLocalNotificationsPlugin.registerWith();
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'initialize':
        case 'requestPermissions':
          return true;
        default:
          return null;
      }
    });
  });

  setUp(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    database = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
    now = DateTime.utc(2026, 12, 12, 8, 0, 0);
    messageStore = VoWifiMessageStore(openDatabase: () async => database);
    callStore = _CountingCallStore(
      openDatabase: () async => database,
      clock: () => now,
      sessionToken: 'persist-test',
    );
    await AppSettings().setVowifiEnabled(true, disclaimerAccepted: true);
  });

  tearDown(() async {
    await AppSettings().setVowifiEnabled(false);
    await database.close();
  });

  tearDownAll(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
    channel.setMethodCallHandler(null);
  });

  test(
    'SMS messages persist to database and restore chronologically across sessions',
    () async {
      final simService = _FakeSimService();
      final notif = LocalNotificationService.forTesting();
      await notif.init();
      late _FakeSmsClient client;

      final firstService = VowifiSmsService.forTesting(
        simService: simService,
        notificationService: notif,
        messageStore: messageStore,
        callStore: callStore,
        clientFactory:
            ({
              required adapter,
              required reader,
              required info,
              required config,
              onLog,
            }) {
              client = _FakeSmsClient(config: config);
              return client;
            },
      );

      final adapter = _FakeAdapter();
      final reader = Reader(id: 'r1', name: 'Reader 1', source: adapter);
      final firstSession = await firstService.connectCurrentCard(
        adapter: adapter,
        reader: reader,
      );

      await firstService.sendTextSms(
        firstSession.id,
        to: '97888',
        text: 'CALLING',
      );
      client.emitEvent(
        VowifiSmsEvent.message(
          VowifiSmsMessage(
            direction: VowifiSmsDirection.system,
            text: 'SMS-SUBMIT-REPORT accepted',
            timestamp: now.add(const Duration(seconds: 1)),
          ),
        ),
      );
      await firstService.flushHistoryForTesting();
      client.emitEvent(
        VowifiSmsEvent.message(
          VowifiSmsMessage(
            direction: VowifiSmsDirection.inbound,
            peer: '97888',
            text: 'You have unlimited mins',
            timestamp: now.add(const Duration(seconds: 2)),
          ),
        ),
      );
      await firstService.flushHistoryForTesting();
      client.shouldFailSend = true;
      await expectLater(
        firstService.sendTextSms(firstSession.id, to: '97888', text: 'FAIL'),
        throwsStateError,
      );
      await firstService.flushHistoryForTesting();
      await firstService.disconnectAll();

      final rows = await messageStore.list('8901000000');
      expect(rows, hasLength(3));
      expect(rows.map((r) => r['content']), [
        'FAIL',
        'You have unlimited mins',
        'CALLING',
      ]);
      expect(rows.map((r) => r['state']), ['failed', 'received', 'submitted']);
      expect(rows.map((r) => r['direction']), [
        'outgoing',
        'incoming',
        'outgoing',
      ]);

      // Simulate restarting the app and reconnecting the same SIM card.
      final secondService = VowifiSmsService.forTesting(
        simService: simService,
        notificationService: notif,
        messageStore: messageStore,
        callStore: callStore,
        clientFactory:
            ({
              required adapter,
              required reader,
              required info,
              required config,
              onLog,
            }) => _FakeSmsClient(config: config),
      );
      final restoredSession = await secondService.connectCurrentCard(
        adapter: adapter,
        reader: Reader(id: 'r2', name: 'Other Reader', source: adapter),
      );
      expect(restoredSession.messages, hasLength(3));
      expect(restoredSession.messages.map((m) => m.text), [
        'CALLING',
        'You have unlimited mins',
        'FAIL',
      ]);
      expect(restoredSession.messages.map((m) => m.direction), [
        VowifiSmsDirection.outbound,
        VowifiSmsDirection.inbound,
        VowifiSmsDirection.outbound,
      ]);
      await secondService.disconnectAll();
    },
    skip: !AppSettings().vowifiAvailable,
  );

  test(
    'voice calls persist outcomes and throttle RTP counter updates',
    () async {
      final simService = _FakeSimService();
      final notif = LocalNotificationService.forTesting();
      await notif.init();
      late _FakeSmsClient client;

      final service = VowifiSmsService.forTesting(
        simService: simService,
        notificationService: notif,
        messageStore: messageStore,
        callStore: callStore,
        clientFactory:
            ({
              required adapter,
              required reader,
              required info,
              required config,
              onLog,
            }) {
              client = _FakeSmsClient(config: config);
              return client;
            },
      );

      final adapter = _FakeAdapter();
      final reader = Reader(id: 'r1', name: 'Reader 1', source: adapter);
      await service.connectCurrentCard(adapter: adapter, reader: reader);

      Future<void> deliver(VowifiSmsEvent event) async {
        client.emitEvent(event);
        await service.flushHistoryForTesting();
      }

      // 1. Outgoing answered call with multiple RTP stat ticks.
      final startedAt = now.add(const Duration(seconds: 5));
      await deliver(
        VowifiSmsEvent.call(
          VowifiCallInfo(
            callId: 'call-out-1',
            peer: '+448005550199',
            isOutgoing: true,
            state: VowifiCallState.dialing,
          ),
        ),
      );
      now = startedAt;
      await deliver(
        VowifiSmsEvent.call(
          VowifiCallInfo(
            callId: 'call-out-1',
            peer: '+448005550199',
            isOutgoing: true,
            state: VowifiCallState.active,
            codec: 'PCMA',
            startedAt: startedAt,
            rtpTx: 10,
            rtpRx: 12,
          ),
        ),
      );
      // Duplicate active state with bumped RTP stats should not add DB writes.
      await deliver(
        VowifiSmsEvent.call(
          VowifiCallInfo(
            callId: 'call-out-1',
            peer: '+448005550199',
            isOutgoing: true,
            state: VowifiCallState.active,
            codec: 'PCMA',
            startedAt: startedAt,
            rtpTx: 120,
            rtpRx: 118,
          ),
        ),
      );
      now = startedAt.add(const Duration(seconds: 42));
      await deliver(
        VowifiSmsEvent.call(
          null,
          endedCall: VowifiCallInfo(
            callId: 'call-out-1',
            peer: '+448005550199',
            isOutgoing: true,
            state: VowifiCallState.active,
            codec: 'PCMA',
            startedAt: startedAt,
          ),
          endedState: 'ended',
          info: 'Remote hangup',
        ),
      );

      // 2. Incoming call declined with 603.
      await deliver(
        VowifiSmsEvent.call(
          const VowifiCallInfo(
            callId: 'call-in-rejected',
            peer: '+441234567890',
            isOutgoing: false,
            state: VowifiCallState.incoming,
          ),
        ),
      );
      await deliver(
        VowifiSmsEvent.call(
          null,
          endedCall: const VowifiCallInfo(
            callId: 'call-in-rejected',
            peer: '+441234567890',
            isOutgoing: false,
            state: VowifiCallState.incoming,
          ),
          endedState: 'rejected',
        ),
      );

      // 3. Outgoing failed call with SIP error.
      await deliver(
        VowifiSmsEvent.call(
          const VowifiCallInfo(
            callId: 'call-out-fail',
            peer: '+447700900123',
            isOutgoing: true,
            state: VowifiCallState.dialing,
          ),
        ),
      );
      await deliver(
        VowifiSmsEvent.call(
          null,
          endedCall: const VowifiCallInfo(
            callId: 'call-out-fail',
            peer: '+447700900123',
            isOutgoing: true,
            state: VowifiCallState.dialing,
          ),
          endedState: 'failed',
          error: '403 Forbidden',
        ),
      );

      await service.flushHistoryForTesting();
      await service.disconnectAll();

      // call-out-1: dialing + active (1x, throttled) + ended = 3
      // call-in-rejected: incoming + rejected = 2
      // call-out-fail: dialing + failed = 2 -> total 7 record calls.
      expect(callStore.recordCalls, 7);

      final calls = await callStore.list('8901000000');
      expect(calls, hasLength(3));
      expect(calls[0]['call_id'], 'call-out-fail');
      expect(calls[0]['outcome'], 'failed');
      expect(calls[0]['last_error'], '403 Forbidden');

      expect(calls[1]['call_id'], 'call-in-rejected');
      expect(calls[1]['direction'], 'incoming');
      expect(calls[1]['outcome'], 'declined');

      expect(calls[2]['call_id'], 'call-out-1');
      expect(calls[2]['direction'], 'outgoing');
      expect(calls[2]['outcome'], 'completed');
      expect(calls[2]['duration_seconds'], 42);
    },
    skip: !AppSettings().vowifiAvailable,
  );
}

class _CountingCallStore extends VoWifiCallStore {
  _CountingCallStore({
    super.openDatabase,
    super.clock,
    super.sessionToken,
  });

  int recordCalls = 0;

  @override
  Future<void> record({
    required String lineKey,
    required Map<String, dynamic> call,
  }) {
    recordCalls++;
    return super.record(lineKey: lineKey, call: call);
  }
}

class _FakeSimService extends VowifiSimService {
  @override
  Future<VowifiCardInfo> probe(
    Adapter adapter,
    Reader reader, {
    void Function(String line)? onLog,
  }) async {
    return const VowifiCardInfo(
      iccid: '8901000000',
      imsi: '310260123456789',
      mncLength: 3,
      smsc: '+12025550123',
    );
  }
}

class _FakeSmsClient extends VowifiSmsClient {
  _FakeSmsClient({super.config = const VowifiSmsConfig()});

  final StreamController<VowifiSmsEvent> _controller =
      StreamController<VowifiSmsEvent>.broadcast();
  bool shouldFailSend = false;

  @override
  Stream<VowifiSmsEvent> get events => _controller.stream;

  @override
  DateTime? get registeredUntil => DateTime.now().add(const Duration(hours: 1));

  @override
  Duration? get registeredDuration => const Duration(hours: 1);

  @override
  String get publicIdentity =>
      'sip:+12025550100@ims.mnc260.mcc310.3gppnetwork.org';

  @override
  List<String> get associatedIdentities => const [
    'sip:+12025550100@ims.mnc260.mcc310.3gppnetwork.org',
  ];

  @override
  String get preferredIdentity => '+12025550100';

  @override
  Future<void> connectAndRegister() async {}

  @override
  Future<void> refreshRegistration() async {}

  @override
  Future<void> disconnect() async {}

  @override
  Future<void> sendTextSms(String to, String text) async {
    if (shouldFailSend) {
      throw StateError('MESSAGE failed: SIP/2.0 403 Forbidden');
    }
    _controller.add(
      VowifiSmsEvent.message(
        VowifiSmsMessage(
          direction: VowifiSmsDirection.outbound,
          peer: to,
          text: text,
          timestamp: DateTime.utc(2026, 12, 12, 8, 0, 0),
          status: 'SIP/2.0 202 Accepted',
        ),
      ),
    );
  }

  void emitEvent(VowifiSmsEvent event) {
    _controller.add(event);
  }
}

class _FakeAdapter extends BaseAdapter {
  _FakeAdapter() : super(Logger('_FakeAdapter'));

  @override
  Future<List<Reader>> listReaders({bool force = false}) async => <Reader>[];

  @override
  Future<void> connect(Reader reader) async {
    updateConnectedReader(reader);
  }

  @override
  Future<void> disconnect() async {
    updateConnectedReader(null);
  }

  @override
  Future<void> reconnect() async {}

  @override
  Future<void> cleanupChannels() async {}

  @override
  Future<Channel> openChannel({List<String>? aids}) {
    throw UnimplementedError();
  }

  @override
  Future<Uint8List> sendRawApdu(Uint8List apdu) async => Uint8List(0);

  @override
  Stream<EuiccPortState> get stateStream => const Stream.empty();

  @override
  bool get requiresRefresh => false;

  @override
  String? get lastAtr => null;
}
