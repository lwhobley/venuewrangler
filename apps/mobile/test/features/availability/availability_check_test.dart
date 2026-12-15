import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/availability/application/availability_check.dart';
import 'package:venuewrangler_mobile/features/availability/data/availability_repository.dart';
import 'package:venuewrangler_mobile/features/availability/domain/staff_availability.dart';

StaffAvailability _entry(
  AvailabilityStatus status, {
  int? from,
  int? to,
  String notes = '',
  DateTime? date,
}) =>
    StaffAvailability(
      id: 'a1',
      organizationId: 'org',
      venueId: 'venue-1',
      userId: 'alice-id',
      date: date ?? DateTime(2026, 12, 12),
      status: status,
      startMinute: from,
      endMinute: to,
      notes: notes,
      updatedAt: DateTime(2026),
    );

class _Repo implements AvailabilityRepository {
  _Repo(this.entries, {this.fail = false});

  final List<StaffAvailability> entries;
  final bool fail;

  @override
  Future<List<StaffAvailability>> listVenueAvailability({
    required String venueId,
    String? staffId,
    required DateTime fromDate,
    required DateTime toDate,
  }) async {
    if (fail) throw StateError('relation "staff_availability" does not exist');
    return entries;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

void main() {
  // Sat Dec 12, 6 PM – Sun 2 AM (venue wall times).
  final start = DateTime.utc(2026, 12, 12, 18);
  final end = DateTime.utc(2026, 12, 13, 2);

  group('availabilityConflict', () {
    test('no entry, or available all day, is fine', () {
      expect(availabilityConflict(null, start: start, end: end), isNull);
      expect(
        availabilityConflict(
          _entry(AvailabilityStatus.available),
          start: start,
          end: end,
        ),
        isNull,
      );
      expect(
        availabilityConflict(
          _entry(AvailabilityStatus.preferred),
          start: start,
          end: end,
        ),
        isNull,
      );
    });

    test('marked Off is always a clash, with the note', () {
      expect(
        availabilityConflict(
          _entry(AvailabilityStatus.unavailable, notes: 'Exam day'),
          start: start,
          end: end,
          name: 'Alice Adams',
        ),
        'Alice Adams marked Sat Dec 12 as Off. Their note: "Exam day"',
      );
    });

    test('a shift starting before their hours is a clash', () {
      final warning = availabilityConflict(
        _entry(AvailabilityStatus.available, from: 20 * 60, to: 1440),
        start: start,
        end: end,
      );
      expect(
        warning,
        startsWith('This person is only available 8:00 PM – 12:00 AM'),
      );
      expect(warning, contains('this shift runs 6:00 PM – 2:00 AM'));
    });

    test('hours ending at midnight are open-ended for closing shifts', () {
      expect(
        availabilityConflict(
          _entry(AvailabilityStatus.available, from: 16 * 60, to: 1440),
          start: start,
          end: end,
        ),
        isNull,
      );
    });

    test('overnight hours that cover the whole shift are not a clash', () {
      expect(
        availabilityConflict(
          // 6 PM – 2 AM (next day)
          _entry(AvailabilityStatus.available, from: 18 * 60, to: 1440 + 120),
          start: start,
          end: end,
        ),
        isNull,
      );
    });

    test('overnight hours ending before the shift does are a clash', () {
      final warning = availabilityConflict(
        // 6 PM – 1:30 AM (next day)
        _entry(AvailabilityStatus.available, from: 18 * 60, to: 1440 + 90),
        start: start,
        end: end,
      );
      expect(
        warning,
        startsWith(
          'This person is only available 6:00 PM – 1:30 AM (next day)',
        ),
      );
      expect(warning, contains('this shift runs 6:00 PM – 2:00 AM'));
    });

    test('a shift ending after earlier hours is a clash', () {
      expect(
        availabilityConflict(
          _entry(AvailabilityStatus.preferred, from: 11 * 60, to: 17 * 60),
          start: DateTime.utc(2026, 12, 12, 11),
          end: DateTime.utc(2026, 12, 12, 18),
        ),
        isNotNull,
      );
      expect(
        availabilityConflict(
          _entry(AvailabilityStatus.preferred, from: 11 * 60, to: 17 * 60),
          start: DateTime.utc(2026, 12, 12, 11),
          end: DateTime.utc(2026, 12, 12, 17),
        ),
        isNull,
      );
    });
  });

  group('availabilityWarning', () {
    test('finds the person\'s entry for the shift date', () async {
      final warning = await availabilityWarning(
        () => _Repo([_entry(AvailabilityStatus.unavailable)]),
        venueId: 'venue-1',
        staffId: 'alice-id',
        start: start,
        end: end,
      );
      expect(warning, contains('marked Sat Dec 12 as Off'));
    });

    test('ignores other people and other dates', () async {
      final other = StaffAvailability(
        id: 'b1',
        organizationId: 'org',
        venueId: 'venue-1',
        userId: 'bob-id',
        date: DateTime(2026, 12, 12),
        status: AvailabilityStatus.unavailable,
        updatedAt: DateTime(2026),
      );
      expect(
        await availabilityWarning(
          () => _Repo([
            other,
            _entry(
              AvailabilityStatus.unavailable,
              date: DateTime(2026, 12, 13),
            ),
          ]),
          venueId: 'venue-1',
          staffId: 'alice-id',
          start: start,
          end: end,
        ),
        isNull,
      );
    });

    test('warns when availability cannot be loaded', () async {
      expect(
        await availabilityWarning(
          () => _Repo(const [], fail: true),
          venueId: 'venue-1',
          staffId: 'alice-id',
          start: start,
          end: end,
        ),
        contains('availability could not be checked'),
      );
      expect(
        await availabilityWarning(
          () => throw StateError('Supabase not initialised'),
          venueId: 'venue-1',
          staffId: 'alice-id',
          start: start,
          end: end,
        ),
        contains('availability could not be checked'),
      );
    });
  });
}
