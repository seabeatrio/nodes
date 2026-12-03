import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import 'app_colors.dart';
import 'canvas_block.dart';
import 'crdt_manager.dart';
import 'database_helper.dart';
import 'note_block.dart';
import 'sync_scheduler.dart';
import 'sync_service.dart';

// Shared tokens (mirrors the other widget files; file-local by design).
const String _kFontFamily = 'Manrope';
const Duration _kAnimationDuration = Duration(milliseconds: 200);
/// Max text width, centered — agents.md §2.6 ("Max-width текста заметки:
/// 680px").
const double _kEditorMaxWidth = 680;
const double _kBlockSpacing = 16; // vertical spacing between blocks
const double _kControlSize = 28; // hover control hit area (7 base units)
const double _kTagRadius = 999; // radius-full

/// Notes module: block-based editor on the paper background.
///
/// Design-system references (agents.md, section 2):
/// - editor max-width 680px, centered (2.6);
/// - note title: H1 scale (Instrument Serif 32px / 600 / 1.2) in the module
///   accent `accent-notes` (#D97706);
/// - tags: radius-full chips on a 10% accent tint (tags are still a demo
///   constant — the V1 schema has no tags table yet);
/// - blocks: Text (Body-L), Task (editable row with the ink checkbox),
///   Image (dashed placeholder), Canvas (vector drawing), 16px apart, with
///   hover controls (+ left, trash right).
///
/// PERSISTENCE (via [DatabaseHelper], SQLite):
/// - the note and its blocks load on EVERY entry to the screen, so module
///   switches always restore the latest saved state;
/// - text edits commit through a 500ms debounce inside TextBlock/TaskBlock
///   (see onCommitted); structural changes (add/delete) write immediately;
/// - canvas strokes are serialized to a JSON array into blocks.content on
///   every finalized stroke / erase / clear;
/// - every change is ALSO mirrored into a per-note CRDT document
///   ([CrdtManager]) — the temporary "Export CRDT" button under the tags
///   proves mergeable binary updates are generated;
/// - the block list state still lives in this screen; that is now safe
///   because the source of truth is the database, not the widget state.
class NotesScreen extends StatefulWidget {
  const NotesScreen({super.key});

  @override
  State<NotesScreen> createState() => _NotesScreenState();
}

class _NotesScreenState extends State<NotesScreen> {
  // The demo note lives in SQLite under this id (seeded on first launch);
  // kDemoNoteId keeps the sync layer and this screen in agreement.
  static const String _noteId = kDemoNoteId;

  // Title comes from the notes table; blocks are loaded in initState.
  // Both start with the seeded demo values, so the first frame looks
  // identical to the prototype even before the async load completes.
  String _title = 'Architecture CRDT';
  final List<NoteBlockData> _blocks = <NoteBlockData>[];

  /// Parsed canvas strokes per block id — parsed once per load, reused on
  /// rebuilds (parsing JSON on every setState would be wasteful).
  final Map<String, List<Stroke>> _canvasStrokesCache =
      <String, List<Stroke>>{};

  /// Tags loaded from the notes.tags column (a JSON array). This list is
  /// also the seed saved on the first load after the v2 migration, so the
  /// column never stays NULL. Editing tags is a later step.
  List<String> _tags = const <String>['architecture', 'ideas'];

  // --- Title inline editing (tap the H1; commit on blur) --------------------

