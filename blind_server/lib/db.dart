import 'dart:ffi';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:sqlite3/open.dart';
import 'package:sqlite3/sqlite3.dart';

/// Server-side storage for the Blind Relay (agents.md §4.1).
///
/// BLIND BY DESIGN: this layer treats blobs as opaque strings. It never
/// parses, decrypts, indexes or inspects the CONTENT of `blob_data` — it
/// only associates a blob with (user_id, timestamp) and later hands the
/// exact same bytes back. A seized server reveals nothing beyond
/// metadata (who stored how many blobs, and when).
///
/// One SQLite database file (`sync_data.db`, created next to the process
/// working directory on first use) holds everything. A single connection
/// is opened lazily and reused: dart_frog serves requests from one
/// isolate, so the synchronous sqlite3 calls here are safe and fast.
const String _kDbFileName = 'sync_data.db';

Database? _db;

/// The process-wide database, opened lazily on first access.
Database get database =>
    _db ??= openDatabase(p.join(Directory.current.path, _kDbFileName));

/// Opens (or creates) the SQLite file at [path] and guarantees the schema.
/// Separate from the singleton getter so tests can use a throwaway file.
Database openDatabase(String path) {
  _configureLinuxLoader();
  final db = sqlite3.open(path);
  _ensureSchema(db);
  return db;
}

/// Linux loader override (idempotent): the default loader opens
/// `libsqlite3.so`, the unversioned symlink that only machines with the
/// sqlite dev package have. Slim images and many dev boxes ship only the
/// versioned soname — so fall back to it before giving up.
void _configureLinuxLoader() {
  open.overrideFor(OperatingSystem.linux, () {
    try {
      return DynamicLibrary.open('libsqlite3.so');
    }
    // DynamicLibrary.open signals "library not found" with an Error, not
    // an Exception — catching it is the only way to probe. (The sqlite3
    // package's own default loader does exactly the same.)
    // ignore: avoid_catching_errors
    on ArgumentError {
      return DynamicLibrary.open('libsqlite3.so.0');
    }
  });
}

/// Table `sync_records` per the sync contract:
/// ┌ id ─────── INTEGER PRIMARY KEY AUTOINCREMENT ──────────────┐
/// │ user_id    TEXT, indexed  — device/user bucket             │
/// │ timestamp  INTEGER, indexed — client-provided cursor       │
/// │ blob_data  TEXT — base64 CRDT delta, stored VERBATIM       │
/// └────────────────────────────────────────────────────────────┘
/// The relay does not interpret any column beyond the two it must
/// filter on (user_id, timestamp). `blob_data` is a black box.
void _ensureSchema(Database db) {
  db
    ..execute('''
      CREATE TABLE IF NOT EXISTS sync_records (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        user_id TEXT NOT NULL,
        timestamp INTEGER NOT NULL,
        blob_data TEXT NOT NULL
      )
    ''')
    ..execute(
      'CREATE INDEX IF NOT EXISTS idx_sync_records_user_id '
      'ON sync_records (user_id)',
    )
    ..execute(
      'CREATE INDEX IF NOT EXISTS idx_sync_records_timestamp '
      'ON sync_records (timestamp)',
    );
}

/// Stores one opaque blob. The server does NOT look inside [blob]: no
/// base64 validation, no schema check, no decryption — a "blind post
/// office" only checks that the envelope has a stamp (timestamp).
void insertRecord(
  Database db, {
  required String userId,
  required int timestamp,
  required String blob,
}) {
  db.execute(
    'INSERT INTO sync_records (user_id, timestamp, blob_data) '
    'VALUES (?, ?, ?)',
    <Object?>[userId, timestamp, blob],
  );
}

/// All opaque blobs [userId] stored STRICTLY after [since], oldest first.
/// Blobs are returned byte-for-byte as they arrived — the relay cannot
/// and does not transform, merge or reorder their content.
List<Map<String, Object?>> recordsSince(
  Database db, {
  required String userId,
  required int since,
}) {
  final rows = db.select(
    'SELECT timestamp, blob_data FROM sync_records '
    'WHERE user_id = ? AND timestamp > ? '
    'ORDER BY timestamp ASC',
    <Object?>[userId, since],
  );
  return <Map<String, Object?>>[
    // Row implements Map<String, dynamic> — index by column name.
    for (final Row row in rows)
      <String, Object?>{
        'timestamp': row['timestamp'],
        'blob': row['blob_data'],
      },
  ];
}
