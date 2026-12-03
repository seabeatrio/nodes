import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'app_colors.dart';
import 'category_chip.dart';
import 'crdt_manager.dart';
import 'database_helper.dart';
import 'flip_card.dart';
import 'sync_scheduler.dart';
import 'srs.dart';
import 'word_card.dart';

/// Monotonic id generator for words created in this session (same pattern
/// as tasks); words restored from SQLite arrive with their stored id.
int _wordIdCounter = 0;

String _generateWordId() {
  _wordIdCounter += 1;
  return 'word-$_wordIdCounter-${DateTime.now().microsecondsSinceEpoch}';
}

/// Word categories defined for V1 (agents.md §5 — language learning). The
/// column is free text, so user-typed categories show up in the filter row
/// automatically; these four are what the form offers.
const List<String> kWordCategories = <String>[
  'food', 'travel', 'work', 'academic',
];

/// One dictionary word loaded from SQLite (a `words` table row).
class _Word {
  _Word.fromRow(Map<String, Object?> row)
      : id = row['id'] as String? ?? '',
        word = row['word'] as String? ?? '',
        transcription = row['transcription'] as String? ?? '',
        translation = row['translation'] as String? ?? '',
        example = row['example'] as String? ?? '',
        synonyms = _decodeList(row['synonyms']),
        antonyms = _decodeList(row['antonyms']),
        category = row['category'] as String?,
        nextReview = row['next_review'] as int? ?? 0,
        intervalDays = row['interval_days'] as int? ?? 0,
        createdAt = row['created_at'] as int? ?? 0;

  final String id;
  final String word;
  final String transcription;
  final String translation;
  final String example;
  final List<String> synonyms;
  final List<String> antonyms;
  final String? category;

  /// Epoch ms when the card is due again (SRS, same as flashcards).
  final int nextReview;
  final int intervalDays;
  final int createdAt;

  /// Full-row CRDT payload (WAVE 6) with optional SRS overrides — a
  /// rating ships the row with its NEW next_review/interval in one op.
  Map<String, Object?> toCrdtPayload({int? nextReview, int? intervalDays}) =>
      <String, Object?>{
        'word': word,
        'transcription': transcription,
        'translation': translation,
        'example': example,
        'synonyms': synonyms,
        'antonyms': antonyms,
        'category': category,
        'nextReview': nextReview ?? this.nextReview,
        'intervalDays': intervalDays ?? this.intervalDays,
        'createdAt': createdAt,
      };

  static List<String> _decodeList(Object? raw) {
    if (raw is! String || raw.isEmpty) return const <String>[];
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return const <String>[];
      return <String>[for (final Object? item in decoded) '$item'];
    } catch (_) {
      return const <String>[]; // corrupted cell → empty, never a crash
    }
  }
}

/// Dictionary module (agents.md §5): the language-learning backbone.
///
/// Deck + SRS + cross-linked word cards:
/// - queue ordered by next_review ASC (same contract as Flashcards);
/// - category filter chips (All + food/travel/work/academic + any
///   user-typed category found in the deck);
/// - word cards flip with the SHARED FlipCard and rate with the SHARED
///   SRS ladder — no forked review code;
/// - tapping a synonym/antonym chip opens that word's card, creating a
///   stub card if it does not exist yet (§4.4's first cross-link taste,
///   kept inside the module for now);
/// - the add-word form lives on the same screen (collapsed by default).
class DictionaryScreen extends StatefulWidget {
  const DictionaryScreen({super.key});

  @override
  State<DictionaryScreen> createState() => _DictionaryScreenState();
}

class _DictionaryScreenState extends State<DictionaryScreen> {
  final List<_Word> _words = <_Word>[];
  bool _loaded = false;

  /// Category filter: null = All.
  String? _categoryFilter;

  /// Explicitly selected word id (synonym navigation). Null → the deck
  /// picks the first due card, exactly like Flashcards does.
  String? _selectedWordId;

