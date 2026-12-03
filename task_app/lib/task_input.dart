import 'dart:async';

import 'package:flutter/material.dart';

import 'app_colors.dart';
import 'category_chip.dart';

// Shared tokens (mirrors task_card.dart). They stay file-local so each demo
// widget remains self-contained; a shared tokens file is a possible refactor.
const String _kFontFamily = 'Manrope';
const Duration _kAnimationDuration = Duration(milliseconds: 200);
const double _kRadiusLg = 16; // radius-lg
const double _kRadiusMd = 12; // radius-md — the slimmer tag row
const double _kRowHeight = 56; // same height as TaskCard
const double _kTagRowHeight = 44; // button-height token (agents.md, 2.9)
const double _kRowPaddingH = 16;
const double _kIconHitArea = 32;

/// Debounce for the tag-autocomplete lookup — keeps the SQLite LIKE query
/// from firing on every keystroke while still feeling instant.
const Duration _kSuggestDebounce = Duration(milliseconds: 200);

/// Input row for adding new tasks WITH smart tags (WAVE 4).
///
/// Layout: the historical 56px title row, then a slimmer 44px tag row
/// ("# tags"), then (while typing) a Wrap of suggestion chips sourced from
/// SQLite through [tagSuggester].
///
/// Tag grammar: comma/space separated, `#` prefix optional, lowercased on
/// parse so `#Home` and `home` are the same tag.
///
/// Design-system references (agents.md, section 2):
/// - title row: height 56 (same as TaskCard), radius-lg, border 1px
///   `divider`, background `surface-card`, NO shadow in the base state;
///   focused: border becomes 2px `accent-tasks` (animated 200ms ease-out);
/// - tag row: height 44 (Button height token), radius-md, same colors;
/// - suggestion chips reuse [CategoryChip] in the tasks accent.
class TaskInput extends StatefulWidget {
  const TaskInput({
    super.key,
    this.hintText = 'Add a task for today...',
    required this.onSubmit,
    this.tagSuggester,
  });

  /// Placeholder shown while the field is empty.
  final String hintText;

  /// Called with the parsed (title, tags) on Enter or + button press.
  /// Tags arrive normalized: trimmed, lowercased, no '#' prefixes.
  final void Function(String title, List<String> tags) onSubmit;

  /// Smart-tag autocomplete source (SQLite LIKE behind it). Null disables
  /// suggestions — the tag row still works, it just never suggests.
  final Future<Set<String>> Function(String query)? tagSuggester;

  @override
  State<TaskInput> createState() => _TaskInputState();
}

class _TaskInputState extends State<TaskInput> {
  final TextEditingController _controller = TextEditingController();
  final TextEditingController _tagsController = TextEditingController();
  final FocusNode _focusNode = FocusNode();
  final FocusNode _tagsFocusNode = FocusNode();
  bool _focused = false;
  Timer? _suggestDebounce;
  List<String> _suggestions = const <String>[];

  @override
  void initState() {
    super.initState();
    // FocusNode listener (not Focus widget) — simplest way to rebuild the
    // border when focus enters/leaves the field.
    _focusNode.addListener(_handleFocusChange);
    _tagsFocusNode.addListener(_handleFocusChange);
  }

  void _handleFocusChange() {
    setState(() => _focused =
        _focusNode.hasFocus || _tagsFocusNode.hasFocus);
  }

  /// The token currently being typed: text after the last separator, with
  /// any '#' stripped — that is what the suggester searches for.
  String _currentQueryToken() {
    final String raw = _tagsController.text;
    final int idx = raw.lastIndexOf(RegExp(r'[ ,]'));
    final String token =
        (idx < 0 ? raw : raw.substring(idx + 1)).trim();
    return token.replaceAll('#', '');
  }

  /// Parses the whole tag field: separators = spaces and/or commas, '#'
  /// prefixes optional, result lowercased and de-duplicated in order.
  List<String> _parseTags() {
    final Set<String> tags = <String>{
      for (final String part in _tagsController.text.split(RegExp(r'[ ,]+')))
        part.trim().replaceAll('#', '').toLowerCase(),
    }..removeWhere((String t) => t.isEmpty);
    return tags.toList();
  }

  void _onTagsChanged(String _) {
    final String query = _currentQueryToken();
    _suggestDebounce?.cancel();
    if (query.isEmpty || widget.tagSuggester == null) {
      setState(() => _suggestions = const <String>[]);
      return;
    }
    _suggestDebounce = Timer(_kSuggestDebounce, () async {
      final Set<String> found = await widget.tagSuggester!(query);
      if (!mounted) return;
      setState(() {
        _suggestions = <String>[
          for (final String t in found)
            if (!_parseTags().contains(t)) t,
        ].take(6).toList();
      });
    });
  }

  /// Suggestion chip tap: replace the token being typed with the full tag.
  void _applySuggestion(String tag) {
    final String raw = _tagsController.text;
    final int idx = raw.lastIndexOf(RegExp(r'[ ,]'));
    _tagsController.text =
        '${idx < 0 ? '' : raw.substring(0, idx + 1)}$tag ';
    _tagsController.selection = TextSelection.collapsed(
      offset: _tagsController.text.length,
    );
    setState(() => _suggestions = const <String>[]);
    _onTagsChanged('');
  }

