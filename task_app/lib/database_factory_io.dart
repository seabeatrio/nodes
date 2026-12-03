import 'dart:io' show Directory, Platform;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;

/// Native (non-web) builds.
///
/// Windows and Linux have no sqflite plugin, so the global factory must be
/// swapped to the FFI driver (SQLite through dart:ffi — package:sqlite3
/// bundles the native library itself via Dart hooks). Android, iOS and macOS
/// have the real plugin registered by their platform shell already, so the
/// factory is left untouched there.
///
/// On Windows/Linux the databases directory is also PINNED to the per-user
/// application-support folder: the FFI default is relative to the current
/// working directory, which would mean the database "moves" depending on
/// whether the app was launched from an IDE, a terminal or the desktop —
/// losing the user's data in the process.
///
/// path_provider is unavailable outside a Flutter app (plain Dart test host)
/// and throws there; in that case the factory keeps its default and tests
/// override it explicitly with a temp directory.
Future<void> installDatabaseFactory() async {
  if (Platform.isWindows || Platform.isLinux) {
    ffi.sqfliteFfiInit();
    ffi.databaseFactory = ffi.databaseFactoryFfi;
    try {
      final Directory dir = await getApplicationSupportDirectory();
      await ffi.databaseFactory.setDatabasesPath(dir.path);
    } catch (_) {
      // Not a Flutter runtime — leave the default path in place.
    }
  }
}

/// Test-only variant for WIDGET tests (`testWidgets`).
///
/// The regular FFI factory hands every operation to a BACKGROUND ISOLATE
/// port. testWidgets runs the body inside a FakeAsync zone whose clock only
/// advances through the tester's pumps — a real-isolate port never fires
/// there, so any `await` on the regular factory deadlocks the test. The
/// no-isolate driver runs SQLite synchronously in the test isolate (pure
/// microtasks), which FakeAsync handles fine. Plain `test()` files do NOT
/// need this — the regular factory works there and is closer to production.
@visibleForTesting
Future<void> installTestDatabaseFactory() async {
  if (Platform.isWindows || Platform.isLinux) {
    ffi.sqfliteFfiInit();
    ffi.databaseFactory = ffi.databaseFactoryFfiNoIsolate;
  }
}
