/// Shared SRS stepping for BOTH review decks (flashcards and the
/// Dictionary word cards).
///
/// ONE ladder, two consumers: hard = 1 day, good = 3 days, easy = 7 days
/// (the values baked into the `interval_days` columns of both tables and
/// the labels on the rating buttons). Extracted so the Dictionary module
/// reuses the exact same review math instead of forking a second copy —
/// a future ladder change (e.g. SM-2 in V1.1) then lands in one file.
library;

import 'day_key.dart';

/// Computes the next review for a rating ('hard' | 'good' | 'easy').
///
/// Returns a record `(intervalDays, nextReview)` — nextReview is epoch ms.
({int intervalDays, int nextReview}) srsStep(String rating, {int? nowMs}) {
  final int intervalDays = switch (rating) {
    'hard' => 1,
    'good' => 3,
    _ => 7,
  };
  final int now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
  return (intervalDays: intervalDays, nextReview: now + intervalDays * kDayMs);
}
