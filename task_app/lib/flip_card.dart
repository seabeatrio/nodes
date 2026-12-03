import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'app_colors.dart';

// Shared tokens (mirrors the other widget files; file-local by design).
const String _kFontFamily = 'Manrope';
const Duration _kAnimationDuration = Duration(milliseconds: 200);
const double _kRadiusXl = 20; // radius-xl — bento widgets & modals (§2.4)

/// Flip motion (agents.md, 2.8): card flip = 400ms ease-in-out.
const Duration _kFlipDuration = Duration(milliseconds: 400);

/// Default card height — both faces must share identical bounds for the
/// mid-flip swap to be seamless, so the card does not rely on intrinsic
/// content size. The Flashcards deck uses 360; callers may override.
const double _kDefaultCardHeight = 360;

/// Perspective strength for the 3D rotation (Matrix4 entry (3,2)).
/// 0.001 is subtle, 0.003 is dramatic; 0.002 reads well at 420px width.
const double _kPerspective = 0.002;

const double _kButtonHeight = 36; // rating pills
const double _kRadiusFull = 999; // radius-full — rating pills

/// External handle for a [FlipCard]: lets a screen flip a card back to its
/// front WITHOUT owning the animation (e.g. after a rating button fired —
/// the "next card starts clean" flow shared by both decks).
class FlipCardController {
  _FlipCardState? _state;

  void _attach(_FlipCardState state) => _state = state;
  void _detach(_FlipCardState state) {
    if (_state == state) _state = null;
  }

  /// Whether the back face is currently showing.
  bool get isShowingBack => _state?._showBack ?? false;

  /// Animates back to the front face (no-op when already there).
  void flipToFront() => _state?._flipToFront();
}

/// The 3D flip primitive shared by Flashcards and the Dictionary.
///
/// EXTRACTED from FlashcardWidget (WAVE 5 refactor): the rotation math —
/// one [AnimationController], `Matrix4.rotationY` with perspective, faces
/// swapped at the 90° midpoint with `IgnorePointer` guarding hit-tests —
/// was previously locked inside the flashcard widget. Both decks now build
/// their own FACES and hand them to this widget, so the motion is defined
/// exactly once (agents.md §2.8: flip = 400ms ease-in-out) and can never
/// drift between modules. The card chrome (surface-card, radius-xl,
/// shadow-md) also lives here, because both decks use identical elevated
/// cards — the faces alone differ.
///
/// No external packages: pure Flutter transforms.
class FlipCard extends StatefulWidget {
  const FlipCard({
    super.key,
    required this.front,
    required this.back,
    this.controller,
    this.height = _kDefaultCardHeight,
  });

  /// Front face builder (rebuilt when the parent rebuilds).
  final WidgetBuilder front;

  /// Back face builder (pre-rotated 180° internally).
  final WidgetBuilder back;

  /// Optional external control (flipToFront after a rating).
  final FlipCardController? controller;

  /// Fixed height for both faces.
  final double height;

  @override
  State<FlipCard> createState() => _FlipCardState();
}

