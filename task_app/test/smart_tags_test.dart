// Smart tags tests (WAVE 4): the input grammar (comma/space separated,
// '#' optional, lowercased), the autocomplete suggestion flow, and the
// tag-filter toggle on the planner list. The SQL suggestion source is
// exercised against a real (hermetic) SQLite file.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' show databaseFactory;
import 'package:task_app/database_factory.dart';
import 'package:task_app/database_helper.dart';
import 'package:task_app/task_input.dart';
import 'package:task_app/tasks_screen.dart';

Future<void> _pumpInput(
  WidgetTester tester,
  List<String> Function() knownTags,
  ValueChanged2 onSubmitted,
) async {
  await tester.pumpWidget(MaterialApp(
    home: Scaffold(
      body: Column(children: <Widget>[
        TaskInput(
          // The suggester stands in for the SQLite LIKE query — the DB
          // itself is covered by the last test in this file.
          tagSuggester: (String query) async => <String>{
            for (final String t in knownTags())
              if (t.contains(query.toLowerCase())) t,
          },
          onSubmit: onSubmitted,
        ),
      ]),
    ),
  ));
  await tester.pumpAndSettle();
}

typedef ValueChanged2 = void Function(String title, List<String> tags);

void main() {
  testWidgets('tag grammar: spaces, commas, optional #, lowercased',
      (WidgetTester tester) async {
    final List<(String, List<String>)> submitted = <(String, List<String>)>[];
    await _pumpInput(
      tester,
      () => const <String>[],
      (String title, List<String> tags) => submitted.add((title, tags)),
    );

    await tester.enterText(
        find.byType(TextField).first, 'Buy oat milk');
    await tester.enterText(
        find.byType(TextField).last, '#Groceries, home  Cleaning');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    expect(submitted, hasLength(1));
    expect(submitted.first.$1, 'Buy oat milk');
    expect(submitted.first.$2, <String>['groceries', 'home', 'cleaning']);
    // Fields are cleared for the next entry.
    expect(
      tester.widget<TextField>(find.byType(TextField).first)
          .controller!
          .text,
      isEmpty,
    );
  });

  testWidgets('autocomplete suggests existing tags while typing and '
      'completes the token on tap', (WidgetTester tester) async {
    final List<String> known = <String>['errands', 'errands-car', 'home'];
    final List<(String, List<String>)> submitted = <(String, List<String>)>[];
    await _pumpInput(
      tester,
      () => known,
      (String title, List<String> tags) => submitted.add((title, tags)),
    );

    await tester.enterText(find.byType(TextField).last, 'err');
    // Wait out the 200ms suggest debounce.
    await tester.pump(const Duration(milliseconds: 250));

    // Both matching tags are offered…
    expect(find.text('#errands'), findsOneWidget);
    expect(find.text('#errands-car'), findsOneWidget);
    expect(find.text('#home'), findsNothing);

    // …tapping one completes the token in place.
    await tester.tap(find.text('#errands-car'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField).last)
          .controller!
          .text,
      'errands-car ',
    );

    // Enter with a completed tag field submits the parsed pair.
    await tester.enterText(find.byType(TextField).first, 'Repair the bike');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(submitted, hasLength(1));
    expect(submitted.first.$2, <String>['errands-car']);
  });

  testWidgets('tapping a tag chip on a card toggles the tag filter',
      (WidgetTester tester) async {
    final int today = DateTime.now().millisecondsSinceEpoch;
    final DemoTask a = DemoTask('Groceries run',
        tags: <String>['errands'], dueDate: null);
    final DemoTask b = DemoTask('Plan the sprint',
        tags: <String>['work', 'planning'], dueDate: null);
    final DemoTask c = DemoTask('No tags at all');

    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: TasksScreen(
          tasks: <DemoTask>[a, b, c],
          onAddTask: (_, __) {},
          onToggleTask: (_) {},
          onMenuTap: (_) {},
          onMoveTask: (_, __) {},
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Groceries run'), findsOneWidget);
    expect(find.text('Plan the sprint'), findsOneWidget);
    expect(find.text('No tags at all'), findsOneWidget);

    // Tap the '#errands' chip on card A → the list filters to it.
    await tester.tap(find.text('#errands'));
    await tester.pumpAndSettle();
    expect(find.text('Groceries run'), findsOneWidget);
    expect(find.text('Plan the sprint'), findsNothing);
    expect(find.text('No tags at all'), findsNothing);
    // The toolbar mirrors the active filter as a selected chip.
    expect(find.text('#errands'), findsNWidgets(2)); // card + toolbar

    // Tap again (the toolbar chip) → filter clears, everything is back.
    await tester.tap(find.text('#errands').last);
    await tester.pumpAndSettle();
    expect(find.text('No tags at all'), findsOneWidget);
  });

  test('SQLite tag suggestions use a case-insensitive LIKE over the tags '
      'column', () async {
    await installDatabaseFactory();
    final dir =
        await Directory.systemTemp.createTemp('task_app_tags_test_db');
    await databaseFactory.setDatabasesPath(dir.path);
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } on FileSystemException {
        // Ignore AV/lock noise on teardown.
      }
    });

    final DatabaseHelper helper = DatabaseHelper.instance;
    await helper.insertTask(
      id: 'tag-1',
      title: 'one',
      isCompleted: false,
      createdAt: 1,
      tags: <String>['Errands', 'home'],
    );
    await helper.insertTask(
      id: 'tag-2',
      title: 'two',
      isCompleted: false,
      createdAt: 2,
      tags: <String>['house-project'],
    );

    expect(
        await helper.getTaskTagSuggestions('err'), <String>{'Errands'});
    expect(
        await helper.getTaskTagSuggestions('HOU'),
        <String>{'house-project'},
        reason: 'the LIKE hits the lowercase JSON payload');
    expect(await helper.getTaskTagSuggestions('  '), isEmpty);
  });
}
