// Planner tests (WAVE 3): day filtering, the overdue marker, drag-and-drop
// reschedule semantics, weekly column expansion, and the graceful
// degradation of TaskCard's optional metadata chips.
//
// UI tests pump TasksScreen directly with an in-memory task list — the
// shell (HomeScreen) is not involved, so no SQLite is needed here; the
// persistence side of due_date is covered by database_migration_test.dart.

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:task_app/app_colors.dart';
import 'package:task_app/category_chip.dart';
import 'package:task_app/day_key.dart';
import 'package:task_app/priority_dot.dart';
import 'package:task_app/tasks_screen.dart';
import 'package:task_app/task_card.dart';

DemoTask _task(
  String title, {
  int? dueDate,
  int priority = 0,
  String? category,
  bool completed = false,
}) {
  return DemoTask(
    title,
    isCompleted: completed,
    priority: priority,
    category: category,
    dueDate: dueDate,
  );
}

Future<void> _pumpTasks(
  WidgetTester tester,
  List<DemoTask> tasks, {
  required ValueChanged<DemoTask> onToggle,
  required void Function(DemoTask task, int? dayKey) onMove,
}) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: TasksScreen(
        tasks: tasks,
        onAddTask: (_, __) {},
        onToggleTask: onToggle,
        onMenuTap: (_) {},
        onMoveTask: onMove,
      ),
    ),
  ));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('day strip selection filters the list to that exact day',
      (WidgetTester tester) async {
    final int today = dayKey(DateTime.now());
    DemoTask? toggled;
    await _pumpTasks(
      tester,
      <DemoTask>[
        _task('due today', dueDate: today),
        _task('due tomorrow', dueDate: today + kDayMs),
        _task('unscheduled'),
      ],
      onToggle: (DemoTask t) => toggled = t,
      onMove: (_, __) {},
    );

    // Default "All" filter shows everything.
    expect(find.text('due today'), findsOneWidget);
    expect(find.text('due tomorrow'), findsOneWidget);
    expect(find.text('unscheduled'), findsOneWidget);

    // Tap tomorrow's cell → only that day's task remains in the list.
    await tester.tap(find.byKey(ValueKey<String>('day-cell-${today + kDayMs}')));
    await tester.pumpAndSettle();
    expect(find.text('due tomorrow'), findsOneWidget);
    expect(find.text('due today'), findsNothing);
    expect(find.text('unscheduled'), findsNothing);

    // Back to All via the toolbar chip.
    await tester.tap(find.text('All'));
    await tester.pumpAndSettle();
    expect(find.text('unscheduled'), findsOneWidget);
  });

  testWidgets('overdue: filter chip picks past uncompleted tasks only, and '
      'the overdue day shows the error dot', (WidgetTester tester) async {
    final int today = dayKey(DateTime.now());
    await _pumpTasks(
      tester,
      <DemoTask>[
        _task('overdue work', dueDate: today - kDayMs),
        _task('done in the past', dueDate: today - kDayMs, completed: true),
        _task('future', dueDate: today + kDayMs),
      ],
      onToggle: (_) {},
      onMove: (_, __) {},
    );

    await tester.tap(find.text('Overdue'));
    await tester.pumpAndSettle();
    expect(find.text('overdue work'), findsOneWidget);
    expect(find.text('done in the past'), findsNothing,
        reason: 'completed tasks are never overdue');
    expect(find.text('future'), findsNothing);

    // The overdue day cell in the strip carries the ERROR dot (red), while
    // a day with open future work carries the sage dot.
    final Finder overdueCell =
        find.byKey(ValueKey<String>('day-cell-${today - kDayMs}'));
    expect(
      find.descendant(
        of: overdueCell,
        matching: find.byWidgetPredicate((Widget w) =>
            w is Container &&
            w.constraints?.maxWidth == 4 &&
            w.decoration is BoxDecoration &&
            (w.decoration! as BoxDecoration).color == AppColors.error),
      ),
      findsOneWidget,
    );
  });

  testWidgets('drag a task card onto another day cell → reschedule callback '
      'with the target day key', (WidgetTester tester) async {
    final int today = dayKey(DateTime.now());
    final int tomorrow = today + kDayMs;
    final List<(String, int?)> moves = <(String, int?)>[];
    await _pumpTasks(
      tester,
      <DemoTask>[_task('movable', dueDate: today)],
      onToggle: (_) {},
      onMove: (DemoTask task, int? day) => moves.add((task.title, day)),
    );

    final Finder card = find.text('movable');
    final Finder target = find.byKey(ValueKey<String>('day-cell-$tomorrow'));
    final Offset from = tester.getCenter(card);
    final Offset to = tester.getCenter(target);

    await tester.dragFrom(from, to - from);
    await tester.pumpAndSettle();

    expect(moves, hasLength(1));
    expect(moves.first.$1, 'movable');
    expect(moves.first.$2, tomorrow);
  });

  testWidgets('weekly column tap expands that day into the daily list',
      (WidgetTester tester) async {
    final int today = dayKey(DateTime.now());
    final int friday = dayKey(mondayOf(DateTime.now())) + 4 * kDayMs;
    await _pumpTasks(
      tester,
      <DemoTask>[_task('friday thing', dueDate: friday)],
      onToggle: (_) {},
      onMove: (_, __) {},
    );

    await tester.tap(find.text('Week'));
    await tester.pumpAndSettle();
    // The grid replaced the strip.
    expect(find.byKey(ValueKey<String>('week-col-$friday')), findsOneWidget);

    await tester.tap(find.byKey(ValueKey<String>('week-col-$friday')));
    await tester.pumpAndSettle();
    // Back in day mode, filtered to Friday.
    expect(find.text('friday thing'), findsOneWidget);
  });

  testWidgets('TaskCard metadata chips appear only when data is present',
      (WidgetTester tester) async {
    final int today = dayKey(DateTime.now());

    // Plain task — no chips at all (the historical 56px row).
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: TaskCard(
          title: 'plain',
          isCompleted: false,
          onTap: () {},
        ),
      ),
    ));
    expect(find.byType(CategoryChip), findsNothing);
    expect(find.byType(PriorityDot), findsNothing);

    // Fully-loaded task — dot + category + due chip in one row.
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Column(
          children: <Widget>[
            TaskCard(
              title: 'loaded',
              isCompleted: false,
              dueDate: today - kDayMs, // past + uncompleted → overdue style
              category: 'work',
              priority: 3,
            ),
          ],
        ),
      ),
    ));
    expect(find.byType(PriorityDot), findsOneWidget);
    expect(find.text('work'), findsOneWidget);
    expect(find.text('Today'), findsNothing); // past date → "24 Nov" style
    expect(find.text(formatDayKey(today - kDayMs)), findsOneWidget);
    // The overdue chip carries the semantic error color.
    final Text dueText = tester.widget<Text>(
      find.text(formatDayKey(today - kDayMs)),
    );
    expect(dueText.style?.color, AppColors.error);

    // Today's due date is labeled "Today", in the calm tertiary color.
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: TaskCard(
          title: 'today task',
          isCompleted: false,
          dueDate: today,
        ),
      ),
    ));
    final Text todayText = tester.widget<Text>(find.text('Today'));
    expect(todayText.style?.color, AppColors.textTertiary);
  });

  testWidgets('priority dot collapses for level 0 and tints per semantic '
      'tokens', (WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: Row(children: <Widget>[PriorityDot(priority: 0)])),
    ));
    expect(find.byType(PriorityDot), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(PriorityDot),
        matching: find.byType(Container),
      ),
      findsNothing,
      reason: 'level 0 renders the collapsed SizedBox, no dot',
    );

    for (final (int level, Color expected) in <(int, Color)>[
      (1, AppColors.success),
      (2, AppColors.warning),
      (3, AppColors.error),
    ]) {
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Row(children: <Widget>[PriorityDot(priority: level)]),
        ),
      ));
      final Finder dot = find.descendant(
        of: find.byType(PriorityDot),
        matching: find.byWidgetPredicate((Widget w) =>
            w is Container &&
            (w.decoration as BoxDecoration?)?.shape == BoxShape.circle &&
            (w.decoration as BoxDecoration?)?.color == expected),
      );
      expect(dot, findsOneWidget, reason: 'priority level $level');
    }
  });
}