  void _submit() {
    final String text = _controller.text.trim();
    // Empty submissions are silently ignored (no error state in the demo).
    if (text.isEmpty) return;
    widget.onSubmit(text, _parseTags());
    _controller.clear();
    _tagsController.clear();
    setState(() => _suggestions = const <String>[]);
    // Focus is NOT dropped: rapid multi-task entry stays friction-free.
  }

  @override
  void dispose() {
    _suggestDebounce?.cancel();
    _focusNode.removeListener(_handleFocusChange);
    _tagsFocusNode.removeListener(_handleFocusChange);
    _focusNode.dispose();
    _tagsFocusNode.dispose();
    _controller.dispose();
    _tagsController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildTitleRow(),
        const SizedBox(height: 8),
        _buildTagRow(),
        if (_suggestions.isNotEmpty) _buildSuggestions(),
      ],
    );
  }

  Widget _buildTitleRow() {
    return AnimatedContainer(
      duration: _kAnimationDuration,
      curve: Curves.easeOut,
      height: _kRowHeight,
      padding: const EdgeInsets.symmetric(horizontal: _kRowPaddingH),
      decoration: BoxDecoration(
        color: AppColors.surfaceCard,
        borderRadius: BorderRadius.circular(_kRadiusLg),
        // 1px `divider` → 2px `accent-tasks` on focus; both the color and
        // the width are animated by AnimatedContainer.
        border: Border.all(
          color: _focused ? AppColors.accentTasks : AppColors.divider,
          width: _focused ? 2 : 1,
        ),
        // No shadow: base cards carry only a border (design-system rule).
      ),
      child: Row(
        children: [
          Expanded(
            child: TextField(
              controller: _controller,
              focusNode: _focusNode,
              onSubmitted: (_) => _submit(),
              textInputAction: TextInputAction.done,
              cursorColor: AppColors.accentTasks,
              style: const TextStyle(
                fontFamily: _kFontFamily,
                fontSize: 15,
                fontWeight: FontWeight.w400,
                height: 1.5,
                color: AppColors.textPrimary,
              ),
              // No border, no background, no built-in padding — the row
              // itself provides all of the card chrome.
              decoration: InputDecoration(
                isCollapsed: true,
                border: InputBorder.none,
                hintText: widget.hintText,
                hintStyle: const TextStyle(
                  fontFamily: _kFontFamily,
                  fontSize: 15,
                  fontWeight: FontWeight.w400,
                  height: 1.5,
                  color: AppColors.textTertiary,
                ),
              ),
            ),
          ),
          const SizedBox(width: 8),
          _AddButton(onTap: _submit),
        ],
      ),
    );
  }

  /// Slim tag row: Body-S text (13/400), '#' glyph as the affordance.
  Widget _buildTagRow() {
    return Container(
      height: _kTagRowHeight,
      padding: const EdgeInsets.symmetric(horizontal: _kRowPaddingH),
      decoration: BoxDecoration(
        color: AppColors.surfaceCard,
        borderRadius: BorderRadius.circular(_kRadiusMd),
        border: Border.all(
          color: _focused ? AppColors.accentTasks : AppColors.divider,
          width: _focused ? 2 : 1,
        ),
      ),
      child: Row(
        children: [
          const Icon(Icons.tag, size: 16, color: AppColors.textTertiary),
          const SizedBox(width: 8),
          Expanded(
            child: TextField(
              controller: _tagsController,
              focusNode: _tagsFocusNode,
              onChanged: _onTagsChanged,
              onSubmitted: (_) => _submit(),
              textInputAction: TextInputAction.done,
              cursorColor: AppColors.accentTasks,
              style: const TextStyle(
                fontFamily: _kFontFamily,
                fontSize: 13,
                fontWeight: FontWeight.w400,
                height: 1.4,
                color: AppColors.textSecondary,
              ),
              decoration: const InputDecoration(
                isCollapsed: true,
                border: InputBorder.none,
                hintText: 'tags — comma or space separated',
                hintStyle: TextStyle(
                  fontFamily: _kFontFamily,
                  fontSize: 13,
                  fontWeight: FontWeight.w400,
                  height: 1.4,
                  color: AppColors.textTertiary,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Autocomplete suggestions: plain chips under the tag row (tap → the
  /// token completes). A dropdown overlay would fight the cream surface;
  /// inline chips keep the paper metaphor.
  Widget _buildSuggestions() {
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        children: <Widget>[
          for (final String tag in _suggestions)
            CategoryChip(
              label: tag,
              showHash: true,
              color: AppColors.accentTasks,
              onTap: () => _applySuggestion(tag),
            ),
        ],
      ),
    );
  }
}

/// + submit button: 20px icon in `text-tertiary`, hover → `text-secondary`
/// (same hover language as the ⋮ button in TaskCard for consistency).
class _AddButton extends StatefulWidget {
  const _AddButton({required this.onTap});

  final VoidCallback onTap;

  @override
  State<_AddButton> createState() => _AddButtonState();
}

class _AddButtonState extends State<_AddButton> {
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
          width: _kIconHitArea,
          height: _kIconHitArea,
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
                  Icon(Icons.add, size: 20, color: color),
            ),
          ),
        ),
      ),
    );
  }
}
