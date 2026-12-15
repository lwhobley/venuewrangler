import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue_clock.dart';

const springForwardGapMessage =
    "That time doesn't exist on this date because clocks go forward. Choose another time.";

/// A supported zone and the next wall time in it that never happens: 02:30 on the day its
/// clocks go forward. One zone per hemisphere is tried so that a gap always falls inside the
/// pickers' one-year range, whatever day the tests run.
({String zone, DateTime wall}) nextSpringForwardGap() {
  for (final zone in const ['America/New_York', 'Australia/Sydney']) {
    final clock = VenueClock(zone);
    final today = clock.now;
    for (var days = 2; days <= 360; days++) {
      final wall =
          DateTime.utc(today.year, today.month, today.day + days, 2, 30);
      if (clock.instantOrNull(wall) == null) return (zone: zone, wall: wall);
    }
  }
  throw StateError('No spring-forward gap within the next year');
}

/// Types [wall] into the date picker that is open, then into the time picker that follows.
Future<void> enterPickedDateTime(WidgetTester tester, DateTime wall) async {
  String two(int n) => n.toString().padLeft(2, '0');

  await tester.tap(find.byTooltip('Switch to input'));
  await tester.pumpAndSettle();
  await tester.enterText(
    find.descendant(
      of: find.byType(DatePickerDialog),
      matching: find.byType(TextField),
    ),
    '${two(wall.month)}/${two(wall.day)}/${wall.year}',
  );
  await tester.tap(find.text('OK'));
  await tester.pumpAndSettle();

  await tester.tap(find.byTooltip('Switch to text input mode'));
  await tester.pumpAndSettle();
  final fields = find.descendant(
    of: find.byType(TimePickerDialog),
    matching: find.byType(TextField),
  );
  await tester.tap(find.text(wall.hour < 12 ? 'AM' : 'PM'));
  await tester.enterText(
    fields.first,
    '${wall.hour % 12 == 0 ? 12 : wall.hour % 12}',
  );
  await tester.enterText(fields.last, two(wall.minute));
  await tester.tap(find.text('OK'));
  await tester.pumpAndSettle();
}
