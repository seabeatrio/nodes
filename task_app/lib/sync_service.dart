/// E2EE transport for the "Blind Relay" server (agents.md §4.1 / §3.4).
///
/// ════════════════════════════════════════════════════════════════════
/// THE E2EE FLOW (why the server stays truly blind):
///
///   PUSH (this device → relay):
///     1. [CrdtManager.exportUpdates] produces the CRDT delta blob
///        (plain bytes, drained once — deltas are not resent).
///     2. AES-256-GCM encrypts those bytes with a FRESH random 12-byte
///        IV on every push. The wire payload is `IV ‖ ciphertext ‖ tag`.
///     3. The payload is base64-wrapped into the envelope
///        `{"timestamp": <ms>, "blob": "<base64>"}` and POSTed.
///        The relay stores the string VERBATIM — it has no key, so it
///        physically cannot read, index or merge what we sent.
///
///   PULL (relay → this device):
///     1. GET /sync/<userId>?since=<cursor> returns stored envelopes.
///     2. Each blob is base64-decoded, the leading IV is split off and
///        AES-256-GCM decrypts the rest (the GCM tag fails closed on a
///        foreign key or tampered bytes — the blob is skipped, not crashed).
///     3. The plain CRDT blob goes to [CrdtManager.importUpdates], which
///        merges it (own echoes and replays are skipped inside; the LWW
///        merge is idempotent).
///
/// Key facts: the same key must exist on every device of the user; the
/// server only ever sees base64 ciphertext plus a timestamp.
/// ════════════════════════════════════════════════════════════════════
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:encrypt/encrypt.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:http/http.dart' as http;

import 'crdt_manager.dart';

/// User bucket the sync demo (and the background scheduler) syncs against.
/// The relay scopes storage by this id only; devices of the same user
/// share one bucket.
const String kDemoUserId = 'demo-user';

/// The demo note the background scheduler syncs. Mirrors NotesScreen's
/// note id — one source of truth for the sync layer.
const String kDemoNoteId = 'demo-note';

/// AES-256 key material — exactly 32 bytes (UTF-8) for AES-256.
///
/// MVP DEMO ONLY: a shared fixed key so any two demo devices can decrypt
/// each other's blobs. In production, derive this from user password or
/// secure enclave (agents.md §3.4: Keychain / Keystore, per-user key).
final Key _kDemoKey = Key.fromUtf8('nodes-demo-key-please-change-32b');

/// One AES-256-GCM cipher reused for every blob. GCM is authenticated
/// encryption: the 16-byte tag appended to the ciphertext makes any
/// tampering (or a wrong key) fail loudly instead of yielding garbage.
final Encrypter _kEncrypter = Encrypter(AES(_kDemoKey, mode: AESMode.gcm));

/// GCM standard nonce length (96 bits). Fresh random IV per blob — reusing
/// an IV under the same key would break GCM's confidentiality guarantees.
const int _kIvLength = 12;

/// Blind Relay base URL (agents.md §4.1). `localhost` works for desktop
/// builds on the same machine as the server; an Android emulator must use
/// `http://10.0.2.2:8080` (the host loopback alias) instead.
const String _kBaseUrl = 'http://localhost:8080';

/// Auth header value — mirrors the server's MVP placeholder token
/// (`BLIND_RELAY_TOKEN` env var, default `dev-token`).
const String _kDevToken = 'dev-token';

/// A sync round-trip could not complete. [message] is user-facing — the
/// temporary demo buttons show it in a SnackBar verbatim.
class SyncException implements Exception {
  SyncException(this.message);

  final String message;

  @override
  String toString() => 'SyncException: $message';
}

/// Push/pull of encrypted CRDT blobs to/from the Blind Relay.
///
/// Transport + crypto only: this class never touches SQLite and holds no
/// note state. After a pull the CRDT document holds the merged result;
/// the calling screen decides how to refresh (see NotesScreen).
class SyncService {
  SyncService._();

  static final SyncService instance = SyncService._();

  /// Injectable so tests can swap in a mock transport.
  http.Client _client = http.Client();

