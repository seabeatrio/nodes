import 'package:flutter/material.dart';

import 'app_colors.dart';

/// A tiny priority marker: a single 8px dot (2 base grid units, §2.6)
/// tinted with the §2.2 semantic tokens via [AppColors.priorityColor].
///
/// Levels: 3=high (error red), 2=medium (warning amber), 1=low (success
/// green), 0=none — level 0 renders NOTHING (the widget collapses), so
/// callers can put [PriorityDot] in a Row unconditionally and existing
/// screens without priorities keep their exact layout.
///
/// A dot, not an emoji or a flag: it survives a 56px task row next to the
/// ink checkbox without adding visual noise, and the color alone carries
/// the level (design-system rule — tokens only, no new colors).
class PriorityDot extends StatelessWidget {
  const PriorityDot({super.key, required this.priority, this.size = 8});

  /// 0=none, 1=low, 2=medium, 3=high.
  final int priority;

  /// Dot diameter; 8px default sits comfortably in the task row baseline.
  final double size;

  @override
  Widget build(BuildContext context) {
    if (priority <= 0) return const SizedBox.shrink();
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: AppColors.priorityColor(priority),
      ),
    );
  }
}
