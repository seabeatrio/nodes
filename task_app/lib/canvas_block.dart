import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import 'app_colors.dart';

// Shared tokens (mirrors the other widget files; file-local by design).
const String _kFontFamily = 'Manrope';
const Duration _kAnimationDuration = Duration(milliseconds: 200);
const double _kCanvasHeight = 300; // fixed for V1, per the task brief
const double _kRadiusLg = 16; // radius-lg — canvas block
const double _kRadiusXl = 20; // radius-xl — floating toolbar
const double _kPenWidth = 2.5; // base stroke width
const double _kHighlighterWidth = 8; // highlighter stroke width
const double _kHighlighterOpacity = 0.4; // highlighter translucency
const double _kDotGridStep = 24; // paper texture: dot every 24px
const double _kDotRadius = 1.5; // paper texture: dot radius
const double _kToolbarBlur = 12; // backdrop blur (agents.md, 2.9)
const double _kToolbarBottomInset = 16; // 16px above the canvas edge

/// Drawing tools of the floating toolbar.
enum _CanvasTool { pen, highlighter, eraser }

/// One vector stroke: an ordered point list with per-point pressure,
/// a color and an opacity.
///
/// Pressure is stored as a WIDTH SCALE per point, not as the raw sensor
/// value: 1.0 when the device has no pressure sensor (mouse/touch report a
/// constant 1.0), and `0.5 + pressure` (→ 0.5×..1.5×) for stylus input, so
/// the stroke width is "2.5px base, up to 1.5× at full pressure". Storing
/// the ready-to-use scale keeps the painter free of device heuristics.
class Stroke {
  Stroke({
    required this.points,
    required this.pressures,
    required this.color,
    required this.baseWidth,
    this.opacity = 1.0,
  });

  final List<Offset> points;
  final List<double> pressures;
  final Color color;
  final double baseWidth;
  final double opacity;

  /// Appends a sampled point while the stroke is being drawn.
  void addPoint(Offset point, double pressureScale) {
    points.add(point);
    pressures.add(pressureScale);
  }

  /// Stroke width: base width scaled by the average pressure of the stroke.
  double get width {
    double sum = 0;
    for (final double p in pressures) {
      sum += p;
    }
    return baseWidth * (sum / pressures.length);
  }

  /// Bounding box, used by the eraser hit-test.
  Rect get bounds {
    double minX = points.first.dx;
    double maxX = minX;
    double minY = points.first.dy;
    double maxY = minY;
    for (final Offset p in points) {
      minX = math.min(minX, p.dx);
      maxX = math.max(maxX, p.dx);
      minY = math.min(minY, p.dy);
      maxY = math.max(maxY, p.dy);
    }
    return Rect.fromLTRB(minX, minY, maxX, maxY);
  }

  /// JSON map for SQLite persistence: blocks.content stores a JSON array
  /// of these maps. Lives here because Stroke owns its fields.
  Map<String, Object?> toJson() => <String, Object?>{
        // [[x, y], ...] pairs — compact and resilient to parsing.
        'points': <Object?>[
          for (final Offset p in points) <double>[p.dx, p.dy],
        ],
        'pressures': pressures,
        // Color as a 32-bit ARGB int.
        'color': color.value,
        'opacity': opacity,
        'baseWidth': baseWidth,
      };

  /// Restores a stroke from its persisted JSON map. Malformed entries
  /// throw — the caller catches and starts with a blank canvas instead of
  /// crashing the editor.
  static Stroke fromJson(Map<String, Object?> json) {
    final List<Object?> rawPoints = json['points'] as List<Object?>;
    final List<Offset> points = <Offset>[
      for (var i = 0; i + 1 < rawPoints.length; i += 2)
        Offset(
          (rawPoints[i] as num).toDouble(),
          (rawPoints[i + 1] as num).toDouble(),
        ),
    ];
    final List<double> pressures = <double>[
      for (final Object? p in json['pressures'] as List<Object?>)
        (p as num).toDouble(),
    ];
    return Stroke(
      points: points,
      pressures: pressures,
      color: Color((json['color'] as num).toInt()),
      baseWidth: (json['baseWidth'] as num).toDouble(),
      opacity: (json['opacity'] as num?)?.toDouble() ?? 1.0,
    );
  }
}

