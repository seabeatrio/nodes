import 'package:sqflite_common/sqflite.dart' show databaseFactory;
import 'package:sqflite_common_ffi_web/sqflite_ffi_web.dart';

/// Web builds: SQLite compiled to WebAssembly, running in a shared worker so
/// tabs share one database and a long query never blocks the page.
///
/// Requires the two assets next to index.html (generated once and committed,
/// or produced in CI before `flutter build web`):
///   dart run sqflite_common_ffi_web:setup
/// → web/sqlite3.wasm + web/sqflite_sw.js
///
/// On the web a database path is only a NAME (getDatabasesPath() returns
/// '/'); storage goes to IndexedDB, so the same DatabaseHelper code works
/// unchanged.
Future<void> installDatabaseFactory() async {
  databaseFactory = databaseFactoryFfiWeb;
}
