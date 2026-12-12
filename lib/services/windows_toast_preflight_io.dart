import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

typedef _NkToastPreflightNative = Int32 Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _NkToastPreflightDart = int Function(Pointer<Utf8>, Pointer<Utf8>);

/// Probes Windows toast prerequisites in C++ (`nk_win_toast_preflight`) so an
/// access-denied HKCU write or missing WinRT class fails safely here instead
/// of aborting across Dart FFI.
bool canInitWindowsToast(String appUserModelId, String guid) {
  if (!Platform.isWindows) {
    return true;
  }
  try {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final candidate = '$exeDir${Platform.pathSeparator}vowifi_win_audio.dll';
    final lib = File(candidate).existsSync()
        ? DynamicLibrary.open(candidate)
        : DynamicLibrary.open('vowifi_win_audio.dll');
    final fn = lib.lookupFunction<_NkToastPreflightNative, _NkToastPreflightDart>(
      'nk_win_toast_preflight',
    );
    final pAumid = appUserModelId.toNativeUtf8();
    final pGuid = guid.toNativeUtf8();
    try {
      return fn(pAumid, pGuid) != 0;
    } finally {
      calloc.free(pAumid);
      calloc.free(pGuid);
    }
  } catch (_) {
    return false;
  }
}
