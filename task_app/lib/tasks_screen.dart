import 'dart:convert';

import 'package:flutter/material.dart';

import 'app_colors.dart';
import 'category_chip.dart';
import 'day_key.dart';
import 'priority_dot.dart';
import 'task_card.dart';
import 'task_input.dart';

// Shared tokens (mirrors the other widget files; file-local by design).
const String _kFontFamily = 'Manrope';
const Duration _kAnimationDuration = Duration(milliseconds: 200);

/// Day-strip geometry: 48px cells keep seven days inside the content
/// column (7 visible per the brief) with room to scroll further.
const double _kDayCellWidth = 48;
const double _kTodayCircleSize = 32;

/// How many days the strip exposes: 3 back (so overdue days are visible
/// without scrolling) + 27 forward.
const int _kStripDays = 30;

/// Monotonic id generator for tasks created in this session (no external
/// packages); tasks restored from SQLite arrive with their stored id.
int _taskIdCounter = 0;

String _generateTaskId() {
  _taskIdCounter += 1;
  return 'task-$_taskIdCounter-${DateTime.now().microsecondsSinceEpoch}';
}

/// Task model for the whole app (shell list + planner + cards).
///
/// [id]/[createdAt] back the SQLite `tasks` table; the planner fields
/// (schema v3) are mutable because the UI mutates them optimistically and
/// persists right after (drag-and-drop moves [dueDate], the tag editor
/// replaces [tags]).
class DemoTask {
  DemoTask(
    this.title, {
    this.isCompleted = false,
    String? id,
    int? createdAt,
    this.category,
    this.priority = 0,
    this.dueDate,
    List<String>? tags,
  })  : id = id ?? _generateTaskId(),
        createdAt = createdAt ?? DateTime.now().millisecondsSinceEpoch,
        tags = tags ?? const <String>[];

  /// SQLite row → model. Centralizes the column mapping so the shell and
  /// tests never duplicate the parsing (and JSON tag cells fail safe to
  /// an empty list instead of crashing a load).
  factory DemoTask.fromRow(Map<String, Object?> row) {
    List<String> tags = const <String>[];
    final Object? rawTags = row['tags'];
    if (rawTags is String && rawTags.isNotEmpty) {
      try {
        final Object? decoded = jsonDecode(rawTags);
        if (decoded is List) {
          tags = <String>[for (final Object? t in decoded) t as String];
        }
      } catch (_) {
        tags = const <String>[]; // corrupted cell → neutral empty list
      }
    }
    return DemoTask(
      row['title'] as String? ?? '',
      isCompleted: (row['is_completed'] as int? ?? 0) == 1,
      id: row['id'] as String?,
      createdAt: row['created_at'] as int?,
      category: row['category'] as String?,
      priority: row['priority'] as int? ?? 0,
      dueDate: row['due_date'] as int?,
      tags: tags,
    );
  }

  /// Stable identity — the primary key in the `tasks` table.
  final String id;
  final String title;
  bool isCompleted;

  /// Epoch ms; the shell orders the list by it (newest first).
  final int createdAt;

  /// Schema v3 planner fields.
  String? category;

  /// 0=none, 1=low, 2=medium, 3=high (see [AppColors.priorityColor]).
  int priority;

  /// Local-midnight day key ([dayKey]) or null when unscheduled — this is
  /// what the daily/weekly planners read and what drag-and-drop rewrites.
  int? dueDate;

  /// Smart tags (WAVE 4), stored as a JSON array in `tasks.tags`.
  List<String> tags;

  /// Full-row CRDT payload (WAVE 6): one op per mutation carries the whole
  /// row, so replicas converge on the newest version of the TASK as a
  /// unit — no field-level merge races between toggle/move/tag edits.
  Map<String, Object?> toCrdtPayload() => <String, Object?>{
        'title': title,
        'isCompleted': isCompleted,
        'createdAt': createdAt,
        'category': category,
        'priority': priority,
        'dueDate': dueDate,
        'tags': tags,
      };
}

/// Which slice of the list the planner shows.
enum _TaskFilter { all, today, overdue, day }

/// Daily strip vs weekly grid.
enum _PlannerMode { day, week }

