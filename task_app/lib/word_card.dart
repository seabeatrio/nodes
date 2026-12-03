import 'package:flutter/material.dart';

import 'app_colors.dart';
import 'category_chip.dart';
import 'flip_card.dart';

// Shared tokens (mirrors flashcard_widget.dart).
const String _kFontFamily = 'Manrope';
/// IPA transcription: the JetBrains Mono face from the design system
/// (agents.md §2.3) — phonetics read best in a monospaced face.
const String _kMonoFamily = 'JetBrains Mono';
const double _kCardPadding = 24;

/// One dictionary word card: word + IPA on the front; translation,
/// example, clickable synonym/antonym chips and the shared SRS rating row
/// on the back.
///
/// Built on the extracted [FlipCard] (same 400ms ease-in-out motion as
/// Flashcards — no forked flip code) and the shared [RatingRow]; the
/// Hard/Good/Easy intervals come from srs.dart, so both decks always step
/// in lockstep.
///
/// Related-word chips are the first intra-module cross-links (agents.md
/// §4.4): tapping one asks the SCREEN to open or create that word's card —
/// the card itself stays navigation-free.
class WordCard extends StatelessWidget {
  const WordCard({
    super.key,
    required this.word,
    required this.transcription,
    required this.translation,
    required this.example,
    required this.synonyms,
    required this.antonyms,
    required this.category,
    this.controller,
    this.onRate,
    this.onSynonymTap,
    this.onAntonymTap,
  });

  final String word;
  final String transcription;
  final String translation;
  final String example;
  final List<String> synonyms;
  final List<String> antonyms;

  /// Word category (food/travel/work/academic) shown as an indigo chip on
  /// the front face — the same chip language as everywhere else.
  final String? category;

  /// External control (the screen flips back to front after a rating).
  final FlipCardController? controller;

  /// 'hard' | 'good' | 'easy'.
  final ValueChanged<String>? onRate;

  /// Tapping a synonym/antonym chip opens (or creates) that word's card.
  final ValueChanged<String>? onSynonymTap;
  final ValueChanged<String>? onAntonymTap;

  @override
  Widget build(BuildContext context) {
    return FlipCard(
      controller: controller,
      front: (BuildContext context) => _buildFront(),
      back: (BuildContext context) => _buildBack(),
    );
  }

  Widget _buildFront() {
    return Padding(
      padding: const EdgeInsets.all(_kCardPadding),
      child: Column(
        children: [
          if (category != null)
            Align(
              alignment: Alignment.topLeft,
              child: CategoryChip(label: category!, color: AppColors.accentCards),
            ),
          Expanded(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    word,
                    textAlign: TextAlign.center,
                    // H2 scale: 24px / 600 / 1.3 (agents.md, 2.3).
                    style: const TextStyle(
                      fontFamily: _kFontFamily,
                      fontSize: 24,
                      fontWeight: FontWeight.w600,
                      height: 1.3,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  if (transcription.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      transcription,
                      textAlign: TextAlign.center,
                      // JetBrains Mono, Body-S — the IPA stays legible and
                      // visually distinct from the word itself.
                      style: const TextStyle(
                        fontFamily: _kMonoFamily,
                        fontSize: 13,
                        fontWeight: FontWeight.w400,
                        height: 1.4,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const Text(
            'Tap to reveal',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: _kFontFamily,
              fontSize: 13,
              fontWeight: FontWeight.w400,
              height: 1.4,
              color: AppColors.textTertiary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBack() {
    return Padding(
      padding: const EdgeInsets.all(_kCardPadding),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    translation,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontFamily: _kFontFamily,
                      fontSize: 24,
                      fontWeight: FontWeight.w600,
                      height: 1.3,
                      color: AppColors.textPrimary,
                    ),
                  ),
                  if (example.isNotEmpty) ...[
                    const SizedBox(height: 8),
                    Text(
                      example,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        fontFamily: _kFontFamily,
                        fontSize: 15,
                        fontWeight: FontWeight.w400,
                        height: 1.5,
                        color: AppColors.textSecondary,
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  _buildRelatedRow(
                      'Synonyms', synonyms, onSynonymTap),
                  _buildRelatedRow(
                      'Antonyms', antonyms, onAntonymTap),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          const Divider(height: 1, thickness: 1, color: AppColors.divider),
          const SizedBox(height: 16),
          RatingRow(onRate: (String r) => onRate?.call(r)),
        ],
      ),
    );
  }

  /// One related-words row: a quiet Caption label + clickable chips. The
  /// row disappears entirely when the list is empty (graceful, like the
  /// TaskCard metadata chips).
  Widget _buildRelatedRow(
    String label,
    List<String> words,
    ValueChanged<String>? onTap,
  ) {
    if (words.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 72,
            child: Padding(
              padding: const EdgeInsets.only(top: 5),
              child: Text(
                label,
                style: const TextStyle(
                  fontFamily: _kFontFamily,
                  fontSize: 11,
                  fontWeight: FontWeight.w500,
                  height: 1.3,
                  color: AppColors.textTertiary,
                ),
              ),
            ),
          ),
          Expanded(
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: <Widget>[
                for (final String w in words)
                  CategoryChip(
                    label: w,
                    color: AppColors.accentCards,
                    onTap: onTap == null ? null : () => onTap(w),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
