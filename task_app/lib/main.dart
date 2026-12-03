import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';

import 'app_colors.dart';
import 'app_sidebar.dart';
import 'crdt_manager.dart';
import 'database_factory.dart';
import 'database_helper.dart';
import 'dictionary_screen.dart';
import 'flashcards_screen.dart';
import 'notes_screen.dart';
import 'sync_scheduler.dart';
import 'tasks_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Install the right sqflite driver for this platform (plugin on
  // Android/iOS/macOS, FFI on Windows/Linux, WASM on web) — MUST happen
  // before the first database access or Windows/Linux crash with
  // "databaseFactory not initialized".
  await installDatabaseFactory();
  // Open (create on first run) the SQLite database and seed the demo
  // content if the tables are empty. Everything changed after this point
  // is written straight to the database, so restarts keep their data.
  await DatabaseHelper.instance.seedDemoDataIfEmpty();
  // Background sync (agents.md 4.2): a pull+push round every 30 seconds
  // plus an immediate catch-up whenever the app resumes from background.
  // start() also fires one tick right away, and every error inside a tick
  // is logged and swallowed — an offline relay must never crash the app.
  // The observer lives inside the scheduler; nothing else is needed here.
  SyncScheduler.instance.start();
  runApp(const TaskApp());
}

class TaskApp extends StatelessWidget {
  const TaskApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Knowledge App Demo',
      debugShowCheckedModeBanner: false,
      // The demo only sets the canvas color; all component styling lives in
      // the design tokens (AppColors / AppShadows / component files).
      theme: ThemeData(scaffoldBackgroundColor: AppColors.surfaceBase),
      home: const HomeScreen(),
    );
  }
}

