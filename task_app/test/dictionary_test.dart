// Dictionary module tests (WAVE 5): the shared FlipCard actually flips
// (controller-driven state), the SRS rating writes through the SAME ladder
// as flashcards, synonym chips navigate/create cards (§4.4 intra-module
// cross-link), and the category filter chips slice the deck.
//
// SQLite is hermetic (FFI + throwaway path). TESTING NOTE (learned the
// hard way): under `testWidgets` the fake clock only advances when the
// tester pumps, and the FFI driver's FILE-BASED openDatabase runs real
// async I/O that FakeAsync never flushes — every test therefore PRE-OPENS
// the database with `tester.runAsync` (real time) FIRST. Once the handle
// is cached in DatabaseHelper, all queries/inserts are synchronous SQLite
// calls wrapped in microtasks, which complete under the tester's clock
// just fine. Direct `await helper.someQuery()` calls in the test body also
// work after the pre-open — but the pattern below keeps seeds started
// before pumpWidget and awaited after the first pumpAndSettle.

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:sqflite/sqflite.dart' show databaseFactory;
import 'package:task_app/crdt_manager.dart';
import 'package:task_app/database_factory.dart'
    show installTestDatabaseFactory;
import 'package:task_app/database_helper.dart';
import 'package:task_app/dictionary_screen.dart';
import 'package:task_app/flip_card.dart';
import 'package:task_app/sync_service.dart';
import 'package:task_app/word_card.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    // Widget tests need the NO-ISOLATE FFI driver — see the long comment
    // on installTestDatabaseFactory (regular factory deadlocks FakeAsync).
    await installTestDatabaseFactory();
    final dir =
        await Directory.systemTemp.createTemp('task_app_dictionary_test_db');
    await databaseFactory.setDatabasesPath(dir.path);
    addTearDown(() async {
      try {
        await dir.delete(recursive: true);
      } on FileSystemException {
        // Ignore AV/lock noise on teardown.
      }
    });
  });

  /// Pre-opens the database in REAL time — see the TESTING NOTE above —
  /// against a FRESH throwaway file, so tests never see each other's rows
  /// (the database file would otherwise live for the whole test file).
  Future<void> _preopenDatabase(WidgetTester tester) async {
    // ALL file-system steps run in REAL time (runAsync): temp dir creation
    // and setDatabasesPath are as deadlock-prone under FakeAsync as the
    // database open itself.
    Directory? dir;
    await tester.runAsync(() async {
      dir = await Directory.systemTemp.createTemp('task_app_dictionary_case');
      await databaseFactory.setDatabasesPath(dir!.path);
    });
    DatabaseHelper.instance.resetForTesting();
    // Fresh CRDT docs too — the singleton survives the whole process, and
    // a previous test's mirrored rows would otherwise re-materialize here.
    CrdtManager.instance.clearDocsForTesting();
    // Deterministic relay: the screen's bootstrap syncNow (and every
    // background tick) talks to an empty mock relay instead of whatever
    // the default HTTP client would reach under the test binding.
    SyncService.instance.clientForTesting = MockClient(
      (http.Request request) async => http.Response(
        request.method == 'POST' ? '{"status":"received"}' : '[]',
        200,
      ),
    );
    await tester.runAsync(() => DatabaseHelper.instance.database);
    addTearDown(() async {
      try {
        await dir?.delete(recursive: true);
      } on FileSystemException {
        // Ignore AV/lock noise on teardown.
      }
    });
  }

  Future<void> _seedWord(
    WidgetTester tester,
    String id,
    String word,
    String translation, {
    String transcription = '',
    List<String> synonyms = const <String>[],
    String? category,
    int? nextReview,
  }) async {
    await tester.runAsync(() => DatabaseHelper.instance.insertWord(
          id: id,
          word: word,
          transcription: transcription,
          translation: translation,
          synonyms: synonyms,
          category: category,
          nextReview: nextReview ?? 0, // due immediately by default
          createdAt: 1,
        ));
  }

  testWidgets('WordCard flips on tap: controller state + back face visible',
      (WidgetTester tester) async {
    final FlipCardController controller = FlipCardController();
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: WordCard(
          controller: controller,
          word: 'serendipity',
          transcription: '/ˌserənˈdɪpɪti/',
          translation: 'Счастливая случайность',
          example: 'Pure serendipity.',
          synonyms: const <String>['fluke'],
          antonyms: const <String>['misfortune'],
          category: 'academic',
        ),
      ),
    ));

    expect(controller.isShowingBack, isFalse);
    // The transcription uses the mono face on the front.
    expect(find.text('/ˌserənˈdɪpɪti/'), findsOneWidget);

    await tester.tap(find.text('serendipity'));
    await tester.pumpAndSettle();
    expect(controller.isShowingBack, isTrue);
    expect(find.text('Счастливая случайность'), findsOneWidget);
    expect(find.text('Synonyms'), findsOneWidget);
    expect(find.text('Antonyms'), findsOneWidget);

    // And back again.
    await tester.tap(find.text('Счастливая случайность'));
    await tester.pumpAndSettle();
    expect(controller.isShowingBack, isFalse);
  });

  testWidgets('rating a word uses the shared SRS ladder (good=3) and '
      'advances the queue to the next due card', (WidgetTester tester) async {
    print('DBG: preopen start');
    await _preopenDatabase(tester);
    print('DBG: preopen done');
    await _seedWord(tester, 'w-rate', 'wanderlust', 'Тяга к путешествиям',
        category: 'travel');
    print('DBG: seeded A');
    await _seedWord(tester, 'w-rate-2', 'diligent', 'Прилежный',
        category: 'work',
        // Not due yet — so wanderlust is unambiguously the current card
        // regardless of the queue's tie-breaking.
        nextReview: DateTime.now().millisecondsSinceEpoch + 86400000);

    print('DBG: pumping screen');
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: DictionaryScreen()),
    ));
    print('DBG: pumped widget');
    await tester.pumpAndSettle();
    print('DBG: settled; wanderlust visible=${find.text('wanderlust').evaluate().isNotEmpty}');

    // Flip the current card (wanderlust — first in the queue).
    await tester.tap(find.text('wanderlust'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Good · 10m'));
    await tester.pumpAndSettle();

    // The SnackBar states the ladder step (shared srs.dart math).
    expect(find.text('Rated: good · next review in 3 day(s)'),
        findsOneWidget);
    // The queue advanced: the next due card is now shown.
    expect(find.text('diligent'), findsOneWidget);
    expect(find.text('wanderlust'), findsNothing);

    // DB cross-check (real time via runAsync).
    List<Map<String, Object?>> rows = <Map<String, Object?>>[];
    await tester.runAsync(() async {
      rows = await DatabaseHelper.instance.getWords();
    });
    final Map<String, Object?> rated = rows
        .firstWhere((Map<String, Object?> r) => r['id'] == 'w-rate');
    expect(rated['interval_days'], 3);
    expect((rated['next_review'] as int),
        greaterThan(DateTime.now().millisecondsSinceEpoch));
  });

  testWidgets('synonym chip navigation opens an existing card, and creates '
      'a stub card for an unknown word', (WidgetTester tester) async {
    await _preopenDatabase(tester);
    await _seedWord(tester, 'w-a', 'bread', 'Хлеб',
        synonyms: <String>['loaf', 'croissant']);
    await _seedWord(tester, 'w-b', 'loaf', 'Батон хлеба',
        // Not due yet — bread stays the current card for the chip tap.
        nextReview: DateTime.now().millisecondsSinceEpoch + 86400000);

    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: DictionaryScreen()),
    ));
    await tester.pumpAndSettle();

    // Open bread's back face, then tap the 'loaf' chip.
    await tester.tap(find.text('bread'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('loaf'));
    await tester.pumpAndSettle();

    // The deck now shows the loaf card, face-up.
    expect(find.text('loaf'), findsOneWidget);
    expect(find.text('Батон хлеба'), findsOneWidget);

    // Existing row reused — no duplicate was created (DB cross-check).
    List<Map<String, Object?>> rows = <Map<String, Object?>>[];
    await tester.runAsync(() async {
      rows = await DatabaseHelper.instance.getWords();
    });
    final int loafRows =
        rows.where((Map<String, Object?> r) => r['word'] == 'loaf').length;
    expect(loafRows, 1);

    // Unknown word: tapping 'croissant' CREATES a stub card and opens it.
    // bread is no longer shown (loaf is selected), so remount the screen —
    // a UniqueKey is REQUIRED: an identical pumpWidget would reuse the
    // existing State (and its _selectedWordId) instead of reloading.
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: KeyedSubtree(
          key: UniqueKey(),
          child: const DictionaryScreen(),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('bread'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('croissant'));
    await tester.pumpAndSettle();

    // The stub card is on screen (front face)…
    expect(find.text('croissant'), findsOneWidget);
    // …and the row exists in SQLite with an empty translation.
    Map<String, Object?>? croissant;
    await tester.runAsync(() async {
      croissant = await DatabaseHelper.instance.getWordByText('croissant');
    });
    expect(croissant, isNotNull);
    expect(croissant?['translation'], '');
  });

  testWidgets('category filter chips slice the deck; the counter follows',
      (WidgetTester tester) async {
    await _preopenDatabase(tester);
    await _seedWord(tester, 'w-food', 'croissant', 'Круассан',
        category: 'food');
    await _seedWord(tester, 'w-travel', 'itinerary', 'Маршрут',
        category: 'travel');
    await _seedWord(tester, 'w-plain', 'serendipity', 'Счастливая случайность');

    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: DictionaryScreen()),
    ));
    await tester.pumpAndSettle();

    expect(find.text('3 cards · 3 due'), findsOneWidget);

    await tester.tap(find.text('travel'));
    await tester.pumpAndSettle();
    expect(find.text('1 cards · 1 due'), findsOneWidget);
    expect(find.text('itinerary'), findsOneWidget);
    expect(find.text('croissant'), findsNothing);

    await tester.tap(find.text('All'));
    await tester.pumpAndSettle();
    expect(find.text('3 cards · 3 due'), findsOneWidget);
  });
}
