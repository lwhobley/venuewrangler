/// Two-week date-based employee availability domain model.
library;

enum AvailabilityStatus {
  available,
  preferred,
  unavailable;

  static AvailabilityStatus? tryFromDb(String? value) => switch (value) {
        'available' => AvailabilityStatus.available,
        'preferred' => AvailabilityStatus.preferred,
        'unavailable' => AvailabilityStatus.unavailable,
        _ => null,
      };

  String toDb() => switch (this) {
        AvailabilityStatus.available => 'available',
        AvailabilityStatus.preferred => 'preferred',
        AvailabilityStatus.unavailable => 'unavailable',
      };

  String get label => switch (this) {
        AvailabilityStatus.available => 'Available',
        AvailabilityStatus.preferred => 'Preferred',
        AvailabilityStatus.unavailable => 'Unavailable',
      };
}

class StaffAvailability {
  const StaffAvailability({
    required this.id,
    required this.organizationId,
    required this.venueId,
    required this.userId,
    required this.date,
    required this.status,
    this.startMinute,
    this.endMinute,
    this.notes = '',
    required this.updatedAt,
  });

  final String id;
  final String organizationId;
  final String venueId;
  final String userId;

  /// Venue calendar date (date-only, `DateTime(year, month, day)`).
  final DateTime date;
  final AvailabilityStatus status;

  /// Optional window in minutes since this day's midnight: start `0..1439`, end `1..2880`.
  /// An end past 1440 runs into the next morning (e.g. 11 PM – 12:30 AM is 1380–1470).
  /// Both null means all day (always null for [AvailabilityStatus.unavailable]).
  final int? startMinute;
  final int? endMinute;
  final String notes;
  final DateTime updatedAt;

  String get dateKey => formatIsoDate(date);

  bool get isAllDay => startMinute == null || endMinute == null;

  String get windowLabel {
    if (status == AvailabilityStatus.unavailable) return 'Unavailable all day';
    if (isAllDay) return 'All day';
    final nextDay = endMinute! > 1440 ? ' (next day)' : '';
    return '${formatMinuteOfDay(startMinute!)} – ${formatMinuteOfDay(endMinute!)}$nextDay';
  }

  static StaffAvailability? tryFromJson(Map<String, dynamic> json) {
    final id = json['id'] as String?;
    final orgId = json['organization_id'] as String?;
    final venueId = json['venue_id'] as String?;
    final userId = json['user_id'] as String?;
    final date = parseIsoDate(json['availability_date'] as String?);
    final status = AvailabilityStatus.tryFromDb(json['status'] as String?);
    final updatedRaw = json['updated_at'] as String?;
    final updatedAt = updatedRaw == null ? null : DateTime.tryParse(updatedRaw);
    if (id == null ||
        orgId == null ||
        venueId == null ||
        userId == null ||
        date == null ||
        status == null ||
        updatedAt == null) {
      return null;
    }
    return StaffAvailability(
      id: id,
      organizationId: orgId,
      venueId: venueId,
      userId: userId,
      date: date,
      status: status,
      startMinute: (json['start_minute'] as num?)?.toInt(),
      endMinute: (json['end_minute'] as num?)?.toInt(),
      notes: (json['notes'] as String?) ?? '',
      updatedAt: updatedAt,
    );
  }
}

/// Formats a date-only [DateTime] as `YYYY-MM-DD`.
String formatIsoDate(DateTime date) {
  final y = date.year.toString().padLeft(4, '0');
  final m = date.month.toString().padLeft(2, '0');
  final d = date.day.toString().padLeft(2, '0');
  return '$y-$m-$d';
}

/// Parses a `YYYY-MM-DD` date string into a local date-only [DateTime].
DateTime? parseIsoDate(String? raw) {
  if (raw == null || raw.length < 10) return null;
  final parts = raw.substring(0, 10).split('-');
  if (parts.length != 3) return null;
  final y = int.tryParse(parts[0]);
  final m = int.tryParse(parts[1]);
  final d = int.tryParse(parts[2]);
  if (y == null || m == null || d == null) return null;
  return DateTime(y, m, d);
}

/// Returns the Monday of the week containing [date] (date-only).
DateTime availabilityPeriodStart(DateTime date) {
  final dayOnly = DateTime(date.year, date.month, date.day);
  return DateTime(
    date.year,
    date.month,
    date.day - dayOnly.weekday + DateTime.monday,
  );
}

/// Returns the 14 consecutive dates starting at [periodStart].
List<DateTime> twoWeekDates(DateTime periodStart) {
  final start = DateTime(periodStart.year, periodStart.month, periodStart.day);
  return List<DateTime>.generate(
    14,
    (index) => DateTime(start.year, start.month, start.day + index),
    growable: false,
  );
}

/// Formats minutes since midnight as 12-hour clock text (e.g. `9:00 AM`). Values past
/// midnight (up to 2880, the next day) show their time of day: 1470 is `12:30 AM`.
String formatMinuteOfDay(int minute) {
  final ofDay = minute.clamp(0, 2880) % 1440;
  final hour24 = ofDay ~/ 60;
  final min = ofDay % 60;
  final suffix = hour24 >= 12 ? 'PM' : 'AM';
  final hour12 = hour24 % 12 == 0 ? 12 : hour24 % 12;
  return '$hour12:${min.toString().padLeft(2, '0')} $suffix';
}