  /// The flip resets whenever the SHOWN word changes, so each card starts
  /// face-up. The controller lives here (not in WordCard) for the same
  /// reason it does in FlashcardsScreen: the screen owns the deck flow.
  final FlipCardController _flipController = FlipCardController();

  /// Add-word form state.
  bool _formVisible = false;
  final TextEditingController _wordController = TextEditingController();
  final TextEditingController _transcriptionController =
      TextEditingController();
  final TextEditingController _translationController =
      TextEditingController();
  final TextEditingController _exampleController = TextEditingController();
  final TextEditingController _synonymsController = TextEditingController();
  final TextEditingController _antonymsController = TextEditingController();
  String? _formCategory;

  @override
  void initState() {
    super.initState();
    // This screen owns the 'words' doc (multicast listener — WAVE 6):
    // background merges reconcile into SQLite + the deck.
    SyncScheduler.instance.addRemoteMergeListener(_onRemoteMerge);
    unawaited(_bootstrapWords());
  }

  @override
  void dispose() {
    SyncScheduler.instance.removeRemoteMergeListener(_onRemoteMerge);
    _wordController.dispose();
    _transcriptionController.dispose();
    _translationController.dispose();
    _exampleController.dispose();
    _synonymsController.dispose();
    _antonymsController.dispose();
    super.dispose();
  }

  void _onRemoteMerge(String docId) {
    if (docId != CrdtManager.wordsDocId || !mounted) return;
    unawaited(_reconcileWordsFromCrdt());
  }

  /// Boot sequence for the words doc — pull-first ordering, same reasoning
  /// as the notes/tasks screens (protects offline remote edits from the
  /// fresh-stamped mirror). syncNow is silent-offline (§4.2).
  Future<void> _bootstrapWords() async {
    await SyncScheduler.instance.syncNow('dictionary-entry');
    await _loadWords();
    await _reconcileWordsFromCrdt();
    _mirrorWordsToCrdt();
  }

  Future<void> _loadWords() async {
    final List<Map<String, Object?>> rows =
        await DatabaseHelper.instance.getWords();
    if (!mounted) return;
    setState(() {
      _words
        ..clear()
        ..addAll(<_Word>[for (final row in rows) _Word.fromRow(row)]);
      _loaded = true;
      // A reload (after rating/creating) invalidates a selection if the
      // word vanished; otherwise keep it.
      if (_selectedWordId != null &&
          !_words.any((_Word w) => w.id == _selectedWordId)) {
        _selectedWordId = null;
      }
    });
  }