/// Tasks module screen: input row + planner + task card list.
///
/// The task DATA still lives in the shell (loaded from SQLite there), so
/// module switching and restarts do not lose it; this screen owns only
/// VIEW state (mode / filter / selected day). The list itself is reused —
/// the planner filters and re-orders the same TaskCard widgets instead of
/// forking a second task widget (agents.md §4.3: one interface).
class TasksScreen extends StatefulWidget {
  const TasksScreen({
    super.key,
    this.title = 'Tasks',
    required this.tasks,
    required this.onAddTask,
    required this.onToggleTask,
    required this.onMenuTap,
    required this.onMoveTask,
    this.tagSuggester,
  });

  /// Header label — mirrors the active sidebar item ("Today", "Inbox", …).
  final String title;
  final List<DemoTask> tasks;

  /// Fires with the parsed (title, tags) pair from [TaskInput].
  final void Function(String title, List<String> tags) onAddTask;

  /// Toggled by the checkbox. Receives the TASK (not an index): the
  /// planner filters the list, so indices no longer map 1:1 to the shell.
  final ValueChanged<DemoTask> onToggleTask;
  final ValueChanged<DemoTask> onMenuTap;

  /// Drag-and-drop reschedule: called with the target day's key, or null
  /// when the task is dropped on "no day". The shell persists it.
  final void Function(DemoTask task, int? dayKey) onMoveTask;

  /// Smart-tag autocomplete source (SQLite-backed; see [TaskInput]).
  final Future<Set<String>> Function(String query)? tagSuggester;

  @override
  State<TasksScreen> createState() => _TasksScreenState();
}

class _TasksScreenState extends State<TasksScreen> {
  _PlannerMode _mode = _PlannerMode.day;
  _TaskFilter _filter = _TaskFilter.all;

  /// Day the strip highlights / the list filters on (day mode).
  int _selectedDayKey = dayKey(DateTime.now());

  /// Active tag filter (WAVE 4): set by tapping a tag chip on a card,
  /// cleared by tapping it again or tapping the toolbar chip.
  String? _activeTag;

  int get _todayKey => dayKey(DateTime.now());

  /// Tasks grouped by their due-date day key (uncompleted AND completed —
  /// the strip counts everything scheduled; the list may filter further).
  Map<int, List<DemoTask>> get _tasksByDay {
    final Map<int, List<DemoTask>> byDay = <int, List<DemoTask>>{};
    for (final DemoTask task in widget.tasks) {
      final int? due = task.dueDate;
      if (due == null) continue;
      byDay.putIfAbsent(due, () => <DemoTask>[]).add(task);
    }
    return byDay;
  }

  /// The slice the current toolbar state selects.
  List<DemoTask> get _visibleTasks {
    // Tag filter first (composes with the day/filters below).
    Iterable<DemoTask> tasks = widget.tasks;
    if (_activeTag != null) {
      tasks = tasks.where(
          (DemoTask t) => t.tags.contains(_activeTag));
    }
    switch (_filter) {
      case _TaskFilter.all:
        return tasks.toList();
      case _TaskFilter.today:
        return <DemoTask>[
          for (final DemoTask t in tasks)
            if (t.dueDate != null && t.dueDate == _todayKey) t,
        ];
      case _TaskFilter.overdue:
        return <DemoTask>[
          for (final DemoTask t in tasks)
            if (t.dueDate != null &&
                t.dueDate! < _todayKey &&
                !t.isCompleted)
              t,
        ];
      case _TaskFilter.day:
        return <DemoTask>[
          for (final DemoTask t in tasks)
            if (t.dueDate == _selectedDayKey) t,
        ];
    }
  }

  /// Tap a tag chip on a card → filter by it; tap again → clear (the
  /// toggle behavior from the brief).
  void _toggleTagFilter(String tag) {
    setState(() => _activeTag = _activeTag == tag ? null : tag);
  }

  void _selectDay(int key) {
    setState(() {
      _mode = _PlannerMode.day;
      _filter = _TaskFilter.day;
      _selectedDayKey = key;
    });
  }

