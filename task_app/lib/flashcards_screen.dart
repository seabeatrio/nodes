import 'dart:async';

import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'app_colors.dart';
import 'database_helper.dart';
import 'flashcard_widget.dart';

/// One flashcard loaded from SQLite (a `flashcards` table row).
class _Card {
  _Card.fromRow(Map<String, Object?> row)
      : id = row['id'] as String? ?? '',
        front = row['front'] as String? ?? '',
        back = row['back'] as String? ?? '',
        example = row['example'] as String? ?? '',
        nextReview = row['next_review'] as int? ?? 0,
        intervalDays = row['interval_days'] as int? ?? 0;

  final String id;
  final String front;
  final String back;
  final String example;

  /// Epoch ms when the card is due again.
  final int nextReview;
  final int intervalDays;
}

/// Flashcards module screen: shows the first due card from SQLite and
/// writes each review back (next_review / interval_days).
///
/// Design-system notes: the module header stays in the flashcards accent
/// (indigo #7C3AED) and the card keeps its 420px width cap — the UI is
/// unchanged, only the data source moved to SQLite.
class FlashcardsScreen extends StatefulWidget {
  const FlashcardsScreen({super.key});

  @override
  State<FlashcardsScreen> createState() => _FlashcardsScreenState();
}

class _FlashcardsScreenState extends State<FlashcardsScreen> {
  final List<_Card> _cards = <_Card>[];
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _loadCards();
  }

  /// Loads the queue ordered by next_review ASC (earliest due first).
  Future<void> _loadCards() async {
    final List<Map<String, Object?>> rows =
        await DatabaseHelper.instance.getFlashcards();
    if (!mounted) return;
    setState(() {
      _cards
        ..clear()
        ..addAll(<_Card>[for (final row in rows) _Card.fromRow(row)]);
      _loaded = true;
    });
  }

  /// The card to show: the first one that is due (next_review <= now),
  /// otherwise simply the first card of the queue.
  _Card? get _currentCard {
    if (_cards.isEmpty) {
      return null;
    }
    final int now = DateTime.now().millisecondsSinceEpoch;
    for (final _Card card in _cards) {
      if (card.nextReview <= now) {
        return card;
      }
    }
    return _cards.first;
  }

  /// Review result → simple SRS write: the interval grows (1 / 3 / 7 days
  /// per the schema's interval_days column) and next_review moves on. The
  /// button labels ("1m / 10m / 4d") are kept exactly as designed in the
  /// prototype; aligning their wording with this algorithm is a future
  /// task (the UI stays untouched for now).
  Future<void> _rate(String rating) async {
    final _Card? card = _currentCard;
    if (card == null) {
      return;
    }
    final int intervalDays =
        rating == 'hard' ? 1 : (rating == 'good' ? 3 : 7);
    final int nextReview =
        DateTime.now().millisecondsSinceEpoch + intervalDays * 86400000;
    await DatabaseHelper.instance.updateReview(
      id: card.id,
      nextReview: nextReview,
      intervalDays: intervalDays,
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('Rated: $rating · next review in $intervalDays day(s)'),
      ),
    );
    // Re-queue: the rated card moves back according to its new due date.
    await _loadCards();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        return SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            // "Centered in the viewport" for a scrollable area: the column
            // fills at least the visible height (minus vertical padding),
            // so Expanded+Center can truly center the card; shorter windows
            // simply scroll instead of overflowing.
            constraints: BoxConstraints(
              minHeight: math.max(0, constraints.maxHeight - 48),
            ),
            child: IntrinsicHeight(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // Module H2 in the flashcards accent (indigo #7C3AED).
                  const Text(
                    'Flashcards',
                    style: TextStyle(
                      fontFamily: 'Instrument Serif',
                      fontSize: 24,
                      fontWeight: FontWeight.w600,
                      color: AppColors.accentCards,
                    ),
                  ),
                  const SizedBox(height: 16),
                  Expanded(
                    child: Center(child: _buildCardContent()),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// Card / empty hint / nothing-while-loading, centered in the viewport.
  Widget _buildCardContent() {
    if (!_loaded) {
      return const SizedBox.shrink();
    }
    final _Card? card = _currentCard;
    if (card == null) {
      return const Text(
        'No flashcards yet',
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
      child: FlashcardWidget(
        // ValueKey(card.id): a different card gets a different key, so the
        // widget (and its flip state) is recreated from scratch and every
        // new card starts face-up — without touching FlashcardWidget.
        key: ValueKey<String>(card.id),
        front: card.front,
        back: card.back,
        example: card.example.isEmpty ? null : card.example,
        onRate: (rating) => unawaited(_rate(rating)),
      ),
    );
  }
}
