import 'package:flutter/material.dart';

import 'app_colors.dart';
import 'flip_card.dart';

// Shared tokens (mirrors task_card.dart / task_input.dart / app_sidebar.dart).
// They stay file-local so each demo widget remains self-contained.
const String _kFontFamily = 'Manrope';
const double _kCardPadding = 24;

/// A single flashcard: 3D flip (word → translation) + SRS rating buttons.
///
/// WAVE 5 REFACTOR: the flip mechanics and the rating buttons moved to the
/// shared [FlipCard]/[RatingRow] (flip_card.dart) so the Dictionary deck
/// reuses the exact same motion and controls. This widget now only decides
/// WHAT the two faces contain — its public API (front/back/example/
/// hintText/onRate) is unchanged, so FlashcardsScreen needed no edits.
///
/// Design-system references (agents.md, section 2):
/// - module accent `#7C3AED` ("Карточки/Языки" in agents.md, stored as
///   `AppColors.accentCards`);
/// - card chrome: `surface-card`, radius-xl (20px), `shadow-md` — lives in
///   FlipCard now;
/// - typography: main word 24/600 (H2 scale), body 15/400 (Body-M).
class FlashcardWidget extends StatefulWidget {
  const FlashcardWidget({
    super.key,
    required this.front,
    required this.back,
    this.example,
    this.hintText = 'Tap to reveal',
    this.onRate,
  });

  /// Foreign word shown on the front face.
  final String front;

  /// Translation shown on the back face.
  final String back;

  /// Optional example sentence on the back face.
  final String? example;

  /// Affordance hint on the front face.
  final String hintText;

  /// Called with 'hard' | 'good' | 'easy' when a rating button is tapped.
  final ValueChanged<String>? onRate;

  @override
  State<FlashcardWidget> createState() => _FlashcardWidgetState();
}

class _FlashcardWidgetState extends State<FlashcardWidget> {
  final FlipCardController _flipController = FlipCardController();

  void _rate(String rating) {
    widget.onRate?.call(rating);
    // Demo flow: after rating, return to the front so the "next" card
    // starts clean (and the reverse flip gets demonstrated too).
    _flipController.flipToFront();
  }

  @override
  Widget build(BuildContext context) {
    return FlipCard(
      controller: _flipController,
      front: (BuildContext context) => _buildFront(),
      back: (BuildContext context) => _buildBack(),
    );
  }

  Widget _buildFront() {
    return Padding(
      padding: const EdgeInsets.all(_kCardPadding),
      child: Column(
        children: [
          Expanded(
            child: Center(
              child: Text(
                widget.front,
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
            ),
          ),
          // Body-S scale: 13px / 400 — quiet affordance in text-tertiary.
          Text(
            widget.hintText,
            textAlign: TextAlign.center,
            style: const TextStyle(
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
        children: [
          Expanded(
            child: Center(
              child: Text(
                widget.back,
                textAlign: TextAlign.center,
                // The translation is the main line of the back face.
                style: const TextStyle(
                  fontFamily: _kFontFamily,
                  fontSize: 24,
                  fontWeight: FontWeight.w600,
                  height: 1.3,
                  color: AppColors.textPrimary,
                ),
              ),
            ),
          ),
          if (widget.example != null)
            Text(
              widget.example!,
              textAlign: TextAlign.center,
              // Body-M: 15px / 400 / 1.5 in text-secondary.
              style: const TextStyle(
                fontFamily: _kFontFamily,
                fontSize: 15,
                fontWeight: FontWeight.w400,
                height: 1.5,
                color: AppColors.textSecondary,
              ),
            ),
          const SizedBox(height: 16),
          // 1px divider separates the content from the rating actions.
          const Divider(height: 1, thickness: 1, color: AppColors.divider),
          const SizedBox(height: 16),
          RatingRow(onRate: _rate),
        ],
      ),
    );
  }
}
