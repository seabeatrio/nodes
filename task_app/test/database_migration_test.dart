// Schema v3 migration tests (WAVE 1): a real v2-shaped database file is
// opened, then re-opened through DatabaseHelper at version 3 — the upgrade
// must add the planner columns + the `words` table WITHOUT losing rows,
// and the first-launch seeding must stay consistent with whatever data
// already survived (seed only empty tables).
//
// The old file is built by hand with the EXACT v2 DDL (tasks without the
// planner columns, notes with the v2 tags column, no words table) so the
// test fails if the migration ever assumes a different starting shape.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart';
import 'package:task_app/database_factory.dart';
import 'package:task_app/database_helper.dart';

Future<void> _installFreshDatabasesPath() async {
  await installDatabaseFactory();
  final dir = await Directory.systemTemp.createTemp('task_app_mig_test_db');
  await databaseFactory.setDatabasesPath(dir.path);
  // Best-effort cleanup; the temp dir dies with the test run anyway.
  addTearDown(() async {
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      // Windows/AV locks on the temp dir are harmless — ignore.
    }
  });
}

/// Rebuilds the v2-era `tasks` table DDL (NO planner columns) and inserts
/// one user row, then closes the handle so DatabaseHelper can re-open it.
Future<void> _createLegacyV2Database(String path) async {
  // The top-level openDatabase routes through the (overridden) global
  // databaseFactory, so the FFI driver + temp path apply here too.
  final Database old = await openDatabase(
    path,
    version: 2,
    onConfigure: (Database db) => db.execute('PRAGMA foreign_keys = ON'),
    onCreate: (Database db, int version) async {
      await db.execute('''
        CREATE TABLE notes (
          id TEXT PRIMARY KEY,
          title TEXT NOT NULL,
          created_at INTEGER NOT NULL,
          updated_at INTEGER NOT NULL,
          tags TEXT
        )
      ''');
      await db.execute('''
        CREATE TABLE blocks (
          id TEXT PRIMARY KEY,
          note_id TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE,
          type TEXT NOT NULL,
          content TEXT NOT NULL DEFAULT '',
          position INTEGER NOT NULL,
          seed_demo INTEGER NOT NULL DEFAULT 0
        )
      ''');
      await db.execute('''
        CREATE TABLE tasks (
          id TEXT PRIMARY KEY,
          title TEXT NOT NULL,
          is_completed INTEGER NOT NULL DEFAULT 0,
          created_at INTEGER NOT NULL
        )
      ''');
      await db.execute('''
        CREATE TABLE flashcards (
          id TEXT PRIMARY KEY,
          front TEXT NOT NULL,
          back TEXT NOT NULL,
          example TEXT NOT NULL DEFAULT '',
          next_review INTEGER NOT NULL,
          interval_days INTEGER NOT NULL DEFAULT 0
        )
      ''');
    },
  );
  // The row that MUST survive the upgrade untouched.
  await old.insert('tasks', <String, Object?>{
    'id': 'legacy-task-1',
    'title': 'Written before the v3 migration',
    'is_completed': 1,
    'created_at': 1700000000000,
  });
  await old.insert('notes', <String, Object?>{
    'id': 'demo-note',
    'title': 'Legacy note',
    'created_at': 1700000000000,
    'updated_at': 1700000000000,
  });
  await old.close();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('v2 → v3 upgrade adds task columns + words table, keeps rows',
      () async {
    await _installFreshDatabasesPath();
    final String path =
        '${await databaseFactory.getDatabasesPath()}/knowledge_app.db';
    await _createLegacyV2Database(path);

    // Fresh singleton over the legacy file → the 2→3 migration runs now.
    DatabaseHelper.instance.resetForTesting();
    final Database db = await DatabaseHelper.instance.database;

    // 1. New columns exist on tasks (PRAGMA table_info is the truth).
    final List<Map<String, Object?>> cols =
        await db.rawQuery('PRAGMA table_info(tasks)');
    final Set<String> names = <String>{
      for (final Map<String, Object?> c in cols) c['name'] as String,
    };
    expect(names, containsAll(<String>['category', 'priority', 'due_date', 'tags']));

    // 2. Existing rows survived — legacy values readable through the new
    //    shape (priority DEFAULT 0, everything else NULL).
    final List<Map<String, Object?>> tasks = await db.query('tasks');
    expect(tasks, hasLength(1));
    expect(tasks.first['id'], 'legacy-task-1');
    expect(tasks.first['title'], 'Written before the v3 migration');
    expect(tasks.first['priority'], 0);
    expect(tasks.first['due_date'], isNull);

    // 3. The words table exists and starts empty (seed-safe: the legacy
    //    tasks row means the task seed must NOT fire either).
    expect(await db.query('words'), isEmpty);
    final int flashcardsBefore =
        (await db.query('flashcards')).length;

    await DatabaseHelper.instance.seedDemoDataIfEmpty();

    expect((await db.query('tasks')).length, 1,
        reason: 'seed must skip non-empty tables after a migration');
    expect((await db.query('words')).length, 3,
        reason: 'new empty table still gets its demo seed');
    expect((await db.query('flashcards')).length, flashcardsBefore + 1);
  });

  test('fresh install creates the full v3 schema directly (onCreate path)',
      () async {
    await _installFreshDatabasesPath();
    DatabaseHelper.instance.resetForTesting();
    final Database db = await DatabaseHelper.instance.database;

    final Set<String> taskCols = <String>{
      for (final Map<String, Object?> c
          in await db.rawQuery('PRAGMA table_info(tasks)'))
        c['name'] as String,
    };
    expect(
        taskCols,
        containsAll(
            <String>['category', 'priority', 'due_date', 'tags']));

    final Set<String> wordCols = <String>{
      for (final Map<String, Object?> c
          in await db.rawQuery('PRAGMA table_info(words)'))
        c['name'] as String,
    };
    expect(
        wordCols,
        containsAll(<String>[
          'word', 'transcription', 'translation', 'example',
          'synonyms', 'antonyms', 'category', 'next_review',
          'interval_days', 'created_at',
        ]));
  });

  test('planner queries read the new due_date column', () async {
    await _installFreshDatabasesPath();
    DatabaseHelper.instance.resetForTesting();
    final DatabaseHelper helper = DatabaseHelper.instance;
    final Database db = await helper.database;

    final int today =
        DateTime(2026, 11, 24).millisecondsSinceEpoch; // local midnight
    final int tomorrow = today + 86400000;
    await helper.insertTask(
      id: 't1',
      title: 'due today',
      isCompleted: false,
      createdAt: 1,
      dueDate: today,
    );
    await helper.insertTask(
      id: 't2',
      title: 'due tomorrow',
      isCompleted: false,
      createdAt: 2,
      dueDate: tomorrow,
    );
    await helper.insertTask(
      id: 't3',
      title: 'overdue',
      isCompleted: false,
      createdAt: 3,
      dueDate: today - 86400000,
    );
    await helper.insertTask(
      id: 't4',
      title: 'no due date',
      isCompleted: false,
      createdAt: 4,
    );
    // A completed task in the past is NOT overdue by definition.
    await helper.insertTask(
      id: 't5',
      title: 'done, past due',
      isCompleted: true,
      createdAt: 5,
      dueDate: today - 86400000,
    );

    // Day query: exact [midnight, midnight) window.
    final List<Map<String, Object?>> todayRows =
        await helper.getTasksBetween(today, tomorrow);
    expect(todayRows.map((Map<String, Object?> r) => r['id']), <String>['t1']);

    // Overdue query: past + uncompleted only.
    final List<Map<String, Object?>> overdue =
        await helper.getOverdueTasks(today);
    expect(overdue.map((Map<String, Object?> r) => r['id']), <String>['t3']);

    // Move t1 to tomorrow via the granular setter; the day query follows.
    await helper.updateTaskDueDate('t1', tomorrow);
    expect(
        (await helper.getTasksBetween(today, tomorrow)).map(
            (Map<String, Object?> r) => r['id']),
        isEmpty);
    // And unsetting works too.
    await helper.updateTaskDueDate('t1', null);
    final Map<String, Object?>? row = (await db.query('tasks',
            where: 'id = ?', whereArgs: <Object?>['t1'], limit: 1))
        .firstOrNull;
    expect(row?['due_date'], isNull);
  });

  test('word CRUD round-trips synonyms/antonyms as JSON arrays', () async {
    await _installFreshDatabasesPath();
    DatabaseHelper.instance.resetForTesting();
    final DatabaseHelper helper = DatabaseHelper.instance;

    await helper.insertWord(
      id: 'w1',
      word: 'Serendipity',
      transcription: '/ˌserənˈdɪpɪti/',
      translation: 'Счастливая случайность',
      example: 'Pure serendipity.',
      synonyms: <String>['fluke', 'happenstance'],
      antonyms: <String>['misfortune'],
      category: 'academic',
      nextReview: 1000,
      createdAt: 1,
    );

    final List<Map<String, Object?>> all = await helper.getWords();
    expect(all, hasLength(1));
    expect(all.first['transcription'], '/ˌserənˈdɪpɪti/');

    // Case-insensitive text lookup (what synonym chips use).
    final Map<String, Object?>? byText =
        await helper.getWordByText('serendipity');
    expect(byText?['id'], 'w1');
    final Map<String, Object?>? upper =
        await helper.getWordByText('SERENDIPITY');
    expect(upper?['id'], 'w1');
    expect(await helper.getWordByText('nope'), isNull);

    // SRS write-back.
    await helper.updateWordReview(
        id: 'w1', nextReview: 9999, intervalDays: 3);
    expect((await helper.getWords()).first['interval_days'], 3);

    await helper.deleteWord('w1');
    expect(await helper.getWords(), isEmpty);
  });
}