  /// Whether the title is currently an editable TextField.
  bool _editingTitle = false;
  final TextEditingController _titleController = TextEditingController();
  final FocusNode _titleFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _loadFromDatabase();
    // Background sync hook: SyncScheduler ticks pull+push every 30s and on
    // app resume; when a tick merged remote changes into a CRDT doc, this
    // screen reconciles its own doc (the note) into SQLite and the widget
    // list. Multicast listeners (WAVE 6): several screens listen at once —
    // the shell owns 'tasks', this screen the note doc.
    SyncScheduler.instance.addRemoteMergeListener(_onRemoteMerge);
    // The "save on blur" contract: losing focus IS the commit.
    _titleFocus.addListener(_onTitleFocusChanged);
  }

  @override
  void dispose() {
    SyncScheduler.instance.removeRemoteMergeListener(_onRemoteMerge);
    _titleFocus
      ..removeListener(_onTitleFocusChanged)
      ..dispose();
    _titleController.dispose();
    super.dispose();
  }

  /// Fires when the title editor loses focus — the commit point.
  void _onTitleFocusChanged() {
    if (!_titleFocus.hasFocus && _editingTitle && mounted) {
      _commitTitleEdit();
    }
  }

  /// Background sync callback: a tick pulled remote changes for a note.
  /// Only this screen's note is reconciled here; the call is guarded so a
  /// disposed State can never be touched (the hook is cleared in dispose).
  void _onRemoteMerge(String noteId) {
    if (noteId != _noteId || !mounted) return;
    unawaited(_reconcileCrdtWithUi());
  }

  /// Loads the demo note + its blocks from SQLite. Runs on every entry to
  /// the screen (module switch → fresh load of the latest saved state).
  ///
  /// ORDER MATTERS now that sync is automatic (agents.md 4.2):
  ///   1. pull via the scheduler — on a fresh launch the mirror below
  ///      re-stamps local content as brand-new ops, which under LWW would
  ///      out-rank remote edits made while this device was offline. Pulling
  ///      first, then reconciling (step 3), closes that window;
  ///   2. load SQLite → first paint (offline-safe: step 1 already failed
  ///      silently if the relay is down);
  ///   3. reconcile CRDT → SQLite/UI so pulled remote edits are visible;
  ///   4. mirror SQLite → CRDT (dedup turns it into a no-op for anything
  ///      step 3 already aligned, and mints ops only for local-only data).
  Future<void> _loadFromDatabase() async {
    // STEP 1 — catch up with the relay (never throws; offline is normal).
    await SyncScheduler.instance.syncNow('notes-screen-entry');

    final DatabaseHelper db = DatabaseHelper.instance;
    final Map<String, Object?>? note = await db.getNote(_noteId);
    final List<Map<String, Object?>> rows = await db.getBlocksForNote(_noteId);
    final List<NoteBlockData> blocks = <NoteBlockData>[
      for (final Map<String, Object?> row in rows) _blockFromRow(row),
    ];
    final String title = note?['title'] as String? ?? _title;

    // Tags: stored as a JSON array in notes.tags (schema v2). The first
    // load after the migration sees NULL and persists the demo defaults;
    // a corrupted cell falls back to the defaults instead of crashing.
    final Object? tagsRaw = note?['tags'];
    List<String> tags = _tags;
    if (tagsRaw is String && tagsRaw.isNotEmpty) {
      try {
        final Object? decoded = jsonDecode(tagsRaw);
        if (decoded is List) {
          tags = <String>[for (final Object? t in decoded) t as String];
        }
      } catch (_) {
        tags = const <String>['architecture', 'ideas'];
      }
    } else if (tagsRaw == null) {
      unawaited(db.saveNoteTags(_noteId, _tags));
    }

    if (!mounted) return;
    setState(() {
      _title = title;
      _tags = tags;
      _canvasStrokesCache.clear();
      _blocks
        ..clear()
        ..addAll(blocks);
    });

    // STEP 3 — reconcile the (possibly just-pulled) CRDT document into
    // SQLite and the widget list, so remote edits and deletes are visible
    // the moment the screen appears.
    await _reconcileCrdtWithUi();

    // STEP 4 — CRDT mirror: replay the loaded state into the note's
    // document as idempotent ops, so the exported blob always reflects the
    // current local truth. One new guard: a block the merge layer
    // tombstoned must NOT be resurrected by the mirror — a merge-confirmed
    // delete beats the SQLite row the tombstone has not reached yet.
    CrdtManager.instance.createNote(_noteId, title: _title);
    for (var i = 0; i < _blocks.length; i++) {
      final NoteBlockData block = _blocks[i];
      if (CrdtManager.instance.isBlockTombstoned(_noteId, block.id)) {
        continue; // remote delete wins — skip the mirror write
      }
      CrdtManager.instance.updateBlock(_noteId, block.id, <String, Object?>{
        'type': block.type.name,
        'content': block.text,
        'position': i,
      });
    }
  }

  /// Maps a `blocks` row onto the UI model. The DB id is injected so the
  /// ValueKey identity (and thus block State) is stable across reloads.
  NoteBlockData _blockFromRow(Map<String, Object?> row) {
    final String typeRaw = row['type'] as String? ?? 'text';
    final NoteBlockType type = NoteBlockType.values.firstWhere(
      (NoteBlockType t) => t.name == typeRaw,
      orElse: () => NoteBlockType.text,
    );
    return NoteBlockData(
      id: row['id'] as String?,
      type: type,
      text: row['content'] as String? ?? '',
      seedDemoStrokes: (row['seed_demo'] as int? ?? 0) == 1,
    );
  }

  // --- Persistence handlers ------------------------------------------------

  /// Debounced commit from TextBlock/TaskBlock (fires 500ms after the last
  /// keystroke, or on dispose if the user left mid-burst).
  void _commitBlockContent(NoteBlockData block, String content) {
    block.text = content; // keep the model in sync with what we persist
    unawaited(DatabaseHelper.instance.updateBlockContent(block.id, content));
    // CRDT mirror (idempotent op — see CrdtManager doc comment).
    CrdtManager.instance.updateBlock(_noteId, block.id, <String, Object?>{
      'type': block.type.name,
      'content': content,
      'position': _blocks.indexOf(block),
    });
  }

  /// Canvas commit: the stroke list is serialized to a JSON array into
  /// blocks.content (see Stroke.toJson). Called only on finalizing events.
  void _commitCanvasStrokes(NoteBlockData block, List<Stroke> strokes) {
    final String json = jsonEncode(
      <Map<String, Object?>>[
        for (final Stroke stroke in strokes) stroke.toJson(),
      ],
    );
    block.text = json;
    _canvasStrokesCache[block.id] = List<Stroke>.unmodifiable(strokes);
    unawaited(DatabaseHelper.instance.updateBlockContent(block.id, json));
    // CRDT mirror: the stroke JSON is opaque to the CRDT — the whole
    // block content converges as a single LWW value.
    CrdtManager.instance.updateBlock(_noteId, block.id, <String, Object?>{
      'type': block.type.name,
      'content': json,
      'position': _blocks.indexOf(block),
    });
  }

  /// Parses canvas strokes back from the block's JSON content. Cached per
  /// block id; a corrupted payload can only start a blank canvas, never
  /// crash the editor.
  List<Stroke> _strokesFor(NoteBlockData block) {
    return _canvasStrokesCache.putIfAbsent(block.id, () {
      if (block.text.isEmpty) {
        return const <Stroke>[];
      }
      try {
        final Object? decoded = jsonDecode(block.text);
        if (decoded is! List) {
          return const <Stroke>[];
        }
        return <Stroke>[
          for (final Object? item in decoded)
            if (item is Map) Stroke.fromJson(Map<String, Object?>.from(item)),
        ];
      } catch (_) {
        return const <Stroke>[];
      }
    });
  }

  // --- Structural changes (persist immediately) ----------------------------

  /// Inserts a new empty block AFTER [afterIndex] (the "+" semantics).
  /// The fresh NoteBlockData brings its own fresh unique id.
  void _insertBlock(int afterIndex, NoteBlockType type) {
    final NoteBlockData block = NoteBlockData(type: type);
    setState(() => _blocks.insert(afterIndex + 1, block));
    unawaited(_persistNewBlock(block));
  }

  Future<void> _persistNewBlock(NoteBlockData block) async {
    await DatabaseHelper.instance.insertBlock(
      id: block.id,
      noteId: _noteId,
      type: block.type.name,
      content: block.text,
      position: _blocks.indexOf(block),
      seedDemo: block.seedDemoStrokes ? 1 : 0,
    );
    // Renumber positions to match the in-memory order.
    await DatabaseHelper.instance.saveBlockOrder(
      _noteId,
      [for (final NoteBlockData b in _blocks) b.id],
    );
    // CRDT mirror for the new block.
    CrdtManager.instance.updateBlock(_noteId, block.id, <String, Object?>{
      'type': block.type.name,
      'content': block.text,
      'position': _blocks.indexOf(block),
    });
  }

  /// Removes the block at [index]. Because rows are keyed by block id, the
  /// remaining blocks keep their State — and their controllers — intact.
  void _deleteBlock(int index) {
    final NoteBlockData block = _blocks[index];
    setState(() => _blocks.removeAt(index));
    unawaited(_deleteBlockOnDatabase(block.id));
  }

  Future<void> _deleteBlockOnDatabase(String id) async {
    await DatabaseHelper.instance.deleteBlock(id);
    await DatabaseHelper.instance.saveBlockOrder(
      _noteId,
      [for (final NoteBlockData b in _blocks) b.id],
    );
    // CRDT tombstone: a mergeable "this block is gone" marker.
    CrdtManager.instance.deleteBlock(_noteId, id);
  }

  /// ★ TEMPORARY demo hook: exports the note's CRDT update blob and shows
  /// its size — proves mergeable updates are generated and can be shipped
  /// to the blind relay later (agents.md 4.1).
  void _exportCrdt() {
    final Uint8List blob = CrdtManager.instance.exportUpdates(_noteId);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          'CRDT update exported: ${blob.length} bytes (idempotent, '
          'merge-ready)',
        ),
      ),
    );
  }

  // --- Title editing (polish: tap the H1; save to SQLite/CRDT on blur) -----

  /// Switches the H1 into a borderless TextField pre-filled with the
  /// current title. Autofocus grabs the caret immediately.
  void _startTitleEdit() {
    _titleController.text = _title;
    setState(() => _editingTitle = true);
  }

  /// Blur handler (FocusNode listener / keyboard "done"): persists the new
  /// title to SQLite and mirrors it into the CRDT document as meta.title —
  /// the background scheduler then encrypts and pushes it within 30s.
  void _commitTitleEdit() {
    if (!_editingTitle) return;
    final String newTitle = _titleController.text.trim();
    setState(() => _editingTitle = false);
    if (newTitle.isEmpty || newTitle == _title) {
      return; // nothing changed (or cleared) — keep the current title
    }
    setState(() => _title = newTitle);
    unawaited(_persistTitle(newTitle));
  }

  Future<void> _persistTitle(String title) async {
    await DatabaseHelper.instance.updateNoteTitle(_noteId, title);
    // CRDT mirror: meta.title is an ordinary LWW attribute — createNote
    // mints the op (dedup makes it a no-op when nothing really changed).
    CrdtManager.instance.createNote(_noteId, title: title);
  }

  // --- AI Pro placeholder (agents.md §2.9 / §5) -----------------------------

  /// ★ V1.0 requirement: visually tease the Pro tier without any LLM
  /// behind it. The button opens a frosted-glass sheet (BackdropFilter
  /// blur σ12) with a locked badge — pure presentation, no functionality.
  void _showAiProSheet() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      barrierColor: AppColors.textPrimary.withValues(alpha: 0.25),
      builder: (BuildContext context) => const _AiProSheet(),
    );
  }

  /// Reconciles the CRDT document into SQLite and the widget list.
  ///
  /// Runs after every screen load and after every background pull. The
  /// merge layer (LWW inside the doc) has already picked winners; this
  /// just propagates them. Rules — deliberately conservative:
  ///   - a block in the doc's live view wins: content/type adopted into
  ///     SQLite and the UI;
  ///   - a SQLite block the doc TOMBSTONED is deleted; mere ABSENCE from
  ///     the live view is NOT a delete — local-only blocks survive (the
  ///     mirror turns them into ops and the scheduler pushes them);
  ///   - a doc title that differs from the local one is adopted.
  Future<void> _reconcileCrdtWithUi() async {
    final List<Map<String, Object?>> live =
        CrdtManager.instance.blocks(_noteId);
    final Set<String> liveIds = <String>{
      for (final Map<String, Object?> m in live) m['id'] as String,
    };

    // Remote tombstones: drop the SQLite rows the merge layer deleted.
    // (Checking the tombstone explicitly — instead of treating absence as
    // a delete — is what keeps offline-created local blocks safe.)
    final Set<String> remoteDeleted = <String>{};
    for (final NoteBlockData b in List<NoteBlockData>.of(_blocks)) {
      if (!liveIds.contains(b.id) &&
          CrdtManager.instance.isBlockTombstoned(_noteId, b.id)) {
        remoteDeleted.add(b.id);
        await DatabaseHelper.instance.deleteBlock(b.id);
      }
    }

    // Adopt the doc's title when a merge changed it (LWW already decided;
    // a title edited on THIS device already lives in the doc — no-op then).
    final String? docTitle = CrdtManager.instance.noteTitle(_noteId);
    if (docTitle != null && docTitle != _title && mounted) {
      setState(() => _title = docTitle);
      await DatabaseHelper.instance.updateNoteTitle(_noteId, docTitle);
    }

    final Map<String, NoteBlockData> currentById = <String, NoteBlockData>{
      for (final NoteBlockData b in _blocks) b.id: b,
    };

    // Update / insert blocks present in the CRDT live view. Reuse the
    // existing model instance (keeps its widget State and text controller
    // alive) unless the remote type differs — NoteBlockType is final, so
    // a type change rebuilds the model under the same stable ValueKey.
    final List<NoteBlockData> merged = <NoteBlockData>[];
    final Set<String> mergedIds = <String>{};
    for (var i = 0; i < live.length; i++) {
      final Map<String, Object?> m = live[i];
      final String id = m['id'] as String;
      final String typeRaw = m['type'] as String? ?? 'text';
      final NoteBlockType type = NoteBlockType.values.firstWhere(
        (NoteBlockType t) => t.name == typeRaw,
        orElse: () => NoteBlockType.text,
      );
      final String content = m['content'] as String? ?? '';

      final NoteBlockData? existing = currentById[id];
      final NoteBlockData block = (existing != null && existing.type == type)
          ? existing
          : NoteBlockData(id: id, type: type);
      if (existing == null || existing.type != type) {
        // New remote block (or type change): upsert the row. insertBlock
        // uses ConflictAlgorithm.replace, so the same id is rewritten.
        await DatabaseHelper.instance.insertBlock(
          id: id,
          noteId: _noteId,
          type: type.name,
          content: content,
          position: i,
        );
      } else if (block.text != content) {
        await DatabaseHelper.instance.updateBlockContent(id, content);
      }
      block.text = content;
      merged.add(block);
      mergedIds.add(id);
      // Canvas strokes are re-parsed from the new JSON on the next build.
      _canvasStrokesCache.remove(id);
    }

    // Local-only blocks survive a pull: they are SQLite truth the doc does
    // not know yet — the mirror below turns them into ops to push. They
    // are appended after the synced blocks (demo-grade ordering).
    for (final NoteBlockData b in _blocks) {
      if (!mergedIds.contains(b.id) &&
          !liveIds.contains(b.id) &&
          !remoteDeleted.contains(b.id)) {
        merged.add(b);
        mergedIds.add(b.id);
      }
    }

    // Renumber positions to match the merged order.
    await DatabaseHelper.instance.saveBlockOrder(
      _noteId,
      <String>[for (final NoteBlockData b in merged) b.id],
    );
    if (!mounted) return;
    setState(() {
      _blocks
        ..clear()
        ..addAll(merged);
    });
  }

  // --- Build -----------------------------------------------------------------

  Widget _buildBlockRow(int index) {
    final NoteBlockData block = _blocks[index];

    Widget child;
    if (block.type == NoteBlockType.text) {
      child = TextBlock(
        block: block,
        onCommitted: (String content) => _commitBlockContent(block, content),
      );
    } else if (block.type == NoteBlockType.task) {
      child = TaskBlock(
        block: block,
        onCommitted: (String content) => _commitBlockContent(block, content),
      );
    } else if (block.type == NoteBlockType.canvas) {
      child = CanvasBlock(
        // Seed only a canvas that was never touched: an empty-but-touched
        // canvas (content '[]') must stay empty across reloads.
        seedDemo: block.seedDemoStrokes && block.text.isEmpty,
        initialStrokes: _strokesFor(block),
        onStrokesChanged: (List<Stroke> strokes) =>
            _commitCanvasStrokes(block, strokes),
      );
    } else {
      child = ImageBlock(
        onTap: () {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Image picker is not wired in the demo'),
            ),
          );
        },
      );
    }

    return _BlockRow(
      // The row is keyed by the block's stable id (which is also the
      // SQLite primary key), so block State survives insert/delete/reload.
      key: ValueKey<String>(block.id),
      onInsert: (type) => _insertBlock(index, type),
      onDelete: () => _deleteBlock(index),
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _kEditorMaxWidth),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Title row: editable H1 + the AI Pro trigger. H1 scale:
              // 32px / 600 / 1.2, module accent; value from the notes table.
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Expanded(
                    child: _editingTitle
                        ? TextField(
                            controller: _titleController,
                            focusNode: _titleFocus,
                            autofocus: true,
                            // Same H1 style as the static title — the
                            // editor is invisible chrome, not a form.
                            style: const TextStyle(
                              fontFamily: 'Instrument Serif',
                              fontSize: 32,
                              fontWeight: FontWeight.w600,
                              height: 1.2,
                              color: AppColors.accentNotes,
                            ),
                            cursorColor: AppColors.accentNotes,
                            decoration: const InputDecoration.collapsed(
                              hintText: 'Note title',
                            ),
                            // Keyboard "done" → unfocus → blur = commit.
                            onSubmitted: (_) => _titleFocus.unfocus(),
                          )
                        : GestureDetector(
                            onTap: _startTitleEdit,
                            child: Text(
                              _title,
                              style: const TextStyle(
                                fontFamily: 'Instrument Serif',
                                fontSize: 32,
                                fontWeight: FontWeight.w600,
                                height: 1.2,
                                color: AppColors.accentNotes,
                              ),
                            ),
                          ),
                  ),
                  const SizedBox(width: 12),
                  _AiProButton(onTap: _showAiProSheet),
                ],
              ),
              const SizedBox(height: 12),
              // Tags row — radius-full chips on a 10% accent tint.
              // Tags are still a demo constant (no tags table in the V1
              // schema); persisting them is a next step.
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final String tag in _tags) _TagChip(tag: tag),
                ],
              ),
              const SizedBox(height: 16),
              // ★ TEMPORARY (demo): proves the CRDT layer generates
              // mergeable binary updates. Transport itself now happens in
              // the background (SyncScheduler pulls+pushes every 30s and
              // on resume) — this button stays only as the visible probe
              // of the CRDT layer.
              Align(
                alignment: Alignment.centerLeft,
                child: _CrdtExportButton(onExport: _exportCrdt),
              ),
              const SizedBox(height: 24),
              // Blocks, 16px apart; hover controls live in _BlockRow.
              for (var i = 0; i < _blocks.length; i++) ...[
                _buildBlockRow(i),
                if (i != _blocks.length - 1)
                  const SizedBox(height: _kBlockSpacing),
              ],
              // Guard against the dead end of an empty note.
              if (_blocks.isEmpty)
                _EmptyState(onAdd: (type) => _insertBlock(-1, type)),
            ],
          ),
        ),
      ),
    );
  }
}

