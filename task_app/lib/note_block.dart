import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'app_colors.dart';
import 'canvas_block.dart';
import 'task_card.dart';

// Shared tokens (mirrors the other widget files; file-local by design).
const String _kFontFamily = 'Manrope';
const Duration _kAnimationDuration = Duration(milliseconds: 200);
/// Debounce window for persisting text edits (one write per typing burst).
const Duration _kSaveDebounce = Duration(milliseconds: 500);
const double _kRadiusXl = 20; // radius-xl — bento-style widgets
const double _kImageBlockHeight = 120; // 30 base units on the 4px grid
const double _kTaskRowHeight = 56; // same as TaskCard
const double _kTaskRowPaddingH = 16; // same as TaskCard
const double _kTaskCardRadius = 16; // radius-lg — task card

/// Monotonic id generator (no external packages): a session counter plus a
/// timestamp suffix. Unique per app run; the CRDT layer will later replace
/// this with real conflict-free ids.
int _blockIdCounter = 0;

String _generateBlockId() {
  _blockIdCounter += 1;
  return 'block-$_blockIdCounter-${DateTime.now().microsecondsSinceEpoch}';
}

/// Block content types supported in V1.
enum NoteBlockType { text, task, image, canvas }

/// Plain data for one note block.
///
/// [id] is generated ONCE at construction and never changes. It is the
/// identity the widget tree keys on (`ValueKey(block.id)` in
/// notes_screen.dart), so Flutter matches block State by identity instead
/// of by list position — inserting or deleting a block no longer shifts
/// neighboring states onto each other.
class NoteBlockData {
  NoteBlockData({
    // When restoring from SQLite the DB id is injected; new blocks
    // generate a fresh unique one. Same id in the DB and in the ValueKey.
    String? id,
    required this.type,
    this.text = '',
    this.seedDemoStrokes = false,
  }) : id = id ?? _generateBlockId();

  /// Stable identity for ValueKey. Never mutated.
  final String id;

  final NoteBlockType type;

  /// Paragraph content for text blocks, task title for task blocks.
  /// Mutated IN PLACE by the block's own TextEditingController (write-
  /// through, no parent setState — see TextBlock/TaskBlock).
  String text;

  /// Canvas-only: seed the block with sample strokes (used by the demo note
  /// only — canvas blocks added via "+" start empty).
  final bool seedDemoStrokes;
}

/// TextBlock — a borderless multiline paragraph editor.
///
/// CONTROLLER LIFECYCLE (the core fix):
/// - exactly ONE TextEditingController per block, created ONCE in
///   initState() from the block's stored text;
/// - disposed in dispose() together with the State;
/// - never created, replaced or re-assigned in build()/didUpdateWidget(),
///   so the caret position and composition state survive every rebuild of
///   the parent list;
/// - edits write straight back into [NoteBlockData.text] (write-through)
///   WITHOUT a parent setState — the block list is not rebuilt per
///   keystroke at all.
///
/// Typography: Body-L scale — Manrope 17px / 400 / 1.5 (agents.md, 2.3).
class TextBlock extends StatefulWidget {
  const TextBlock({super.key, required this.block, this.onCommitted});

  /// The model object for THIS block. Its identity is stable (keyed by id);
  /// edits mutate it in place.
  final NoteBlockData block;

  /// Called DEBOUNCED (500ms after the last keystroke) so the screen can
  /// persist the final text to SQLite — not on every keystroke. Also
  /// called from dispose() if the user left while a save was pending.
  final ValueChanged<String>? onCommitted;

  @override
  State<TextBlock> createState() => _TextBlockState();
}

class _TextBlockState extends State<TextBlock> {
  late final TextEditingController _controller;
  Timer? _saveDebounce;
  bool _pendingSave = false;

  @override
  void initState() {
    super.initState();
    // Created exactly once per State — never inside build().
    _controller = TextEditingController(text: widget.block.text);
  }