/// App shell: fixed 260px sidebar + the active module's screen.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  // Active navigation: the label drives the sidebar highlight, the module
  // drives which screen is rendered.
  String _activeLabel = 'Today';
  AppModule _activeModule = AppModule.tasks;

  // Tasks are DB-backed: loaded from SQLite in initState, every mutation
  // is mirrored to the database (optimistically — the UI updates first,
  // the write follows in the background) AND to the tasks CRDT document
  // (WAVE 6), which the background scheduler encrypts and pushes.
  final List<DemoTask> _tasks = <DemoTask>[];

  @override
  void initState() {
    super.initState();
    // This screen owns the 'tasks' doc: background merges announced by the
    // scheduler reconcile into SQLite + the visible list (same pattern as
    // NotesScreen for the note doc). The shell lives as long as the app.
    SyncScheduler.instance.addRemoteMergeListener(_onRemoteMerge);
    unawaited(_bootstrapTasks());
  }

  @override
  void dispose() {
    SyncScheduler.instance.removeRemoteMergeListener(_onRemoteMerge);
    super.dispose();
  }

  void _onRemoteMerge(String docId) {
    if (docId != CrdtManager.tasksDocId || !mounted) return;
    unawaited(_reconcileTasksFromCrdt());
  }

  /// Boot sequence for the tasks doc — the ORDER protects remote edits
  /// (same reasoning as NotesScreen._loadFromDatabase): pull first (the
  /// mirror below re-stamps local content as fresh ops, which would
  /// otherwise out-rank offline remote edits under LWW), then load,
  /// reconcile, mirror. syncNow is silent-offline (§4.2).
  Future<void> _bootstrapTasks() async {
    await SyncScheduler.instance.syncNow('home-entry');
    await _loadTasks();
    await _reconcileTasksFromCrdt();
    _mirrorTasksToCrdt();
  }

  /// Loads tasks from SQLite. Newest first (ORDER BY created_at DESC),
  /// which matches the UI rule "new tasks go on top". Row parsing is
  /// centralized in DemoTask.fromRow (incl. the v3 planner columns).
  Future<void> _loadTasks() async {
    final List<Map<String, Object?>> rows =
        await DatabaseHelper.instance.getTasks();
    if (!mounted) return;
    setState(() {
      _tasks
        ..clear()
        ..addAll(<DemoTask>[
          for (final Map<String, Object?> row in rows)
            DemoTask.fromRow(row),
        ]);
    });
  }

  /// Creates a task with its smart tags (WAVE 4). Optimistic UI first,
  /// then the background write with the JSON-encoded tags column.
  void _addTask(String title, List<String> tags) {
    final DemoTask task = DemoTask(title, tags: tags);
    // Optimistic UI first...
    setState(() => _tasks.insert(0, task));
    // ...then the background write (the row already carries its id and
    // created_at, so a reload produces the same order)...
    unawaited(DatabaseHelper.instance.insertTask(
      id: task.id,
      title: task.title,
      isCompleted: task.isCompleted,
      createdAt: task.createdAt,
      tags: tags,
    ));
    // ...and the CRDT mirror (whole-row op; the scheduler ships it).
    CrdtManager.instance
        .upsertTaskOp(task.id, task.toCrdtPayload());
  }

  /// Toggle now receives the TASK: the planner filters the list, so a
  /// list index no longer maps 1:1 onto [_tasks].
  void _toggleTask(DemoTask task) {
    setState(() => task.isCompleted = !task.isCompleted);
    unawaited(DatabaseHelper.instance.updateTaskCompletion(
      task.id,
      task.isCompleted,
    ));
    // Whole-row CRDT op — completion is just the newest version of the row.
    CrdtManager.instance.upsertTaskOp(task.id, task.toCrdtPayload());
  }

  /// Planner drag-and-drop: reschedule a task to another day (or out of
  /// the calendar with null). Offline-first (§4.2): the UI moves the card
  /// optimistically; if the SQLite write fails, the move reverts and the
  /// user hears about it — a silently lost drop would be worse.
  Future<void> _moveTask(DemoTask task, int? dayKey) async {
    if (task.dueDate == dayKey) return; // dropped back onto its own day
    final int? previous = task.dueDate;
    setState(() => task.dueDate = dayKey);
    try {
      await DatabaseHelper.instance.updateTaskDueDate(task.id, dayKey);
      // Success: ship the moved row to the relay (encrypted, E2EE).
      CrdtManager.instance.upsertTaskOp(task.id, task.toCrdtPayload());
    } on Object catch (e) {
      if (!mounted) return;
      setState(() => task.dueDate = previous); // revert on failure
      // Re-mirror the reverted row — dedup makes it a no-op unless an
      // earlier successful move already shipped the new value.
      CrdtManager.instance.upsertTaskOp(task.id, task.toCrdtPayload());
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Could not move the task — try again')),
      );
      debugPrint('[TASKS] move failed: $e');
    }
  }

  /// Applies remote task merges (CRDT doc → SQLite → the visible list).
  ///
  /// Rules mirror the notes reconcile: a row in the doc's live view wins
  /// (upserted into SQLite); a local task the doc TOMBSTONED is deleted;
  /// absence alone is NOT a delete — local-only tasks survive and get
  /// mirrored by [_mirrorTasksToCrdt].
  Future<void> _reconcileTasksFromCrdt() async {
    final List<Map<String, Object?>> live =
        CrdtManager.instance.tasksSnapshot();
    final Set<String> liveIds = <String>{
      for (final Map<String, Object?> row in live) row['id'] as String,
    };

    // Remote tombstones first: drop SQLite rows the merge layer deleted.
    for (final DemoTask task in List<DemoTask>.of(_tasks)) {
      if (!liveIds.contains(task.id) &&
          CrdtManager.instance.isTaskOpTombstoned(task.id)) {
        await DatabaseHelper.instance.deleteTask(task.id);
      }
    }

    // Upsert every live row (ConflictAlgorithm.replace = clean upsert).
    final int now = DateTime.now().millisecondsSinceEpoch;
    final List<DemoTask> merged = <DemoTask>[];
    for (final Map<String, Object?> row in live) {
      final String id = row['id'] as String;
      final List<String> tags = <String>[
        if ((row['tags'] as List<Object?>?) != null)
          for (final Object? t in row['tags'] as List<Object?>) '$t',
      ];
      await DatabaseHelper.instance.insertTask(
        id: id,
        title: row['title'] as String? ?? '',
        isCompleted: row['isCompleted'] == true,
        createdAt: row['createdAt'] as int? ?? now,
        category: row['category'] as String?,
        priority: (row['priority'] as int?) ?? 0,
        dueDate: row['dueDate'] as int?,
        tags: tags,
      );
      merged.add(DemoTask(
        row['title'] as String? ?? '',
        isCompleted: row['isCompleted'] == true,
        id: id,
        createdAt: row['createdAt'] as int? ?? now,
        category: row['category'] as String?,
        priority: (row['priority'] as int?) ?? 0,
        dueDate: row['dueDate'] as int?,
        tags: tags,
      ));
    }

    // Local-only tasks survive a pull (they are SQLite truth the doc does
    // not know yet) and are appended after the synced ones.
    final Set<String> mergedIds = <String>{for (final DemoTask t in merged) t.id};
    for (final DemoTask task in _tasks) {
      if (!mergedIds.contains(task.id) &&
          !liveIds.contains(task.id) &&
          !CrdtManager.instance.isTaskOpTombstoned(task.id)) {
        merged.add(task);
        mergedIds.add(task.id);
      }
    }

    if (!mounted) return;
    setState(() {
      _tasks
        ..clear()
        ..addAll(merged);
    });
  }

  /// Mirrors the whole visible list into the tasks doc as idempotent ops —
  /// the dedup inside CrdtManager turns this into a no-op for rows the doc
  /// already holds, so merely entering the screen never produces new bytes.
  void _mirrorTasksToCrdt() {
    for (final DemoTask task in _tasks) {
      CrdtManager.instance.upsertTaskOp(task.id, task.toCrdtPayload());
    }
  }

  void _onNavTap(SidebarNavItem item) {
    setState(() {
      _activeLabel = item.label;
      _activeModule = item.module;
    });
  }

  Widget _buildActiveScreen() {
    switch (_activeModule) {
      case AppModule.tasks:
        return TasksScreen(
          title: _activeLabel,
          tasks: _tasks,
          onAddTask: _addTask,
          onToggleTask: _toggleTask,
          onMenuTap: (task) {
            // Demo placeholder — wire to a context menu later.
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Menu: ${task.title}')),
            );
          },
          onMoveTask: _moveTask,
          // Smart-tag autocomplete straight from SQLite (WAVE 4).
          tagSuggester: (String query) =>
              DatabaseHelper.instance.getTaskTagSuggestions(query),
        );
      case AppModule.flashcards:
        // The flashcards screen owns its own DB loading + review writes.
        return const FlashcardsScreen();
      case AppModule.dictionary:
        // The dictionary screen owns its own DB loading, SRS writes and
        // the add-word form (same self-contained module pattern, §4.3).
        return const DictionaryScreen();
      case AppModule.notes:
        // The notes screen loads its note + blocks from SQLite on entry.
        return const NotesScreen();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Row(
        // stretch makes the sidebar and the content column fill the full
        // window height (the sidebar relies on this to draw its border).
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Fixed 260px navigation panel (agents.md, 2.6). A responsive
          // collapse into a drawer is a future improvement.
          AppSidebar(
            activeLabel: _activeLabel,
            onItemTap: _onNavTap,
          ),
          Expanded(
            child: SafeArea(
              child: AnimatedSwitcher(
                // Module switching motion: agents.md 2.8 pins module
                // transitions at 350ms ease-in-out.
                duration: const Duration(milliseconds: 350),
                switchInCurve: Curves.easeInOut,
                switchOutCurve: Curves.easeInOut,
                // Keyed by module: switching between task lists
                // (Inbox → Today) updates in place without a re-fade,
                // while a real module change cross-fades.
                child: KeyedSubtree(
                  key: ValueKey<AppModule>(_activeModule),
                  child: _buildActiveScreen(),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
