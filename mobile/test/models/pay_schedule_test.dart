import 'package:flutter_test/flutter_test.dart';
import 'package:sure_mobile/models/pay_schedule.dart';

void main() {
  DateTime d(int y, int m, int day) => DateTime.utc(y, m, day);

  group('PaySchedule.nextPayday', () {
    test('every 2 weeks counts from any anchor, past or future', () {
      // Fridays 2026-11-06 and 2026-11-20 are paydays.
      const past = PaySchedule(anchorDay: '2026-11-06');
      const future = PaySchedule(anchorDay: '2027-01-15');
      expect(past.nextPayday(DateTime(2026, 11, 28)), d(2026, 12, 4));
      expect(future.nextPayday(DateTime(2026, 11, 28)), d(2026, 12, 4));
      expect(past.nextPayday(DateTime(2026, 11, 20)), d(2026, 11, 20));
    });

    test('weekly', () {
      const s = PaySchedule(frequency: PayFrequency.weekly, anchorDay: '2026-11-06');
      expect(s.nextPayday(DateTime(2026, 11, 28)), d(2026, 12, 4));
      expect(s.daysUntilPayday(DateTime(2026, 12, 4, 23, 59)), 0);
    });

    test('monthly on the last day, moved to Friday on weekends', () {
      const s = PaySchedule(
          frequency: PayFrequency.monthly, anchorDay: '2026-11-01', firstDay: PaySchedule.lastDay);
      // 2026-11-30 is a Monday; 2027-01-31 is a Sunday -> Friday 2027-01-29.
      expect(s.nextPayday(DateTime(2026, 11, 28)), d(2026, 11, 30));
      expect(s.nextPayday(DateTime(2027, 1, 2)), d(2027, 1, 29));
      // February has 28 days in 2027 (a Sunday) -> Friday 2027-02-26.
      expect(s.nextPayday(DateTime(2027, 2, 1)), d(2027, 2, 26));
    });

    test('twice a month without the weekend rule', () {
      const s = PaySchedule(
          frequency: PayFrequency.semimonthly,
          anchorDay: '2026-11-01',
          firstDay: 1,
          secondDay: 15,
          weekendToFriday: false);
      expect(s.nextPayday(DateTime(2026, 11, 2)), d(2026, 11, 15));
      expect(s.nextPayday(DateTime(2026, 11, 16)), d(2026, 12, 1));
    });

    test('early direct deposit arrives days before payday', () {
      const s = PaySchedule(anchorDay: '2026-11-06', daysEarly: 2);
      expect(s.nextPayday(DateTime(2026, 11, 28)), d(2026, 12, 2));
      expect(s.daysUntilPayday(DateTime(2026, 11, 28)), 4);
    });
  });

  test('JSON round trip and unknown frequency', () {
    const s = PaySchedule(
        frequency: PayFrequency.semimonthly,
        anchorDay: '2026-11-06',
        secondDay: 31,
        daysEarly: 1);
    expect(PaySchedule.fromJson(s.toJson()), s);
    expect(PaySchedule.fromJson({'frequency': 'yearly'}), isNull);
    expect(PaySchedule.fromJson('nope'), isNull);
  });
}
