import 'dart:async';
import 'dart:io';

import 'package:logging/logging.dart';

import 'adapter/composite_adapter.dart';
import 'settings/app_settings.dart';
import 'adapter/euicc_adapter.dart';
import 'services/vowifi_sim_service.dart';
import 'services/vowifi_sms_service.dart';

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
  // Flush every line: a native crash still leaves the last step on disk.
  void say(String line) {
    out.writeln(line);
    try {
      out.flush();
    } catch (_) {}
  }
  Logger.root.level = Level.ALL;
  Logger.root.onRecord.listen((record) {
    out.writeln(
      '${record.level.name} ${record.loggerName}: ${record.message}',
    );
  });

  out.writeln('SELFTEST-START scenario=$scenario');
  out.writeln('SELFTEST-PLATFORM ${Platform.operatingSystem} '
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
      out.writeln(
        'SELFTEST-READER name="${reader.name}" '
        'raw=${reader.source.supportsRawApdu} source=${reader.source.runtimeType}',
      );
    }
    if (readers.isEmpty) {
      out.writeln('SELFTEST-FAIL no reader');
      exitCode = 2;
      return;
    }
    final reader = readers.firstWhere(
      (r) => r.source.supportsRawApdu,
      orElse: () => readers.first,
    );
    out.writeln('SELFTEST-USING "${reader.name}"');

    if (scenario == 'probe') {
      final info = await VowifiSimService().probe(
        adapter,
        reader,
        onLog: (line) => out.writeln('[probe] $line'),
      );
      out.writeln(
        'SELFTEST-PROBE iccid=${info.iccid} imsi=${info.imsi} '
        'mncLength=${info.mncLength} smsc=${info.smsc} '
        'impi=${info.impi} impu=${info.impu} domain=${info.isimDomain}',
      );
      out.writeln('SELFTEST-OK');
      exitCode = 0;
      return;
    }

    say('STEP connect');
    final session = await VowifiSmsService().connectCurrentCard(
      adapter: adapter,
      reader: reader,
      onLog: (line) => out.writeln('[vowifi] $line'),
    );
    out.writeln(
      'SELFTEST-SESSION iccid=${session.iccid} '
      'profile="${session.profileName}" state=${session.state} '
      'expires=${session.expiresAt}',
    );
    out.writeln('SELFTEST-OK');
    exitCode = 0;
  } catch (error, stack) {
    out.writeln('SELFTEST-FAIL $error');
    out.writeln('$stack');
  } finally {
    // stdout.flush() throws when the sink is already bound to a stream, so it
    // must never be allowed to skip the exit below.
    try {
      await out.flush();
    } catch (_) {}
    // The Flutter engine keeps the process alive; a self-test has no window to
    // close, so terminate explicitly.
    exit(exitCode);
  }
}