  @override
  Widget build(BuildContext context) {
    final List<DemoTask> visible = _visibleTasks;
    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Module H2 in the tasks accent color (sage green #6B8E5B),
          // per the design-system rule for module headings.
          Text(
            widget.title,
            style: const TextStyle(
              fontFamily: 'Instrument Serif',
              fontSize: 24,
              fontWeight: FontWeight.w600,
              color: AppColors.accentTasks,
            ),
          ),
          const SizedBox(height: 16),
          TaskInput(
            onSubmit: widget.onAddTask,
            tagSuggester: widget.tagSuggester,
          ),
          const SizedBox(height: 16),
          _PlannerToolbar(
            mode: _mode,
            filter: _filter,
            activeTag: _activeTag,
            onModeChanged: (_PlannerMode m) => setState(() => _mode = m),
            onFilterChanged: (_TaskFilter f) =>
                setState(() => _filter = f),
            onClearTag: () => setState(() => _activeTag = null),
          ),
          const SizedBox(height: 12),
          if (_mode == _PlannerMode.day)
            DayStrip(
              todayKey: _todayKey,
              selectedDayKey: _selectedDayKey,
              tasksByDay: _tasksByDay,
              onDayTap: _selectDay,
              onTaskDropped: widget.onMoveTask,
            )
          else
            _WeekGrid(
              todayKey: _todayKey,
              selectedDayKey: _selectedDayKey,
              tasksByDay: _tasksByDay,
              onColumnTap: _selectDay,
              onTaskDropped: widget.onMoveTask,
            ),
          const SizedBox(height: 12),
          if (visible.isEmpty)
            const _PlannerEmptyState()
          else
            _TaskList(
              tasks: visible,
              onToggleTask: widget.onToggleTask,
              onMenuTap: widget.onMenuTap,
              onMoveTask: widget.onMoveTask,
              onTagTap: _toggleTagFilter,
            ),
        ],
      ),
    );
  }
}

/// Toolbar row: Day/Week switch + All/Today/Overdue filters, all rendered
/// with [CategoryChip] in the tasks accent (Caption chips per §2.2/§2.9 —
/// the same chip language everywhere, no bespoke button styles).
class _PlannerToolbar extends StatelessWidget {
  const _PlannerToolbar({
    required this.mode,
    required this.filter,
    required this.onModeChanged,
    required this.onFilterChanged,
    this.activeTag,
    this.onClearTag,
  });

  final _PlannerMode mode;
  final _TaskFilter filter;
  final ValueChanged<_PlannerMode> onModeChanged;
  final ValueChanged<_TaskFilter> onFilterChanged;

  /// The active tag filter (WAVE 4), rendered as a selected chip that
  /// clears on tap — so the user always sees WHY the list is short.
  final String? activeTag;
  final VoidCallback? onClearTag;

  @override
  Widget build(BuildContext context) {
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        CategoryChip(
          label: 'Day',
          color: AppColors.accentTasks,
          selected: mode == _PlannerMode.day,
          onTap: () => onModeChanged(_PlannerMode.day),
        ),
        CategoryChip(
          label: 'Week',
          color: AppColors.accentTasks,
          selected: mode == _PlannerMode.week,
          onTap: () => onModeChanged(_PlannerMode.week),
        ),
        const SizedBox(width: 8),
        CategoryChip(
          label: 'All',
          color: AppColors.accentTasks,
          selected: filter == _TaskFilter.all,
          onTap: () => onFilterChanged(_TaskFilter.all),
        ),
        CategoryChip(
          label: 'Today',
          color: AppColors.accentTasks,
          selected: filter == _TaskFilter.today,
          onTap: () => onFilterChanged(_TaskFilter.today),
        ),
        CategoryChip(
          label: 'Overdue',
          color: AppColors.error,
          selected: filter == _TaskFilter.overdue,
          onTap: () => onFilterChanged(_TaskFilter.overdue),
        ),
        if (activeTag != null) ...[
          const SizedBox(width: 8),
          CategoryChip(
            label: activeTag!,
            showHash: true,
            color: AppColors.accentTasks,
            selected: true,
            onTap: onClearTag,
          ),
        ],
      ],
    );
  }
}

/// One strip cell's dot state: hasTasks (sage dot) vs overdue (error dot).
/// Overdue wins the dot color — a past day with uncompleted work must read
/// as a warning even when today's dot would be sage.
class DayStrip extends StatelessWidget {
  const DayStrip({
    super.key,
    required this.todayKey,
    required this.selectedDayKey,
    required this.tasksByDay,
    required this.onDayTap,
    required this.onTaskDropped,
    this.dayCount = _kStripDays,
    this.startOffsetDays = -3,
  });