/// CanvasBlock — a 300px vector drawing surface with a dot-grid paper
/// texture and a floating glass toolbar (pen / highlighter / eraser /
/// colors / clear all).
///
/// Design-system references (agents.md, section 2):
/// - surface: `surface-card`, border 1px `divider`, radius-lg (16px);
/// - paper texture: faint dot grid (24px pitch, `divider` color, 1.5px dots);
/// - toolbar: `surface-elevated` + backdrop-blur 12px, radius-xl (20px),
///   `shadow-lg`, height 56px — the "floating drawing panel" from 2.9;
/// - active tool: 15% `accent-notes` background + amber icon;
/// - toolbar shows when the canvas is focused (tap inside), fades out
///   200ms on a tap outside ([TapRegion]).
///
/// Input: raw [Listener] pointer events (mouse / touch / stylus pressure),
/// not a gesture recognizer — so pressure and exact positions survive.
/// A no-op pan [GestureDetector] sits on top purely to win the gesture
/// arena over the page scroll, otherwise drawing vertically would also
/// scroll the note.
class CanvasBlock extends StatefulWidget {
  const CanvasBlock({
    super.key,
    this.seedDemo = false,
    this.initialStrokes = const <Stroke>[],
    this.onStrokesChanged,
  });

  /// When true, seeds the canvas with sample strokes after the first
  /// layout pass. Skipped automatically when strokes were restored from
  /// the database ([initialStrokes] not empty), so restored canvases stay
  /// exactly as drawn.
  final bool seedDemo;

  /// Strokes restored from SQLite (parsed from the block's JSON content).
  final List<Stroke> initialStrokes;

  /// Called when the drawing is FINALIZED — a stroke is committed, erased
  /// or everything is cleared — with the full current stroke list. Never
  /// called per pointer move; the screen serializes this into
  /// blocks.content and writes it to SQLite.
  final ValueChanged<List<Stroke>>? onStrokesChanged;

  @override
  State<CanvasBlock> createState() => _CanvasBlockState();
}

class _CanvasBlockState extends State<CanvasBlock> {
  bool _focused = false;
  _CanvasTool _tool = _CanvasTool.pen;
  Color _color = AppColors.textPrimary;
  final List<Stroke> _strokes = <Stroke>[];
  Stroke? _active; // stroke currently being drawn
  /// Bumped on every stroke mutation; the painter compares it in
  /// shouldRepaint, which is cheaper than deep-comparing point lists.
  int _revision = 0;

  @override
  void initState() {
    super.initState();
    // Restore persisted strokes (empty for a brand-new block).
    _strokes.addAll(widget.initialStrokes);
    if (widget.seedDemo) {
      // Canvas size is only known after the first layout pass.
      WidgetsBinding.instance.addPostFrameCallback((_) => _seedDemoStrokes());
    }
  }

  // --- Pointer input -----------------------------------------------------

  /// Mouse/touch report a constant pressure (pressureMin == pressureMax) —
  /// treated as "no sensor". Styluses report a real range; their width
  /// scale is 0.5 + pressure, i.e. 0.5×..1.5× with 1.0 at mid pressure.
  double _pressureScaleOf(PointerEvent event) {
    if (event.pressureMin == event.pressureMax) {
      return 1.0;
    }
    return 0.5 + event.pressure;
  }