  @override
  void dispose() {
    // Flush an edit that was still inside the debounce window: leaving the
    // screen right after typing must not lose the tail of the text.
    if (_pendingSave) {
      widget.onCommitted?.call(_controller.text);
    }
    _saveDebounce?.cancel();
    // Released exactly once, together with the State. No leaks, no
    // "controller used after dispose".
    _controller.dispose();
    super.dispose();
  }

  /// In-memory write-through (no parent setState), then a debounced DB
  /// commit: the timer restarts on every keystroke and fires once the user
  /// pauses — one write per typing burst, not one per key.
  void _onChanged(String value) {
    widget.block.text = value;
    _pendingSave = true;
    _saveDebounce?.cancel();
    _saveDebounce = Timer(_kSaveDebounce, () {
      _pendingSave = false;
      widget.onCommitted?.call(_controller.text);
    });
  }

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: _controller,
      onChanged: _onChanged,
      // Grows with content: 1 line minimum, unlimited lines.
      minLines: 1,
      maxLines: null,
      keyboardType: TextInputType.multiline,
      // Module accent caret — the notes module answers in amber.
      cursorColor: AppColors.accentNotes,
      style: const TextStyle(
        fontFamily: _kFontFamily,
        fontSize: 17, // Body-L
        fontWeight: FontWeight.w400,
        height: 1.5,
        color: AppColors.textPrimary,
      ),
      // No border/background: the note lives directly on the paper surface.
      // The hint is always supplied; the TextField itself shows it only
      // while its (persistent) controller is empty.
      decoration: const InputDecoration(
        isCollapsed: true,
        border: InputBorder.none,
        hintText: 'Write something…',
        hintStyle: TextStyle(
          fontFamily: _kFontFamily,
          fontSize: 17,
          fontWeight: FontWeight.w400,
          height: 1.5,
          color: AppColors.textTertiary,
        ),
      ),
    );
  }
}

/// TaskBlock — an editable task row embedded in a note: the ink checkbox
/// from task_card.dart + an EDITABLE title field, in TaskCard chrome
/// (56px, radius-lg, border `divider`, hover → surface-hover + shadow-sm).
///
/// Same controller lifecycle as TextBlock (initState/dispose, one per
/// block). Toggling the checkbox calls setState on THIS widget only — the
/// controller (text + caret) survives untouched, so the task text is never
/// reset or lost by a completion toggle.
class TaskBlock extends StatefulWidget {
  const TaskBlock({super.key, required this.block, this.onCommitted});

  final NoteBlockData block;

  /// Debounced persistence hook — same contract as TextBlock.onCommitted.
  final ValueChanged<String>? onCommitted;

  @override
  State<TaskBlock> createState() => _TaskBlockState();
}

class _TaskBlockState extends State<TaskBlock> {
  late final TextEditingController _controller;
  bool _completed = false;
  bool _hovered = false;
  Timer? _saveDebounce;
  bool _pendingSave = false;

  @override
  void initState() {
    super.initState();
    // One controller per block, created once — the same rule as TextBlock.
    _controller = TextEditingController(text: widget.block.text);
  }

  @override
  void dispose() {
    // Flush a pending save before releasing the controller (see TextBlock).
    if (_pendingSave) {
      widget.onCommitted?.call(_controller.text);
    }
    _saveDebounce?.cancel();
    _controller.dispose();
    super.dispose();
  }