  final int todayKey;
  final int selectedDayKey;
  final Map<int, List<DemoTask>> tasksByDay;
  final ValueChanged<int> onDayTap;

  /// Drag-and-drop reschedule target (Dart Frog-free: pure Draggable).
  final void Function(DemoTask task, int? dayKey) onTaskDropped;

  final int dayCount;
  final int startOffsetDays;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 76,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        itemCount: dayCount,
        separatorBuilder: (_, __) => const SizedBox(width: 4),
        itemBuilder: (context, index) {
          final int key = todayKey + (startOffsetDays + index) * kDayMs;
          return _DayCell(
            key: ValueKey<String>('day-cell-$key'),
            dayKey: key,
            todayKey: todayKey,
            selected: key == selectedDayKey,
            stat: _DayStat.forDay(tasksByDay[key], key, todayKey),
            onTap: () => onDayTap(key),
            onTaskDropped: onTaskDropped,
          );
        },
      ),
    );
  }
}

/// Per-day summary the strip needs: is anything scheduled / overdue here.
class _DayStat {
  const _DayStat({required this.hasOpenTasks, required this.overdue});

  final bool hasOpenTasks;
  final bool overdue;

  factory _DayStat.forDay(List<DemoTask>? tasks, int key, int todayKey) {
    final bool past = key < todayKey;
    bool open = false;
    bool overdue = false;
    for (final DemoTask t in tasks ?? const <DemoTask>[]) {
      if (t.isCompleted) continue;
      open = true;
      if (past) overdue = true;
    }
    return _DayStat(hasOpenTasks: open, overdue: overdue);
  }
}

class _DayCell extends StatelessWidget {
  const _DayCell({
    super.key, // ValueKey('day-cell-<epoch>') — tests target cells by it
    required this.dayKey,
    required this.todayKey,
    required this.selected,
    required this.stat,
    required this.onTap,
    required this.onTaskDropped,
  });

  final int dayKey;
  final int todayKey;
  final bool selected;
  final _DayStat stat;
  final VoidCallback onTap;
  final void Function(DemoTask task, int? dayKey) onTaskDropped;

