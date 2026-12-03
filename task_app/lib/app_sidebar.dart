import 'package:flutter/material.dart';

import 'app_colors.dart';

// Shared tokens (mirrors task_card.dart / task_input.dart / flashcard_widget).
// They stay file-local so each demo widget remains self-contained.
const String _kFontFamily = 'Manrope';
const Duration _kAnimationDuration = Duration(milliseconds: 200);
const double _kRadiusMd = 12; // radius-md — nav items
const double _kSidebarWidth = 260; // fixed sidebar width (agents.md, 2.6)
const double _kSidebarPaddingV = 24;
const double _kSidebarPaddingH = 16;
/// Item height is not pinned by agents.md; 40px = 10 base units on the 4px
/// grid and matches the "icon-only 40×40" touch-target convention (2.9).
const double _kItemHeight = 40;
const double _kIconSize = 20; // icon size scale (agents.md, 2.7)
const double _kAccentBarWidth = 3; // active-state left accent bar
const double _kItemGap = 4; // gap between items inside one group
const double _kGroupGap = 16; // section break between nav groups

/// Modules reachable from the sidebar; the shell maps each to a screen.
enum AppModule { tasks, flashcards, dictionary, notes }

/// Public navigation model so the shell receives the full item context
/// (label for the highlight, module for screen switching).
class SidebarNavItem {
  const SidebarNavItem(
    this.label,
    this.icon, {
    required this.accent,
    required this.module,
    this.count,
  });

  final String label;
  final IconData icon;
  /// Module accent used by the active state (agents.md, 2.2: Заметки —
  /// amber, Задачи — sage, Карточки/Языки — indigo).
  final Color accent;
  final AppModule module;
  final int? count;
}

/// Left navigation panel.
///
/// Design-system references (agents.md, section 2):
/// - fixed 260px width (2.6), background `surface-base`,
///   right border 1px `divider`, padding 24v / 16h;
/// - items: Manrope 15/500 in `text-secondary`, 20px outlined Material icons
///   chosen to match the Lucide line style (2.7);
/// - active item: `surface-hover` background, radius-md, 3px left bar and
///   icon+label tinted with the item's MODULE accent color;
/// - counts: `radius-full` chips, Caption 11/500 in `text-tertiary`.
///
/// The sidebar itself is stateless: the active item comes from the parent
/// via [activeLabel], keeping the demo architecture simple.
class AppSidebar extends StatelessWidget {
  const AppSidebar({
    super.key,
    this.activeLabel = 'Today',
    this.onItemTap,
  });

  /// Label of the currently active item (drives the active visual state).
  final String activeLabel;

  /// Called with the tapped item. The shell decides what to render.
  final ValueChanged<SidebarNavItem>? onItemTap;

  // Demo navigation model. Material outlined variants are used because they
  // visually match the Lucide line icons required by the design system.
  static const List<SidebarNavItem> _items = [
    // Task lists — all views share the tasks accent (sage green).
    SidebarNavItem('Inbox', Icons.inbox_outlined,
        accent: AppColors.accentTasks, module: AppModule.tasks, count: 5),
    SidebarNavItem('Today', Icons.calendar_today_outlined,
        accent: AppColors.accentTasks, module: AppModule.tasks, count: 15),
    SidebarNavItem('Upcoming', Icons.event_note_outlined,
        accent: AppColors.accentTasks, module: AppModule.tasks),
    SidebarNavItem('Someday', Icons.archive_outlined,
        accent: AppColors.accentTasks, module: AppModule.tasks),
    // Standalone modules, each with its own accent color (agents.md, 2.2).
    SidebarNavItem('Flashcards', Icons.style_outlined,
        accent: AppColors.accentCards, module: AppModule.flashcards),
    // Dictionary (WAVE 5) sits right after Flashcards: both belong to the
    // language-learning family, which agents.md §2.2 tints with the SAME
    // indigo accent ("Карточки/Языки") — one family, one color, and the
    // group gap stays between the task lists and this language group.
    SidebarNavItem('Dictionary', Icons.menu_book_outlined,
        accent: AppColors.accentCards, module: AppModule.dictionary),
    SidebarNavItem('Notes', Icons.description_outlined,
        accent: AppColors.accentNotes, module: AppModule.notes),
  ];