  /// Write-through + debounced DB commit — identical to TextBlock.
  void _onChanged(String value) {
    widget.block.text = value;
    _pendingSave = true;
    _saveDebounce?.cancel();
    _saveDebounce = Timer(_kSaveDebounce, () {
      _pendingSave = false;
      widget.onCommitted?.call(_controller.text);
    });
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedContainer(
        duration: _kAnimationDuration,
        curve: Curves.easeOut,
        height: _kTaskRowHeight,
        padding: const EdgeInsets.symmetric(horizontal: _kTaskRowPaddingH),
        decoration: BoxDecoration(
          // TaskCard chrome: hover swaps surface-card → surface-hover and
          // reveals shadow-sm; base state has no shadow (design rule).
          color: _hovered ? AppColors.surfaceHover : AppColors.surfaceCard,
          borderRadius: BorderRadius.circular(_kTaskCardRadius),
          border: Border.all(color: AppColors.divider),
          boxShadow: _hovered ? AppShadows.sm : null,
        ),
        child: Row(
          children: [
            // InkCheckbox carries its own animation controller and keeps
            // the tasks module accent (sage green).
            InkCheckbox(
              isChecked: _completed,
              onTap: () => setState(() => _completed = !_completed),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: TextField(
                controller: _controller,
                onChanged: _onChanged,
                // Tasks accent caret: this row is a tasks component.
                cursorColor: AppColors.accentTasks,
                style: TextStyle(
                  fontFamily: _kFontFamily,
                  fontSize: 15,
                  fontWeight: FontWeight.w400,
                  height: 1.5,
                  // Completed: text fades to text-tertiary + strikethrough,
                  // same language as TaskCard — but editable.
                  color: _completed
                      ? AppColors.textTertiary
                      : AppColors.textPrimary,
                  decoration: _completed
                      ? TextDecoration.lineThrough
                      : TextDecoration.none,
                  decorationColor: AppColors.textTertiary,
                ),
                decoration: const InputDecoration(
                  isCollapsed: true,
                  border: InputBorder.none,
                  hintText: 'Task title...',
                  hintStyle: TextStyle(
                    fontFamily: _kFontFamily,
                    fontSize: 15,
                    fontWeight: FontWeight.w400,
                    height: 1.5,
                    color: AppColors.textTertiary,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// ImageBlock — dashed drop-zone placeholder ("Click to add image").
///
/// Stateless and controller-free: nothing to preserve across rebuilds.
///
/// Flutter has no built-in dashed border, so a small CustomPainter walks
/// the rounded-rect contour with PathMetrics and paints dash/gap segments —
/// the same technique the ink strikethrough uses for partial strokes.
class ImageBlock extends StatelessWidget {
  const ImageBlock({super.key, this.onTap});

  /// Demo action — a real image picker is out of scope for now.
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        height: _kImageBlockHeight,
        decoration: BoxDecoration(
          color: AppColors.surfaceCard,
          borderRadius: BorderRadius.circular(_kRadiusXl),
        ),
        child: CustomPaint(
          painter: _DashedRRectPainter(
            color: AppColors.textTertiary,
            radius: _kRadiusXl,
          ),
          child: Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(
                  Icons.image_outlined,
                  size: 24,
                  color: AppColors.textTertiary,
                ),
                const SizedBox(width: 8),
                // Body-S scale: 13px / 400.
                const Text(
                  'Click to add image',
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
          ),
        ),
      ),
    );
  }
}

/// Paints a 1px dashed rounded rectangle (6px dash / 4px gap).
class _DashedRRectPainter extends CustomPainter {
  const _DashedRRectPainter({required this.color, required this.radius});

  final Color color;
  final double radius;

  static const double _strokeWidth = 1;
  static const double _dashLength = 6;
  static const double _gapLength = 4;

  @override
  void paint(Canvas canvas, Size size) {
    // Deflate by half the stroke width so the dashes stay inside bounds.
    final RRect rrect = RRect.fromRectAndRadius(
      (Offset.zero & size).deflate(_strokeWidth / 2),
      Radius.circular(radius),
    );
    final Path path = Path()..addRRect(rrect);
    // No explicit type here: PathMetric is not re-exported by
    // material.dart (it lives in dart:ui), so we rely on type inference —
    // same as in task_card.dart / canvas_block.dart.
    final metric = path.computeMetrics().first;
    final Paint paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = _strokeWidth
      ..color = color;

    // Walk the closed contour drawing dash/gap segments.
    double distance = 0;
    while (distance < metric.length) {
      final double end = math.min(distance + _dashLength, metric.length);
      canvas.drawPath(metric.extractPath(distance, end), paint);
      distance = end + _gapLength;
    }
  }

  @override
  bool shouldRepaint(_DashedRRectPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.radius != radius;
}
