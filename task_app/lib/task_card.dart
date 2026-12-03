import 'package:flutter/material.dart';

import 'app_colors.dart';
import 'category_chip.dart';
import 'day_key.dart';
import 'priority_dot.dart';

/// Typography token for task body text: Body-M = Manrope 15px / w400 / 1.5
/// (agents.md, section 2.3). The 'Manrope' family must be declared in
/// pubspec.yaml; if it is missing, Flutter silently falls back to the
/// platform font — the demo still works, just with a different face.
const String _kFontFamily = 'Manrope';

/// Animation duration for state changes: 200ms ease-out (agents.md, 2.8).
const Duration _kAnimationDuration = Duration(milliseconds: 200);

/// Geometry tokens (agents.md, 2.9): card 56px high with 16px horizontal
/// padding, checkbox is a 22px circle with a 2px stroke.
const double _kCardHeight = 56;
const double _kCardPaddingH = 16;
const double _kCardRadius = 16; // radius-lg
const double _kCheckboxSize = 22;
const double _kCheckboxStroke = 2;
/// Enlarged tap target around the visible 22px ring (touch ergonomics),
/// still centered inside the 56px row.
const double _kCheckboxHitArea = 32;

/// A single task row: animated "ink" checkbox + title + overflow menu.
///
/// Design-system references (agents.md, section 2):
/// - height 56, radius-lg (16px), border 1px `divider`, background `surface-card`;
/// - hover: background `surface-hover` + `shadow-sm` (base state has NO shadow);
/// - body text: Manrope 15/400; when completed → `text-tertiary` + ink
///   strikethrough that draws itself left→right and erases right→left;
/// - checkbox: 22px circle, 2px `text-tertiary` ring, checked → `accent-tasks`
///   fill with a self-drawing white checkmark, 200ms ease-out + slight bounce.
class TaskCard extends StatefulWidget {
  const TaskCard({
    super.key,
    required this.title,
    required this.isCompleted,
    this.dueDate,
    this.category,
    this.priority = 0,
    this.tags = const <String>[],
    this.onTap,
    this.onMenuTap,
    this.onTagTap,
  });

  /// Task text.
  final String title;

  /// Completion status. The widget animates whenever this flips.
  final bool isCompleted;

  /// Planner metadata (schema v3) — ALL optional, so existing callers
  /// (sidebar-driven lists, tests) render the exact same 56px row as
  /// before. Chips appear only when the corresponding value is present.
  final int? dueDate;
  final String? category;
  final int priority;
  final List<String> tags;

  /// Checkbox tap handler (toggle completion).
  final VoidCallback? onTap;

  /// ⋮ menu tap handler.
  final VoidCallback? onMenuTap;

  /// Tag chip tap (filter toggle). Null → tag chips are static.
  final void Function(String tag)? onTagTap;

  @override
  State<TaskCard> createState() => _TaskCardState();
}