  void _onPointerDown(PointerEvent event) {
    // Any contact with the surface focuses the canvas → toolbar appears.
    _setFocused(true);

    final Offset position = event.localPosition;
    if (_tool == _CanvasTool.eraser) {
      bool changed = false;
      setState(() {
        changed = _eraseAt(position);
        _revision++;
      });
      if (changed) {
        // Erasing is finalizing → persist.
        _notifyStrokesChanged();
      }
      return;
    }
    setState(() {
      _active = Stroke(
        points: <Offset>[position],
        pressures: <double>[_pressureScaleOf(event)],
        color: _tool == _CanvasTool.highlighter
            ? AppColors.accentNotes
            : _color,
        baseWidth: _tool == _CanvasTool.highlighter
            ? _kHighlighterWidth
            : _kPenWidth,
        opacity:
            _tool == _CanvasTool.highlighter ? _kHighlighterOpacity : 1.0,
      );
      _revision++;
    });
  }

  void _onPointerMove(PointerEvent event) {
    if (_tool == _CanvasTool.eraser) {
      // Hover moves (no button pressed) must NOT erase — only a drag.
      if (!event.down) {
        return;
      }
      final bool changed = _eraseAt(event.localPosition);
      if (changed) {
        setState(() => _revision++);
        // Erasing is finalizing → persist.
        _notifyStrokesChanged();
      }
      return;
    }

    final Stroke? active = _active;
    if (active == null) {
      return; // hover move without a pressed button
    }
    final Offset position = event.localPosition;
    // Skip duplicate points: zero-length segments produce degenerate
    // metrics and pointless repaints.
    if (active.points.last == position) {
      return;
    }
    setState(() {
      active.addPoint(position, _pressureScaleOf(event));
      _revision++;
    });
  }

  void _onPointerUp(PointerEvent event) {
    final Stroke? active = _active;
    if (active == null) {
      return;
    }
    setState(() {
      _strokes.add(active);
      _active = null;
      _revision++;
    });
    // The stroke is final → persist.
    _notifyStrokesChanged();
  }

  /// Pushes the current stroke list to the parent (which serializes it
  /// into SQLite). Called only on finalizing events, never per move.
  void _notifyStrokesChanged() {
    widget.onStrokesChanged?.call(List<Stroke>.unmodifiable(_strokes));
  }

  /// Removes every stroke whose bounding box contains [position].
  /// Returns true when something was erased (→ repaint needed).
  bool _eraseAt(Offset position) {
    final int before = _strokes.length;
    _strokes.removeWhere((Stroke stroke) => stroke.bounds.contains(position));
    return _strokes.length != before;
  }

  // --- State changes -----------------------------------------------------

  void _setFocused(bool value) {
    if (_focused == value) {
      return;
    }
    setState(() => _focused = value);
  }

  void _selectTool(_CanvasTool tool) {
    setState(() => _tool = tool);
  }

  void _selectColor(Color color) {
    setState(() {
      _color = color;
      // The highlighter has a fixed amber look, so picking a color implies
      // switching back to the pen.
      _tool = _CanvasTool.pen;
    });
  }

  void _clearAll() {
    if (_strokes.isEmpty) {
      return;
    }
    setState(() {
      _strokes.clear();
      _revision++;
    });
    // Clearing is finalizing → persist (the content becomes an empty
    // JSON array, so a reload shows an empty canvas, not the old art).
    _notifyStrokesChanged();
  }

  /// Seeds 3 sample strokes (irregular circle + arrow) fitted to the real
  /// canvas size, so the feature is visible on first load.
  void _seedDemoStrokes() {
    if (!mounted || _strokes.isNotEmpty) {
      return;
    }
    final RenderBox? box = context.findRenderObject() as RenderBox?;
    final Size? size = box?.size;
    if (size == null || size.width < 160) {
      return; // too narrow to place the demo art meaningfully
    }
    setState(() {
      _strokes.addAll(_demoStrokes(size));
      _revision++;
    });
  }