  /// Applies remote word merges (CRDT doc → SQLite → the deck). Same
  /// conservative rules as the tasks/notes reconciles: a row in the doc's
  /// live view wins (upserted); a local word the doc TOMBSTONED is
  /// deleted; absence alone is NOT a delete — local-only words survive.
  Future<void> _reconcileWordsFromCrdt() async {
    final List<Map<String, Object?>> live =
        CrdtManager.instance.wordsSnapshot();
    final Set<String> liveIds = <String>{
      for (final Map<String, Object?> row in live) row['id'] as String,
    };

    // Remote tombstones first.
    for (final _Word word in List<_Word>.of(_words)) {
      if (!liveIds.contains(word.id) &&
          CrdtManager.instance.isWordOpTombstoned(word.id)) {
        await DatabaseHelper.instance.deleteWord(word.id);
      }
    }

    // Upsert every live row (ConflictAlgorithm.replace).
    final List<_Word> merged = <_Word>[];
    for (final Map<String, Object?> row in live) {
      final String id = row['id'] as String;
      final List<String> synonyms = <String>[
        for (final Object? s in (row['synonyms'] as List<Object?>?) ?? const <Object?>[]) '$s',
      ];
      final List<String> antonyms = <String>[
        for (final Object? s in (row['antonyms'] as List<Object?>?) ?? const <Object?>[]) '$s',
      ];
      await DatabaseHelper.instance.insertWord(
        id: id,
        word: row['word'] as String? ?? '',
        transcription: row['transcription'] as String? ?? '',
        translation: row['translation'] as String? ?? '',
        example: row['example'] as String? ?? '',
        synonyms: synonyms,
        antonyms: antonyms,
        category: row['category'] as String?,
        nextReview: (row['nextReview'] as int?) ?? 0,
        intervalDays: (row['intervalDays'] as int?) ?? 0,
        createdAt: (row['createdAt'] as int?) ?? 0,
      );
      merged.add(_Word.fromRow(<String, Object?>{
        'id': id,
        'word': row['word'],
        'transcription': row['transcription'],
        'translation': row['translation'],
        'example': row['example'],
        'synonyms': jsonEncode(synonyms),
        'antonyms': jsonEncode(antonyms),
        'category': row['category'],
        'next_review': row['nextReview'],
        'interval_days': row['intervalDays'],
        'created_at': row['createdAt'],
      }));
    }

    // Local-only words survive (appended after the synced ones).
    final Set<String> mergedIds = <String>{for (final _Word w in merged) w.id};
    for (final _Word word in _words) {
      if (!mergedIds.contains(word.id) &&
          !liveIds.contains(word.id) &&
          !CrdtManager.instance.isWordOpTombstoned(word.id)) {
        merged.add(word);
        mergedIds.add(word.id);
      }
    }

    if (!mounted) return;
    setState(() {
      _words
        ..clear()
        ..addAll(merged);
      // A merged card may have replaced the selected one's content; keep
      // the selection only when the word still exists.
      if (_selectedWordId != null &&
          !_words.any((_Word w) => w.id == _selectedWordId)) {
        _selectedWordId = null;
      }
    });
  }

  /// Mirrors the whole deck into the words doc (idempotent — dedup makes
  /// it a no-op for rows the doc already holds).
  void _mirrorWordsToCrdt() {
    for (final _Word word in _words) {
      CrdtManager.instance.upsertWordOp(word.id, word.toCrdtPayload());
    }
  }

  List<_Word> get _deck {
    final String? filter = _categoryFilter;
    if (filter == null) return _words;
    return <_Word>[
      for (final _Word w in _words)
        if (w.category == filter) w,
    ];
  }

  /// Distinct categories present in the deck — the filter row is built
  /// from the data, so user-typed categories appear automatically.
  List<String> get _knownCategories {
    final Set<String> found = <String>{
      for (final _Word w in _words)
        if (w.category != null) w.category!,
    };
    // Canonical order first, extras (user-typed) after.
    return <String>[
      for (final String c in kWordCategories)
        if (found.remove(c)) c,
      ...found,
    ];
  }

  _Word? get _currentWord {
    final List<_Word> deck = _deck;
    if (deck.isEmpty) return null;
    if (_selectedWordId != null) {
      for (final _Word w in deck) {
        if (w.id == _selectedWordId) return w;
      }
    }
    final int now = DateTime.now().millisecondsSinceEpoch;
    for (final _Word w in deck) {
      if (w.nextReview <= now) return w;
    }
    return deck.first;
  }