class _FlipCardState extends State<FlipCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: _kFlipDuration,
  );

  /// Flip progress 0..1, eased with easeInOut per the design system.
  late final Animation<double> _flip =
      CurvedAnimation(parent: _controller, curve: Curves.easeInOut);

  /// Which side the card SHOULD be on. Visuals are derived from the
  /// animation value inside AnimatedBuilder, so the flip itself needs no
  /// setState — the controller ticks repaint everything.
  bool _showBack = false;

  @override
  void initState() {
    super.initState();
    widget.controller?._attach(this);
  }

  @override
  void didUpdateWidget(covariant FlipCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.controller != oldWidget.controller) {
      oldWidget.controller?._detach(this);
      widget.controller?._attach(this);
    }
  }

  @override
  void dispose() {
    widget.controller?._detach(this);
    _controller.dispose();
    super.dispose();
  }

  void _toggleSide() {
    _showBack = !_showBack;
    if (_showBack) {
      _controller.forward();
    } else {
      _controller.reverse();
    }
  }

  void _flipToFront() {
    if (!_showBack) return;
    _showBack = false;
    _controller.reverse();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: _toggleSide,
      child: Container(
        // Static shell carries the chrome (white card, radius-xl, shadow-md)
        // so the shadow stays steady while the faces rotate inside it.
        height: widget.height,
        decoration: BoxDecoration(
          color: AppColors.surfaceCard,
          borderRadius: BorderRadius.circular(_kRadiusXl),
          boxShadow: AppShadows.md,
        ),
        child: AnimatedBuilder(
          animation: _controller,
          builder: (context, _) {
            // angle sweeps 0 → pi over the flip.
            final double angle = _flip.value * math.pi;
            // The viewer sees the front while the rotation is under 90°
            // and the pre-rotated back afterwards (cosY switches sign
            // exactly at 90°, i.e. at eased progress 0.5).
            final bool showFront = _flip.value < 0.5;

            return Transform(
              alignment: Alignment.center,
              // setEntry(3, 2, p) injects perspective: the receding edge
              // shrinks, giving the rotation depth instead of a flat squash.
              transform: Matrix4.identity()
                ..setEntry(3, 2, _kPerspective)
                ..rotateY(angle),
              child: Stack(
                children: [
                  // FRONT FACE.
                  Positioned.fill(
                    child: IgnorePointer(
                      // Only the visible face may receive taps; without
                      // this the hidden face would win hit-tests stacked
                      // above/below and swallow the rating buttons.
                      ignoring: !showFront,
                      child: Opacity(
                        opacity: showFront ? 1.0 : 0.0,
                        child: widget.front(context),
                      ),
                    ),
                  ),
                  // BACK FACE — pre-rotated 180° around Y so that once the
                  // whole stack passes 90°, it appears correct
                  // (non-mirrored) to the viewer.
                  Positioned.fill(
                    child: Transform(
                      alignment: Alignment.center,
                      transform: Matrix4.identity()..rotateY(math.pi),
                      child: IgnorePointer(
                        ignoring: showFront,
                        child: Opacity(
                          opacity: showFront ? 0.0 : 1.0,
                          child: widget.back(context),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

/// Outlined pill rating button: height 36, radius-full, semantic color for
/// border + label, Manrope 13/500 — EXTRACTED from FlashcardWidget so the
/// Dictionary deck renders the identical Hard/Good/Easy controls (§2.9
/// component reuse; the SRS labels come from the callers).
///
/// Its own GestureDetector wins the gesture arena over the card's flip tap
/// (innermost detector wins), so rating never triggers a flip.
class RatingButton extends StatefulWidget {
  const RatingButton({super.key, required this.label, required this.color, this.onTap});

  final String label;
  final Color color;
  final VoidCallback? onTap;

  @override
  State<RatingButton> createState() => _RatingButtonState();
}

class _RatingButtonState extends State<RatingButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: _kAnimationDuration,
          curve: Curves.easeOut,
          height: _kButtonHeight,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            // Outlined style: semantic border + label on the card surface;
            // hover adds the neutral surface-hover wash (token-safe).
            color: _hovered ? AppColors.surfaceHover : Colors.transparent,
            borderRadius: BorderRadius.circular(_kRadiusFull),
            border: Border.all(color: widget.color),
          ),
          // FittedBox guards very narrow screens: the label scales down
          // instead of overflowing the pill.
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              widget.label,
              style: TextStyle(
                fontFamily: _kFontFamily,
                fontSize: 13,
                fontWeight: FontWeight.w500,
                height: 1.2,
                color: widget.color,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The standard Hard/Good/Easy rating row shared by both decks.
/// Colors: error / accentCards / success — exactly as the flashcards
/// prototype established (semantic tokens, §2.2).
class RatingRow extends StatelessWidget {
  const RatingRow({super.key, required this.onRate});

  final ValueChanged<String> onRate;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: <Widget>[
        Expanded(
          child: RatingButton(
            label: 'Hard · 1m',
            color: AppColors.error,
            onTap: () => onRate('hard'),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: RatingButton(
            label: 'Good · 10m',
            color: AppColors.accentCards,
            onTap: () => onRate('good'),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: RatingButton(
            label: 'Easy · 4d',
            color: AppColors.success,
            onTap: () => onRate('easy'),
          ),
        ),
      ],
    );
  }
}