  static List<Stroke> _demoStrokes(Size size) {
    final double w = size.width;
    final double h = size.height;

    // 1) Circle — a parametric loop with a slight radius wobble, which
    //    reads as hand-drawn once smoothed.
    final Offset center = Offset(w * 0.20, h * 0.52);
    final double radius = math.min(h * 0.26, 52);
    final List<Offset> circle = List<Offset>.generate(48, (int i) {
      final double t = (i / 48) * 2 * math.pi;
      final double wobble = 1.0 + 0.05 * math.sin(3 * t);
      return center + Offset(math.cos(t), math.sin(t)) * (radius * wobble);
    });

    // 2) Arrow shaft — three points, gently curved.
    final Offset tip = Offset(w * 0.72, h * 0.40);
    final List<Offset> shaft = <Offset>[
      Offset(w * 0.42, h * 0.62),
      Offset(w * 0.57, h * 0.52),
      tip,
    ];

    // 3) Arrowhead — a V whose tip coincides with the shaft tip.
    final Offset direction = (tip - shaft[1]) / (tip - shaft[1]).distance;
    final Offset barb1 = tip - _rotate(direction, 0.5) * 26;
    final Offset barb2 = tip - _rotate(direction, -0.5) * 26;
    final List<Offset> head = <Offset>[barb1, tip, barb2];

    return <Stroke>[
      Stroke(
        points: circle,
        pressures: List<double>.filled(circle.length, 1.0),
        color: AppColors.textPrimary,
        baseWidth: _kPenWidth,
      ),
      Stroke(
        points: shaft,
        pressures: List<double>.filled(shaft.length, 1.0),
        color: AppColors.textPrimary,
        baseWidth: _kPenWidth,
      ),
      Stroke(
        points: head,
        pressures: List<double>.filled(head.length, 1.0),
        color: AppColors.textPrimary,
        baseWidth: _kPenWidth,
      ),
    ];
  }

  static Offset _rotate(Offset v, double angle) => Offset(
        v.dx * math.cos(angle) - v.dy * math.sin(angle),
        v.dx * math.sin(angle) + v.dy * math.cos(angle),
      );

  // --- Build -------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final bool isEmpty = _strokes.isEmpty && _active == null;

