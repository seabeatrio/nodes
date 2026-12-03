import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:sqflite/sqflite.dart';

import 'database_helper.dart';

/// CRDT layer for sync-ready notes (agents.md §3.2 / §4.1).
///
/// WHY A LAYER, NOT A REPLACEMENT: SQLite stays the queryable local source
/// of truth for the UI (fast queries, full-text search later); the CRDT
/// document mirrors the same note so two devices can converge WITHOUT a
/// central authority. The future "blind relay" (agents.md 4.1) only stores
/// and forwards opaque [exportUpdates] blobs — it never reads them.
///
/// WHY HAND-ROLLED JSON OPS (owner-approved fallback, 24.11.2026): the
/// dart_crdt 0.4.0 public sync surface (`encodeStateAsUpdate` /
/// `applyUpdate`, verified in the installed package source) exchanges the
/// FULL binary document state. It cannot express this contract:
///   - export must be "ops since last export" (a delta that is 0 bytes on
///     the second click — the proven "0 bytes on second export" test),
///   - import must skip the device's own echoed ops (nodeId) and skip
///     already-seen ops (idempotency),
///   - attrs must be plain values like 'blocks.<blockId>' = jsonEncode(content).
/// So the op log lives here, dependency-free and guaranteed to compile.
/// When official Loro Dart bindings ship, ONLY this file changes — the
/// screens talk exclusively to this API:
///   createNote / updateBlock / deleteBlock / exportUpdates / importUpdates
///
/// DOCUMENT MODEL — one in-memory document per note:
///   attr 'meta.title'      → String
///   attr 'blocks.<blockId>' → JSON string:
///       '{"type":"text","content":"..."}'
///       deleted blocks are written as '{"deleted":true}' — a TOMBSTONE:
///       deletes must be mergeable ops too, so replicas converge on
///       "this block is gone" instead of resurrecting it on merge.
///   attr 'order.<blockId>' → int position
///
/// Last-writer-wins per attr key, ordered by the (timestamp, nodeId, opId)
/// tuple — so re-applying an old op can never regress state, and two
/// devices writing in the same millisecond still converge deterministically.
///
/// Operations are synchronous in-memory mutations; call sites fire them
/// from async flows already, so nothing blocks the UI. The document itself
/// is rebuilt from SQLite on every screen entry (SQLite stays the source
/// of truth), and identical replays are deduplicated (see [_writeAttr]),
/// so merely navigating never produces new export bytes.
class CrdtManager {
  CrdtManager._() {
    // Persistent device identity: kicks off the async load-or-create on
    // first access (see _initNodeId). Ops created before the async load
    // lands are restamped to the persisted id by [_adoptNodeId], so the
    // nodeId is stable across restarts even though the load is async.
    unawaited(_initNodeId());
  }

  static final CrdtManager instance = CrdtManager._();

  /// One document per NOTE (not per app) — matches the task brief and
  /// keeps merge scopes small: a note merges independently of the others.
  final Map<String, _NoteDoc> _docs = <String, _NoteDoc>{};

  /// This device's identity inside op metadata. Generated once, persisted
  /// in the `crdt_meta` SQLite table on first launch, loaded on every
  /// launch after that. Import uses it to skip our own echoed ops.
  String _nodeId = '';

  /// Guards [_initNodeId] against double-starts.
  bool _nodeIdInitStarted = false;

  /// Monotonic counter making op ids unique within a millisecond.
  int _opSequence = 0;

  /// The persisted identity once loaded ('' until then). Exposed for the
  /// demo verification ("restart twice → same nodeId") and for the future
  /// sync layer's logs.
  String get nodeId => _nodeId;

  /// Origin id used when creating an op right now. Falls back to a
  /// session-local id if an op runs before the async load resolves —
  /// [_adoptNodeId] then restamps those ops to the persisted id.
  String get _originNodeId {
    if (_nodeId.isEmpty) _nodeId = _generateNodeId();
    return _nodeId;
  }

  // --- Persistent nodeId ----------------------------------------------------

  static const String _kMetaTable = 'crdt_meta';
  static const String _kNodeIdKey = 'node_id';

