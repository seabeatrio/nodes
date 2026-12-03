import 'dart:async';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
// AppLifecycleState is re-exported from dart:ui via widgets' binding.
import 'package:flutter/widgets.dart'
    show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;

import 'crdt_manager.dart';
import 'sync_service.dart';

/// How often the background loop runs a pull+push round. agents.md 4.2:
/// «Синхронизация — фоновый процесс» — 30s is frequent enough for the demo
/// to feel live and cheap enough to never matter on battery.
const Duration kSyncInterval = Duration(seconds: 30);

/// Background sync driver for the Blind Relay (agents.md §4.1 / §4.2).
///
/// ════════════════════════════════════════════════════════════════════
/// STRATEGY — one tick every [kSyncInterval], per configured DOC:
///
///   1. PULL first: merge remote deltas into that CRDT document, so local
///      pending ops and remote ops meet inside the merge layer.
///   2. PUSH after: ship the (possibly now larger) pending delta.
///
/// WAVE 6: the registry covers EVERY entity type — the notes doc, the
/// tasks doc and the words doc (per-entity documents, agents.md §4.3) —
/// so no screen hardcodes what gets synced anymore. Doc ids never travel
/// on the wire: the relay buckets by userId only, each doc's delta is an
/// opaque encrypted blob inside its own envelope.
///
/// ERROR POLICY: a background job must never crash or nag the user. Any
/// [SyncException] (relay offline, HTTP error) is logged and silently
/// retried by the next tick — CRDT merges are idempotent, so a failed
/// attempt loses nothing. Successful remote merges are announced to the
/// UI through the [addRemoteMergeListener] multicast (each screen
/// reconciles its own entity type).
///
/// There is deliberately NO auto-tick at [start]: screens pull on entry
/// (pull-before-mirror is what protects remote edits from being
/// out-ranked by freshly-stamped local mirrors — see NotesScreen /
/// HomeScreen), and the periodic timer + resume hook cover the rest.
/// ════════════════════════════════════════════════════════════════════
class SyncScheduler with WidgetsBindingObserver {
  SyncScheduler._();

  static final SyncScheduler instance = SyncScheduler._();

  Timer? _timer;
  bool _started = false;

  /// Re-entrancy guard: a tick still in flight skips the next one instead
  /// of queueing overlapping HTTP rounds (the timer keeps ticking).
  bool _busy = false;

  String _userId = kDemoUserId;
  List<String> _docIds = const <String>[
    kDemoNoteId,
    CrdtManager.tasksDocId,
    CrdtManager.wordsDocId,
  ];

  /// Pull cursor per doc (in-memory). Deliberately NOT persisted: every
  /// launch re-pulls the full history and re-merges idempotently — at demo
  /// scale that is cheaper and safer than trusting a stale saved cursor.
  final Map<String, int> _cursors = <String, int>{};

  /// Multicast merge notifications: several screens can listen at once
  /// (the shell listens for 'tasks', NotesScreen for the note doc,
  /// DictionaryScreen for 'words'). A single assignable callback could be
  /// stolen by whoever mounted last — screens register/unregister here.
  final Set<void Function(String docId)> _mergeListeners =
      <void Function(String docId)>{};

  void addRemoteMergeListener(void Function(String docId) listener) =>
      _mergeListeners.add(listener);

  void removeRemoteMergeListener(void Function(String docId) listener) =>
      _mergeListeners.remove(listener);

  /// Starts the periodic loop (idempotent — a second [start] is a no-op)
  /// and registers for app-lifecycle events.
  void start({
    Duration interval = kSyncInterval,
    String userId = kDemoUserId,
    List<String> docIds = const <String>[
      kDemoNoteId,
      CrdtManager.tasksDocId,
      CrdtManager.wordsDocId,
    ],
  }) {
    if (_started) return;
    _started = true;
    _userId = userId;
    _docIds = List<String>.unmodifiable(docIds);
    _timer = Timer.periodic(interval, (_) => _tick('periodic'));
    WidgetsBinding.instance.addObserver(this);
  }

  /// Stops the loop and detaches the observer (tests, hot restarts).
  void stop() {
    _timer?.cancel();
    _timer = null;
    WidgetsBinding.instance.removeObserver(this);
    _started = false;
  }

  /// One pull+push round right now (screen entry, resume, tests). Shares
  /// the busy-guard with the periodic timer, so overlapping calls fold
  /// into the running one.
  Future<void> syncNow([String reason = 'manual']) => _tick(reason);

  /// App came back to the foreground: sync immediately instead of waiting
  /// up to [kSyncInterval] for the next timer tick.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_tick('resume'));
    }
  }

  /// Runs one full round: pull → merge → (notify) → push, per doc.
  Future<void> _tick(String reason) async {
    if (_busy) return; // previous round still in flight — skip this one
    _busy = true;
    try {
      for (final String docId in _docIds) {
        // 1. PULL: everything the relay holds newer than our cursor.
        final bool changed = await SyncService.instance.pullUpdates(
          _userId,
          docId,
          _cursors[docId] ?? 0,
        );
        _cursors[docId] = SyncService.instance.syncCursor;
        if (changed) {
          for (final void Function(String docId) listener
              in List<void Function(String docId)>.of(_mergeListeners)) {
            listener(docId);
          }
        }

        // 2. PUSH: our pending delta (a no-op when there is nothing new).
        await SyncService.instance.pushUpdates(_userId, docId);
      }
    } on SyncException catch (e) {
      // Expected when offline: silent for the user, visible in the log.
      debugPrint('[SYNC] background tick ($reason) deferred: ${e.message}');
    } on Object catch (e) {
      debugPrint('[SYNC] background tick ($reason) failed: $e');
    } finally {
      _busy = false;
    }
  }

  /// Full state reset between tests (timer stopped, cursors cleared).
  @visibleForTesting
  void resetForTesting() {
    stop();
    _cursors.clear();
    _mergeListeners.clear();
    _busy = false;
  }
}
