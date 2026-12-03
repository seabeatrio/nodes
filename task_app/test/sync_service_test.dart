// Behavioral contract tests for SyncService — the E2EE blind-relay
// transport: encrypted push envelope shape, empty-delta no-op, pull merge
// + cursor advance, graceful handling of undecryptable blobs, and the
// full App → Server → App loop over a fake HTTP transport.
//
// The service never talks to the network directly in these tests: an
// http.MockClient stands in for the relay, which also lets us assert the
// exact bytes that would leave the device. SQLite is hermetic (FFI +
// throwaway path) because CrdtManager persists its nodeId there — the
// same setup the other test files use.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:encrypt/encrypt.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite/sqflite.dart' show databaseFactory;
import 'package:task_app/crdt_manager.dart';
import 'package:task_app/database_factory.dart';
import 'package:task_app/sync_service.dart';

/// Same demo key as sync_service.dart (deliberately duplicated here so a
/// test failure means the documented wire format drifted, not a refactor).
const String _kTestKeyString = 'nodes-demo-key-please-change-32b';

/// Rebuilds the documented wire format `IV ‖ ciphertext ‖ tag` — the exact
/// contract the service encrypts with and must be able to decrypt.
Uint8List encryptForTest(Uint8List plain) {
  final IV iv = IV.fromSecureRandom(12);
  final Encrypter encrypter =
      Encrypter(AES(Key.fromUtf8(_kTestKeyString), mode: AESMode.gcm));
  final Encrypted encrypted = encrypter.encryptBytes(plain, iv: iv);
  return Uint8List.fromList(<int>[...iv.bytes, ...encrypted.bytes]);
}

/// Wraps a plain CRDT envelope into the base64 blob the relay stores.
String base64EncryptedForTest(Map<String, Object?> envelope) {
  return base64Encode(encryptForTest(
    Uint8List.fromList(utf8.encode(jsonEncode(envelope))),
  ));
}

