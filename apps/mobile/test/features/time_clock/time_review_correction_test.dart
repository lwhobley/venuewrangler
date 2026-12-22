import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/schedules/application/schedules_providers.dart';
import 'package:venuewrangler_mobile/features/time_clock/data/time_review_repository.dart';
import 'package:venuewrangler_mobile/features/time_clock/domain/time_entry.dart';
import 'package:venuewrangler_mobile/features/time_clock/presentation/time_review_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';
import 'package:venuewrangler_mobile/features/venues/presentation/venue_time_widgets.dart';

class _Review implements TimeReviewRepository {
  _Review(this.entry);

  final TimeEntry entry;
  final corrections = <DateTime>[];

  @override
  Future<List<TimeEntry>> entries(
    String venueId,
    DateTime from,
    DateTime to,
  ) async =>
      [entry];

  @override
  Future<void> correct(String id, DateTime out, String reason) async =>
      corrections.add(out);

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

/// Clocked out at 03:30 on the day US clocks go forward (02:00 to 03:00 is skipped).
Future<_Review> _pumpReview(WidgetTester tester, String timezone) async {
  final repo = _Review(
    TimeEntry(
      id: 'e1',
      organizationId: 'o1',
      venueId: 'v1',
      userId: 'u2',
      clockInAt: DateTime.utc(2026, 3, 8, 3),
      clockOutAt: DateTime.utc(2026, 3, 8, 8, 30),
      isOpen: false,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    ),
  );
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        activeVenueProvider.overrideWith(
          (ref) => Venue(
            id: 'v1',
            organizationId: 'o1',
            name: 'Venue',
            timezone: timezone,
            createdAt: DateTime(2026),
          ),
        ),
        canManageActiveVenueProvider.overrideWith((ref) async => true),
        scheduleRosterForVenueProvider
            .overrideWith((ref, venueId) async => const []),
        timeReviewRepositoryProvider.overrideWithValue(repo),
      ],
      child: const MaterialApp(home: TimeReviewScreen()),
    ),
  );
  await tester.pumpAndSettle();
  await tester.tap(find.text('Correct'));
  await tester.pumpAndSettle();
  return repo;
}

void main() {
  test('correctionDaysBack reaches the clock-in day, never less than 1', () {
    final now = DateTime.utc(2026, 11, 25, 9, 30);
    expect(correctionDaysBack(now, DateTime.utc(2026, 11, 25, 6)), 1);
    expect(correctionDaysBack(now, DateTime.utc(2026, 11, 24, 23)), 1);
    expect(correctionDaysBack(now, DateTime.utc(2026, 11, 20, 23, 59)), 5);
    expect(correctionDaysBack(now, DateTime.utc(2026, 9, 10, 18)), 76);
    // Across a month and year boundary.
    expect(correctionDaysBack(now, DateTime.utc(2025, 12, 31, 22)), 329);
  });

  testWidgets(
      'a punch from weeks ago can be corrected on its own day (picker is not capped at yesterday)',
      (tester) async {
    final nowWall = DateTime.utc(2026, 11, 25, 12);
    final clockInWall = DateTime.utc(2026, 9, 10, 9);
    final clockOutWall = DateTime.utc(2026, 9, 10, 17);

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => pickVenueDateTime(
              context,
              initial: clockOutWall,
              nowWall: nowWall,
              daysBack: correctionDaysBack(nowWall, clockInWall),
            ),
            child: const Text('Correct'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Correct'));
    await tester.pumpAndSettle();

    final picker = tester.widget<DatePickerDialog>(
      find.byType(DatePickerDialog),
    );
    expect(picker.initialDate, DateTime(2026, 9, 10));
    expect(picker.firstDate.isAfter(DateTime(2026, 9, 10)), isFalse);
  });

  testWidgets('a correction to a skipped venue time is refused',
      (tester) async {
    final repo = await _pumpReview(tester, 'America/Chicago');
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.keyboard_outlined));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '2');
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    expect(find.textContaining("That time doesn't exist"), findsOneWidget);
    expect(find.byType(AlertDialog), findsNothing);
    expect(repo.corrections, isEmpty);
  });

  testWidgets('corrections are blocked in an unsupported time zone',
      (tester) async {
    final repo = await _pumpReview(tester, 'Mars/Olympus_Mons');

    expect(find.byType(DatePickerDialog), findsNothing);
    expect(find.textContaining("isn't supported"), findsWidgets);
    expect(repo.corrections, isEmpty);
  });
}
