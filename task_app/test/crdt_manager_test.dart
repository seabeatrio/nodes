// Behavioral contract tests for CrdtManager — the proven JSON-ops model:
// delta export ("N bytes after an edit, 0 bytes on the second export"),
// own-echo suppression, seen-op idempotency, LWW staleness guard, and
// tombstone deletes.
//
// The manager touches SQLite for the persistent nodeId, so the FFI driver
// plus a throwaway databases path are installed first — the same hermetic
// setup widget_test.dart uses. Each test uses its own note id because the
// manager is a process-wide singleton.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' show databaseFactory;
import 'package:task_app/crdt_manager.dart';
import 'package:task_app/database_factory.dart';

void main() {
  setUpAll(() async {
    await installDatabaseFactory();
    final Directory dir =
        await Directory.systemTemp.createTemp('task_app_crdt_test_db');
    await databaseFactory.setDatabasesPath(dir.path);
    addTearDown(() => dir.delete(recursive: true));
  });

  /// The nodeId load is async (SQLite row). Ops do not depend on it, but
  /// the echo-suppression assertions below compare against the loaded id,
  /// so give the one-time init a moment (it also self-heals to a session
  /// id if storage fails, so the wait always terminates).
  Future<void> waitForNodeId() async {
    for (var i = 0;
        i < 100 && CrdtManager.instance.nodeId.isEmpty;
        i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(CrdtManager.instance.nodeId, isNotEmpty);
  }

  test('export is a delta: N bytes after an edit, 0 bytes on the next click',
      () async {
    await waitForNodeId();
    const String noteId = 'crdt-test-delta';
    CrdtManager.instance.createNote(noteId, title: 'Delta');
    CrdtManager.instance.updateBlock(noteId, 'b1', <String, Object?>{
      'type': 'text',
      'content': 'hello',
      'position': 0,
    });

    final Uint8List first = CrdtManager.instance.exportUpdates(noteId);
    expect(first.length, greaterThan(0));

    // Replaying the same state (what NotesScreen does on every screen
    // entry) mints no new ops — writes that change nothing are skipped.
    CrdtManager.instance.updateBlock(noteId, 'b1', <String, Object?>{
      'type': 'text',
      'content': 'hello',
      'position': 0,
    });
    // The pending log was drained by the first export → 0 bytes.
    expect(CrdtManager.instance.exportUpdates(noteId).length, 0);
  });

  test('import skips own echo, merges foreign ops, replays are no-ops',
      () async {
    await waitForNodeId();
    const String noteId = 'crdt-test-merge';
    CrdtManager.instance.createNote(noteId, title: 'Merge');
    CrdtManager.instance.updateBlock(noteId, 'b1', <String, Object?>{
      'type': 'text',
      'content': 'local',
      'position': 0,
    });
    final Uint8List own = CrdtManager.instance.exportUpdates(noteId);
    expect(own.length, greaterThan(0));

    // Own echo: accepted as valid, changes nothing — twice (idempotent).
    expect(CrdtManager.instance.importUpdates(noteId, own), isTrue);
    expect(CrdtManager.instance.importUpdates(noteId, own), isTrue);
    expect(CrdtManager.instance.blocks(noteId).single['content'], 'local');

    // Foreign op (same key, newer timestamp) merges and shows up.
    final String foreign = jsonEncode(<String, Object?>{
      'v': 1,
      'noteId': noteId,
      'ops': <Object?>[
        <String, Object?>{
          'id': 'foreign-999-0',
          'nodeId': 'crdt-foreigndevice',
          'ts': DateTime.now().millisecondsSinceEpoch + 5000,
          'key': 'blocks.b1',
          'value': jsonEncode(<String, Object?>{
            'type': 'text',
            'content': 'remote',
          }),
        },
      ],
    });
    expect(
      CrdtManager.instance.importUpdates(noteId, utf8.encode(foreign)),
      isTrue,
    );
    expect(CrdtManager.instance.blocks(noteId).single['content'], 'remote');

    // Same blob again: op id already seen → no-op, still successful.
    expect(
      CrdtManager.instance.importUpdates(noteId, utf8.encode(foreign)),
      isTrue,
    );
    expect(CrdtManager.instance.blocks(noteId).single['content'], 'remote');
  });

  test('a stale foreign op cannot regress newer state (LWW)', () async {
    await waitForNodeId();
    const String noteId = 'crdt-test-lww';
    CrdtManager.instance.createNote(noteId, title: 'LWW');
    CrdtManager.instance.updateBlock(noteId, 'b1', <String, Object?>{
      'type': 'text',
      'content': 'newer',
      'position': 0,
    });
    final String stale = jsonEncode(<String, Object?>{
      'v': 1,
      'noteId': noteId,
      'ops': <Object?>[
        <String, Object?>{
          'id': 'foreign-111-0',
          'nodeId': 'crdt-foreigndevice',
          'ts': 1, // ancient — must lose the LWW race
          'key': 'blocks.b1',
          'value': jsonEncode(<String, Object?>{
            'type': 'text',
            'content': 'older',
          }),
        },
      ],
    });
    expect(
      CrdtManager.instance.importUpdates(noteId, utf8.encode(stale)),
      isTrue,
    );
    expect(CrdtManager.instance.blocks(noteId).single['content'], 'newer');
  });

  test('delete writes a tombstone; malformed blobs are rejected', () async {
    await waitForNodeId();
    const String noteId = 'crdt-test-tomb';
    CrdtManager.instance.createNote(noteId, title: 'Tomb');
    CrdtManager.instance.updateBlock(noteId, 'b1', <String, Object?>{
      'type': 'text',
      'content': 'x',
      'position': 0,
    });
    CrdtManager.instance.deleteBlock(noteId, 'b1');
    expect(CrdtManager.instance.blocks(noteId), isEmpty);

    // Not JSON → rejected.
    expect(
      CrdtManager.instance.importUpdates(noteId, utf8.encode('not json')),
      isFalse,
    );
    // Valid envelope addressed to another note → rejected (misroute).
    expect(
      CrdtManager.instance.importUpdates(
        'crdt-other-note',
        utf8.encode(jsonEncode(<String, Object?>{
          'v': 1,
          'noteId': noteId,
          'ops': <Object?>[],
        })),
      ),
      isFalse,
    );
    // Empty blob: nothing to merge, but not an error.
    expect(CrdtManager.instance.importUpdates(noteId, <int>[]), isTrue);
  });
}
