import 'dart:async';
import 'dart:io';

import 'package:logging/logging.dart';

import 'adapter/composite_adapter.dart';
import 'settings/app_settings.dart';
import 'adapter/euicc_adapter.dart';
import 'services/vowifi_sim_service.dart';
import 'services/vowifi_sms_service.dart';
import 'vowifi_sms/vowifi_sms_plugin.dart';

/// Headless VoWiFi self-test, enabled with the NLPA2_SELFTEST environment
/// variable. It runs the same code path the UI action runs — probe the card,
/// derive the IMS configuration, attach the ePDG, register — and prints every
/// log line to stdout, so the exchange can be driven from a script instead of
/// by clicking through the app.
///
/// Scenarios:
///   NLPA2_SELFTEST=1        probe + ePDG + REGISTER (default)
///   NLPA2_SELFTEST=probe    card probe only
///
/// Exit code 0 means the registration succeeded.
Future<void> runVowifiSelfTest(String scenario) async {
  final out = stdout;
  // stdout is claimed by the Flutter engine (flush throws), so every line also
  // goes to a file synchronously: a native crash still leaves the last step.
  File logFile = File(
    Platform.environment['NLPA2_SELFTEST_LOG'] ??
        '${File(Platform.resolvedExecutable).parent.path}${Platform.pathSeparator}selftest.log',
  );
  try {
    logFile.writeAsStringSync('', flush: true);
  } catch (_) {
    if (Platform.environment['NLPA2_SELFTEST_LOG'] == null) {
      final fallback = File(
        '${Directory.systemTemp.path}${Platform.pathSeparator}nlpa2-selftest.log',
      );
      try {
        fallback.writeAsStringSync('', flush: true);
        logFile = fallback;
      } catch (_) {}
    }
  }
  void say(String line) {
    try {
      logFile.writeAsStringSync(
        '$line\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {}
    try {
      out.writeln(line);
    } catch (_) {}
  }
  Logger.root.level = Level.ALL;
  Logger.root.onRecord.listen((record) {
    say('${record.level.name} ${record.loggerName}: ${record.message}');
  });

  say('SELFTEST-START scenario=$scenario');
  say('SELFTEST-PLATFORM ${Platform.operatingSystem} '
      '${Platform.operatingSystemVersion}');
  var exitCode = 1;
  try {
    // The UI path requires the opt-in; a scripted run sets it here instead.
    say('STEP appsettings-init');
    await AppSettings().init();
    say('STEP appsettings-done');
    await AppSettings().setVowifiEnabled(true, disclaimerAccepted: true);
    say('STEP optin enabled=${AppSettings().vowifiEnabled}');

    final adapter = CompositeAdapter();
    final readers = await adapter.listReaders(force: true);
    say('SELFTEST-READERS count=${readers.length}');
    for (final reader in readers) {
      say(
        'SELFTEST-READER name="${reader.name}" '
        'raw=${reader.source.supportsRawApdu} source=${reader.source.runtimeType}',
      );
    }
    if (readers.isEmpty) {
      say('SELFTEST-FAIL no reader');
      exitCode = 2;
      return;
    }
    final reader = readers.firstWhere(
      (r) => r.source.supportsRawApdu,
      orElse: () => readers.first,
    );
    say('SELFTEST-USING "${reader.name}"');

    if (scenario == 'probe') {
      final info = await VowifiSimService().probe(
        adapter,
        reader,
        onLog: (line) => say('[probe] $line'),
      );
      say(
        'SELFTEST-PROBE iccid=${info.iccid} imsi=${info.imsi} '
        'mncLength=${info.mncLength} smsc=${info.smsc} '
        'impi=${info.impi} impu=${info.impu} domain=${info.isimDomain}',
      );
      say('SELFTEST-OK');
      exitCode = 0;
      return;
    }

    say('STEP connect');
    final session = await VowifiSmsService().connectCurrentCard(
      adapter: adapter,
      reader: reader,
      onLog: (line) => say('[vowifi] $line'),
    );
    say(
      'SELFTEST-SESSION iccid=${session.iccid} '
      'profile="${session.profileName}" state=${session.state} '
      'expires=${session.expiresAt}',
    );
    if (scenario == 'sms') {
      final smsTo = (Platform.environment['NLPA2_SELFTEST_SMS_TO'] ?? '')
          .trim();
      final smsText = Platform.environment['NLPA2_SELFTEST_SMS_TEXT'] ?? '';
      if (smsTo.isEmpty || smsText.isEmpty) {
        say('SELFTEST-FAIL missing NLPA2_SELFTEST_SMS_TO/TEXT');
        exitCode = 2;
        return;
      }
      final inboundCompleter = Completer<VowifiSmsMessage>();
      final sub = session.client.events.listen((event) {
        final msg = event.message;
        if (msg == null) {
          return;
        }
        say(
          'SELFTEST-SMS-EVENT dir=${msg.direction.name} peer="${msg.peer}" '
          'status="${msg.status ?? ''}" text="${msg.text}"',
        );
        if (msg.direction == VowifiSmsDirection.inbound &&
            !inboundCompleter.isCompleted) {
          inboundCompleter.complete(msg);
        }
      });
      try {
        say('STEP sms-send to="$smsTo" text="$smsText"');
        await VowifiSmsService().sendTextSms(
          session.id,
          to: smsTo,
          text: smsText,
        );
        say('STEP sms-sent waiting-inbound');
        final reply = await inboundCompleter.future.timeout(
          const Duration(seconds: 40),
        );
        say('SELFTEST-SMS-RX peer="${reply.peer}" text="${reply.text}"');
        // Allow the automatic SIP MESSAGE (RP-ACK) to flush cleanly.
        await Future<void>.delayed(const Duration(seconds: 2));
      } finally {
        await sub.cancel();
      }
    } else if (scenario == 'call') {
      final callTo = (Platform.environment['NLPA2_SELFTEST_CALL_TO'] ?? '')
          .trim();
      if (callTo.isEmpty) {
        say('SELFTEST-FAIL missing NLPA2_SELFTEST_CALL_TO');
        exitCode = 2;
        return;
      }
      final activeOrRtpCompleter = Completer<void>();
      final endedCompleter = Completer<String>();
      VowifiCallInfo? latestCall;
      final sub = session.client.events.listen((event) {
        final call = event.call;
        if (call != null) {
          latestCall = call;
          say(
            'SELFTEST-CALL-STATE state=${call.state.name} codec=${call.codec} '
            'early=${call.earlyMedia} rtpTx=${call.rtpTx} rtpRx=${call.rtpRx} '
            'rxFrames=${call.audioRxFrames} maxPeak=${call.audioMaxPeak}',
          );
          if ((call.state == VowifiCallState.active || call.earlyMedia) &&
              call.rtpRx > 0 &&
              !activeOrRtpCompleter.isCompleted) {
            activeOrRtpCompleter.complete();
          }
        } else if (event.callCleared && !endedCompleter.isCompleted) {
          endedCompleter.complete(event.error ?? event.info ?? 'ended');
        }
      });
      try {
        say('STEP call-dial to="$callTo"');
        await VowifiSmsService().placeCall(session.id, to: callTo);
        await Future.any(<Future<void>>[
          activeOrRtpCompleter.future,
          endedCompleter.future.then((reason) {
            throw StateError('Call ended early: $reason');
          }),
        ]).timeout(const Duration(seconds: 25));
        say('STEP call-media-flowing collecting 6s of audio');
        await Future<void>.delayed(const Duration(seconds: 6));
        final snapshot = session.client.activeCall ?? latestCall;
        say(
          'SELFTEST-CALL-STATS state=${snapshot?.state.name} codec=${snapshot?.codec} '
          'rtpTx=${snapshot?.rtpTx} rtpRx=${snapshot?.rtpRx} '
          'rxFrames=${snapshot?.audioRxFrames} maxPeak=${snapshot?.audioMaxPeak}',
        );
        if ((snapshot?.rtpRx ?? 0) <= 0 || (snapshot?.audioRxFrames ?? 0) <= 0) {
          throw StateError('No inbound RTP audio frames received');
        }
        await VowifiSmsService().hangupCall(session.id);
        await Future<void>.delayed(const Duration(milliseconds: 1500));
        say('SELFTEST-CALL-OK');
      } finally {
        await sub.cancel();
      }
    }
    say('SELFTEST-OK');
    exitCode = 0;
  } catch (error, stack) {
    say('SELFTEST-FAIL $error');
    say('$stack');
  } finally {
    // stdout.flush() throws when the sink is already bound to a stream, so it
    // must never be allowed to skip the exit below.
    try {
      await out.flush().timeout(const Duration(milliseconds: 250));
    } catch (_) {}
    // The Flutter engine keeps the process alive; a self-test has no window to
    // close, so terminate explicitly.
    exit(exitCode);
  }
}