  @override
  Widget build(BuildContext context) {
    final DateTime day = dayFromKey(dayKey);
    final bool isToday = dayKey == todayKey;

    return GestureDetector(
      onTap: onTap,
      child: DragTarget<DemoTask>(
        onWillAcceptWithDetails: (DragTargetDetails<DemoTask> d) =>
            d.data != null,
        onAcceptWithDetails: (DragTargetDetails<DemoTask> d) =>
            onTaskDropped(d.data, dayKey),
        builder: (context, candidates, _) {
          final bool hovered = candidates.isNotEmpty;
          return AnimatedContainer(
            duration: _kAnimationDuration,
            curve: Curves.easeOut,
            width: _kDayCellWidth,
            decoration: BoxDecoration(
              // Hovering a drag over a cell tints it — the drop target is
              // discoverable without any extra chrome.
              color: hovered ? AppColors.surfaceHover : Colors.transparent,
              borderRadius: BorderRadius.circular(12), // radius-md
            ),
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Column(
              children: [
                Text(
                  kWeekdayLabels[day.weekday - 1],
                  style: const TextStyle(
                    fontFamily: _kFontFamily,
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    height: 1.3,
                    color: AppColors.textTertiary,
                  ),
                ),
                const SizedBox(height: 4),
                Container(
                  width: _kTodayCircleSize,
                  height: _kTodayCircleSize,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    // TODAY: filled with the tasks accent (sage).
                    color: isToday ? AppColors.accentTasks : null,
                    // Selected (non-today): an accent ring instead.
                    border: selected && !isToday
                        ? Border.all(color: AppColors.accentTasks)
                        : null,
                  ),
                  child: Text(
                    '${day.day}',
                    style: TextStyle(
                      fontFamily: _kFontFamily,
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      height: 1.4,
                      color: isToday
                          ? Colors.white
                          : (selected
                              ? AppColors.accentTasks
                              : AppColors.textPrimary),
                    ),
                  ),
                ),
                const SizedBox(height: 4),
                // The tiny status dot under the number: error for overdue
                // days, sage when something is scheduled, absent otherwise.
                SizedBox(
                  height: 4,
                  child: stat.hasOpenTasks || stat.overdue
                      ? Container(
                          width: 4,
                          height: 4,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: stat.overdue
                                ? AppColors.error
                                : AppColors.accentTasks,
                          ),
                        )
                      : null,
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// Weekly grid: Mon–Sun columns for the week of [selectedDayKey] (clamped
/// to today's week on first build — the planner starts "now"). Tap a
/// column to expand it into the daily list; drop a task on a column to
/// reschedule it to that day.
class _WeekGrid extends StatelessWidget {
  const _WeekGrid({
    required this.todayKey,
    required this.selectedDayKey,
    required this.tasksByDay,
    required this.onColumnTap,
    required this.onTaskDropped,
  });

  final int todayKey;
  final int selectedDayKey;
  final Map<int, List<DemoTask>> tasksByDay;
  final ValueChanged<int> onColumnTap;
  final void Function(DemoTask task, int? dayKey) onTaskDropped;

  @override
  Widget build(BuildContext context) {
    final int monday = dayKey(mondayOf(dayFromKey(selectedDayKey)));
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < 7; i++) ...[
          if (i > 0) const SizedBox(width: 4),
          Expanded(
            child: _WeekColumn(
              key: ValueKey<String>('week-col-${monday + i * kDayMs}'),
              dayKey: monday + i * kDayMs,
              todayKey: todayKey,
              selected: monday + i * kDayMs == selectedDayKey,
              tasks: tasksByDay[monday + i * kDayMs] ?? const <DemoTask>[],
              onTap: () => onColumnTap(monday + i * kDayMs),
              onTaskDropped: onTaskDropped,
            ),
          ),
        ],
      ],
    );
  }
}

class _WeekColumn extends StatelessWidget {
  const _WeekColumn({
    super.key, // ValueKey('week-col-<epoch>') — tests target columns by it
    required this.dayKey,
    required this.todayKey,
    required this.selected,
    required this.tasks,
    required this.onTap,
    required this.onTaskDropped,
  });

  static const int _kMaxVisibleTasks = 3;

  final int dayKey;
  final int todayKey;
  final bool selected;
  final List<DemoTask> tasks;
  final VoidCallback onTap;
  final void Function(DemoTask task, int? dayKey) onTaskDropped;

  @override
  Widget build(BuildContext context) {
    final DateTime day = dayFromKey(dayKey);
    final bool isToday = dayKey == todayKey;
    final bool overdue = tasks.any(
        (DemoTask t) => !t.isCompleted && dayKey < todayKey);
    final List<DemoTask> shown = tasks.take(_kMaxVisibleTasks).toList();
    final int overflow = tasks.length - shown.length;

    return GestureDetector(
      onTap: onTap,
      child: DragTarget<DemoTask>(
        onWillAcceptWithDetails: (DragTargetDetails<DemoTask> d) =>
            d.data != null,
        onAcceptWithDetails: (DragTargetDetails<DemoTask> d) =>
            onTaskDropped(d.data, dayKey),
        builder: (context, candidates, _) {
          final bool hovered = candidates.isNotEmpty;
          return AnimatedContainer(
            duration: _kAnimationDuration,
            curve: Curves.easeOut,
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: hovered
                  ? AppColors.surfaceHover
                  : (selected ? AppColors.surfaceHover : Colors.transparent),
              borderRadius: BorderRadius.circular(12), // radius-md
              border: selected
                  ? Border.all(color: AppColors.accentTasks)
                  : null,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (overdue) ...[
                      Container(
                        width: 4,
                        height: 4,
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          color: AppColors.error,
                        ),
                      ),
                      const SizedBox(width: 4),
                    ],
                    Text(
                      kWeekdayLabels[day.weekday - 1],
                      style: TextStyle(
                        fontFamily: _kFontFamily,
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        height: 1.3,
                        color: isToday
                            ? AppColors.accentTasks
                            : AppColors.textTertiary,
                      ),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      '${day.day}',
                      style: TextStyle(
                        fontFamily: _kFontFamily,
                        fontSize: 11,
                        fontWeight: FontWeight.w500,
                        height: 1.3,
                        color: isToday
                            ? AppColors.accentTasks
                            : AppColors.textSecondary,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                for (final DemoTask t in shown)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 6, vertical: 4),
                      decoration: BoxDecoration(
                        color: AppColors.surfaceCard,
                        borderRadius: BorderRadius.circular(8), // radius-sm
                        border: Border.all(color: AppColors.divider),
                      ),
                      child: Row(
                        children: [
                          if (t.priority > 0) ...[
                            PriorityDot(priority: t.priority, size: 6),
                            const SizedBox(width: 4),
                          ],
                          Expanded(
                            child: Text(
                              t.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontFamily: _kFontFamily,
                                fontSize: 11,
                                fontWeight: FontWeight.w500,
                                height: 1.3,
                                color: AppColors.textSecondary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                if (overflow > 0)
                  Text(
                    '+$overflow more',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontFamily: _kFontFamily,
                      fontSize: 11,
                      fontWeight: FontWeight.w500,
                      height: 1.3,
                      color: AppColors.textTertiary,
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// The filtered task list. Every card is wrapped in a [Draggable] so it
/// can be dropped onto any planner day (strip cell or weekly column).
class _TaskList extends StatelessWidget {
  const _TaskList({
    required this.tasks,
    required this.onToggleTask,
    required this.onMenuTap,
    required this.onMoveTask,
    required this.onTagTap,
  });

  final List<DemoTask> tasks;
  final ValueChanged<DemoTask> onToggleTask;
  final ValueChanged<DemoTask> onMenuTap;
  final void Function(DemoTask task, int? dayKey) onMoveTask;
  final ValueChanged<String> onTagTap;

  @override
  Widget build(BuildContext context) {
    return ListView.separated(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      itemCount: tasks.length,
      padding: EdgeInsets.zero,
      separatorBuilder: (_, __) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final DemoTask task = tasks[index];
        return Draggable<DemoTask>(
          data: task,
          // Drag ghost: the same card lifted by the §2.8 drag motion —
          // scale 1.02 + shadow-lg — inside a fixed-width box so the
          // overlay gives the Row a bounded width to lay out in.
          feedback: _DragGhost(task: task),
          // The source row dims while its ghost is flying: the user sees
          // exactly which card is being moved.
          childWhenDragging: Opacity(
            opacity: 0.4,
            child: TaskCard(
              title: task.title,
              isCompleted: task.isCompleted,
              dueDate: task.dueDate,
              category: task.category,
              priority: task.priority,
              tags: task.tags,
            ),
          ),
          child: TaskCard(
            title: task.title,
            isCompleted: task.isCompleted,
            dueDate: task.dueDate,
            category: task.category,
            priority: task.priority,
            tags: task.tags,
            onTap: () => onToggleTask(task),
            onMenuTap: () => onMenuTap(task),
            onTagTap: onTagTap,
          ),
        );
      },
    );
  }
}

/// Drag ghost per §2.8 ("перетаскивание: 4px lift + shadow-lg + scale
/// 1.02"): the scale is the lift, the shadow communicates elevation, and
/// the 200ms-feel comes from the pointer itself (no delay animations).
class _DragGhost extends StatelessWidget {
  const _DragGhost({required this.task});

  final DemoTask task;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: 360,
      child: Transform.scale(
        scale: 1.02,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(16), // radius-lg
            boxShadow: AppShadows.lg,
          ),
          child: TaskCard(
            title: task.title,
            isCompleted: task.isCompleted,
            dueDate: task.dueDate,
            category: task.category,
            priority: task.priority,
            tags: task.tags,
          ),
        ),
      ),
    );
  }
}

/// Empty state for the current filter — a quiet caption, never a dead end.
class _PlannerEmptyState extends StatelessWidget {
  const _PlannerEmptyState();

  @override
  Widget build(BuildContext context) {
    return const Padding(
      padding: EdgeInsets.symmetric(vertical: 24),
      child: Text(
        'Nothing here yet — add a task or pick another day.',
        textAlign: TextAlign.center,
        style: TextStyle(
          fontFamily: 'Manrope',
          fontSize: 15,
          fontWeight: FontWeight.w400,
          height: 1.5,
          color: AppColors.textTertiary,
        ),
      ),
    );
  }
}
