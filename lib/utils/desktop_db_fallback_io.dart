import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show inMemoryDatabasePath;

/// Fallback database paths for Windows environments where `%LOCALAPPDATA%` or
/// `Documents` is unwritable (such as Low Integrity sandboxes).
List<String> desktopDbFallbackPaths(
  String relativePath, {
  bool includeInMemory = true,
}) {
  if (!Platform.isWindows) {
    return const <String>[];
  }
  final paths = <String>[];
  final userProfile = Platform.environment['USERPROFILE'];
  if (userProfile != null && userProfile.isNotEmpty) {
    paths.add(
      p.join(userProfile, 'AppData', 'LocalLow', 'NekokoLPA2', relativePath),
    );
  }
  paths.add(p.join(Directory.systemTemp.path, 'NekokoLPA2', relativePath));
  if (includeInMemory) {
    paths.add(inMemoryDatabasePath);
  }
  return paths;
}

void ensureParentDirectory(String filePath) {
  final dir = Directory(p.dirname(filePath));
  if (!dir.existsSync()) {
    dir.createSync(recursive: true);
  }
}
