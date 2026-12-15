import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/theme/app_theme.dart';
import 'package:venuewrangler_mobile/features/availability/application/availability_providers.dart';
import 'package:venuewrangler_mobile/features/availability/data/availability_repository.dart';
import 'package:venuewrangler_mobile/features/availability/domain/staff_availability.dart';
import 'package:venuewrangler_mobile/features/availability/presentation/availability_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venue_clock.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';
import 'package:venuewrangler_mobile/features/workforce/application/workforce_providers.dart';
import 'package:venuewrangler_mobile/features/workforce/domain/workforce_models.dart';

class _FixedVenueClock extends VenueClock {
  const _FixedVenueClock(this._fixedNow) : super('UTC');

  final DateTime _fixedNow;

  @override
  DateTime get now => _fixedNow;
}

class _FakeAvailabilityRepository implements AvailabilityRepository {
  _FakeAvailabilityRepository({
    List<StaffAvailability>? initial,
  }) : _rows = List<StaffAvailability>.from(initial ?? const []);

  final List<StaffAvailability> _rows;
  final List<({DateTime date, AvailabilityStatus status, String notes})>
      upserts = [];
  final List<DateTime> clears = [];

  @override
  Future<List<StaffAvailability>> listMyAvailability({
    required String venueId,
    required DateTime fromDate,
    required DateTime toDate,
  }) async {
    final fromKey = formatIsoDate(fromDate);
    final toKey = formatIsoDate(toDate);
    return _rows
        .where(
          (r) =>
              r.venueId == venueId &&
              r.userId == 'u1' &&
              r.dateKey.compareTo(fromKey) >= 0 &&
              r.dateKey.compareTo(toKey) <= 0,
        )
        .toList(growable: false);
  }

  @override
  Future<List<StaffAvailability>> listVenueAvailability({
    required String venueId,
    String? staffId,
    required DateTime fromDate,
    required DateTime toDate,
  }) async {
    final fromKey = formatIsoDate(fromDate);
    final toKey = formatIsoDate(toDate);
    return _rows
        .where(
          (r) =>
              r.venueId == venueId &&
              r.dateKey.compareTo(fromKey) >= 0 &&
              r.dateKey.compareTo(toKey) <= 0,
        )
        .toList(growable: false);
  }

  @override
  Future<StaffAvailability> upsertDay({
    required String venueId,
    required DateTime date,
    required AvailabilityStatus status,
    int? startMinute,
    int? endMinute,
    String notes = '',
  }) async {
    upserts.add((date: date, status: status, notes: notes));
    final key = formatIsoDate(date);
    _rows.removeWhere(
      (r) => r.venueId == venueId && r.userId == 'u1' && r.dateKey == key,
    );
    final saved = StaffAvailability(
      id: 'saved-$key',
      organizationId: 'org-1',
      venueId: venueId,
      userId: 'u1',
      date: DateTime(date.year, date.month, date.day),
      status: status,
      startMinute:
          status == AvailabilityStatus.unavailable ? null : startMinute,
      endMinute: status == AvailabilityStatus.unavailable ? null : endMinute,
      notes: notes,
      updatedAt: DateTime.utc(2026, 12, 9),
    );
    _rows.add(saved);
    return saved;
  }

  @override
  Future<void> clearDay({
    required String venueId,
    required DateTime date,
  }) async {
    clears.add(date);
    final key = formatIsoDate(date);
    _rows.removeWhere(
      (r) => r.venueId == venueId && r.userId == 'u1' && r.dateKey == key,
    );
  }
}