    return TapRegion(
      // A pointer down anywhere outside this subtree unfocuses the canvas
      // and fades the toolbar out.
      onTapOutside: (_) => _setFocused(false),
      child: Container(
        height: _kCanvasHeight,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: AppColors.surfaceCard,
          borderRadius: BorderRadius.circular(_kRadiusLg),
          border: Border.all(color: AppColors.divider),
        ),
        child: Stack(
          children: [
            // Paper texture: faint dot grid under the strokes.
            const Positioned.fill(
              child: CustomPaint(painter: _DotGridPainter()),
            ),
            // Drawing surface: raw pointer events + stroke rendering.
            Positioned.fill(
              child: Listener(
                onPointerDown: _onPointerDown,
                onPointerMove: _onPointerMove,
                onPointerUp: _onPointerUp,
                onPointerCancel: _onPointerUp,
                child: GestureDetector(
                  // No-op pan handlers: they exist only to win the gesture
                  // arena against the page's SingleChildScrollView, so a
                  // vertical drawing drag does not scroll the note. Actual
                  // input handling happens in the Listener above.
                  onPanStart: (_) {},
                  onPanUpdate: (_) {},
                  onPanEnd: (_) {},
                  child: CustomPaint(
                    painter: StrokePainter(
                      revision: _revision,
                      strokes: _strokes,
                      active: _active,
                    ),
                    child: isEmpty
                        ? const Center(
                            child: Text(
                              'Draw or write here...',
                              style: TextStyle(
                                fontFamily: _kFontFamily,
                                fontSize: 15,
                                fontWeight: FontWeight.w400,
                                height: 1.5,
                                color: AppColors.textTertiary,
                              ),
                            ),
                          )
                        : null,
                  ),
                ),
              ),
            ),
            // Floating toolbar, 16px above the bottom edge, shown while the
            // canvas is focused (200ms fade per the task brief).
            Positioned(
              left: 0,
              right: 0,
              bottom: _kToolbarBottomInset,
              child: IgnorePointer(
                ignoring: !_focused,
                child: AnimatedOpacity(
                  duration: _kAnimationDuration,
                  curve: Curves.easeOut,
                  opacity: _focused ? 1.0 : 0.0,
                  child: Center(
                    child: _Toolbar(
                      tool: _tool,
                      color: _color,
                      onToolSelected: _selectTool,
                      onColorSelected: _selectColor,
                      onClear: _clearAll,
                    ),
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

/// Floating drawing panel: surface-elevated glass with backdrop blur,
/// radius-xl, shadow-lg, 56px high (agents.md, 2.9).
class _Toolbar extends StatelessWidget {
  const _Toolbar({
    required this.tool,
    required this.color,
    required this.onToolSelected,
    required this.onColorSelected,
    required this.onClear,
  });

  final _CanvasTool tool;
  final Color color;
  final ValueChanged<_CanvasTool> onToolSelected;
  final ValueChanged<Color> onColorSelected;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 56,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(_kRadiusXl),
        boxShadow: AppShadows.lg,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(_kRadiusXl),
        child: BackdropFilter(
          filter: ImageFilter.blur(
            sigmaX: _kToolbarBlur,
            sigmaY: _kToolbarBlur,
          ),
          child: Container(
            // Semi-transparent surface-elevated: the tint stays warm while
            // the backdrop blur shows the strokes sliding underneath.
            color: AppColors.surfaceElevated.withOpacity(0.85),
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _ToolButton(
                  icon: Icons.edit_outlined,
                  active: tool == _CanvasTool.pen,
                  onTap: () => onToolSelected(_CanvasTool.pen),
                ),
                const SizedBox(width: 2),
                _ToolButton(
                  icon: Icons.highlight,
                  active: tool == _CanvasTool.highlighter,
                  onTap: () => onToolSelected(_CanvasTool.highlighter),
                ),
                const SizedBox(width: 2),
                _ToolButton(
                  icon: Icons.cleaning_services,
                  active: tool == _CanvasTool.eraser,
                  onTap: () => onToolSelected(_CanvasTool.eraser),
                ),
                const _ToolbarDivider(),
                _ColorDot(
                  color: AppColors.textPrimary,
                  selected: color == AppColors.textPrimary,
                  onTap: () => onColorSelected(AppColors.textPrimary),
                ),
                const SizedBox(width: 4),
                _ColorDot(
                  color: AppColors.accentNotes,
                  selected: color == AppColors.accentNotes,
                  onTap: () => onColorSelected(AppColors.accentNotes),
                ),
                const SizedBox(width: 4),
                _ColorDot(
                  color: AppColors.accentCards,
                  selected: color == AppColors.accentCards,
                  onTap: () => onColorSelected(AppColors.accentCards),
                ),
                const SizedBox(width: 4),
                _ColorDot(
                  color: AppColors.accentTasks,
                  selected: color == AppColors.accentTasks,
                  onTap: () => onColorSelected(AppColors.accentTasks),
                ),
                const _ToolbarDivider(),
                _ToolButton(
                  icon: Icons.delete_outline,
                  active: false,
                  onTap: onClear,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Thin separator between toolbar groups.
class _ToolbarDivider extends StatelessWidget {
  const _ToolbarDivider();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Container(width: 1, height: 24, color: AppColors.divider),
    );
  }
}

/// Icon-only tool button: 40×40, radius-full.
/// Active state: 15% accent-notes background + amber icon (task brief);
/// inactive: text-secondary, hover → text-primary.
class _ToolButton extends StatefulWidget {
  const _ToolButton({
    required this.icon,
    required this.active,
    required this.onTap,
  });

  final IconData icon;
  final bool active;
  final VoidCallback onTap;

  @override
  State<_ToolButton> createState() => _ToolButtonState();
}

class _ToolButtonState extends State<_ToolButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final Color targetColor = widget.active
        ? AppColors.accentNotes
        : (_hovered ? AppColors.textPrimary : AppColors.textSecondary);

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
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            shape: BoxShape.circle, // radius-full
            color: widget.active
                ? AppColors.accentNotes.withOpacity(0.15)
                : Colors.transparent,
          ),
          child: Center(
            child: TweenAnimationBuilder<Color?>(
              tween: ColorTween(
                begin: AppColors.textSecondary,
                end: targetColor,
              ),
              duration: _kAnimationDuration,
              builder: (context, color, _) =>
                  Icon(widget.icon, size: 20, color: color),
            ),
          ),
        ),
      ),
    );
  }
}

/// Color swatch: a 16px dot inside a 24px hit area; the selected swatch
/// gets a 2px ring in its own color.
class _ColorDot extends StatelessWidget {
  const _ColorDot({
    required this.color,
    required this.selected,
    required this.onTap,
  });

  final Color color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: Container(
          width: 24,
          height: 24,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            border: Border.all(
              color: selected ? color : Colors.transparent,
              width: 2,
            ),
          ),
          padding: const EdgeInsets.all(3),
          child: Container(
            decoration: BoxDecoration(shape: BoxShape.circle, color: color),
          ),
        ),
      ),
    );
  }
}