  /// Swaps the HTTP transport (tests inject a [http.MockClient] here).
  @visibleForTesting
  set clientForTesting(http.Client value) => _client = value;

  // --- Results of the most recent operation (demo SnackBar payloads) ------

  /// Encrypted payload size actually sent by the last [pushUpdates]
  /// call — 0 when there was nothing to send.
  int get lastPushedBytes => _lastPushedBytes;
  int _lastPushedBytes = 0;

  /// Number of envelopes the last [pullUpdates] received from the relay.
  int get lastPulledCount => _lastPulledCount;
  int _lastPulledCount = 0;

  /// How many of those were accepted by [CrdtManager.importUpdates].
  int get lastMergedCount => _lastMergedCount;
  int _lastMergedCount = 0;

  /// How many were dropped (bad base64 / wrong key / tampered tag).
  int get lastSkippedCount => _lastSkippedCount;
  int _lastSkippedCount = 0;

  /// Cursor to pass as `lastSyncTimestamp` on the NEXT pull. Advanced to
  /// the newest timestamp of the last pull ONLY when every envelope was
  /// processed; if any was skipped it stays put, so undecryptable blobs
  /// are retried next time (imports are idempotent, so retries are safe).
  int get syncCursor => _syncCursor;
  int _syncCursor = 0;

  // --- PUSH -----------------------------------------------------------------

  /// Ships the note's pending CRDT delta to the relay, encrypted.
  ///
  /// No-op (and cheap) when there is nothing pending: the export drains
  /// the pending log, so the second push in a row sends nothing.
  ///
  /// Throws [SyncException] on network or server errors — the caller
  /// decides how to surface it (the demo buttons show a SnackBar).
  Future<void> pushUpdates(String userId, String noteId) async {
    _lastPushedBytes = 0;

    // 1. Collect what this device has not shipped yet (plain CRDT bytes).
    final Uint8List plainBlob =
        CrdtManager.instance.exportUpdates(noteId);
    if (plainBlob.isEmpty) {
      debugPrint('[SYNC] nothing to push for "$noteId"');
      return;
    }

    // 2. E2EE: only ciphertext ever leaves this device.
    final Uint8List wirePayload = _encryptBlob(plainBlob);
    _lastPushedBytes = wirePayload.length;

    // 3. Envelope + send. The relay validates the envelope shape only
    //    (int timestamp + non-empty blob string) and stores it verbatim.
    try {
      final http.Response response = await _client.post(
        Uri.parse('$_kBaseUrl/sync/$userId'),
        headers: const <String, String>{
          'Authorization': 'Bearer $_kDevToken',
          'Content-Type': 'application/json',
        },
        body: jsonEncode(<String, Object?>{
          'timestamp': DateTime.now().millisecondsSinceEpoch,
          'blob': base64Encode(wirePayload),
        }),
      );
      if (response.statusCode != 200) {
        throw SyncException('Server error ${response.statusCode}');
      }
      debugPrint('[SYNC] pushed ${wirePayload.length}B encrypted '
          '(plain ${plainBlob.length}B) → /sync/$userId');
    } on SyncException {
      rethrow;
    } on Object catch (_) {
      // Socket/DNS/timeout — http wraps these inconsistently across
      // platforms, so any non-Sync failure means "could not reach relay".
      throw SyncException('Server unreachable — is the blind relay running?');
    }
  }

  // --- PULL -----------------------------------------------------------------