  /// Loads this device's nodeId from SQLite, creating and persisting a
  /// fresh random one on first launch. Runs once, from the constructor.
  ///
  /// Uses a tiny key-value side table created with IF NOT EXISTS, so the
  /// CRDT layer never has to bump DatabaseHelper's schema version for a
  /// single row. shared_preferences would work too, but it is not a
  /// project dependency; SQLite already is (and the task allows a row).
  Future<void> _initNodeId() async {
    if (_nodeIdInitStarted) return;
    _nodeIdInitStarted = true;
    try {
      final Database db = await DatabaseHelper.instance.database;
      await db.execute(
        'CREATE TABLE IF NOT EXISTS $_kMetaTable '
        '(key TEXT PRIMARY KEY, value TEXT NOT NULL)',
      );
      final List<Map<String, Object?>> rows = await db.query(
        _kMetaTable,
        where: 'key = ?',
        whereArgs: <Object?>[_kNodeIdKey],
        limit: 1,
      );
      final Object? stored = rows.isEmpty ? null : rows.first['value'];
      if (stored is String && stored.isNotEmpty) {
        _adoptNodeId(stored);
        debugPrint('[CRDT] nodeId loaded: $_nodeId');
      } else {
        // First launch ever: keep a provisional id if one was already
        // used, otherwise generate now — then persist it.
        if (_nodeId.isEmpty) _nodeId = _generateNodeId();
        await db.insert(
          _kMetaTable,
          <String, Object?>{'key': _kNodeIdKey, 'value': _nodeId},
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
        debugPrint('[CRDT] nodeId created: $_nodeId');
      }
    } catch (_) {
      // Storage unavailable (e.g. a test's temp database vanishing
      // mid-flight): fall back to a session id and move on. SQLite stays
      // the source of truth for user data, so nothing user-visible breaks;
      // the next launch retries persistence.
      if (_nodeId.isEmpty) _nodeId = _generateNodeId();
      debugPrint('[CRDT] nodeId (session fallback): $_nodeId');
    }
  }

  /// Adopts the persisted id, restamping any ops that were created before
  /// the async load finished. Safe because those ops have not left this
  /// device yet — their origin must be the canonical device id.
  void _adoptNodeId(String stored) {
    if (_nodeId == stored) return;
    final String provisional = _nodeId;
    _nodeId = stored;
    if (provisional.isEmpty) return;
    for (final _NoteDoc doc in _docs.values) {
      for (var i = 0; i < doc.pending.length; i++) {
        final _PendingOp op = doc.pending[i];
        if (op.nodeId == provisional) {
          doc.pending[i] = _PendingOp(
            id: op.id,
            nodeId: stored,
            ts: op.ts,
            key: op.key,
            value: op.value,
          );
        }
      }
      for (final MapEntry<String, _AttrValue> entry in doc.attrs.entries) {
        final _AttrValue attr = entry.value;
        if (attr.nodeId == provisional) {
          doc.attrs[entry.key] = _AttrValue(
            value: attr.value,
            ts: attr.ts,
            nodeId: stored,
            opId: attr.opId,
          );
        }
      }
    }
  }

  /// Random, collision-safe device id: `crdt-<base36 time>-<8 hex chars>`.
  String _generateNodeId() {
    final Random random = Random.secure();
    final String timePart =
        DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    final String randomPart = List<String>.generate(
      8,
      (_) => random.nextInt(16).toRadixString(16),
    ).join();
    return 'crdt-$timePart-$randomPart';
  }

  // --- Document access ------------------------------------------------------

  /// Returns (creating if needed) the CRDT document for [noteId].
  _NoteDoc _docFor(String noteId) {
    return _docs.putIfAbsent(noteId, _NoteDoc.new);
  }

  /// Writes one attribute as a new op — unless the value is unchanged.
  ///
  /// The dedup matters: NotesScreen replays the whole loaded state into
  /// the document on EVERY screen entry (idempotent mirror). Without the
  /// check, each replay would mint fresh ops and the second "Export CRDT"
  /// click would never show 0 bytes. With it, replays are true no-ops.
  void _writeAttr(String noteId, String key, Object? value) {
    final _NoteDoc doc = _docFor(noteId);
    final _AttrValue? current = doc.attrs[key];
    if (current != null && current.value == value) return;

    final String origin = _originNodeId;
    final int ts = DateTime.now().millisecondsSinceEpoch;
    final String opId = '$origin-$ts-${_opSequence++}';
    doc.attrs[key] = _AttrValue(
      value: value,
      ts: ts,
      nodeId: origin,
      opId: opId,
    );
    doc.pending.add(_PendingOp(
      id: opId,
      nodeId: origin,
      ts: ts,
      key: key,
      value: value,
    ));
    // Our own ops are "seen" from birth: if one echoes back through the
    // relay, the seen-set skips it even before the nodeId check does.
    doc.seenOpIds.add(opId);
  }

  // --- Public API (the contract the screens and sync layer code against) ---

  /// Creates a new empty CRDT document for a note (idempotent: re-calling
  /// with the same title writes nothing new).
  void createNote(String noteId, {String title = ''}) {
    _writeAttr(noteId, 'meta.title', title);
  }

  /// CRDT update for one block: type, content and (optionally) position.
  /// The block payload goes into 'blocks.<blockId>' as a JSON string;
  /// concurrent edits from two devices converge to the latest write per
  /// key, and applying an update twice is a no-op (seen-op idempotency).
  void updateBlock(
    String noteId,
    String blockId,
    Map<String, Object?> content,
  ) {
    _writeAttr(
      noteId,
      'blocks.$blockId',
      jsonEncode(<String, Object?>{
        'type': content['type'],
        'content': content['content'],
      }),
    );
    final Object? position = content['position'];
    if (position is int) {
      _writeAttr(noteId, 'order.$blockId', position);
    }
  }

  /// CRDT delete: a tombstone, not a hard removal — remote replicas merge
  /// to the same "deleted" state regardless of delivery order.
  void deleteBlock(String noteId, String blockId) {
    _writeAttr(noteId, 'blocks.$blockId', '{"deleted":true}');
  }

  /// Live blocks of a note, decoded from the document and ordered by
  /// position (tombstones excluded). Read-only view for the future sync
  /// layer / tests; the UI keeps reading SQLite directly.
  List<Map<String, Object?>> blocks(String noteId) {
    final _NoteDoc? doc = _docs[noteId];
    if (doc == null) return const <Map<String, Object?>>[];

    const int noPosition = 1 << 30;
    final List<Map<String, Object?>> result = <Map<String, Object?>>[];
    doc.attrs.forEach((String key, _AttrValue attr) {
      if (!key.startsWith('blocks.')) return;
      final String blockId = key.substring('blocks.'.length);
      final Object? decoded = attr.value is String
          ? _tryJsonDecode(attr.value as String)
          : null;
      if (decoded is! Map) return;
      final Map<String, Object?> block = Map<String, Object?>.from(decoded);
      if (block['deleted'] == true) return; // tombstone
      final Object? order = doc.attrs['order.$blockId']?.value;
      result.add(<String, Object?>{
        'id': blockId,
        'type': block['type'],
        'content': block['content'],
        'position': order is int ? order : noPosition,
      });
    });
    result.sort((Map<String, Object?> a, Map<String, Object?> b) {
      final int byPosition =
          (a['position'] as int).compareTo(b['position'] as int);
      if (byPosition != 0) return byPosition;
      return (a['id'] as String).compareTo(b['id'] as String);
    });
    return result;
  }

  /// Current 'meta.title' of the document, or null when the document has
  /// none yet. Lets the screen ADOPT a title changed by a remote merge
  /// (the LWW race inside the doc already picked the winner).
  String? noteTitle(String noteId) {
    final _NoteDoc? doc = _docs[noteId];
    final Object? value = doc?.attrs['meta.title']?.value;
    return value is String ? value : null;
  }

  /// True when the document currently holds a tombstone for [blockId] —
  /// a merge decided this block is deleted, even though SQLite may still
  /// carry the row. Two consumers:
  ///   - the screen's mirror (SQLite → doc) must NOT resurrect the block;
  ///   - reconciliation deletes the stale SQLite row.
  bool isBlockTombstoned(String noteId, String blockId) {
    final _NoteDoc? doc = _docs[noteId];
    if (doc == null) return false;
    final _AttrValue? attr = doc.attrs['blocks.$blockId'];
    return attr != null && attr.value == '{"deleted":true}';
  }

  // --- Entity-type documents (WAVE 6, agents.md §4.1/§4.3) -------------------
  //
  // The CRDT core is a GENERIC per-document op log — `createNote` /
  // `updateBlock` are note-shaped helpers on top of `_writeAttr(docId,
  // key, value)`. Tasks and words reuse the SAME machinery under their own
  // doc ids (per-entity documents, not one app-wide document): merge scopes
  // stay small (§4.1 "маленькие пакеты"), modules stay independent (§4.3),
  // and the proven contract (delta export, echo suppression, tombstones,
  // LWW) applies unchanged — zero core edits, only new helpers.

  /// Doc id of the whole task list (one merge scope for all tasks).
  static const String tasksDocId = 'tasks';

  /// Doc id of the whole dictionary deck.
  static const String wordsDocId = 'words';

  /// Mirrors one task row as a full-payload op (LWW per key: the newest
  /// write of 'tasks.<id>' carries the whole row — create/toggle/move/tags
  /// all ship the same shape, so any two devices converge on the row).
  void upsertTaskOp(String taskId, Map<String, Object?> payload) =>
      _writeAttr(tasksDocId, 'tasks.$taskId', jsonEncode(payload));

  /// Mergeable delete for a task (tombstone, same as block deletes).
  void deleteTaskOp(String taskId) =>
      _writeAttr(tasksDocId, 'tasks.$taskId', '{"deleted":true}');

  /// Mirrors one word card row (same full-payload op semantics).
  void upsertWordOp(String wordId, Map<String, Object?> payload) =>
      _writeAttr(wordsDocId, 'words.$wordId', jsonEncode(payload));

  /// Mergeable delete for a word card.
  void deleteWordOp(String wordId) =>
      _writeAttr(wordsDocId, 'words.$wordId', '{"deleted":true}');

  /// Live tasks view decoded from the tasks document (non-tombstoned
  /// rows, ordered by id) — the reconcile side's input, like [blocks]
  /// is for notes. Each map carries the payload fields PLUS 'id'.
  List<Map<String, Object?>> tasksSnapshot() =>
      _entitySnapshot(tasksDocId, 'tasks.');

  /// Live words view of the words document.
  List<Map<String, Object?>> wordsSnapshot() =>
      _entitySnapshot(wordsDocId, 'words.');

  /// True when the document holds a tombstone for this task — the mirror
  /// must not resurrect it and reconciliation must delete the row.
  bool isTaskOpTombstoned(String taskId) =>
      _isTombstoned(tasksDocId, 'tasks.$taskId');

  /// True when the document holds a tombstone for this word card.
  bool isWordOpTombstoned(String wordId) =>
      _isTombstoned(wordsDocId, 'words.$wordId');

  List<Map<String, Object?>> _entitySnapshot(String docId, String prefix) {
    final _NoteDoc? doc = _docs[docId];
    if (doc == null) return const <Map<String, Object?>>[];
    final List<String> keys = doc.attrs.keys
        .where((String key) => key.startsWith(prefix))
        .toList()
      ..sort();
    final List<Map<String, Object?>> result = <Map<String, Object?>>[];
    for (final String key in keys) {
      final _AttrValue attr = doc.attrs[key]!;
      if (_isTombstoned(docId, key)) continue; // merge-confirmed delete
      final Object? decoded =
          attr.value is String ? _tryJsonDecode(attr.value as String) : null;
      if (decoded is! Map) continue; // corrupted payload → skip the row
      final Map<String, Object?> row = Map<String, Object?>.from(decoded);
      row['id'] = key.substring(prefix.length);
      result.add(row);
    }
    return result;
  }

  bool _isTombstoned(String docId, String key) {
    final _NoteDoc? doc = _docs[docId];
    if (doc == null) return false;
    final _AttrValue? attr = doc.attrs[key];
    return attr != null && attr.value == '{"deleted":true}';
  }

  /// Test hook: wipes ALL in-memory documents. Widget tests share this
  /// process-wide singleton; without the wipe, one test's mirrored rows
  /// would re-materialize into the next test's fresh SQLite through the
  /// bootstrap reconcile+mirror. NodeId is deliberately KEPT — device
  /// identity is not test state.
  @visibleForTesting
  void clearDocsForTesting() => _docs.clear();

  /// Binary blob with the note's ops since the LAST export — exactly the
  /// payload the "blind server" (agents.md 4.1) will store and forward
  /// without being able to read it. Drains the pending log, so exporting
  /// twice in a row yields N bytes, then 0 bytes. With nothing new to
  /// send, the blob is empty (0 bytes) by contract.
  Uint8List exportUpdates(String noteId) {
    final _NoteDoc? doc = _docs[noteId];
    if (doc == null || doc.pending.isEmpty) return Uint8List(0);
    final String json = jsonEncode(<String, Object?>{
      'v': _kEnvelopeVersion,
      'noteId': noteId,
      'ops': <Object?>[
        for (final _PendingOp op in doc.pending) op.toJson(),
      ],
    });
    doc.pending.clear(); // handed to the transport — not ours to resend
    return Uint8List.fromList(utf8.encode(json));
  }

  /// Merges a remote blob into the local document.
  ///
  /// Returns true when the blob was valid for this note (an empty blob or
  /// a blob whose ops are all echoes/duplicates is still a successful,
  /// idempotent merge); false when the payload is malformed or addresses
  /// a different note. Skips, in order:
  ///   1. own nodeId echo — ops we exported ourselves, relayed back;
  ///   2. already-seen op ids — replays, within or across sessions;
  ///   3. stale ops — LWW: an op older than the attr's current stamp
  ///      cannot regress state (safe even after an app restart, where the
  ///      in-memory seen-set starts empty).
  bool importUpdates(String noteId, List<int> blob) {
    if (blob.isEmpty) return true; // nothing to merge — not an error

    final Map<String, Object?> envelope;
    try {
      final Object? decoded = jsonDecode(utf8.decode(blob));
      if (decoded is! Map) return false;
      envelope = Map<String, Object?>.from(decoded);
    } catch (_) {
      return false; // not valid UTF-8 / not valid JSON
    }
    if (envelope['v'] != _kEnvelopeVersion) return false;
    if (envelope['noteId'] != noteId) return false; // misrouted blob
    final Object? rawOps = envelope['ops'];
    if (rawOps is! List) return false;

    // Parse everything BEFORE mutating anything: a malformed op rejects
    // the whole blob instead of half-applying it.
    final List<_PendingOp> ops = <_PendingOp>[
      for (final Object? raw in rawOps)
        if (_PendingOp.fromJson(raw) case final _PendingOp op) op,
    ];
    if (ops.length != rawOps.length) return false;

    final _NoteDoc doc = _docFor(noteId);
    final String ownId = _originNodeId;
    for (final _PendingOp op in ops) {
      if (op.nodeId == ownId) continue; // our own echo
      if (doc.seenOpIds.contains(op.id)) continue; // replayed op
      final _AttrValue? current = doc.attrs[op.key];
      final _AttrValue incoming = _AttrValue(
        value: op.value,
        ts: op.ts,
        nodeId: op.nodeId,
        opId: op.id,
      );
      if (current == null || incoming.isNewerThan(current)) {
        doc.attrs[op.key] = incoming;
      }
      doc.seenOpIds.add(op.id); // considered, even if it lost the LWW race
    }
    return true;
  }
}

/// Envelope version of [CrdtManager.exportUpdates] payloads. Bump only
/// when the op shape itself changes; import rejects other versions so a
/// future format never silently corrupts old replicas.
const int _kEnvelopeVersion = 1;

/// LWW stamp + value for one attribute of a note document.
class _AttrValue {
  const _AttrValue({
    required this.value,
    required this.ts,
    required this.nodeId,
    required this.opId,
  });

