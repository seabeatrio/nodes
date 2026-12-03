import 'dart:io';

import 'package:blind_server/db.dart';
import 'package:test/test.dart';

/// Storage-layer tests for the blind relay. The server treats blobs as
/// opaque strings, so the tests use obviously-non-CRDT strings ("AAA",
/// "BBB") — proving the relay stores and returns content it does not
/// need to understand. Each test opens a throwaway SQLite file instead
/// of the real sync_data.db.
void main() {
  late Directory tempDir;
  late String dbPath;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('blind_server_db_test');
    dbPath = '${tempDir.path}/test.db';
  });

  tearDown(() => tempDir.delete(recursive: true));

  test('roundtrip: blobs come back byte-for-byte, ordered ASC, filtered '
      'by user and strict-since cursor', () {
    final db = openDatabase(dbPath);

    insertRecord(db, userId: 'alice', timestamp: 300, blob: 'LATER-BLOB');
    insertRecord(db, userId: 'alice', timestamp: 100, blob: 'AAA-OPAQUE');
    insertRecord(db, userId: 'alice', timestamp: 200, blob: 'BBB-OPAQUE');
    insertRecord(db, userId: 'bob', timestamp: 200, blob: 'BOB-ONLY');

    // Everything for alice, oldest first regardless of insert order.
    expect(recordsSince(db, userId: 'alice', since: 0), <Object?>[
      <String, Object?>{'timestamp': 100, 'blob': 'AAA-OPAQUE'},
      <String, Object?>{'timestamp': 200, 'blob': 'BBB-OPAQUE'},
      <String, Object?>{'timestamp': 300, 'blob': 'LATER-BLOB'},
    ]);

    // STRICTLY newer than the cursor (the boundary value is excluded).
    expect(recordsSince(db, userId: 'alice', since: 200), <Object?>[
      <String, Object?>{'timestamp': 300, 'blob': 'LATER-BLOB'},
    ]);

    // Per-user isolation: bob's blobs never leak into alice's feed.
    expect(
      recordsSince(db, userId: 'bob', since: 0).single,
      <String, Object?>{'timestamp': 200, 'blob': 'BOB-ONLY'},
    );

    // Unknown user → empty list, not an error.
    expect(recordsSince(db, userId: 'ghost', since: 0), isEmpty);
  });

  test('schema is idempotent: reopening the same file does not reset data',
      () {
    openDatabase(dbPath);
    insertRecord(openDatabase(dbPath), userId: 'u1', timestamp: 1, blob: 'X');

    // A server restart re-runs CREATE TABLE/INDEX IF NOT EXISTS — data
    // must survive.
    expect(
      recordsSince(openDatabase(dbPath), userId: 'u1', since: 0),
      hasLength(1),
    );
  });

  test('the relay is blind: arbitrary non-CRDT strings round-trip untouched',
      () {
    final db = openDatabase(dbPath);
    const weird = '{"not":"even a blob"} !!! ???';
    insertRecord(db, userId: 'u1', timestamp: 42, blob: weird);
    expect(recordsSince(db, userId: 'u1', since: 0).single['blob'], weird);
  });
}