/// Opens the small "Text / Task / Image / Canvas" popup anchored to
/// [context]'s render box (the row that owns the pressed "+" button).
/// Returns the chosen type, or null when the menu was dismissed.
///
/// The context is used synchronously inside this call only — it is never
/// stored in a widget field, so it can never go stale across an await.
Future<NoteBlockType?> showBlockTypeMenu(BuildContext context) async {
  final RenderBox button = context.findRenderObject()! as RenderBox;
  final RenderBox overlay =
      Overlay.of(context).context.findRenderObject()! as RenderBox;
  final Offset position = button.localToGlobal(Offset.zero, ancestor: overlay);

  return showMenu<NoteBlockType>(
    context: context,
    position: RelativeRect.fromRect(
      position & button.size,
      Offset.zero & overlay.size,
    ),
    // Raised elements: surface-elevated + radius-md (agents.md, 2.2/2.4).
    color: AppColors.surfaceElevated,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
    items: const [
      PopupMenuItem(
        value: NoteBlockType.text,
        child: _MenuEntry(icon: Icons.subject_outlined, label: 'Text'),
      ),
      PopupMenuItem(
        value: NoteBlockType.task,
        child: _MenuEntry(icon: Icons.check_circle_outline, label: 'Task'),
      ),
      PopupMenuItem(
        value: NoteBlockType.image,
        child: _MenuEntry(icon: Icons.image_outlined, label: 'Image'),
      ),
      PopupMenuItem(
        value: NoteBlockType.canvas,
        child: _MenuEntry(icon: Icons.gesture, label: 'Canvas'),
      ),
    ],
  );
}

