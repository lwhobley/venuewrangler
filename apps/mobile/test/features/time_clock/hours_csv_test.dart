import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/time_clock/data/time_review_repository.dart';
import 'package:venuewrangler_mobile/features/time_clock/domain/time_entry.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue_clock.dart';

void main() {
  test('payroll exports names, venue times, net hours and safe CSV cells', () {
    final start = DateTime.utc(2026, 10, 20, 22);
    final entry = TimeEntry(
      id: 'entry',
      organizationId: 'org',
      venueId: 'venue',
      userId: 'user',
      clockInAt: start,
      clockOutAt: start.add(const Duration(hours: 8)),
      isOpen: false,
      breaks: [
        TimeBreak(
          type: 'unpaid',
          startAt: start.add(const Duration(hours: 4)),
          endAt: start.add(const Duration(hours: 4, minutes: 30)),
        ),
      ],
      createdAt: start,
      updatedAt: start,
    );
    final csv = hoursCsv(
      [entry],
      {'user': '=IMPORTDATA("bad")'},
      const VenueClock('America/Chicago').formatDateTime,
    );
    expect(csv, contains('"0.50","7.50"'));
    expect(csv, contains('5:00 PM'));
    expect(csv, contains("\"'=IMPORTDATA(\"\"bad\"\")\""));
    expect(csv, contains('"Closed"'));
  });

  TimeEntry shift(List<(int, int?)> breaks) {
    final start = DateTime.utc(2026, 10, 20, 8);
    DateTime at(int minutes) => start.add(Duration(minutes: minutes));
    return TimeEntry(
      id: 'entry',
      organizationId: 'org',
      venueId: 'venue',
      userId: 'user',
      clockInAt: start,
      clockOutAt: at(480),
      isOpen: false,
      breaks: [
        for (final (from, to) in breaks)
          TimeBreak(
            type: 'unpaid',
            startAt: at(from),
            endAt: to == null ? null : at(to),
          ),
      ],
      createdAt: start,
      updatedAt: start,
    );
  }

  test('time inside two unpaid breaks at once is taken off once', () {
    // 12:00 to 13:15 and 13:00 to 13:30, in either order.
    for (final breaks in [
      [(240, 315), (300, 330)],
      [(300, 330), (240, 315)],
    ]) {
      final entry = shift(breaks);
      expect(entry.unpaidBreakDuration, const Duration(minutes: 90));
      expect(entry.workedDuration, const Duration(minutes: 390));
      expect(
        entry.netWorkedMinutesWithin(entry.clockInAt, entry.clockOutAt!),
        390,
      );
      final csv = hoursCsv([entry], const {}, (d) => '$d');
      expect(csv, contains('"1.50","6.50","Closed - breaks overlap, check"'));
    }
    // One inside the other, and one that was never ended.
    expect(shift([(60, 180), (90, 100)]).unpaidBreakDuration.inMinutes, 120);
    expect(shift([(60, null), (90, 100)]).unpaidBreakDuration.inMinutes, 420);
  });

  test('breaks overlap only when they share time', () {
    expect(shift([(60, 90), (90, 120)]).hasOverlappingBreaks, isFalse);
    expect(shift([(90, 120), (60, 91)]).hasOverlappingBreaks, isTrue);
    expect(shift([(60, null), (90, 120)]).hasOverlappingBreaks, isTrue);
    expect(shift([(60, 90), (120, null)]).hasOverlappingBreaks, isFalse);
    expect(shift([(60, 200), (70, 80), (90, 95)]).hasOverlappingBreaks, isTrue);
    // Started and ended in the same instant, as the next one began.
    expect(shift([(60, 90), (60, 60)]).hasOverlappingBreaks, isFalse);
  });
}