  /// Review write-back — the SAME ladder as Flashcards via srs.dart, and
  /// the same whole-row CRDT op as every other mutation (WAVE 6).
  Future<void> _rate(String rating) async {
    final _Word? word = _currentWord;
    if (word == null) return;
    // Named-field record destructuring (srs.dart returns named fields).
    final (:intervalDays, :nextReview) = srsStep(rating);
    await DatabaseHelper.instance.updateWordReview(
      id: word.id,
      nextReview: nextReview,
      intervalDays: intervalDays,
    );
    // Mirror the rated row (payload carries the new SRS values).
    CrdtManager.instance.upsertWordOp(word.id,
        word.toCrdtPayload(nextReview: nextReview, intervalDays: intervalDays));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content:
            Text('Rated: $rating · next review in $intervalDays day(s)'),
      ),
    );
    // Re-queue: drop the explicit selection so the next due card surfaces.
    setState(() => _selectedWordId = null);
    await _loadWords();
  }

  /// Cross-link navigation (§4.4 taste): open the card for [wordText],
  /// creating a stub card when the word is unknown. Offline-first: the
  /// stub is written to SQLite immediately and syncs later like any row.
  Future<void> _openRelatedWord(String wordText) async {
    final String needle = wordText.trim().toLowerCase();
    _Word? target;
    for (final _Word w in _words) {
      if (w.word.toLowerCase() == needle) {
        target = w;
        break;
      }
    }
    if (target == null) {
      final int now = DateTime.now().millisecondsSinceEpoch;
      final String newId = _generateWordId();
      await DatabaseHelper.instance.insertWord(
        id: newId,
        word: wordText.trim(),
        translation: '',
        nextReview: now,
        createdAt: now,
      );
      // Mirror the stub (whole-row op) so other devices get the same card.
      CrdtManager.instance.upsertWordOp(newId, <String, Object?>{
        'word': wordText.trim(),
        'transcription': '',
        'translation': '',
        'example': '',
        'synonyms': const <String>[],
        'antonyms': const <String>[],
        'category': null,
        'nextReview': now,
        'intervalDays': 0,
        'createdAt': now,
      });
      await _loadWords();
      for (final _Word w in _words) {
        if (w.word.toLowerCase() == needle) {
          target = w;
          break;
        }
      }
    }
    if (target == null || !mounted) return;
    setState(() {
      _selectedWordId = target!.id;
      _categoryFilter = null; // make sure the target is visible in the deck
      _formVisible = false;
    });
    _flipController.flipToFront(); // the new card starts face-up
  }

  // --- Add-word form --------------------------------------------------------

  void _toggleForm() => setState(() => _formVisible = !_formVisible);

  List<String> _parseWordList(String raw) {
    final Set<String> parsed = <String>{
      for (final String part in raw.split(RegExp(r'[ ,]+')))
        part.trim().replaceAll('#', ''),
    }..removeWhere((String t) => t.isEmpty);
    return parsed.toList();
  }

  Future<void> _submitWord() async {
    final String word = _wordController.text.trim();
    final String translation = _translationController.text.trim();
    if (word.isEmpty || translation.isEmpty) return; // quiet validation
    final int now = DateTime.now().millisecondsSinceEpoch;
    final String newId = _generateWordId();
    final List<String> synonyms = _parseWordList(_synonymsController.text);
    final List<String> antonyms = _parseWordList(_antonymsController.text);
    await DatabaseHelper.instance.insertWord(
      id: newId,
      word: word,
      transcription: _transcriptionController.text.trim(),
      translation: translation,
      example: _exampleController.text.trim(),
      synonyms: synonyms,
      antonyms: antonyms,
      category: _formCategory,
      nextReview: now, // new cards are due immediately
      createdAt: now,
    );
    // CRDT mirror (whole-row op — WAVE 6).
    CrdtManager.instance.upsertWordOp(newId, <String, Object?>{
      'word': word,
      'transcription': _transcriptionController.text.trim(),
      'translation': translation,
      'example': _exampleController.text.trim(),
      'synonyms': synonyms,
      'antonyms': antonyms,
      'category': _formCategory,
      'nextReview': now,
      'intervalDays': 0,
      'createdAt': now,
    });
    if (!mounted) return;
    setState(() {
      _formVisible = false;
      _categoryFilter = null;
      _selectedWordId = null;
      _wordController.clear();
      _transcriptionController.clear();
      _translationController.clear();
      _exampleController.clear();
      _synonymsController.clear();
      _antonymsController.clear();
      _formCategory = null;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Added "$word" to the dictionary')),
    );
    await _loadWords();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            // Same "centered in the viewport" trick as Flashcards: the
            // column fills at least the visible height so the deck centers
            // nicely; taller content (the form) simply scrolls.
            constraints: BoxConstraints(
              minHeight: math.max(0, constraints.maxHeight - 48),
            ),
            child: IntrinsicHeight(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Dictionary',
                    style: TextStyle(
                      fontFamily: 'Instrument Serif',
                      fontSize: 24,
                      fontWeight: FontWeight.w600,
                      color: AppColors.accentCards,
                    ),
                  ),
                  const SizedBox(height: 16),
                  _buildDeckHeader(),
                  const SizedBox(height: 8),
                  _buildCategoryFilters(),
                  const SizedBox(height: 12),
                  Expanded(child: Center(child: _buildDeckContent())),
                  const SizedBox(height: 12),
                  _buildAddWordSection(),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// Deck counter + due count + the form toggle, one quiet row.
  Widget _buildDeckHeader() {
    final int dueCount = _deck
        .where((_Word w) =>
            w.nextReview <= DateTime.now().millisecondsSinceEpoch)
        .length;
    return Row(
      children: [
        Expanded(
          child: Text(
            '${_deck.length} cards · $dueCount due',
            style: const TextStyle(
              fontFamily: 'Manrope',
              fontSize: 13,
              fontWeight: FontWeight.w500,
              height: 1.4,
              color: AppColors.textTertiary,
            ),
          ),
        ),
        _FormToggle(visible: _formVisible, onTap: _toggleForm),
      ],
    );
  }

  Widget _buildCategoryFilters() {
    final List<String> categories = _knownCategories;
    if (categories.isEmpty) return const SizedBox.shrink();
    return Wrap(
      spacing: 8,
      runSpacing: 8,
      children: <Widget>[
        CategoryChip(
          label: 'All',
          color: AppColors.accentCards,
          selected: _categoryFilter == null,
          onTap: () => setState(() {
            _categoryFilter = null;
            _selectedWordId = null;
          }),
        ),
        for (final String category in categories)
          CategoryChip(
            label: category,
            color: AppColors.accentCards,
            selected: _categoryFilter == category,
            onTap: () => setState(() {
              _categoryFilter = category;
              _selectedWordId = null;
            }),
          ),
      ],
    );
  }

  Widget _buildDeckContent() {
    if (!_loaded) {
      return const SizedBox.shrink();
    }
    final _Word? word = _currentWord;
    if (word == null) {
      return const Text(
        'No words yet — add your first one below.',
        textAlign: TextAlign.center,
        style: TextStyle(
          fontFamily: 'Manrope',
          fontSize: 15,
          fontWeight: FontWeight.w400,
          height: 1.5,
          color: AppColors.textTertiary,
        ),
      );
    }
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 420),
      child: WordCard(
        // ValueKey(word.id): a different card gets a different key, so the
        // flip state resets per card — same pattern as FlashcardsScreen.
        key: ValueKey<String>(word.id),
        controller: _flipController,
        word: word.word,
        transcription: word.transcription,
        translation: word.translation,
        example: word.example,
        synonyms: word.synonyms,
        antonyms: word.antonyms,
        category: word.category,
        onRate: (String rating) => _rate(rating),
        onSynonymTap: (String w) => _openRelatedWord(w),
        onAntonymTap: (String w) => _openRelatedWord(w),
      ),
    );
  }

  /// The add-word form: collapsed by default, expanded in place — one
  /// screen for the whole module, no navigation (per the brief).
  Widget _buildAddWordSection() {
    if (!_formVisible) return const SizedBox.shrink();
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.surfaceCard,
        borderRadius: BorderRadius.circular(20), // radius-xl
        border: Border.all(color: AppColors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'New word',
            style: TextStyle(
              fontFamily: 'Instrument Serif',
              fontSize: 20,
              fontWeight: FontWeight.w600,
              height: 1.3,
              color: AppColors.accentCards,
            ),
          ),
          const SizedBox(height: 12),
          _FormField(
              controller: _wordController, label: 'Word', required_: true),
          _FormField(
              controller: _translationController,
              label: 'Translation',
              required_: true),
          _FormField(
              controller: _transcriptionController,
              label: 'Transcription (optional)',
              mono: true),
          _FormField(
              controller: _exampleController, label: 'Example sentence'),
          _FormField(
              controller: _synonymsController,
              label: 'Synonyms (comma separated)'),
          _FormField(
              controller: _antonymsController,
              label: 'Antonyms (comma separated)'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              for (final String category in kWordCategories)
                CategoryChip(
                  label: category,
                  color: AppColors.accentCards,
                  selected: _formCategory == category,
                  onTap: () => setState(() => _formCategory = category),
                ),
            ],
          ),
          const SizedBox(height: 16),
          // Primary button per §2.9: accent bg, white text, 44px, radius-md.
          GestureDetector(
            onTap: _submitWord,
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: Container(
                height: 44,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: AppColors.accentCards,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Text(
                  'Add to dictionary',
                  style: TextStyle(
                    fontFamily: 'Manrope',
                    fontSize: 15,
                    fontWeight: FontWeight.w500,
                    height: 1.2,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Small "Add word / Hide form" toggle chip in the deck header.
class _FormToggle extends StatelessWidget {
  const _FormToggle({required this.visible, required this.onTap});

  final bool visible;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: AppColors.surfaceHover,
            borderRadius: BorderRadius.circular(999), // radius-full
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                visible ? Icons.close : Icons.add,
                size: 14,
                color: AppColors.accentCards,
              ),
              const SizedBox(width: 4),
              Text(
                visible ? 'Hide form' : 'Add word',
                style: const TextStyle(
                  fontFamily: 'Manrope',
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  height: 1.3,
                  color: AppColors.accentCards,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// One labeled input of the add-word form: a quiet label row + a bordered
/// field (surface-card, radius-md, divider border; focus → accent, the
/// same focus language as TaskInput). [mono] switches the text face to
/// JetBrains Mono for the IPA field (§2.3).
class _FormField extends StatefulWidget {
  const _FormField({
    required this.controller,
    required this.label,
    this.required_ = false,
    this.mono = false,
  });

  final TextEditingController controller;
  final String label;
  final bool required_;
  final bool mono;

  @override
  State<_FormField> createState() => _FormFieldState();
}

class _FormFieldState extends State<_FormField> {
  final FocusNode _focus = FocusNode();
  bool _focused = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (mounted) setState(() => _focused = _focus.hasFocus);
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text.rich(
            TextSpan(
              text: widget.label,
              style: const TextStyle(
                fontFamily: 'Manrope',
                fontSize: 11,
                fontWeight: FontWeight.w500,
                height: 1.3,
                color: AppColors.textSecondary,
              ),
              children: <InlineSpan>[
                if (widget.required_)
                  const TextSpan(
                    text: ' *',
                    style: TextStyle(color: AppColors.error),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Container(
            height: 44,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: AppColors.surfaceCard,
              borderRadius: BorderRadius.circular(12), // radius-md
              border: Border.all(
                color: _focused ? AppColors.accentCards : AppColors.divider,
                width: _focused ? 2 : 1,
              ),
            ),
            child: Center(
              child: TextField(
                controller: widget.controller,
                focusNode: _focus,
                cursorColor: AppColors.accentCards,
                style: TextStyle(
                  fontFamily: widget.mono ? 'JetBrains Mono' : 'Manrope',
                  fontSize: 14,
                  fontWeight: FontWeight.w400,
                  height: 1.4,
                  color: AppColors.textPrimary,
                ),
                decoration: InputDecoration(
                  isCollapsed: true,
                  border: InputBorder.none,
                  hintText: widget.label,
                  hintStyle: const TextStyle(
                    fontFamily: 'Manrope',
                    fontSize: 14,
                    fontWeight: FontWeight.w400,
                    height: 1.4,
                    color: AppColors.textTertiary,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
