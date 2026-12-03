// Smoke test for the app shell.
//
// The app is SQLite-backed: HomeScreen loads its task list from
// DatabaseHelper in initState, and sqflite's platform plugin does not exist
// inside the Flutter test environment (MissingPluginException). The
// production bootstrap (database_factory.dart) swaps in the FFI driver on
// non-web native platforms, so calling it here gives the tests the same
// setup the Windows/Linux app gets — against a throwaway on-disk database.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common/sqflite.dart' show databaseFactory;
import 'package:task_app/app_sidebar.dart';
import 'package:task_app/database_factory.dart';

import 'package:task_app/main.dart';

void main() {
  setUpAll(() async {
    await installDatabaseFactory();
    // Hermetic: point the databases path at a temp directory that is
    // deleted afterwards, so the test never reads (or leaves behind) a
    // real 'knowledge_app.db'.
    final Directory dir =
        await Directory.systemTemp.createTemp('task_app_test_db');
    await databaseFactory.setDatabasesPath(dir.path);
    addTearDown(() => dir.delete(recursive: true));
  });

  testWidgets('shell renders sidebar navigation and the tasks screen',
      (WidgetTester tester) async {
    await tester.pumpWidget(const TaskApp());
    // Let initState's async DB load (and the setState it triggers) settle.
    await tester.pump();

    // Sidebar items (app_sidebar.dart _items) are always visible. The find
    // is scoped to the sidebar because the active screen's title reuses the
    // nav label ('Today' renders both there and as the tasks screen header).
    Finder sidebarItem(String label) => find.descendant(
          of: find.byType(AppSidebar),
          matching: find.text(label),
        );
    expect(sidebarItem('Inbox'), findsOneWidget);
    expect(sidebarItem('Today'), findsOneWidget);
    expect(sidebarItem('Upcoming'), findsOneWidget);
    expect(sidebarItem('Someday'), findsOneWidget);
    expect(sidebarItem('Flashcards'), findsOneWidget);
    expect(sidebarItem('Notes'), findsOneWidget);
  });

  testWidgets('tapping a nav item switches the active module',
      (WidgetTester tester) async {
    await tester.pumpWidget(const TaskApp());
    await tester.pump();

    // 'Today' is both the initial nav item's label and its screen title, so
    // the switch below targets a DIFFERENT module to prove state changed.
    await tester.tap(find.descendant(
      of: find.byType(AppSidebar),
      matching: find.text('Notes'),
    ));
    await tester.pumpAndSettle();

    // NotesScreen's demo note title only exists inside that module, so its
    // presence proves the shell really switched (AnimatedSwitcher, 350ms).
    expect(find.text('Architecture CRDT'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