/// One row of the block-type popup menu.
class _MenuEntry extends StatelessWidget {
  const _MenuEntry({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(icon, size: 20, color: AppColors.textSecondary),
        const SizedBox(width: 8),
        // Button scale: 15px / 500.
        Text(
          label,
          style: const TextStyle(
            fontFamily: _kFontFamily,
            fontSize: 15,
            fontWeight: FontWeight.w500,
            height: 1.2,
            color: AppColors.textPrimary,
          ),
        ),
      ],
    );
  }
}

/// Chrome around a block: hover-revealed "+" (left, inserts after this
/// block) and trash (right, deletes). Controls hide via Opacity +
/// IgnorePointer so the block layout never shifts on hover.
///
/// This widget stores NO BuildContext — it holds only callbacks and its
/// child; all context use happens synchronously inside build/callbacks.
class _BlockRow extends StatefulWidget {
  const _BlockRow({
    super.key, // receives ValueKey(block.id) from the caller
    required this.onInsert,
    required this.onDelete,
    required this.child,
  });

  final ValueChanged<NoteBlockType> onInsert;
  final VoidCallback onDelete;
  final Widget child;

  @override
  State<_BlockRow> createState() => _BlockRowState();
}

class _BlockRowState extends State<_BlockRow> {
  bool _hovered = false;

