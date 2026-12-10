import 'package:flutter/material.dart';

import '../data/availability_repository.dart';
import '../domain/staff_availability.dart';

const _weekdays = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _months = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];

String _dayLabel(DateTime date) =>
    '${_weekdays[date.weekday - 1]} ${_months[date.month - 1]} ${date.day}';

/// Why scheduling someone from [start] to [end] clashes with their availability [entry] for the
/// shift's start date, or null when it doesn't. [start] and [end] are venue wall-clock times.
///
/// - Marked Off (unavailable): always a clash.
/// - Available/Preferred all day: never a clash.
/// - Available/Preferred with hours: a clash when the shift starts before their hours or ends
///   after them. Hours ending exactly at midnight count as open-ended, so a closing shift that
///   runs past midnight isn't flagged for someone available "4 PM – 12 AM". Hours that run into
///   the next morning (e.g. "11 PM – 1:30 AM (next day)") are a real end time.
String? availabilityConflict(
  StaffAvailability? entry, {
  required DateTime start,
  required DateTime end,
  String? name,
}) {
  if (entry == null) return null;
  final who = (name == null || name.trim().isEmpty) ? 'This person' : name;
  final day = _dayLabel(entry.date);
  final note =
      entry.notes.trim().isEmpty ? '' : ' Their note: "${entry.notes.trim()}"';

  if (entry.status == AvailabilityStatus.unavailable) {
    return '$who marked $day as Off.$note';
  }
  if (entry.isAllDay) return null;

  final startMinute = start.hour * 60 + start.minute;
  final endMinute = startMinute + end.difference(start).inMinutes;
  final windowStart = entry.startMinute!;
  final windowEnd = entry.endMinute!;
  final openEnded = windowEnd == 1440;
  final outside =
      startMinute < windowStart || (!openEnded && endMinute > windowEnd);
  if (!outside) return null;

  return '$who is only available ${entry.windowLabel} on $day, and this shift runs '
      '${formatMinuteOfDay(startMinute)} – ${formatMinuteOfDay(endMinute)}.$note';
}

/// Looks up [staffId]'s availability for the shift's start date and describes any clash. Never
/// blocks scheduling: if availability can't be loaded (offline, no permission, the feature
/// isn't set up yet, or the repository itself can't be created), it returns null. [repository]
/// is read lazily so that last case is caught too.
Future<String?> availabilityWarning(
  AvailabilityRepository Function() repository, {
  required String venueId,
  required String staffId,
  required DateTime start,
  required DateTime end,
  String? name,
}) async {
  try {
    final day = DateTime(start.year, start.month, start.day);
    final entries = await repository().listVenueAvailability(
      venueId: venueId,
      fromDate: day,
      toDate: day,
    );
    final entry = entries
        .where((e) => e.userId == staffId && e.dateKey == formatIsoDate(day))
        .firstOrNull;
    return availabilityConflict(entry, start: start, end: end, name: name);
  } catch (_) {
    return null;
  }
}

/// Shows [warning] and asks whether to schedule anyway. True means go ahead.
Future<bool> confirmDespiteAvailability(
  BuildContext context,
  String warning,
) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      icon: const Icon(Icons.event_busy_outlined),
      title: const Text('Availability conflict'),
      content: Text(warning),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialog, false),
          child: const Text('Go back'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialog, true),
          child: const Text('Schedule anyway'),
        ),
      ],
    ),
  );
  return confirmed ?? false;
}