/// Paints the paper texture: faint dots on a 24px grid, inset 12px so edge
/// dots are not clipped by the rounded border.
class _DotGridPainter extends CustomPainter {
  const _DotGridPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final Paint paint = Paint()..color = AppColors.divider;
    const double inset = _kDotGridStep / 2;
    for (double y = inset; y < size.height; y += _kDotGridStep) {
      for (double x = inset; x < size.width; x += _kDotGridStep) {
        canvas.drawCircle(Offset(x, y), _kDotRadius, paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DotGridPainter oldDelegate) => false;
}

/// Renders committed strokes + the in-progress stroke.
///
/// Each stroke becomes ONE smooth path: quadratic bezier segments through
/// the midpoints of consecutive points (the raw points act as control
/// coordinates), with round caps/joins. A single-point stroke is drawn as
/// a dot, so pen taps leave a mark.
class StrokePainter extends CustomPainter {
  StrokePainter({
    required this.revision,
    required this.strokes,
    required this.active,
  });

  /// Mutation counter from the widget; compared in [shouldRepaint].
  final int revision;
  final List<Stroke> strokes;
  final Stroke? active;

  @override
  void paint(Canvas canvas, Size size) {
    final List<Stroke> all =
        active == null ? strokes : <Stroke>[...strokes, active!];

    for (final Stroke stroke in all) {
      final Paint paint = Paint()
        ..color = stroke.color.withOpacity(stroke.opacity)
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke.width
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;

      if (stroke.points.length == 1) {
        canvas.drawCircle(
          stroke.points.single,
          stroke.width / 2,
          Paint()..color = stroke.color.withOpacity(stroke.opacity),
        );
      } else {
        canvas.drawPath(_smoothedPath(stroke.points), paint);
      }
    }
  }

  /// Midpoint smoothing: run the path through the midpoints between
  /// consecutive sampled points while using the sampled points themselves
  /// as quadratic control coordinates — a raw polyline becomes a soft,
  /// hand-drawn curve without any external package.
  static Path _smoothedPath(List<Offset> points) {
    final Path path = Path()..moveTo(points.first.dx, points.first.dy);
    for (int i = 1; i < points.length - 1; i++) {
      final Offset midpoint = Offset(
        (points[i].dx + points[i + 1].dx) / 2,
        (points[i].dy + points[i + 1].dy) / 2,
      );
      path.quadraticBezierTo(
        points[i].dx,
        points[i].dy,
        midpoint.dx,
        midpoint.dy,
      );
    }
    path.lineTo(points.last.dx, points.last.dy);
    return path;
  }

  @override
  bool shouldRepaint(StrokePainter oldDelegate) =>
      oldDelegate.revision != revision;
}