void main() {
  setUpAll(() async {
    await installDatabaseFactory();
    final Directory dir =
        await Directory.systemTemp.createTemp('task_app_sync_test_db');
    await databaseFactory.setDatabasesPath(dir.path);
    addTearDown(() => dir.delete(recursive: true));
  });

  // The nodeId load is async (SQLite row); give the one-time init a moment.
  Future<void> waitForNodeId() async {
    for (var i = 0;
        i < 100 && CrdtManager.instance.nodeId.isEmpty;
        i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(CrdtManager.instance.nodeId, isNotEmpty);
  }

  test('push sends an encrypted envelope; decrypting it yields the CRDT '
      'delta', () async {
    await waitForNodeId();
    const String noteId = 'sync-test-push';
    CrdtManager.instance.createNote(noteId, title: 'Push');
    CrdtManager.instance.updateBlock(noteId, 'b1', <String, Object?>{
      'type': 'text',
      'content': 'secret hello',
      'position': 0,
    });

    http.Request? captured;
    SyncService.instance.clientForTesting = MockClient(
      (http.Request request) async {
        captured = request;
        return http.Response('{"status":"received"}', 200);
      },
    );

    await SyncService.instance.pushUpdates('demo-user', noteId);

    // Envelope contract: URL, auth, JSON content type, int timestamp,
    // non-empty base64 blob — exactly what the relay endpoint validates.
    expect(captured, isNotNull);
    expect(captured!.method, 'POST');
    expect(captured!.url.toString(), 'http://localhost:8080/sync/demo-user');
    expect(captured!.headers['Authorization'], 'Bearer dev-token');
    expect(captured!.headers['Content-Type'], 'application/json');

    final Map<String, Object?> body =
        Map<String, Object?>.from(jsonDecode(captured!.body) as Map);
    expect(body['timestamp'], isA<int>());
    expect(body['blob'], isA<String>());
    expect((body['blob'] as String).isNotEmpty, isTrue);
    // The reported size is the wire payload (IV ‖ ciphertext ‖ tag),
    // i.e. exactly the byte length inside the base64 blob.
    expect(SyncService.instance.lastPushedBytes,
        base64Decode(body['blob'] as String).length);

    // E2EE proof: only ciphertext went over the wire, but the same key
    // decrypts it straight back into the CRDT envelope with our data.
    final String wireText = captured!.body;
    expect(wireText.contains('secret hello'), isFalse,
        reason: 'plaintext must never appear in the request body');

    final Uint8List wire = base64Decode(body['blob'] as String);
    final IV iv = IV(wire.sublist(0, 12));
    final Encrypted encrypted = Encrypted(wire.sublist(12));
    final List<int> plain = Encrypter(
      AES(Key.fromUtf8(_kTestKeyString), mode: AESMode.gcm),
    ).decryptBytes(encrypted, iv: iv);
    final Map<String, Object?> envelope =
        Map<String, Object?>.from(jsonDecode(utf8.decode(plain)) as Map);
    expect(envelope['v'], 1);
    expect(envelope['noteId'], noteId);
    final List<Object?> ops = envelope['ops'] as List<Object?>;
    // createNote runs first, so the block op is in there — just not first.
    expect(jsonEncode(ops), contains('secret hello'));

    // The delta drained: a second push must not hit the network at all.
    var calls = 0;
    SyncService.instance.clientForTesting = MockClient(
      (http.Request request) async {
        calls++;
        return http.Response('{}', 200);
      },
    );
    await SyncService.instance.pushUpdates('demo-user', noteId);
    expect(calls, 0, reason: 'nothing pending — no request expected');
    expect(SyncService.instance.lastPushedBytes, 0);
  });

  test('push when the server is unreachable throws a friendly '
      'SyncException', () async {
    await waitForNodeId();
    const String noteId = 'sync-test-unreachable';
    CrdtManager.instance.createNote(noteId, title: 'Offline');
    CrdtManager.instance.updateBlock(noteId, 'b1', <String, Object?>{
      'type': 'text',
      'content': 'will not ship',
      'position': 0,
    });

    SyncService.instance.clientForTesting = MockClient(
      (http.Request request) async =>
          throw http.ClientException('connection refused'),
    );

    await expectLater(
      SyncService.instance.pushUpdates('demo-user', noteId),
      throwsA(isA<SyncException>()
          .having((SyncException e) => e.message, 'message',
              contains('Server unreachable'))),
    );
  });

  test('pull decrypts and merges a foreign blob, advances the cursor, and '
      'reports nothing new afterwards', () async {
    await waitForNodeId();
    const String noteId = 'sync-test-pull';
    CrdtManager.instance.createNote(noteId, title: 'Pull');

    final int ts = DateTime.now().millisecondsSinceEpoch + 60000;
    final String blob = base64EncryptedForTest(<String, Object?>{
      'v': 1,
      'noteId': noteId,
      'ops': <Object?>[
        <String, Object?>{
          'id': 'device-b-op-1',
          'nodeId': 'device-b', // a DIFFERENT replica — not our echo
          'ts': ts,
          'key': 'blocks.remote-b1',
          'value': jsonEncode(<String, Object?>{
            'type': 'text',
            'content': 'from device b',
          }),
        },
      ],
    });

    var calls = 0;
    SyncService.instance.clientForTesting = MockClient(
      (http.Request request) async {
        calls++;
        expect(request.method, 'GET');
        expect(request.url.path, '/sync/demo-user');
        expect(request.headers['Authorization'], 'Bearer dev-token');
        // Faithful "since" filter — the second pull must get an empty
        // history, exactly like the real relay endpoint.
        final int since =
            int.tryParse(request.url.queryParameters['since'] ?? '0') ?? 0;
        return http.Response(
          jsonEncode(<Object?>[
            if (ts > since)
              <String, Object?>{'timestamp': ts, 'blob': blob},
          ]),
          200,
        );
      },
    );

    final bool changed = await SyncService.instance
        .pullUpdates('demo-user', noteId, 0);
    expect(calls, 1);
    expect(changed, isTrue);
    expect(SyncService.instance.lastPulledCount, 1);
    expect(SyncService.instance.lastMergedCount, 1);
    expect(SyncService.instance.lastSkippedCount, 0);
    expect(SyncService.instance.syncCursor, ts);
    expect(
      CrdtManager.instance.blocks(noteId).map(
        (Map<String, Object?> b) => b['id'],
      ),
      contains('remote-b1'),
    );
    expect(
      CrdtManager.instance.blocks(noteId).firstWhere(
        (Map<String, Object?> b) => b['id'] == 'remote-b1',
      )['content'],
      'from device b',
    );

    // A second pull with the advanced cursor fetches an empty history.
    final bool changedAgain = await SyncService.instance
        .pullUpdates('demo-user', noteId, SyncService.instance.syncCursor);
    expect(changedAgain, isFalse);
    expect(SyncService.instance.lastPulledCount, 0);
  });

  test('pull skips undecryptable blobs without crashing and keeps the '
      'cursor for a retry', () async {
    await waitForNodeId();
    const String noteId = 'sync-test-garbage';
    CrdtManager.instance.createNote(noteId, title: 'Garbage');

    SyncService.instance.clientForTesting = MockClient(
      (http.Request request) async => http.Response(
        jsonEncode(<Object?>[
          // Not base64 at all.
          <String, Object?>{'timestamp': 10, 'blob': '!!!not-base64!!!'},
          // Valid base64 of garbage (too short to contain an IV).
          <String, Object?>{'timestamp': 20, 'blob': base64Encode(<int>[1, 2, 3])},
          // Real AES-GCM bytes with one flipped bit → auth tag fails
          // closed (deterministic corruption, not a string hack).
          <String, Object?>{
            'timestamp': 30,
            'blob': base64Encode(() {
              final Uint8List good = encryptForTest(
                utf8.encode('{"v":1,"noteId":"$noteId","ops":[]}'),
              );
              final Uint8List corrupted = Uint8List.fromList(good);
              corrupted[corrupted.length - 1] ^= 0x01;
              return corrupted;
            }()),
          },
        ]),
        200,
      ),
    );

    final bool changed = await SyncService.instance
        .pullUpdates('demo-user', noteId, 0);
    expect(changed, isFalse, reason: 'nothing merged — garbage only');
    expect(SyncService.instance.lastPulledCount, 3);
    expect(SyncService.instance.lastSkippedCount, 3);
    // Cursor did NOT advance past unprocessed data — the blobs are
    // retried on the next pull instead of being silently lost.
    expect(SyncService.instance.syncCursor, 0);
  });

  test('full loop App → Server → App over a fake relay', () async {
    await waitForNodeId();
    const String noteId = 'sync-test-loop';
    CrdtManager.instance.createNote(noteId, title: 'Loop');
    CrdtManager.instance.updateBlock(noteId, 'b1', <String, Object?>{
      'type': 'text',
      'content': 'round trip',
      'position': 0,
    });

    // The fake relay: stores envelopes per user, serves them by cursor —
    // exactly the blind contract of the Dart Frog server.
    final Map<String, List<Map<String, Object?>>> storage =
        <String, List<Map<String, Object?>>>{};
    SyncService.instance.clientForTesting = MockClient(
      (http.Request request) async {
        final Uri url = request.url;
        final String user = url.pathSegments.last;
        if (request.method == 'POST') {
          final Map<String, Object?> body =
              Map<String, Object?>.from(jsonDecode(request.body) as Map);
          (storage[user] ??= <Map<String, Object?>>[]).add(body);
          return http.Response('{"status":"received"}', 200);
        }
        final int since =
            int.tryParse(url.queryParameters['since'] ?? '0') ?? 0;
        final List<Map<String, Object?>> mine = storage[user] ?? const [];
        return http.Response(
          jsonEncode(<Object?>[
            for (final Map<String, Object?> r in mine)
              if ((r['timestamp'] as int) > since) r,
          ]),
          200,
        );
      },
    );

    await SyncService.instance.pushUpdates('demo-user', noteId);
    expect(SyncService.instance.lastPushedBytes, greaterThan(0));
    expect(storage['demo-user'], hasLength(1));

    // The stored blob must be unreadable without the key.
    final String stored = storage['demo-user']!.first['blob'] as String;
    expect(utf8.decode(base64Decode(stored), allowMalformed: true),
        isNot(contains('round trip')));

    // Pull it back: decrypt → import → idempotent no-op (our own echo).
    final bool changed = await SyncService.instance
        .pullUpdates('demo-user', noteId, 0);
    expect(changed, isTrue, reason: 'import succeeded (echo-suppressed)');
    expect(SyncService.instance.lastSkippedCount, 0);
    // State did not duplicate: exactly one block, unchanged content.
    final List<Map<String, Object?>> blocks =
        CrdtManager.instance.blocks(noteId);
    expect(blocks, hasLength(1));
    expect(blocks.first['content'], 'round trip');
    expect(SyncService.instance.syncCursor,
        storage['demo-user']!.first['timestamp']);
  });
}
