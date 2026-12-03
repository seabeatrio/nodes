import 'package:flutter/material.dart';

/// Design tokens of the "Warm Working Glow" design system (agents.md, section 2).
///
/// Single source of truth for colors: widgets must reference these constants
/// and never hardcode hex values, so a palette change stays a one-file edit.
class AppColors {
  AppColors._(); // Static token holder — no instances.

  // --- Surfaces ---
  /// Main cream background.
  static const Color surfaceBase = Color(0xFFF4F1EA);
  /// Cards and blocks.
  static const Color surfaceCard = Color(0xFFFFFFFF);
  /// Modals, raised elements.
  static const Color surfaceElevated = Color(0xFFFAF8F3);
  /// Hover states.
  static const Color surfaceHover = Color(0xFFEDEAE1);

  // --- Text ---
  static const Color textPrimary = Color(0xFF1C1917);
  static const Color textSecondary = Color(0xFF57534E);
  static const Color textTertiary = Color(0xFFA8A29E);

  // --- Lines ---
  /// Card borders and dividers.
  static const Color divider = Color(0xFFE7E5E4);

  // --- Module accents ---
  static const Color accentNotes = Color(0xFFD97706); // amber
  static const Color accentTasks = Color(0xFF6B8E5B); // sage green
  static const Color accentCards = Color(0xFF7C3AED); // indigo
  static const Color accentCalendar = Color(0xFFC2410C); // terracotta

  // --- AI / Pro gradient (agents.md §2: «AI / Pro: градиент #7C3AED → #F97316») ---
  /// AI gradient start — the indigo half of the Pro gradient.
  static const Color aiGradientStart = Color(0xFF7C3AED);
  /// AI gradient end — the warm orange half of the Pro gradient.
  static const Color aiGradientEnd = Color(0xFFF97316);

  // --- Task category palette (WAVE 2, derived from §2.2) ---------------------
  //
  // Four MUTED tones that coexist with the module accents on the cream
  // surface. Rule: every tone is a desaturated/softened child of an
  // existing §2.2 hue — no new hue families enter the palette.
  //
  //   work     → info (#2563EB) desaturated to a steel blue; reads calm
  //              next to the sage tasks accent without stealing focus.
  //   personal → cards indigo (#7C3AED) lightened + desaturated to lavender.
  //   health   → error red (#DC2626) desaturated to a dusty rose: warm,
  //              human, NOT alarming (red is reserved for priority/error).
  //   study    → notes amber (#D97706) softened to ochre — study lives in
  //              notes (§4.4), so the kinship is intentional.
  //
  // All four sit in the same mid-value band as the module accents: darker
  // than text-tertiary (readable as chip text at Caption size on the 10%
  // tint), lighter than text-primary (never competes with body copy).
  static const Color categoryWork = Color(0xFF5C7CAA);
  static const Color categoryPersonal = Color(0xFF8A7DC9);
  static const Color categoryHealth = Color(0xFFC26D6D);
  static const Color categoryStudy = Color(0xFFC79A57);

  /// Resolves a task category name to its palette tone. Unknown or unset
  /// categories degrade to `text-tertiary` — a chip without a tone is a
  /// neutral chip, never a crash.
  static Color categoryColor(String? category) {
    switch (category) {
      case 'work':
        return categoryWork;
      case 'personal':
        return categoryPersonal;
      case 'health':
        return categoryHealth;
      case 'study':
        return categoryStudy;
      default:
        return textTertiary;
    }
  }

  /// Priority levels use the §2.2 semantic tokens directly — 3=high draws
  /// the eye via `error`, 2=medium via `warning`, 1=low via `success`,
  /// 0=none stays invisible (no dot at all). Reuses existing tokens, so
  /// priority can never drift away from the semantic palette.
  static Color priorityColor(int priority) {
    switch (priority) {
      case 3:
        return error;
      case 2:
        return warning;
      case 1:
        return success;
      default:
        return textTertiary;
    }
  }

  // --- Semantic ---
  static const Color success = Color(0xFF16A34A);
  static const Color warning = Color(0xFFD97706);
  static const Color error = Color(0xFFDC2626);
  static const Color info = Color(0xFF2563EB);
}

/// Elevation tokens (agents.md, section 2.5).
///
/// Design-system rule: base cards carry ONLY a 1px `divider` border, no shadow.
/// Shadows appear exclusively on hover or drag.
class AppShadows {
  AppShadows._();

  /// `shadow-sm` — cards in a list (TaskCard hover state).
  /// 0 1px 2px rgba(28,25,23,0.04)
  static const List<BoxShadow> sm = [
    BoxShadow(
      offset: Offset(0, 1),
      blurRadius: 2,
      color: Color.fromRGBO(28, 25, 23, 0.04),
    ),
  ];

  /// `shadow-md` — bento widgets / drag states.
  /// 0 4px 12px rgba(28,25,23,0.06)
  static const List<BoxShadow> md = [
    BoxShadow(
      offset: Offset(0, 4),
      blurRadius: 12,
      color: Color.fromRGBO(28, 25, 23, 0.06),
    ),
  ];

  /// `shadow-lg` — floating panels and strong drag states.
  /// 0 12px 32px rgba(28,25,23,0.10)
  static const List<BoxShadow> lg = [
    BoxShadow(
      offset: Offset(0, 12),
      blurRadius: 32,
      color: Color.fromRGBO(28, 25, 23, 0.10),
    ),
  ];
}
