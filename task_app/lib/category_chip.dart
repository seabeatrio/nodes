import 'package:flutter/material.dart';

import 'app_colors.dart';

const String _kFontFamily = 'Manrope';
const Duration _kAnimationDuration = Duration(milliseconds: 200);
const double _kTagRadius = 999; // radius-full (agents.md, 2.4)

/// A reusable category chip used by TaskCard, the planner toolbar and the
/// add-task form — ONE implementation, no per-screen duplicates.
///
/// Visual language = the notes module's `_TagChip` recipe, generalized:
/// `radius-full`, a 10% tint of the category tone as background and the
/// tone itself as Caption text (11px / 500 / 1.3, agents.md §2.2/§2.3).
/// The tone comes from [AppColors.categoryColor] — widgets never hardcode
/// hexes (rule 7.1).
///
/// [selected] switches to the "Primary button" reading (§2.9): solid tone
/// background + white text, so a chip doubles as a filter toggle without
/// inventing a third visual language. [onTap] null → static label.
class CategoryChip extends StatelessWidget {
  const CategoryChip({
    super.key,
    required this.label,
    this.color,
    this.onTap,
    this.selected = false,
    this.showHash = false,
  });

  /// Category display text (no '#' — categories are not tags).
  final String label;

  /// Chip tone; defaults to [AppColors.categoryColor] for task categories,
  /// but any accent can be passed (the Dictionary reuses this widget for
  /// word categories tinted with accentCards).
  final Color? color;

  /// Optional tap (filter toggle / selection). Null renders a static chip.
  final VoidCallback? onTap;

  /// Selected state (solid tone + white text) for filter/choice chips.
  final bool selected;

  /// Renders the '#' prefix — used for TAG chips, not category chips.
  final bool showHash;

  @override
  Widget build(BuildContext context) {
    final Color tone = color ?? AppColors.categoryColor(label);

    final Widget chip = Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: selected ? tone : tone.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(_kTagRadius),
      ),
      child: Text(
        showHash ? '#$label' : label,
        style: TextStyle(
          fontFamily: _kFontFamily,
          fontSize: 11, // Caption scale (§2.3)
          fontWeight: FontWeight.w500,
          height: 1.3,
          color: selected ? Colors.white : tone,
        ),
      ),
    );

    if (onTap == null) return chip;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: AnimatedContainer(
          duration: _kAnimationDuration,
          curve: Curves.easeOut,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(_kTagRadius),
          ),
          child: chip,
        ),
      ),
    );
  }
}