  /// Payload: String title, JSON-string block payload, or int position.
  final Object? value;
  final int ts;
  final String nodeId;
  final String opId;

  /// Deterministic total order: newest timestamp wins; ties break by
  /// nodeId, then opId — so every replica picks the same winner without
  /// any central authority.
  bool isNewerThan(_AttrValue other) {
    if (ts != other.ts) return ts > other.ts;
    final int byNode = nodeId.compareTo(other.nodeId);
    if (byNode != 0) return byNode > 0;
    return opId.compareTo(other.opId) > 0;
  }
}

/// One mergeable operation, in-memory and on the wire (JSON).
class _PendingOp {
  const _PendingOp({
    required this.id,
    required this.nodeId,
    required this.ts,
    required this.key,
    required this.value,
  });

  final String id; // unique per op — the idempotency key
  final String nodeId; // originating device — the echo-suppression key
  final int ts; // LWW timestamp (epoch ms)
  final String key; // 'meta.title' | 'blocks.<id>' | 'order.<id>'
  final Object? value;

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'nodeId': nodeId,
        'ts': ts,
        'key': key,
        'value': value,
      };

  /// Parses one wire op; null when the shape is wrong (rejects the blob).
  static _PendingOp? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final Object? id = raw['id'];
    final Object? nodeId = raw['nodeId'];
    final Object? ts = raw['ts'];
    final Object? key = raw['key'];
    if (id is! String || nodeId is! String || ts is! int || key is! String) {
      return null;
    }
    return _PendingOp(
      id: id,
      nodeId: nodeId,
      ts: ts,
      key: key,
      value: raw['value'],
    );
  }
}

/// Per-note CRDT document: current attribute state + ops not yet exported
/// + op ids already processed (idempotency guard, session-scoped; LWW
/// stamps make cross-restart replays safe even without persisting this).
class _NoteDoc {
  final Map<String, _AttrValue> attrs = <String, _AttrValue>{};
  final List<_PendingOp> pending = <_PendingOp>[];
  final Set<String> seenOpIds = <String>{};
}

/// Returns the decoded [json] payload, or null when it is not valid JSON
/// (a corrupted attr can only drop one block from the CRDT view, never
/// crash the editor — SQLite remains the source of truth).
Object? _tryJsonDecode(String json) {
  try {
    return jsonDecode(json);
  } catch (_) {
    return null;
  }
}