  Future<void> _openInsertMenu() async {
    // own context, used synchronously before the await — no stale-context
    // risk; the result is applied through the callback, not the context.
    final NoteBlockType? type = await showBlockTypeMenu(context);
    if (type != null) {
      widget.onInsert(type);
    }
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _BlockControl(
            icon: Icons.add,
            visible: _hovered,
            onTap: _openInsertMenu,
          ),
          const SizedBox(width: 8),
          Expanded(child: widget.child),
          const SizedBox(width: 8),
          _BlockControl(
            icon: Icons.delete_outline,
            visible: _hovered,
            onTap: widget.onDelete,
          ),
        ],
      ),
    );
  }
}

/// Small hover control (+ / trash): 28px hit area, 20px glyph,
/// text-tertiary → text-secondary on hover (same language as the ⋮ button).
class _BlockControl extends StatefulWidget {
  const _BlockControl({
    required this.icon,
    required this.visible,
    required this.onTap,
  });

  final IconData icon;
  final bool visible;
  final VoidCallback onTap;

  @override
  State<_BlockControl> createState() => _BlockControlState();
}

class _BlockControlState extends State<_BlockControl> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      // Invisible controls must not eat clicks or show the click cursor.
      ignoring: !widget.visible,
      child: AnimatedOpacity(
        duration: _kAnimationDuration,
        curve: Curves.easeOut,
        opacity: widget.visible ? 1.0 : 0.0,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: GestureDetector(
            onTap: widget.onTap,
            behavior: HitTestBehavior.opaque,
            child: SizedBox(
              width: _kControlSize,
              height: _kControlSize,
              child: Center(
                child: TweenAnimationBuilder<Color?>(
                  tween: ColorTween(
                    begin: AppColors.textTertiary,
                    end: _hovered
                        ? AppColors.textSecondary
                        : AppColors.textTertiary,
                  ),
                  duration: _kAnimationDuration,
                  builder: (context, color, _) =>
                      Icon(widget.icon, size: 20, color: color),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Shown only when every block was deleted, so the editor never dead-ends.
///
/// No BuildContext is stored anywhere: the menu opens with this widget's
/// own context synchronously, and the result flows back through [onAdd].
class _EmptyState extends StatelessWidget {
  const _EmptyState({required this.onAdd});

  final ValueChanged<NoteBlockType> onAdd;

  /// `context` is passed in from build() at call time and used strictly
  /// synchronously (RenderBox lookup + Overlay.of) BEFORE the await — a
  /// StatelessWidget has no `context` getter of its own, and storing it in
  /// a field is exactly the anti-pattern we removed.
  Future<void> _pick(BuildContext context) async {
    final NoteBlockType? type = await showBlockTypeMenu(context);
    if (type != null) {
      onAdd(type);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Center(
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => _pick(context),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 12),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: const [
                Icon(Icons.add, size: 20, color: AppColors.textTertiary),
                SizedBox(width: 8),
                Text(
                  'Add block',
                  style: TextStyle(
                    fontFamily: 'Manrope',
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    height: 1.3,
                    color: AppColors.textTertiary,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Tag chip: radius-full, 10% tint of the module accent, Caption text.
class _TagChip extends StatelessWidget {
  const _TagChip({required this.tag});

  final String tag;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        // 10% tint of the module accent, per the task brief. `withOpacity`
        // is deprecated (info-level) on Flutter 3.27+; swap to
        // `withValues(alpha: 0.10)` once that becomes the project baseline.
        color: AppColors.accentNotes.withOpacity(0.10),
        borderRadius: BorderRadius.circular(_kTagRadius),
      ),
      child: Text(
        '#$tag',
        // Caption scale: 11px / 500 / 1.3, module accent text.
        style: const TextStyle(
          fontFamily: _kFontFamily,
          fontSize: 11,
          fontWeight: FontWeight.w500,
          height: 1.3,
          color: AppColors.accentNotes,
        ),
      ),
    );
  }
}

/// ★ AI PRO placeholder trigger (agents.md §2.9 / §5): icon-only gradient
/// button (40×40, radius-full) teasing the Pro tier. The gradient and glow
/// are the ONLY Pro styling in V1 — no LLM is behind it yet; the tap opens
/// the frosted "Coming in Pro" sheet (see [_AiProSheet]).
class _AiProButton extends StatelessWidget {
  const _AiProButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: 'AI — coming in Pro',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          child: Container(
            width: 40, // icon-only button size (agents.md, 2.9)
            height: 40,
            decoration: BoxDecoration(
              shape: BoxShape.circle, // radius-full
              gradient: const LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: <Color>[
                  AppColors.aiGradientStart, // #7C3AED
                  AppColors.aiGradientEnd, // #F97316
                ],
              ),
              // Subtle glow in the gradient's own colors — the "AI is
              // special" cue (agents.md §2: AI accent is a gradient).
              boxShadow: <BoxShadow>[
                BoxShadow(
                  color: AppColors.aiGradientStart.withValues(alpha: 0.35),
                  blurRadius: 14,
                  offset: const Offset(0, 2),
                ),
                BoxShadow(
                  color: AppColors.aiGradientEnd.withValues(alpha: 0.20),
                  blurRadius: 22,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            // Material's auto_awesome is the ✨ sparkles glyph.
            child: const Icon(Icons.auto_awesome, size: 20, color: Colors.white),
          ),
        ),
      ),
    );
  }
}

/// ★ AI PRO placeholder sheet (agents.md §2.9 / §5): a frosted-glass
/// modal — BackdropFilter blur σ12 over the app behind, a locked badge on
/// the Pro gradient, and the copy "AI Summarization & Smart Tags. Coming
/// in Pro." Deliberately non-functional in V1: it sells the future tier,
/// it does not pretend to work.
class _AiProSheet extends StatelessWidget {
  const _AiProSheet();

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        // Floating card look: margins around the rounded sheet.
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(20), // radius-xl (2.4)
          child: BackdropFilter(
            // σ12 per the task brief — the app behind melts into the blur.
            filter: ImageFilter.blur(sigmaX: 12, sigmaY: 12),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.all(24),
              decoration: BoxDecoration(
                // Translucent warm paper — the blur shows through.
                color: AppColors.surfaceElevated.withValues(alpha: 0.90),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: AppColors.divider),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  // Locked badge on the Pro gradient, same soft glow.
                  Container(
                    width: 56,
                    height: 56,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: const LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: <Color>[
                          AppColors.aiGradientStart,
                          AppColors.aiGradientEnd,
                        ],
                      ),
                      boxShadow: <BoxShadow>[
                        BoxShadow(
                          color: AppColors.aiGradientStart.withValues(alpha: 0.35),
                          blurRadius: 18,
                          offset: const Offset(0, 3),
                        ),
                      ],
                    ),
                    child: const Icon(
                      Icons.lock_outline,
                      size: 24,
                      color: Colors.white,
                    ),
                  ),
                  const SizedBox(height: 16),
                  // H2 scale (24px / 600) in the Pro gradient itself.
                  ShaderMask(
                    shaderCallback: (Rect bounds) => const LinearGradient(
                      colors: <Color>[
                        AppColors.aiGradientStart,
                        AppColors.aiGradientEnd,
                      ],
                    ).createShader(bounds),
                    blendMode: BlendMode.srcIn,
                    child: const Text(
                      'AI Summarization & Smart Tags',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontFamily: 'Instrument Serif',
                        fontSize: 24,
                        fontWeight: FontWeight.w600,
                        height: 1.2,
                        color: Colors.white, // tinted by the shader
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Coming in Pro.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontFamily: _kFontFamily,
                      fontSize: 15,
                      fontWeight: FontWeight.w400,
                      height: 1.5,
                      color: AppColors.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 20),
                  // Ghost dismiss (agents.md 2.9: text + icon only).
                  MouseRegion(
                    cursor: SystemMouseCursors.click,
                    child: GestureDetector(
                      onTap: () => Navigator.of(context).pop(),
                      behavior: HitTestBehavior.opaque,
                      child: const Padding(
                        padding:
                            EdgeInsets.symmetric(vertical: 8, horizontal: 16),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.close,
                                size: 16, color: AppColors.textTertiary),
                            SizedBox(width: 6),
                            Text(
                              'Got it',
                              style: TextStyle(
                                fontFamily: _kFontFamily,
                                fontSize: 15,
                                fontWeight: FontWeight.w500,
                                height: 1.2,
                                color: AppColors.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// ★ TEMPORARY test button: Primary style per agents.md 2.9 (accent bg,
/// white text, 44px height, radius-md). Planned for removal together with
/// the blind-relay integration.
class _CrdtExportButton extends StatefulWidget {
  const _CrdtExportButton({required this.onExport});

  final VoidCallback onExport;

  @override
  State<_CrdtExportButton> createState() => _CrdtExportButtonState();
}

class _CrdtExportButtonState extends State<_CrdtExportButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onExport,
        behavior: HitTestBehavior.opaque,
        child: AnimatedContainer(
          duration: _kAnimationDuration,
          curve: Curves.easeOut,
          height: 44, // Primary button height (agents.md, 2.9)
          padding: const EdgeInsets.symmetric(horizontal: 16),
          decoration: BoxDecoration(
            // Primary: module accent background + white text; hover
            // slightly dims the fill (same token family).
            color: _hovered
                ? AppColors.accentNotes.withOpacity(0.85)
                : AppColors.accentNotes,
            borderRadius: BorderRadius.circular(12), // radius-md
          ),
          child: const Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.file_upload, size: 20, color: Colors.white),
              SizedBox(width: 8),
              Text(
                'Export CRDT',
                style: TextStyle(
                  fontFamily: 'Manrope',
                  fontSize: 15,
                  fontWeight: FontWeight.w500,
                  height: 1.2,
                  color: Colors.white,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