  /// Fetches and merges everything newer than [lastSyncTimestamp].
  ///
  /// Returns `true` when at least one blob was accepted by the CRDT merge
  /// (the UI uses that to trigger a refresh). Empty server responses are
  /// a normal success (`false`, nothing new). Throws [SyncException] on
  /// network/server errors — callers must catch it, never crash.
  Future<bool> pullUpdates(
    String userId,
    String noteId,
    int lastSyncTimestamp,
  ) async {
    _lastPulledCount = 0;
    _lastMergedCount = 0;
    _lastSkippedCount = 0;
    _syncCursor = lastSyncTimestamp;

    // 1. Ask the relay for envelopes newer than our cursor (ASC order).
    final http.Response response;
    try {
      response = await _client.get(
        Uri.parse('$_kBaseUrl/sync/$userId?since=$lastSyncTimestamp'),
        headers: const <String, String>{
          'Authorization': 'Bearer $_kDevToken',
        },
      );
    } on Object catch (_) {
      throw SyncException('Server unreachable — is the blind relay running?');
    }
    if (response.statusCode != 200) {
      throw SyncException('Server error ${response.statusCode}');
    }

    // 2. The relay answers `[{timestamp, blob}, ...]` — validate the
    //    envelope shape here (it never validated content for us).
    final Object? decoded;
    try {
      decoded = jsonDecode(response.body);
    } on FormatException catch (_) {
      throw SyncException('Server sent malformed JSON');
    }
    if (decoded is! List) {
      throw SyncException('Unexpected server response shape');
    }

    // 3. Decrypt + merge each blob. One bad blob must not lose the batch:
    //    it is skipped and counted, the rest still merge.
    bool anyChanged = false;
    bool anySkipped = false;
    int newestProcessed = lastSyncTimestamp;
    for (final Object? item in decoded) {
      final Object? ts = item is Map ? item['timestamp'] : null;
      final Object? blob64 = item is Map ? item['blob'] : null;
      if (ts is! int || blob64 is! String || blob64.isEmpty) {
        anySkipped = true;
        continue;
      }
      _lastPulledCount++;

      final List<int>? plainBlob = _tryDecryptBase64(blob64);
      if (plainBlob == null) {
        // Wrong key (another user's data in this bucket), tampered or
        // truncated payload: GCM failed closed. Skip — do not crash.
        _lastSkippedCount++;
        anySkipped = true;
        debugPrint('[SYNC] skipped an undecryptable blob (ts=$ts)');
        continue;
      }

      // CRDT merge — idempotent inside: our own echoed ops and replays
      // are dropped there, so a lone-device pull is a clean no-op.
      final bool merged =
          CrdtManager.instance.importUpdates(noteId, plainBlob);
      if (merged) {
        _lastMergedCount++;
        anyChanged = true;
      }
      if (ts > newestProcessed) newestProcessed = ts;
    }

    // 4. Advance the cursor only past fully-processed data (see getter).
    if (!anySkipped) _syncCursor = newestProcessed;
    debugPrint('[SYNC] pulled ${decoded.length} envelope(s) from /sync/$userId '
        '(merged $_lastMergedCount, skipped $_lastSkippedCount, '
        'cursor → $_syncCursor)');
    return anyChanged;
  }

  // --- Crypto helpers (the only place key material is used) -----------------

  /// AES-256-GCM over [plain], wire format `IV ‖ ciphertext ‖ tag`.
  Uint8List _encryptBlob(Uint8List plain) {
    final IV iv = IV.fromSecureRandom(_kIvLength); // fresh nonce per blob
    final Encrypted encrypted = _kEncrypter.encryptBytes(plain, iv: iv);
    return Uint8List.fromList(<int>[...iv.bytes, ...encrypted.bytes]);
  }

  /// Inverse of [_encryptBlob]; throws on any malformed/tampered input.
  Uint8List _decryptBlob(Uint8List payload) {
    if (payload.length <= _kIvLength) {
      throw const FormatException('payload shorter than the IV');
    }
    final IV iv = IV(payload.sublist(0, _kIvLength));
    final Encrypted encrypted = Encrypted(payload.sublist(_kIvLength));
    return Uint8List.fromList(_kEncrypter.decryptBytes(encrypted, iv: iv));
  }

  /// Decrypts a base64 payload, or returns null when it cannot be trusted
  /// (bad base64, wrong key, tampered tag) — GCM fails closed either way.
  List<int>? _tryDecryptBase64(String blob64) {
    try {
      return _decryptBlob(base64Decode(blob64));
    } on Object catch (_) {
      return null;
    }
  }
}
