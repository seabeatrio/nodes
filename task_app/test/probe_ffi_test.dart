import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite/sqflite.dart' show databaseFactory;
import 'package:task_app/database_factory.dart';
import 'package:task_app/database_helper.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await installTestDatabaseFactory();
    final dir =
        await Directory.systemTemp.createTemp('task_app_probe3_test_db');
    await databaseFactory.setDatabasesPath(dir.path);
  });

  testWidgets('D: pre-open via runAsync, then fake-zone ops complete',
      (WidgetTester tester) async {
    // REAL time for the file-based OPEN (the only genuinely async step).
    await tester.runAsync(() => DatabaseHelper.instance.database);
    print('PROBE D: db pre-opened');

    final Future<void> seeding = DatabaseHelper.instance.insertWord(
      id: 'w1',
      word: 'wanderlust',
      translation: 'Тяга',
      nextReview: 0,
      createdAt: 1,
    );
    await tester.pump();
    await seeding;
    print('PROBE D: insert completed under fake time');

    final rows = await DatabaseHelper.instance.getWords();
    print('PROBE D: query completed, rows=${rows.length}');
  }, timeout: const Timeout(Duration(seconds: 15)));
}
