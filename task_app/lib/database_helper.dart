import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:sqflite/sqflite.dart';

/// Local SQLite persistence for the demo app (offline-first, agents.md 1.2).
///
/// SINGLETON: one [Database] instance for the whole app, opened lazily on
/// first access to [database] and reused everywhere. All methods are
/// async and return Futures; the UI calls them fire-and-forget after an
/// optimistic update (see HomeScreen / NotesScreen).
///
/// SCHEMA (v3):
/// ┌ notes ──────────────────────────────────────────────────────┐
/// │ id TEXT PK · title TEXT · created_at INT · updated_at INT · │
/// │ tags TEXT (JSON array, nullable — added in v2)              │
/// └─────────────────────────────────────────────────────────────┘
/// ┌ blocks ────────────────────────────────────────────────────┐
/// │ id TEXT PK · note_id TEXT FK→notes · type TEXT             │
/// │ ('text'|'task'|'image'|'canvas') · content TEXT            │
/// │ position INT · seed_demo INT (0/1)                         │
/// └─────────────────────────────────────────────────────────────┘
/// content holds: paragraph text (text), task title (task), '' (image)
/// or a JSON array of stroke maps (canvas — see Stroke.toJson).
/// ┌ tasks ──────────────────────────────────────────────────────┐
/// │ id TEXT PK · title TEXT · is_completed INT (0/1) ·         │
/// │ created_at INT · category TEXT · priority INT (0..3) ·     │
/// │ due_date INT (local-midnight day key, nullable) ·          │
/// │ tags TEXT (JSON array, nullable) — added in v3             │
/// └─────────────────────────────────────────────────────────────┘
/// ┌ flashcards ────────────────────────────────────────────────┐
/// │ id TEXT PK · front TEXT · back TEXT · example TEXT         │
/// │ next_review INT (epoch ms) · interval_days INT             │
/// └─────────────────────────────────────────────────────────────┘
class DatabaseHelper {
  DatabaseHelper._();

  static final DatabaseHelper instance = DatabaseHelper._();

  static const String _dbName = 'knowledge_app.db';
  static const int _dbVersion = 3;

  Database? _db;

  /// Test hook: drops the cached handle so a test can re-open a different
  /// database file (e.g. a hand-built pre-migration one) at the same path.
  @visibleForTesting
  void resetForTesting() => _db = null;

  /// Lazy accessor: opens (or creates) the database on first use, then
  /// caches the handle for every later call.
  Future<Database> get database async {
    _db ??= await _initDatabase();
    return _db!;
  }

  Future<Database> _initDatabase() async {
    final String path = '${await getDatabasesPath()}/$_dbName';
    return openDatabase(
      path,
      version: _dbVersion,
      // Enforce the notes → blocks relation at the DB level.
      onConfigure: (Database db) {
        db.execute('PRAGMA foreign_keys = ON');
      },
      onCreate: _onCreate,
      onUpgrade: _onUpgrade,
    );
  }

  /// Additive migrations only: every step keeps existing user data intact.
  Future<void> _onUpgrade(Database db, int oldVersion, int newVersion) async {
    // v2: note tags — a JSON array column. ALTER TABLE ADD COLUMN is safe
    // for existing rows (they read as NULL until the screen saves them).
    if (oldVersion < 2) {
      await db.execute('ALTER TABLE notes ADD COLUMN tags TEXT');
    }
    // v3: task planner fields (category / priority / due_date / tags) and
    // the Dictionary module's `words` table. Same additive pattern as v2:
    // nullable columns keep every pre-existing row valid untouched.
    if (oldVersion < 3) {
      await db.execute('ALTER TABLE tasks ADD COLUMN category TEXT');
      await db.execute(
        'ALTER TABLE tasks ADD COLUMN priority INTEGER NOT NULL DEFAULT 0',
      );
      await db.execute('ALTER TABLE tasks ADD COLUMN due_date INTEGER');
      await db.execute('ALTER TABLE tasks ADD COLUMN tags TEXT');
      await db.execute('''
        CREATE TABLE IF NOT EXISTS words (
          id TEXT PRIMARY KEY,
          word TEXT NOT NULL,
          transcription TEXT NOT NULL DEFAULT '',
          translation TEXT NOT NULL DEFAULT '',
          example TEXT NOT NULL DEFAULT '',
          synonyms TEXT NOT NULL DEFAULT '[]',
          antonyms TEXT NOT NULL DEFAULT '[]',
          category TEXT,
          next_review INTEGER NOT NULL DEFAULT 0,
          interval_days INTEGER NOT NULL DEFAULT 0,
          created_at INTEGER NOT NULL
        )
      ''');
    }
  }

