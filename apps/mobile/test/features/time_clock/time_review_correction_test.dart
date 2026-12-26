import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/time_clock/data/time_review_repository.dart';
import 'package:venuewrangler_mobile/features/time_clock/domain/time_entry.dart';
import 'package:venuewrangler_mobile/features/time_clock/presentation/time_review_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';
import 'package:venuewrangler_mobile/features/venues/presentation/venue_time_widgets.dart';

class _Review implements TimeReviewRepository {
  _Review(this.entry);

  final TimeEntry entry;
  Object? failWith;
  final corrections =
      <({DateTime? out, List<TimeBreak>? breaks, String reason})>[];

  @override
  Future<List<TimeEntry>> entries(
    String venueId,
    DateTime from,
    DateTime to,
  ) async =>
      [entry];

  @override
  Future<Map<String, String?>> people(
    String venueId,
    DateTime from,
    DateTime to,
  ) async =>
      {'u2': 'Una'};

  @override
  Future<List<({TimeEntry entry, String? name})>> retained(
    String venueId,
    DateTime from,
    DateTime to,
  ) async =>
      const [];

  @override
  Future<void> correct(
    TimeEntry entry, {
    DateTime? out,
    List<TimeBreak>? breaks,
    required String reason,
  }) async {
    if (failWith != null) throw failWith!;
    corrections.add((out: out, breaks: breaks, reason: reason));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

/// Clocked out at 03:30 on the day US clocks go forward (02:00 to 03:00 is skipped).
Future<_Review> _pumpReview(
  WidgetTester tester,
  String timezone, {
  List<TimeBreak> breaks = const [],
}) async {
  final repo = _Review(
    TimeEntry(
      id: 'e1',
      organizationId: 'o1',
      venueId: 'v1',
      userId: 'u2',
      clockInAt: DateTime.utc(2026, 3, 8, 3),
      clockOutAt: DateTime.utc(2026, 3, 8, 8, 30),
      isOpen: false,
      breaks: breaks,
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
    await tester.tap(find.text('Change clock-out'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.keyboard_outlined));
    await tester.pumpAndSettle();
    await tester.enterText(
      find
          .descendant(
            of: find.byType(TimePickerDialog),
            matching: find.byType(TextField),
          )
          .first,
      '2',
    );
    await tester.tap(find.text('OK'));
    await tester.pumpAndSettle();

    expect(find.textContaining("That time doesn't exist"), findsOneWidget);
    expect(repo.corrections, isEmpty);
  });

  testWidgets('corrections are blocked in an unsupported time zone',
      (tester) async {
    final repo = await _pumpReview(tester, 'Mars/Olympus_Mons');

    expect(find.byType(AlertDialog), findsNothing);
    expect(find.textContaining("isn't supported"), findsWidgets);
    expect(repo.corrections, isEmpty);
  });

  final forgotten = TimeBreak(
    type: 'unpaid',
    startAt: DateTime.utc(2026, 3, 8, 5),
    endAt: DateTime.utc(2026, 3, 8, 8, 30),
  );

  testWidgets('a forgotten break is shown and can be removed', (tester) async {
    final repo =
        await _pumpReview(tester, 'America/Chicago', breaks: [forgotten]);
    expect(
      find.textContaining('2.00 hours, after 3.50 hours unpaid break'),
      findsOneWidget,
    );
    expect(find.text('Correct hours: Una'), findsOneWidget);

    await tester.tap(find.text('Remove break'));
    await tester.enterText(find.byType(TextField), 'Forgot to end it');
    await tester.pump();
    await tester.tap(find.text('Save correction'));
    await tester.pumpAndSettle();

    final sent = repo.corrections.single;
    expect((sent.out, sent.reason), (null, 'Forgot to end it'));
    expect(sent.breaks, isEmpty);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('breaks that overlap are pointed out and cannot be saved',
      (tester) async {
    TimeBreak at(int from, int to) => TimeBreak(
          type: 'unpaid',
          startAt: DateTime.utc(2026, 3, 8, 4, from),
          endAt: DateTime.utc(2026, 3, 8, 4, to),
        );
    final repo = await _pumpReview(
      tester,
      'America/Chicago',
      breaks: [at(0, 30), at(10, 40), at(20, 50)],
    );
    expect(find.textContaining('Breaks overlap'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'tapped twice');
    await tester.pump();

    Future<void> removeFirstAndSave() async {
      await tester.ensureVisible(find.text('Remove break').first);
      await tester.tap(find.text('Remove break').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save correction'));
      await tester.pumpAndSettle();
    }

    await removeFirstAndSave();
    expect(find.textContaining('Two breaks overlap'), findsOneWidget);
    expect(repo.corrections, isEmpty);

    await removeFirstAndSave();
    expect(repo.corrections.single.breaks, hasLength(1));
  });

  testWidgets('a refused correction keeps what was entered and says why',
      (tester) async {
    final repo =
        await _pumpReview(tester, 'America/Chicago', breaks: [forgotten]);
    repo.failWith = const PostgrestException(message: 'x', code: 'PT409');
    await tester.tap(find.text('Remove break'));
    await tester.enterText(find.byType(TextField), 'Forgot to end it');
    await tester.pump();
    await tester.tap(find.text('Save correction'));
    await tester.pumpAndSettle();

    expect(find.textContaining('This punch changed'), findsOneWidget);
    expect(find.text('Forgot to end it'), findsOneWidget);
  });
}