  @override
  Widget build(BuildContext context) {
    return Container(
      width: _kSidebarWidth,
      decoration: const BoxDecoration(
        color: AppColors.surfaceBase,
        // Right border only — a non-uniform Border is safe here because this
        // container has NO borderRadius (BoxDecoration asserts against that
        // combination, which is why the active bar is a child, not a border).
        border: Border(right: BorderSide(color: AppColors.divider)),
      ),
      padding: const EdgeInsets.symmetric(
        vertical: _kSidebarPaddingV,
        horizontal: _kSidebarPaddingH,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < _items.length; i++) ...[
            // Section break: a wider gap where the task-list group ends and
            // the standalone modules (Flashcards, Notes) begin.
            if (i > 0)
              _items[i - 1].module == AppModule.tasks &&
                      _items[i].module != AppModule.tasks
                  ? const SizedBox(height: _kGroupGap)
                  : const SizedBox(height: _kItemGap),
            SidebarItem(
              label: _items[i].label,
              icon: _items[i].icon,
              count: _items[i].count,
              accent: _items[i].accent,
              isActive: _items[i].label == activeLabel,
              onTap: () => onItemTap?.call(_items[i]),
            ),
          ],
        ],
      ),
    );
  }
}

/// Single navigation row: 3px accent bar + icon + label + optional count chip.
///
/// The accent bar is implemented as a child painted inside a clipped rounded
/// container instead of `BoxDecoration.border` — Flutter forbids combining
/// a non-uniform (left-only) border with a borderRadius in one decoration.
class SidebarItem extends StatefulWidget {
  const SidebarItem({
    super.key,
    required this.label,
    required this.icon,
    required this.accent,
    this.count,
    this.isActive = false,
    this.onTap,
  });

  final String label;
  final IconData icon;
  /// Accent for the active state (module color, not a fixed token).
  final Color accent;
  final int? count;
  final bool isActive;
  final VoidCallback? onTap;

  @override
  State<SidebarItem> createState() => _SidebarItemState();
}

class _SidebarItemState extends State<SidebarItem> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    // Active rows are always surface-hover; inactive rows get surface-hover
    // only while hovered. Transparent base lets the sidebar show through.
    final Color background =
        widget.isActive || _hovered ? AppColors.surfaceHover : Colors.transparent;

    // Icon and label share one color: text-secondary normally, the item's
    // module accent when active.
    final Color contentColor =
        widget.isActive ? widget.accent : AppColors.textSecondary;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        behavior: HitTestBehavior.opaque,
        child: AnimatedContainer(
          duration: _kAnimationDuration,
          curve: Curves.easeOut,
          height: _kItemHeight,
          // Clip makes the accent bar follow the rounded corners of the row.
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            color: background,
            borderRadius: BorderRadius.circular(_kRadiusMd),
          ),
          child: Row(
            children: [
              // 3px left accent bar (active state). Inactive rows keep a
              // transparent 3px spacer so every label sits on the same
              // x-offset regardless of state — no layout jump on toggle.
              Container(
                width: _kAccentBarWidth,
                height: double.infinity,
                color:
                    widget.isActive ? widget.accent : Colors.transparent,
              ),
              // 3 (bar) + 9 = 12px left inset in both states.
              const SizedBox(width: 9),
              TweenAnimationBuilder<Color?>(
                tween: ColorTween(
                  begin: AppColors.textSecondary,
                  end: contentColor,
                ),
                duration: _kAnimationDuration,
                builder: (context, color, _) =>
                    Icon(widget.icon, size: _kIconSize, color: color),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: AnimatedDefaultTextStyle(
                  duration: _kAnimationDuration,
                  curve: Curves.easeOut,
                  style: TextStyle(
                    fontFamily: _kFontFamily,
                    fontSize: 15,
                    // Nav labels use weight 500
                    // (Body-M size, button-like emphasis).
                    fontWeight: FontWeight.w500,
                    height: 1.5,
                    color: contentColor,
                  ),
                  child: Text(
                    widget.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
              if (widget.count != null) ...[
                const SizedBox(width: 8),
                _CountChip(count: widget.count!, highlighted: widget.isActive),
              ],
              const SizedBox(width: 12),
            ],
          ),
        ),
      ),
    );
  }
}

/// Small `radius-full` count chip on the right side of a nav item.
/// Caption scale: 11px / 500, line height 1.3, `text-tertiary`.
class _CountChip extends StatelessWidget {
  const _CountChip({required this.count, required this.highlighted});

  final int count;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        // On the active row a surface-hover chip would melt into the row
        // (same tone), so the highlighted variant uses `divider` — the
        // closest slightly-darker token from the design system.
        color: highlighted ? AppColors.divider : AppColors.surfaceHover,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        '$count',
        style: const TextStyle(
          fontFamily: _kFontFamily,
          fontSize: 11,
          fontWeight: FontWeight.w500,
          height: 1.3,
          color: AppColors.textTertiary,
        ),
      ),
    );
  }
}