  /// Creates all tables. Ids are TEXT (generated in Dart, so the same id
  /// drives both the ValueKey in the UI and the primary key here).
  Future<void> _onCreate(Database db, int version) async {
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
        created_at INTEGER NOT NULL,
        category TEXT,
        priority INTEGER NOT NULL DEFAULT 0,
        due_date INTEGER,
        tags TEXT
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
    // Dictionary module (agents.md §5: language learning backbone). One
    // row per word card; synonyms/antonyms are JSON arrays of words, and
    // the SRS columns mirror the flashcards contract (1/3/7-day steps).
    await db.execute('''
      CREATE TABLE words (
        id TEXT PRIMARY KEY,
        word TEXT NOT NULL,
        transcription TEXT NOT NULL DEFAULT '',
        translation TEXT NOT NULL DEFAULT '',
        example TEXT NOT NULL DEFAULT '',
        synonyms TEXT NOT NULL DEFAULT '[]',
        antonyms TEXT NOT NULL DEFAULT '[]',
        category TEXT,
        next_review INTEGER NOT NULL DEFAULT 0,
        interval_days INTEGER NOT NULL DEFAULT 0,
        created_at INTEGER NOT NULL
      )
    ''');
  }

  // --- Notes ---------------------------------------------------------------

  /// Insert-or-replace a note row.
  Future<void> insertNote({
    required String id,
    required String title,
    required int createdAt,
  }) async {
    final Database db = await database;
    await db.insert(
      'notes',
      <String, Object?>{
        'id': id,
        'title': title,
        'created_at': createdAt,
        'updated_at': createdAt,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<Map<String, Object?>?> getNote(String id) async {
    final Database db = await database;
    final List<Map<String, Object?>> rows = await db.query(
      'notes',
      where: 'id = ?',
      whereArgs: <Object?>[id],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  Future<List<Map<String, Object?>>> getNotes() async {
    final Database db = await database;
    return db.query('notes', orderBy: 'created_at ASC');
  }

  Future<void> updateNoteTitle(String id, String title) async {
    final Database db = await database;
    await db.update(
      'notes',
      <String, Object?>{
        'title': title,
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  /// Persists the note's tags as a JSON array into notes.tags (v2 column).
  /// The demo does not edit tags yet — the screen saves its list on the
  /// first load after the migration, so the column is never left NULL.
  Future<void> saveNoteTags(String id, List<String> tags) async {
    final Database db = await database;
    await db.update(
      'notes',
      <String, Object?>{
        'tags': jsonEncode(tags),
        'updated_at': DateTime.now().millisecondsSinceEpoch,
      },
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  // --- Blocks ---------------------------------------------------------------

  /// All blocks of one note, ordered by their position column.
  Future<List<Map<String, Object?>>> getBlocksForNote(String noteId) async {
    final Database db = await database;
    return db.query(
      'blocks',
      where: 'note_id = ?',
      whereArgs: <Object?>[noteId],
      orderBy: 'position ASC',
    );
  }

  Future<void> insertBlock({
    required String id,
    required String noteId,
    required String type,
    required String content,
    required int position,
    int seedDemo = 0,
  }) async {
    final Database db = await database;
    await db.insert(
      'blocks',
      <String, Object?>{
        'id': id,
        'note_id': noteId,
        'type': type,
        'content': content,
        'position': position,
        'seed_demo': seedDemo,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Persists edited content (debounced text commits, canvas strokes JSON).
  Future<void> updateBlockContent(String id, String content) async {
    final Database db = await database;
    await db.update(
      'blocks',
      <String, Object?>{'content': content},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  Future<void> deleteBlock(String id) async {
    final Database db = await database;
    await db.delete('blocks', where: 'id = ?', whereArgs: <Object?>[id]);
  }

  Future<void> deleteBlocksForNote(String noteId) async {
    final Database db = await database;
    await db.delete(
      'blocks',
      where: 'note_id = ?',
      whereArgs: <Object?>[noteId],
    );
  }

  /// Persists the current in-memory order: position = index for each id.
  /// One batch → the order is never half-written.
  Future<void> saveBlockOrder(String noteId, List<String> orderedIds) async {
    final Database db = await database;
    final Batch batch = db.batch();
    for (var i = 0; i < orderedIds.length; i++) {
      batch.update(
        'blocks',
        <String, Object?>{'position': i},
        where: 'id = ? AND note_id = ?',
        whereArgs: <Object?>[orderedIds[i], noteId],
      );
    }
    await batch.commit(noResult: true);
  }

  // --- Tasks ---------------------------------------------------------------

  /// Newest first — matches the UI rule "new tasks go on top".
  /// rowid breaks ties for tasks created within the same millisecond.
  Future<List<Map<String, Object?>>> getTasks() async {
    final Database db = await database;
    return db.query('tasks', orderBy: 'created_at DESC, rowid DESC');
  }

  /// Insert-or-replace a task row. The planner fields are optional: a NULL
  /// category / due_date / tags means "unset" and priority defaults to 0
  /// (none). Replace-on-conflict also makes this the upsert used by the
  /// CRDT reconciliation path.
  Future<void> insertTask({
    required String id,
    required String title,
    required bool isCompleted,
    required int createdAt,
    String? category,
    int priority = 0,
    int? dueDate,
    List<String>? tags,
  }) async {
    final Database db = await database;
    await db.insert(
      'tasks',
      <String, Object?>{
        'id': id,
        'title': title,
        'is_completed': isCompleted ? 1 : 0,
        'created_at': createdAt,
        'category': category,
        'priority': priority,
        'due_date': dueDate,
        'tags': tags == null ? null : jsonEncode(tags),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> updateTaskCompletion(String id, bool isCompleted) async {
    final Database db = await database;
    await db.update(
      'tasks',
      <String, Object?>{'is_completed': isCompleted ? 1 : 0},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  Future<void> deleteTask(String id) async {
    final Database db = await database;
    await db.delete('tasks', where: 'id = ?', whereArgs: <Object?>[id]);
  }

  // --- Task planner fields (WAVE 1) -----------------------------------------

  /// Moves a task to another day. [dueDate] is the LOCAL MIDNIGHT epoch ms
  /// of the target day (the planner's day key), or null to unschedule.
  Future<void> updateTaskDueDate(String id, int? dueDate) async {
    final Database db = await database;
    await db.update(
      'tasks',
      <String, Object?>{'due_date': dueDate},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  Future<void> updateTaskCategory(String id, String? category) async {
    final Database db = await database;
    await db.update(
      'tasks',
      <String, Object?>{'category': category},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  /// 0=none, 1=low, 2=medium, 3=high (PriorityDot renders these levels).
  Future<void> updateTaskPriority(String id, int priority) async {
    final Database db = await database;
    await db.update(
      'tasks',
      <String, Object?>{'priority': priority},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  Future<void> updateTaskTags(String id, List<String> tags) async {
    final Database db = await database;
    await db.update(
      'tasks',
      <String, Object?>{'tags': tags.isEmpty ? null : jsonEncode(tags)},
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  /// Tasks whose due_date falls in [startMs, endMs) — the planner's day
  /// query (due_date is a local-midnight day key, so the range is exact).
  Future<List<Map<String, Object?>>> getTasksBetween(
    int startMs,
    int endMs,
  ) async {
    final Database db = await database;
    return db.query(
      'tasks',
      where: 'due_date IS NOT NULL AND due_date >= ? AND due_date < ?',
      whereArgs: <Object?>[startMs, endMs],
      orderBy: 'created_at DESC, rowid DESC',
    );
  }

  /// Uncompleted tasks that were due STRICTLY BEFORE [beforeMs] — the
  /// "Overdue" filter. Completed tasks are never overdue.
  Future<List<Map<String, Object?>>> getOverdueTasks(int beforeMs) async {
    final Database db = await database;
    return db.query(
      'tasks',
      where: 'due_date IS NOT NULL AND due_date < ? AND is_completed = 0',
      whereArgs: <Object?>[beforeMs],
      orderBy: 'due_date ASC',
    );
  }

  /// Smart-tag autocomplete source: every stored tag whose text contains
  /// [query] (case-insensitive). A plain LIKE over the JSON column is fine
  /// for V1 scale; full-text search (FTS4/5) is a V1.1 improvement once
  /// the dataset grows — noted here so the seam is visible.
  Future<Set<String>> getTaskTagSuggestions(String query) async {
    final String needle = query.trim();
    if (needle.isEmpty) return <String>{};
    final Database db = await database;
    final List<Map<String, Object?>> rows = await db.query(
      'tasks',
      columns: const <String>['tags'],
      where: 'tags LIKE ?',
      whereArgs: <Object?>['%${needle.toLowerCase()}%'],
    );
    final Set<String> found = <String>{};
    final String lower = needle.toLowerCase();
    for (final Map<String, Object?> row in rows) {
      final Object? raw = row['tags'];
      if (raw is! String) continue;
      try {
        final Object? decoded = jsonDecode(raw);
        if (decoded is! List) continue;
        for (final Object? tag in decoded) {
          final String t = '$tag';
          if (t.toLowerCase().contains(lower)) found.add(t);
        }
      } catch (_) {
        // Corrupted tags cell — skip the row, never crash the suggestion.
      }
    }
    return found;
  }

  // --- Flashcards ----------------------------------------------------------

  /// Queue ordered by next_review ASC (earliest due first).
  Future<List<Map<String, Object?>>> getFlashcards() async {
    final Database db = await database;
    return db.query(
      'flashcards',
      orderBy: 'next_review ASC, rowid ASC',
    );
  }

  Future<void> insertFlashcard({
    required String id,
    required String front,
    required String back,
    required String example,
    required int nextReview,
    required int intervalDays,
  }) async {
    final Database db = await database;
    await db.insert(
      'flashcards',
      <String, Object?>{
        'id': id,
        'front': front,
        'back': back,
        'example': example,
        'next_review': nextReview,
        'interval_days': intervalDays,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Review result: moves next_review forward and stores the new interval.
  Future<void> updateReview({
    required String id,
    required int nextReview,
    required int intervalDays,
  }) async {
    final Database db = await database;
    await db.update(
      'flashcards',
      <String, Object?>{
        'next_review': nextReview,
        'interval_days': intervalDays,
      },
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  // --- Words (Dictionary module, WAVE 1) -------------------------------------

  /// Insert-or-replace a word card. Synonyms/antonyms are stored as JSON
  /// arrays of word STRINGS (the cross-link to another card is resolved by
  /// word text at UI level — §4.4 links via ids come with the graph work).
  Future<void> insertWord({
    required String id,
    required String word,
    String transcription = '',
    required String translation,
    String example = '',
    List<String> synonyms = const <String>[],
    List<String> antonyms = const <String>[],
    String? category,
    required int nextReview,
    int intervalDays = 0,
    required int createdAt,
  }) async {
    final Database db = await database;
    await db.insert(
      'words',
      <String, Object?>{
        'id': id,
        'word': word,
        'transcription': transcription,
        'translation': translation,
        'example': example,
        'synonyms': jsonEncode(synonyms),
        'antonyms': jsonEncode(antonyms),
        'category': category,
        'next_review': nextReview,
        'interval_days': intervalDays,
        'created_at': createdAt,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  /// Deck queue ordered like flashcards: earliest due first (newest rowid
  /// breaks ties within the same millisecond).
  Future<List<Map<String, Object?>>> getWords() async {
    final Database db = await database;
    return db.query(
      'words',
      orderBy: 'next_review ASC, rowid DESC',
    );
  }

  /// Finds a card by the WORD TEXT — how synonym/antonym chips resolve
  /// their cross-links (§4.4 first taste, kept inside Dictionary for now).
  Future<Map<String, Object?>?> getWordByText(String word) async {
    final Database db = await database;
    final List<Map<String, Object?>> rows = await db.query(
      'words',
      where: 'LOWER(word) = ?',
      whereArgs: <Object?>[word.trim().toLowerCase()],
      limit: 1,
    );
    return rows.isEmpty ? null : rows.first;
  }

  /// SRS write-back after a Hard/Good/Easy rating (same contract as
  /// flashcards' updateReview — words are a second SRS deck, not a fork).
  Future<void> updateWordReview({
    required String id,
    required int nextReview,
    required int intervalDays,
  }) async {
    final Database db = await database;
    await db.update(
      'words',
      <String, Object?>{
        'next_review': nextReview,
        'interval_days': intervalDays,
      },
      where: 'id = ?',
      whereArgs: <Object?>[id],
    );
  }

  Future<void> deleteWord(String id) async {
    final Database db = await database;
    await db.delete('words', where: 'id = ?', whereArgs: <Object?>[id]);
  }

  // --- First-launch seeding --------------------------------------------------

  /// If a table is empty, fills it with the same demo content the prototype
  /// used to hardcode. Runs once before runApp; later launches skip
  /// seeding entirely, so everything the user does survives restarts.
  Future<void> seedDemoDataIfEmpty() async {
    final Database db = await database;
    final int now = DateTime.now().millisecondsSinceEpoch;

    if ((await getTasks()).isEmpty) {
      final Batch batch = db.batch();
      // created_at descending → the exact order the prototype showed.
      batch.insert('tasks', <String, Object?>{
        'id': 'demo-task-1',
        'title': 'Outline the CRDT sync schema',
        'is_completed': 1,
        'created_at': now,
      });
      batch.insert('tasks', <String, Object?>{
        'id': 'demo-task-2',
        'title': 'Buy oat milk and sourdough bread',
        'is_completed': 0,
        'created_at': now - 1000,
      });
      batch.insert('tasks', <String, Object?>{
        'id': 'demo-task-3',
        'title': 'Review flashcards: Spanish verbs',
        'is_completed': 0,
        'created_at': now - 2000,
      });
      await batch.commit(noResult: true);
    }

    if ((await getNotes()).isEmpty) {
      final Batch batch = db.batch();
      batch.insert('notes', <String, Object?>{
        'id': 'demo-note',
        'title': 'Architecture CRDT',
        'created_at': now,
        'updated_at': now,
      });
      batch.insert('blocks', <String, Object?>{
        'id': 'demo-block-1',
        'note_id': 'demo-note',
        'type': 'text',
        'content': 'CRDT merges concurrent edits without a central authority: '
            'replicas apply operations in any order and still converge to '
            'the same state. This note is the playground for the block '
            'editor.',
        'position': 0,
        'seed_demo': 0,
      });
      batch.insert('blocks', <String, Object?>{
        'id': 'demo-block-2',
        'note_id': 'demo-note',
        'type': 'task',
        'content': 'Prototype Loro bindings for Dart',
        'position': 1,
        'seed_demo': 0,
      });
      batch.insert('blocks', <String, Object?>{
        'id': 'demo-block-3',
        'note_id': 'demo-note',
        'type': 'canvas',
        'content': '',
        'position': 2,
        // CanvasBlock seeds its sample strokes when content is empty.
        'seed_demo': 1,
      });
      batch.insert('blocks', <String, Object?>{
        'id': 'demo-block-4',
        'note_id': 'demo-note',
        'type': 'text',
        'content': '',
        'position': 3,
        'seed_demo': 0,
      });
      await batch.commit(noResult: true);
    }

    if ((await getFlashcards()).isEmpty) {
      await db.insert('flashcards', <String, Object?>{
        'id': 'demo-card-1',
        'front': 'Serendipity',
        'back': 'Счастливая случайность',
        'example': 'Finding that book in a junk shop was pure serendipity.',
        'next_review': now, // due immediately on first launch
        'interval_days': 0,
      });
    }

    if ((await getWords()).isEmpty) {
      // Dictionary demo deck (WAVE 5): three words across three of the
      // seeded categories so filters and the review queue have something
      // to show on first launch. next_review = now → due immediately.
      final Batch batch = db.batch();
      batch.insert('words', <String, Object?>{
        'id': 'demo-word-1',
        'word': 'serendipity',
        'transcription': '/ˌserənˈdɪpɪti/',
        'translation': 'Счастливая случайность',
        'example': 'Finding that book in a junk shop was pure serendipity.',
        'synonyms': jsonEncode(<String>['fluke', 'happenstance']),
        'antonyms': jsonEncode(<String>['misfortune']),
        'category': 'academic',
        'next_review': now,
        'interval_days': 0,
        'created_at': now,
      });
      batch.insert('words', <String, Object?>{
        'id': 'demo-word-2',
        'word': 'wanderlust',
        'transcription': '/ˈwɒndərlʌst/',
        'translation': 'Тяга к путешествиям',
        'example': 'Her wanderlust took her to Iceland twice a year.',
        'synonyms': jsonEncode(<String>['itchy feet']),
        'antonyms': jsonEncode(<String>['homesickness']),
        'category': 'travel',
        'next_review': now,
        'interval_days': 0,
        'created_at': now - 1000,
      });
      batch.insert('words', <String, Object?>{
        'id': 'demo-word-3',
        'word': 'deadline',
        'transcription': '/ˈdedlaɪn/',
        'translation': 'Крайний срок',
        'example': 'The deadline for the CRDT prototype is Friday.',
        'synonyms': jsonEncode(<String>['due date']),
        'antonyms': jsonEncode(<String>[]),
        'category': 'work',
        'next_review': now,
        'interval_days': 0,
        'created_at': now - 2000,
      });
      await batch.commit(noResult: true);
    }
  }
}
