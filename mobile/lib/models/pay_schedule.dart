/// How often an account gets paid, for the home screen widget's payday
/// countdown.
///
/// Stored in the App Group as JSON keyed by Sure account id; the widget's
/// `PaySchedule` (mobile/ios/SureWidget/Payday.swift) reads the same JSON and
/// follows the same rules.
enum PayFrequency { weekly, biweekly, semimonthly, monthly }

class PaySchedule {
  /// Day of the month meaning "the last day", whatever the month's length.
  static const int lastDay = 31;

  final PayFrequency frequency;

  /// Weekly and every 2 weeks: any payday, past or future, as "yyyy-MM-dd".
  final String anchorDay;

  /// Once a month: this day. Twice a month: this day and [secondDay].
  /// [lastDay] means the last day of the month.
  final int firstDay;
  final int secondDay;

  /// Once/twice a month: a payday on a weekend is paid the Friday before.
  final bool weekendToFriday;

  /// Some banks release direct deposits up to a few days early.
  final int daysEarly;

  const PaySchedule({
    this.frequency = PayFrequency.biweekly,
    required this.anchorDay,
    this.firstDay = 1,
    this.secondDay = 15,
    this.weekendToFriday = true,
    this.daysEarly = 0,
  });

  /// A new every-2-weeks schedule anchored on [today].
  factory PaySchedule.starting(DateTime today) =>
      PaySchedule(anchorDay: isoDay(today));

  static PaySchedule? fromJson(Object? json) {
    if (json is! Map) return null;
    final frequency = PayFrequency.values
        .where((f) => f.name == json['frequency'])
        .firstOrNull;
    if (frequency == null) return null;
    return PaySchedule(
      frequency: frequency,
      anchorDay: json['anchorDay'] as String? ?? isoDay(DateTime.now()),
      firstDay: (json['firstDay'] as num?)?.toInt() ?? 1,
      secondDay: (json['secondDay'] as num?)?.toInt() ?? 15,
      weekendToFriday: json['weekendToFriday'] as bool? ?? true,
      daysEarly: (json['daysEarly'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> toJson() => {
        'frequency': frequency.name,
        'anchorDay': anchorDay,
        'firstDay': firstDay,
        'secondDay': secondDay,
        'weekendToFriday': weekendToFriday,
        'daysEarly': daysEarly,
      };

  PaySchedule copyWith({
    PayFrequency? frequency,
    String? anchorDay,
    int? firstDay,
    int? secondDay,
    bool? weekendToFriday,
    int? daysEarly,
  }) =>
      PaySchedule(
        frequency: frequency ?? this.frequency,
        anchorDay: anchorDay ?? this.anchorDay,
        firstDay: firstDay ?? this.firstDay,
        secondDay: secondDay ?? this.secondDay,
        weekendToFriday: weekendToFriday ?? this.weekendToFriday,
        daysEarly: daysEarly ?? this.daysEarly,
      );

  /// The next day money arrives on or after [from] (a payday today counts),
  /// as a date without time, or null if the schedule can't be worked out.
  DateTime? nextPayday(DateTime from) {
    final today = _day(from);
    final early = daysEarly.clamp(0, 6);
    DateTime arrival(DateTime scheduled) => _addDays(scheduled, -early);
    switch (frequency) {
      case PayFrequency.weekly:
      case PayFrequency.biweekly:
        final anchor = parseIsoDay(anchorDay);
        if (anchor == null) return null;
        final step = frequency == PayFrequency.weekly ? 7 : 14;
        final gap = _daysBetween(anchor, today);
        var k = (gap / step).floor() - 1;
        while (true) {
          final scheduled = _addDays(anchor, k * step);
          if (!arrival(scheduled).isBefore(today)) return arrival(scheduled);
          k++;
        }
      case PayFrequency.monthly:
      case PayFrequency.semimonthly:
        final days = frequency == PayFrequency.monthly
            ? [firstDay]
            : [firstDay, secondDay];
        final found = <DateTime>[];
        for (var offset = -1; offset <= 2; offset++) {
          final month = DateTime.utc(today.year, today.month + offset, 1);
          final length = DateTime.utc(month.year, month.month + 1, 0).day;
          for (final day in days) {
            var paid = DateTime.utc(month.year, month.month, day.clamp(1, length));
            if (weekendToFriday) {
              if (paid.weekday == DateTime.saturday) paid = _addDays(paid, -1);
              if (paid.weekday == DateTime.sunday) paid = _addDays(paid, -2);
            }
            found.add(arrival(paid));
          }
        }
        final upcoming = found.where((d) => !d.isBefore(today)).toList()..sort();
        return upcoming.firstOrNull;
    }
  }

  /// Whole days until the next payday: 0 = today.
  int? daysUntilPayday(DateTime from) {
    final next = nextPayday(from);
    return next == null ? null : _daysBetween(_day(from), next);
  }

  /// "yyyy-MM-dd" for [date]'s calendar day.
  static String isoDay(DateTime date) =>
      '${date.year.toString().padLeft(4, '0')}-'
      '${date.month.toString().padLeft(2, '0')}-'
      '${date.day.toString().padLeft(2, '0')}';

  /// Parses "yyyy-MM-dd" (anything after the first 10 characters is ignored)
  /// as a date without time.
  static DateTime? parseIsoDay(String value) {
    if (value.length < 10) return null;
    final parts = value.substring(0, 10).split('-').map(int.tryParse).toList();
    if (parts.length != 3 || parts.contains(null)) return null;
    return DateTime.utc(parts[0]!, parts[1]!, parts[2]!);
  }

  // Dates are handled as UTC midnights so daylight saving never shifts a day.
  static DateTime _day(DateTime date) =>
      DateTime.utc(date.year, date.month, date.day);
  static DateTime _addDays(DateTime date, int days) =>
      DateTime.utc(date.year, date.month, date.day + days);
  static int _daysBetween(DateTime from, DateTime to) =>
      to.difference(from).inDays;

  @override
  bool operator ==(Object other) =>
      other is PaySchedule &&
      other.frequency == frequency &&
      other.anchorDay == anchorDay &&
      other.firstDay == firstDay &&
      other.secondDay == secondDay &&
      other.weekendToFriday == weekendToFriday &&
      other.daysEarly == daysEarly;

  @override
  int get hashCode =>
      Object.hash(frequency, anchorDay, firstDay, secondDay, weekendToFriday, daysEarly);
}