void main() {
  group('StaffAvailability domain', () {
    test(
        'availabilityPeriodStart aligns to Monday and twoWeekDates yields 14 days',
        () {
      // Wed Dec 9, 2026 -> Mon Dec 7, 2026
      final start = availabilityPeriodStart(DateTime(2026, 12, 9));
      expect(formatIsoDate(start), '2026-12-07');
      final days = twoWeekDates(start);
      expect(days.length, 14);
      expect(formatIsoDate(days.first), '2026-12-07');
      expect(formatIsoDate(days.last), '2026-12-20');
    });

    test('formatMinuteOfDay formats AM/PM and midnight cleanly', () {
      expect(formatMinuteOfDay(0), '12:00 AM');
      expect(formatMinuteOfDay(540), '9:00 AM');
      expect(formatMinuteOfDay(720), '12:00 PM');
      expect(formatMinuteOfDay(1050), '5:30 PM');
      expect(formatMinuteOfDay(1440), '12:00 AM');
      expect(formatMinuteOfDay(1470), '12:30 AM');
      expect(formatMinuteOfDay(2880), '12:00 AM');
    });

    test('windowLabel marks hours that end the next morning', () {
      final overnight = StaffAvailability(
        id: 'a1',
        organizationId: 'o1',
        venueId: 'v1',
        userId: 'u1',
        date: DateTime(2026, 12, 18),
        status: AvailabilityStatus.available,
        startMinute: 23 * 60,
        endMinute: 1440 + 30,
        updatedAt: DateTime(2026),
      );
      expect(overnight.windowLabel, '11:00 PM – 12:30 AM (next day)');
    });

    test('tryFromJson parses valid row and formats windowLabel', () {
      final item = StaffAvailability.tryFromJson({
        'id': 'a1',
        'organization_id': 'o1',
        'venue_id': 'v1',
        'user_id': 'u1',
        'availability_date': '2026-12-10',
        'status': 'preferred',
        'start_minute': 960,
        'end_minute': 1380,
        'notes': 'Closing shift',
        'updated_at': '2026-12-09T12:00:00Z',
      });
      expect(item, isNotNull);
      expect(item!.status, AvailabilityStatus.preferred);
      expect(item.windowLabel, '4:00 PM – 11:00 PM');
    });
  });

  group('AvailabilityScreen', () {
    final venue = Venue(
      id: 'v1',
      organizationId: 'org-1',
      name: 'Main Room',
      timezone: 'UTC',
      createdAt: DateTime.utc(2026, 1, 1),
    );
    final fixedClock = _FixedVenueClock(DateTime.utc(2026, 12, 9, 14));

    testWidgets('staff can set availability on a day without seeing Team tab',
        (tester) async {
      final repo = _FakeAvailabilityRepository();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeVenueProvider.overrideWith((ref) => venue),
            myVenueRoleProvider.overrideWith((ref) async => 'staff'),
            venueClockProvider.overrideWithValue(fixedClock),
            availabilityRepositoryProvider.overrideWithValue(repo),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const AvailabilityScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Dec 7 – 20'), findsOneWidget);
      expect(find.text('Week 1'), findsOneWidget);
      expect(find.text('Team'), findsNothing);

      await tester.tap(find.text('Wed, Dec 9'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Preferred'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Happy to close');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(repo.upserts.length, 1);
      expect(repo.upserts.single.status, AvailabilityStatus.preferred);
      expect(repo.upserts.single.notes, 'Happy to close');
      expect(find.text('Preferred'), findsOneWidget);
    });

    testWidgets('managers see Team tab with teammate availability',
        (tester) async {
      final repo = _FakeAvailabilityRepository(
        initial: [
          StaffAvailability(
            id: 'a2',
            organizationId: 'org-1',
            venueId: 'v1',
            userId: 'u2',
            date: DateTime(2026, 12, 10),
            status: AvailabilityStatus.unavailable,
            notes: 'Class',
            updatedAt: DateTime.utc(2026, 12, 9),
          ),
        ],
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeVenueProvider.overrideWith((ref) => venue),
            myVenueRoleProvider.overrideWith((ref) async => 'venue_manager'),
            venueClockProvider.overrideWithValue(fixedClock),
            availabilityRepositoryProvider.overrideWithValue(repo),
            rosterForVenueProvider('v1').overrideWith(
              (ref) async => const [
                RosterMember(
                  userId: 'u2',
                  role: 'staff',
                  displayName: 'Jordan Lee',
                ),
              ],
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const AvailabilityScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('My availability'), findsOneWidget);
      expect(find.text('Team'), findsOneWidget);

      await tester.tap(find.text('Team'));
      await tester.pumpAndSettle();

      expect(find.text('Thu, Dec 10'), findsOneWidget);
      expect(find.text('Jordan Lee'), findsOneWidget);
      expect(find.text('Unavailable'), findsOneWidget);
    });
  });
}
