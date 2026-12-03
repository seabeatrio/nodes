// Background sync driver tests: the periodic tick actually ships deltas,
// the app-resume trigger fires an immediate round, an offline relay fails
// silently, and — since WAVE 6 — the registry covers EVERY entity type
// (notes + tasks + words docs) with the pull→push order per doc.
//
// The transport is an http.MockClient standing in for the blind relay;
// SQLite is hermetic (FFI + throwaway path) because CrdtManager persists
// its nodeId there — the same setup the other test files use.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:encrypt/encrypt.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite/sqflite.dart' show databaseFactory;
import 'package:task_app/crdt_manager.dart';
import 'package:task_app/database_factory.dart';
import 'package:task_app/sync_scheduler.dart';
import 'package:task_app/sync_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await installDatabaseFactory();
    final Directory dir =
        await Directory.systemTemp.createTemp('task_app_sched_test_db');
    await databaseFactory.setDatabasesPath(dir.path);
    addTearDown(() => dir.delete(recursive: true));
  });

  tearDown(() {
    // Kills the timer and clears cursors/callbacks between tests.
    SyncScheduler.instance.resetForTesting();
  });

  int posts = 0;

  /// Fake relay: counts POSTs, answers GET with an empty history.
  void installRelay() {
    posts = 0;
    SyncService.instance.clientForTesting = MockClient(
      (http.Request request) async {
        if (request.method == 'POST') posts++;
        return http.Response(
          request.method == 'POST' ? '{"status":"received"}' : '[]',
          200,
        );
      },
    );
  }

  /// Mints a note with pending ops (its delta must eventually ship).
  void seedNote(String noteId) {
    CrdtManager.instance.createNote(noteId, title: 'Sched');
    CrdtManager.instance.updateBlock(noteId, 'b1', <String, Object?>{
      'type': 'text',
      'content': 'pending',
      'position': 0,
    });
  }

  test('periodic tick ships deltas that appear between ticks', () async {
    installRelay();
    const String noteId = 'sched-test-periodic';
    seedNote(noteId);

    SyncScheduler.instance.start(
      interval: const Duration(milliseconds: 30),
      docIds: const <String>[noteId],
    );
    // The first PERIODIC tick drains the delta (the scheduler no longer
    // auto-ticks at start — screens pull on entry instead).
    await Future<void>.delayed(const Duration(milliseconds: 150));
    final int afterFirstTicks = posts;
    expect(afterFirstTicks, greaterThanOrEqualTo(1));

    // New pending ops are picked up by a LATER timer tick — that is what
    // makes the loop a loop.
    CrdtManager.instance.updateBlock(noteId, 'b2', <String, Object?>{
      'type': 'text',
      'content': 'second delta',
      'position': 1,
    });
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(posts, greaterThan(afterFirstTicks));
  });

  test('app resume triggers an immediate tick (no waiting for the timer)',
      () async {
    installRelay();
    const String noteId = 'sched-test-resume';
    seedNote(noteId);

    // Interval longer than the test — the TIMER cannot fire.
    SyncScheduler.instance.start(
      interval: const Duration(hours: 1),
      docIds: const <String>[noteId],
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(posts, 0, reason: 'no auto-tick at start; the timer is idle');

    CrdtManager.instance.updateBlock(noteId, 'b2', <String, Object?>{
      'type': 'text',
      'content': 'resumed delta',
      'position': 1,
    });
    // Simulate the OS handing the app back to the foreground.
    SyncScheduler.instance
        .didChangeAppLifecycleState(AppLifecycleState.resumed);
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(posts, greaterThanOrEqualTo(1));
  });

  test('offline relay: ticks fail silently and the scheduler stays alive',
      () async {
    SyncService.instance.clientForTesting = MockClient(
      (http.Request request) async =>
          throw http.ClientException('connection refused'),
    );
    const String noteId = 'sched-test-offline';
    seedNote(noteId);

    SyncScheduler.instance.start(
      interval: const Duration(milliseconds: 20),
      docIds: const <String>[noteId],
    );
    // Several ticks against a dead relay: no unhandled async error may
    // escape (reaching the end of this await chain IS the assertion).
    await Future<void>.delayed(const Duration(milliseconds: 120));

    // And a manual round still completes — swallowed, not rethrown.
    await SyncScheduler.instance.syncNow('after-offline');
  });

  test('tick order is pull-then-push, and cursors advance per doc',
      () async {
    const String noteId = 'sched-test-order';
    // Local pending ops, so the tick has something to PUSH after the pull
    // (a pull-only tick would legitimately skip POST — nothing to ship).
    seedNote(noteId);

    final List<String> methodOrder = <String>[];
    final int ts = DateTime.now().millisecondsSinceEpoch;
    SyncService.instance.clientForTesting = MockClient(
      (http.Request request) async {
        methodOrder.add(request.method);
        if (request.method == 'POST') {
          return http.Response('{"status":"received"}', 200);
        }
        // One foreign encrypted envelope for the note — round-tripped
        // through the documented wire format (same key as sync_service).
        final IV iv = IV.fromSecureRandom(12);
        final Encrypted encrypted = Encrypter(
          AES(Key.fromUtf8('nodes-demo-key-please-change-32b'),
              mode: AESMode.gcm),
        ).encryptBytes(
          Uint8List.fromList(utf8.encode(jsonEncode(<String, Object?>{
            'v': 1,
            'noteId': noteId,
            'ops': <Object?>[
              <String, Object?>{
                'id': 'remote-op-1',
                'nodeId': 'device-b',
                'ts': ts,
                'key': 'blocks.remote-b1',
                'value': '{"type":"text","content":"from b"}',
              },
            ],
          }))),
          iv: iv,
        );
        final Uint8List wire =
            Uint8List.fromList(<int>[...iv.bytes, ...encrypted.bytes]);
        return http.Response(
          jsonEncode(<Object?>[
            <String, Object?>{'timestamp': ts, 'blob': base64Encode(wire)},
          ]),
          200,
        );
      },
    );

    SyncScheduler.instance.start(
      interval: const Duration(hours: 1),
      docIds: const <String>[noteId],
    );
    await SyncScheduler.instance.syncNow('test');

    // Within one tick, PULL precedes PUSH.
    expect(methodOrder, <String>['GET', 'POST']);
    // The merged remote block is visible in the CRDT document...
    expect(
      CrdtManager.instance.blocks(noteId).map(
        (Map<String, Object?> b) => b['id'],
      ),
      contains('remote-b1'),
    );
    // ...and the cursor advanced to the envelope's timestamp.
    expect(SyncService.instance.syncCursor, ts);
  });

  test('default registry covers notes, tasks AND words docs (WAVE 6)',
      () async {
    final List<String> methods = <String>[];
    int localPosts = 0;
    SyncService.instance.clientForTesting = MockClient(
      (http.Request request) async {
        methods.add(request.method);
        if (request.method == 'POST') localPosts++;
        return http.Response(
          request.method == 'POST' ? '{"status":"received"}' : '[]',
          200,
        );
      },
    );

    // Pending deltas in ALL THREE docs. The registry's notes doc IS
    // kDemoNoteId, so seed THAT one — otherwise its push is legitimately
    // skipped (nothing pending) and the strict order below would fail.
    seedNote(kDemoNoteId);
    CrdtManager.instance.upsertTaskOp('registry-task-1', <String, Object?>{
      'title': 'ship the planner',
      'isCompleted': false,
      'createdAt': 1,
      'category': 'work',
      'priority': 2,
      'dueDate': 1700000000000,
      'tags': <String>['sync'],
    });
    CrdtManager.instance.upsertWordOp('registry-word-1', <String, Object?>{
      'word': 'converge',
      'transcription': '',
      'translation': 'сходиться',
      'example': '',
      'synonyms': <String>[],
      'antonyms': <String>[],
      'category': 'academic',
      'nextReview': 0,
      'intervalDays': 0,
      'createdAt': 1,
    });

    SyncScheduler.instance.start(interval: const Duration(hours: 1));
    await SyncScheduler.instance.syncNow('registry-test');

    // Three docs → three pull+push PAIRS, notes first (registry order).
    expect(methods,
        <String>['GET', 'POST', 'GET', 'POST', 'GET', 'POST']);
    expect(localPosts, 3);
  });

  test('tasks doc round-trips the CRDT contract: foreign merge, snapshot, '
      'tombstone', () async {
    const String docId = CrdtManager.tasksDocId;
    const String taskId = 'remote-task-1';
    final int ts = DateTime.now().millisecondsSinceEpoch + 60000;

    // Device B encrypts a tasks-doc delta with a whole-row op...
    final IV iv = IV.fromSecureRandom(12);
    final Encrypted encrypted = Encrypter(
      AES(Key.fromUtf8('nodes-demo-key-please-change-32b'),
          mode: AESMode.gcm),
    ).encryptBytes(
      Uint8List.fromList(utf8.encode(jsonEncode(<String, Object?>{
        'v': 1,
        'noteId': docId,
        'ops': <Object?>[
          <String, Object?>{
            'id': 'device-b-task-op-1',
            'nodeId': 'device-b',
            'ts': ts,
            'key': 'tasks.$taskId',
            'value': jsonEncode(<String, Object?>{
              'title': 'from device b',
              'isCompleted': false,
              'createdAt': ts,
              'category': 'personal',
              'priority': 3,
              'dueDate': ts,
              'tags': <String>['remote'],
            }),
          },
        ],
      }))),
      iv: iv,
    );
    final Uint8List wire =
        Uint8List.fromList(<int>[...iv.bytes, ...encrypted.bytes]);
    final String blob = base64Encode(wire);

    SyncService.instance.clientForTesting = MockClient(
      (http.Request request) async {
        if (request.method == 'GET') {
          return http.Response(
            jsonEncode(<Object?>[
              <String, Object?>{'timestamp': ts, 'blob': blob},
            ]),
            200,
          );
        }
        return http.Response('{"status":"received"}', 200);
      },
    );

    final bool changed =
        await SyncService.instance.pullUpdates('demo-user', docId, 0);
    expect(changed, isTrue);

    // The merged row is visible in the tasks snapshot with all fields.
    final Map<String, Object?> merged =
        CrdtManager.instance.tasksSnapshot().firstWhere(
            (Map<String, Object?> row) => row['id'] == taskId);
    expect(merged['title'], 'from device b');
    expect(merged['isCompleted'], isFalse);
    expect(merged['priority'], 3);
    expect(merged['dueDate'], ts);
    expect((merged['tags'] as List<Object?>), contains('remote'));
    expect(CrdtManager.instance.isTaskOpTombstoned(taskId), isFalse);

    // A tombstone op from device B deletes it — merge-confirmed.
    final IV iv2 = IV.fromSecureRandom(12);
    final Encrypted enc2 = Encrypter(
      AES(Key.fromUtf8('nodes-demo-key-please-change-32b'),
          mode: AESMode.gcm),
    ).encryptBytes(
      Uint8List.fromList(utf8.encode(jsonEncode(<String, Object?>{
        'v': 1,
        'noteId': docId,
        'ops': <Object?>[
          <String, Object?>{
            'id': 'device-b-task-op-2',
            'nodeId': 'device-b',
            'ts': ts + 1,
            'key': 'tasks.$taskId',
            'value': '{"deleted":true}',
          },
        ],
      }))),
      iv: iv2,
    );
    final Uint8List wire2 =
        Uint8List.fromList(<int>[...iv2.bytes, ...enc2.bytes]);
    SyncService.instance.clientForTesting = MockClient(
      (http.Request request) async => http.Response(
        jsonEncode(<Object?>[
          <String, Object?>{
            'timestamp': ts + 1,
            'blob': base64Encode(wire2),
          },
        ]),
        200,
      ),
    );
    await SyncService.instance.pullUpdates('demo-user', docId, 0);
    expect(CrdtManager.instance.isTaskOpTombstoned(taskId), isTrue);
    expect(
      CrdtManager.instance
          .tasksSnapshot()
          .where((Map<String, Object?> row) => row['id'] == taskId),
      isEmpty,
      reason: 'tombstoned rows leave the live view',
    );
  });
}
