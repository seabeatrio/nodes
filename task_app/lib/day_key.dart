/// Day arithmetic shared by the planner (tasks), the day strip and the
/// task card's due-date chip.
///
/// Canonical day key = LOCAL MIDNIGHT epoch ms. SQLite stores exactly this
/// value in `tasks.due_date`, so a day query is a simple
/// [key, key + 86400000) range and no timezone math ever leaks into SQL.
library;

/// Local-midnight day key for [dateTime]'s calendar day.
int dayKey(DateTime dateTime) =>
    DateTime(dateTime.year, dateTime.month, dateTime.day)
        .millisecondsSinceEpoch;

/// The calendar day for a [dayKey] value (local time).
DateTime dayFromKey(int key) => DateTime.fromMillisecondsSinceEpoch(key);

/// Milliseconds in one day — the day-key stride.
const int kDayMs = 86400000;

/// Short English weekday label, Monday-first (a MaterialLocalizations
/// dependency would work too, but the demo UI language is fixed English).
const List<String> kWeekdayLabels = <String>[
  'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun',
];

/// Short English month labels for compact due-date chips ("24 Nov").
const List<String> kMonthLabels = <String>[
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];

/// "24 Nov" style formatting for a day key — Caption-size chips.
String formatDayKey(int key) {
  final DateTime d = dayFromKey(key);
  return '${d.day} ${kMonthLabels[d.month - 1]}';
}

/// Monday (00:00 local) of the week containing [dateTime].
DateTime mondayOf(DateTime dateTime) {
  final DateTime day = DateTime(
      dateTime.year, dateTime.month, dateTime.day);
  // DateTime.weekday: Mon=1 … Sun=7 → shift back (weekday-1) days.
  return day.subtract(Duration(days: day.weekday - 1));
}