class _TaskCardState extends State<TaskCard>
    with SingleTickerProviderStateMixin {
  bool _hovered = false;

  /// True when ANY optional planner metadata is present — gates the whole
  /// trailing chip group so plain tasks stay pixel-identical to before.
  bool get _hasMeta =>
      widget.priority > 0 ||
      widget.category != null ||
      widget.dueDate != null ||
      widget.tags.isNotEmpty;

  /// Caption-style chips: Caption 11/500 (§2.3), radius-full (§2.4). All
  /// colors come from tokens ([AppColors.categoryColor] /
  /// [AppColors.priorityColor]) — no hexes in this widget (rule 7.1).
  /// Tags are capped at two with a "+N" overflow so a heavily-tagged task
  /// can never push the row into overflow errors.
  List<Widget> _buildMetaChips() {
    final List<Widget> chips = <Widget>[];
    if (widget.priority > 0) {
      chips.add(PriorityDot(priority: widget.priority));
      chips.add(const SizedBox(width: 6));
    }
    if (widget.category != null) {
      chips.add(CategoryChip(label: widget.category!));
      chips.add(const SizedBox(width: 6));
    }
    if (widget.dueDate != null) {
      chips.add(_DueChip(
        dueDate: widget.dueDate!,
        isCompleted: widget.isCompleted,
      ));
      chips.add(const SizedBox(width: 6));
    }
    for (final String tag in widget.tags.take(2)) {
      chips.add(CategoryChip(
        label: tag,
        showHash: true,
        color: AppColors.textTertiary,
        onTap: widget.onTagTap == null
            ? null
            : () => widget.onTagTap!(tag),
      ));
      chips.add(const SizedBox(width: 6));
    }
    if (widget.tags.length > 2) {
      chips.add(Text(
        '+${widget.tags.length - 2}',
        style: const TextStyle(
          fontFamily: _kFontFamily,
          fontSize: 11,
          fontWeight: FontWeight.w500,
          height: 1.3,
          color: AppColors.textTertiary,
        ),
      ));
    }
    // Trailing gap cleanup: a dangling separator widens the row for nothing.
    if (chips.isNotEmpty && chips.last is SizedBox) chips.removeLast();
    return chips;
  }

  /// Drives the ink strikethrough only. The checkbox owns its own separate
  /// controller inside [InkCheckbox], so the two animations never interfere.
  late final AnimationController _strikeController = AnimationController(
    vsync: this,
    duration: _kAnimationDuration,
    // Start in the correct visual state (e.g. a pre-completed task in a list)
    // without playing the animation on first build.
    value: widget.isCompleted ? 1.0 : 0.0,
  );

  /// easeOut per the design system: the stroke starts fast and settles,
  /// like a pen pressed into paper.
  late final Animation<double> _strike =
      CurvedAnimation(parent: _strikeController, curve: Curves.easeOut);

  @override
  void didUpdateWidget(covariant TaskCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isCompleted != oldWidget.isCompleted) {
      // forward()  → the line draws itself left→right;
      // reverse()  → the same path shrinks back, i.e. erases right→left.
      if (widget.isCompleted) {
        _strikeController.forward();
      } else {
        _strikeController.reverse();
      }
    }
  }

  @override
  void dispose() {
    _strikeController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedContainer(
        duration: _kAnimationDuration,
        curve: Curves.easeOut,
        height: _kCardHeight,
        padding: const EdgeInsets.symmetric(horizontal: _kCardPaddingH),
        decoration: BoxDecoration(
          // Hover swaps surface-card → surface-hover and reveals shadow-sm.
          // The border stays 1px `divider` in every state (design rule).
          color: _hovered ? AppColors.surfaceHover : AppColors.surfaceCard,
          borderRadius: BorderRadius.circular(_kCardRadius),
          border: Border.all(color: AppColors.divider),
          boxShadow: _hovered ? AppShadows.sm : null,
        ),
        child: Row(
          children: [
            InkCheckbox(
              isChecked: widget.isCompleted,
              onTap: widget.onTap,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Align(
                alignment: Alignment.centerLeft,
                child: Stack(
                  children: [
                    AnimatedDefaultTextStyle(
                      duration: _kAnimationDuration,
                      curve: Curves.easeOut,
                      style: TextStyle(
                        fontFamily: _kFontFamily,
                        fontSize: 15,
                        fontWeight: FontWeight.w400,
                        height: 1.5,
                        // Completed: text still fades to text-tertiary…
                        color: widget.isCompleted
                            ? AppColors.textTertiary
                            : AppColors.textPrimary,
                        // …but there is NO TextDecoration.lineThrough:
                        // the strike is an ink stroke painted by the
                        // CustomPainter below.
                      ),
                      child: Text(
                        widget.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    // Ink strikethrough overlay. Align shrink-wraps the
                    // Stack to the Text's own bounds, so Positioned.fill
                    // spans exactly the glyphs — not the whole row width.
                    Positioned.fill(
                      child: IgnorePointer(
                        child: AnimatedBuilder(
                          animation: _strikeController,
                          builder: (context, _) => CustomPaint(
                            painter: InkStrikePainter(
                              progress: _strike.value,
                              color: AppColors.textTertiary,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            // Planner metadata chips (WAVE 2/3): priority dot, category,
            // due date, tags. Built into one trailing group that COLLAPSES
            // entirely when nothing is set — callers without planner data
            // keep the historical layout pixel-for-pixel.
            if (_hasMeta) ...[
              const SizedBox(width: 8),
              Flexible(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: _buildMetaChips(),
                ),
              ),
            ],
            const SizedBox(width: 8),
            _MenuButton(onTap: widget.onMenuTap),
          ],
        ),
      ),
    );
  }
}

/// Draws a horizontal "ink" strikethrough over the text.
///
/// Logic: a straight horizontal path is laid across the full width of the
/// text box at its vertical middle (≈ the x-height center for Body-M).
/// `PathMetric.extractPath(0, length * progress)` strokes only the first
/// `progress` fraction of that path — so a growing progress draws the line
/// left→right, and a shrinking one (controller.reverse) retracts the tail
/// right→left, which reads as the ink being erased. Round caps make the
/// stroke start and end like a pen touch.
class InkStrikePainter extends CustomPainter {
  InkStrikePainter({required this.progress, required this.color});

  /// Draw progress, 0..1 (already eased by Curves.easeOut).
  final double progress;

  /// Stroke color — `text-tertiary`: same token as the completed text,
  /// which keeps the line subtle and the palette closed.
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    // Guard: a zero-length stroke with StrokeCap.round would still paint
    // a round dot, so skip painting entirely when nothing is drawn yet.
    if (progress <= 0) return;

    final y = size.height / 2;
    final path = Path()
      ..moveTo(0, y)
      ..lineTo(size.width, y);

    final metric = path.computeMetrics().first;
    final partial = metric.extractPath(0, metric.length * progress);

    canvas.drawPath(
      partial,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round
        ..color = color,
    );
  }

  @override
  bool shouldRepaint(InkStrikePainter oldDelegate) =>
      oldDelegate.progress != progress || oldDelegate.color != color;
}

/// Circular 22px checkbox with an "ink" fill and a self-drawing checkmark.
///
/// Animation (agents.md, 2.8 — "отметка чекбокса: 200ms, ease-out + bounce"):
/// one 200ms [AnimationController] drives two curved animations:
/// - fill scale uses `Curves.easeOutBack`: its slight overshoot reads as ink
///   spreading a touch past the ring and settling back — the required bounce;
/// - the checkmark uses `Curves.easeOut` and is a real path animation:
///   [InkCheckboxPainter] strokes only the first `t` fraction of the path
///   via `PathMetric.extractPath`, so the tick literally draws itself
///   instead of fading in.
///
/// Unchecking plays the same controller in reverse, so the ink retracts.
class InkCheckbox extends StatefulWidget {
  const InkCheckbox({
    super.key,
    required this.isChecked,
    this.onTap,
    // Default accent is kept as a parameter so the same checkbox can be
    // reused by other modules (notes/calendar) with their accent colors.
    this.accentColor = AppColors.accentTasks,
  });

  final bool isChecked;
  final VoidCallback? onTap;
  final Color accentColor;

  @override
  State<InkCheckbox> createState() => _InkCheckboxState();
}

class _InkCheckboxState extends State<InkCheckbox>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: _kAnimationDuration,
    // Start in the correct visual state (e.g. a pre-completed task in a list).
    value: widget.isChecked ? 1.0 : 0.0,
  );

  /// Fill scale with the "slight bounce" required by the design system.
  late final Animation<double> _fill =
      CurvedAnimation(parent: _controller, curve: Curves.easeOutBack);

  /// Checkmark draw progress: plain ease-out so the stroke feels decisive.
  late final Animation<double> _draw =
      CurvedAnimation(parent: _controller, curve: Curves.easeOut);

  @override
  void didUpdateWidget(covariant InkCheckbox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isChecked != oldWidget.isChecked) {
      if (widget.isChecked) {
        _controller.forward();
      } else {
        _controller.reverse();
      }
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: widget.onTap,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: SizedBox(
          width: _kCheckboxHitArea,
          height: _kCheckboxHitArea,
          // Center the 22px paint inside the larger hit target.
          child: Center(
            child: AnimatedBuilder(
              animation: _controller,
              builder: (context, _) => CustomPaint(
                size: const Size(_kCheckboxSize, _kCheckboxSize),
                painter: InkCheckboxPainter(
                  fill: _fill.value,
                  draw: _draw.value,
                  accent: widget.accentColor,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Paints, in order: ink fill (scaled), ring (color eases tertiary→accent),
/// and the partially-stroked white checkmark path.
class InkCheckboxPainter extends CustomPainter {
  InkCheckboxPainter({
    required this.fill,
    required this.draw,
    required this.accent,
  });

  /// Fill scale, 0..1 (easeOutBack may overshoot slightly above 1 — that is
  /// the intentional ink "bounce": the fill briefly spreads ~1px past the
  /// ring and settles back).
  final double fill;

  /// Checkmark path progress, 0..1.
  final double draw;

  /// Module accent color (`accent-tasks` by default).
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.width / 2; // 11 for the 22px checkbox

    // 1) Ink fill (painted first, under the ring).
    if (fill > 0) {
      canvas.drawCircle(center, radius * fill, Paint()..color = accent);
    }

    // 2) Ring. Its color eases from text-tertiary to the accent while
    //    checking, so the border melts into the fill instead of remaining
    //    visible as a grey outline under the green disc.
    canvas.drawCircle(
      center,
      radius - _kCheckboxStroke / 2,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = _kCheckboxStroke
        ..color = Color.lerp(AppColors.textTertiary, accent, draw)!,
    );

    // 3) Self-drawing checkmark: stroke only the first `draw` fraction of
    //    the path length. Round caps/joins match the design system's rounded
    //    icon language (Lucide-like, 2px stroke at this size).
    if (draw > 0) {
      final path = Path()
        ..moveTo(center.dx - 4.5, center.dy + 0.5)
        ..lineTo(center.dx - 1.0, center.dy + 4.0)
        ..lineTo(center.dx + 5.0, center.dy - 4.0);

      final metric = path.computeMetrics().first;
      final partial = metric.extractPath(0, metric.length * draw);

      canvas.drawPath(
        partial,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round
          ..color = Colors.white,
      );
    }
  }

  @override
  bool shouldRepaint(InkCheckboxPainter oldDelegate) =>
      oldDelegate.fill != fill ||
      oldDelegate.draw != draw ||
      oldDelegate.accent != accent;
}

/// ⋮ overflow button: 20px icon, text-tertiary → text-secondary on hover.
/// MouseRegion is used instead of InkWell.hoverColor so the effect works
/// identically on desktop/web where hover exists.
class _DueChip extends StatelessWidget {
  const _DueChip({required this.dueDate, required this.isCompleted});

  final int dueDate;
  final bool isCompleted;

  @override
  Widget build(BuildContext context) {
    final int today = dayKey(DateTime.now());
    final bool overdue = dueDate < today && !isCompleted;
    final String label = dueDate == today ? 'Today' : formatDayKey(dueDate);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: AppColors.surfaceHover,
        borderRadius: BorderRadius.circular(999), // radius-full
      ),
      child: Text(
        label,
        style: TextStyle(
          fontFamily: _kFontFamily,
          fontSize: 11,
          fontWeight: FontWeight.w500,
          height: 1.3,
          // Overdue reads as an urgent marker via the semantic token;
          // the card surface itself stays calm (§2.2 discipline).
          color: overdue ? AppColors.error : AppColors.textTertiary,
        ),
      ),
    );
  }
}

/// ⋮ overflow button: 20px icon, text-tertiary → text-secondary on hover.
/// MouseRegion is used instead of InkWell.hoverColor so the effect works
/// identically on desktop/web where hover exists.
class _MenuButton extends StatefulWidget {
  const _MenuButton({this.onTap});

  final VoidCallback? onTap;

  @override
  State<_MenuButton> createState() => _MenuButtonState();
}

class _MenuButtonState extends State<_MenuButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        behavior: HitTestBehavior.opaque,
        // 32px hit area around the 20px glyph — comfortable touch target.
        child: SizedBox(
          width: _kCheckboxHitArea,
          height: _kCheckboxHitArea,
          child: Center(
            child: TweenAnimationBuilder<Color?>(
              tween: ColorTween(
                begin: AppColors.textTertiary,
                end: _hovered
                    ? AppColors.textSecondary
                    : AppColors.textTertiary,
              ),
              duration: _kAnimationDuration,
              builder: (context, color, _) =>
                  Icon(Icons.more_vert, size: 20, color: color),
            ),
          ),
        ),
      ),
    );
  }
}
