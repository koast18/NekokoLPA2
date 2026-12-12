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

  test(
    'SmsCodec parses 8-bit and 16-bit concatenated UDH references',
    () {
      List<int> wrapRpData(List<int> tpdu) => <int>[
        0x01,
        0x01,
        0x00,
        0x00,
        tpdu.length,
        ...tpdu,
      ];

      // 8-bit ref UDH (ref=42, total=3, seq=2) with GSM-7 "AB".
      final gsm7Tpdu = <int>[
        0x44,
        0x05, 0x81, 0x79, 0x88, 0xF8,
        0x00,
        0x00,
        0x62, 0x21, 0x21, 0x80, 0x85, 0x00, 0x00,
        0x09, // 7 UDH septets + 2 text septets
        0x05, 0x00, 0x03, 0x2A, 0x03, 0x02,
        0x82, 0x42,
      ];
      final decoded8 = SmsCodec.decode(
        'application/vnd.3gpp.sms',
        wrapRpData(gsm7Tpdu),
      );
      expect(decoded8.direction, VowifiSmsDirection.inbound);
      expect(decoded8.peer, '97888');
      expect(decoded8.text, 'AB');
      expect(decoded8.concatReference, 42);
      expect(decoded8.concatTotal, 3);
      expect(decoded8.concatSequence, 2);

      // 16-bit ref UDH (ref=0x1234, total=2, seq=1) with UCS-2 "Hi".
      final ucs2Tpdu = <int>[
        0x44,
        0x05, 0x81, 0x79, 0x88, 0xF8,
        0x00,
        0x08,
        0x62, 0x21, 0x21, 0x80, 0x85, 0x00, 0x00,
        0x0B, // 7 UDH bytes + 4 UCS-2 bytes
        0x06, 0x08, 0x04, 0x12, 0x34, 0x02, 0x01,
        0x00, 0x48, 0x00, 0x69,
      ];
      final decoded16 = SmsCodec.decode(
        'application/vnd.3gpp.sms',
        wrapRpData(ucs2Tpdu),
      );
      expect(decoded16.text, 'Hi');
      expect(decoded16.concatReference, 0x1234);
      expect(decoded16.concatTotal, 2);
      expect(decoded16.concatSequence, 1);
    },
  );

  test(
    'concatenated incoming SMS parts assemble into one timeline card, notification, and DB row',
    () async {
      final simService = _FakeSimService();
      final notif = LocalNotificationService.forTesting();
      await notif.init();
      final foreground = <ForegroundNotification>[];
      final notifSub = notif.foregroundNotificationStream.listen(
        foreground.add,
      );
      late _FakeSmsClient client;

      try {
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
        final session = await service.connectCurrentCard(
          adapter: adapter,
          reader: reader,
        );

        // Emit parts 2/3, 1/3, then 3/3 out of order.
        client.emitEvent(
          VowifiSmsEvent.message(
            VowifiSmsMessage(
              direction: VowifiSmsDirection.inbound,
              peer: '97888',
              text: 'WiFi calling ',
              timestamp: now.add(const Duration(seconds: 2)),
              concatReference: 99,
              concatTotal: 3,
              concatSequence: 2,
            ),
          ),
        );
        await service.flushHistoryForTesting();
        expect(session.messages, isEmpty);
        expect(await messageStore.list('8901000000'), isEmpty);
        expect(foreground, isEmpty);

        client.emitEvent(
          VowifiSmsEvent.message(
            VowifiSmsMessage(
              direction: VowifiSmsDirection.inbound,
              peer: '97888',
              text: 'Hello. ',
              timestamp: now.add(const Duration(seconds: 1)),
              concatReference: 99,
              concatTotal: 3,
              concatSequence: 1,
            ),
          ),
        );
        await service.flushHistoryForTesting();
        expect(session.messages, isEmpty);
        expect(await messageStore.list('8901000000'), isEmpty);
        expect(foreground, isEmpty);

        client.emitEvent(
          VowifiSmsEvent.message(
            VowifiSmsMessage(
              direction: VowifiSmsDirection.inbound,
              peer: '97888',
              text: 'enabled.',
              timestamp: now.add(const Duration(seconds: 3)),
              concatReference: 99,
              concatTotal: 3,
              concatSequence: 3,
            ),
          ),
        );
        await service.flushHistoryForTesting();

        expect(session.messages, hasLength(1));
        expect(session.messages.single.text, 'Hello. WiFi calling enabled.');
        expect(session.messages.single.mergedPartCount, 3);
        expect(foreground, hasLength(1));
        expect(foreground.single.body, '••••••');

        final rows = await messageStore.list('8901000000');
        expect(rows, hasLength(1));
        expect(rows.single['content'], 'Hello. WiFi calling enabled.');
        expect((rows.single['message_id'] as String?), startsWith('multipart:'));
        final counts = await messageStore.multipartCounts([
          rows.single['id'] as int,
        ]);
        expect(counts[rows.single['id'] as int], 3);
        await service.disconnectAll();

        // Simulate app restart and reconnection.
        final restoredService = VowifiSmsService.forTesting(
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
        final restoredSession = await restoredService.connectCurrentCard(
          adapter: adapter,
          reader: Reader(id: 'r2', name: 'Other Reader', source: adapter),
        );
        expect(restoredSession.messages, hasLength(1));
        expect(
          restoredSession.messages.single.text,
          'Hello. WiFi calling enabled.',
        );
        expect(restoredSession.messages.single.mergedPartCount, 3);
        await restoredService.disconnectAll();
      } finally {
        await notifSub.cancel();
      }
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
