/// Time entry and break domain models for VenueWrangler.
///
/// Hand-written domain models representing clock punches, geofence fixes,
/// break intervals, and location anomaly audit markers.
library;

class TimeBreak {
  const TimeBreak({
    required this.type,
    required this.startAt,
    this.endAt,
  });

  final String type; // 'paid' | 'unpaid'
  final DateTime startAt;
  final DateTime? endAt;

  bool get isOpen => endAt == null;

  Duration get duration {
    final end = endAt ?? DateTime.now();
    return end.isAfter(startAt) ? end.difference(startAt) : Duration.zero;
  }

  factory TimeBreak.fromJson(Map<String, dynamic> json) => TimeBreak(
        type: json['type'] as String? ?? 'unpaid',
        startAt: DateTime.parse(json['start_at'] as String),
        endAt: json['end_at'] != null
            ? DateTime.parse(json['end_at'] as String)
            : null,
      );

  Map<String, dynamic> toJson() => {
        'type': type,
        'start_at': startAt.toUtc().toIso8601String(),
        if (endAt != null) 'end_at': endAt!.toUtc().toIso8601String(),
      };
}

class TimeEntry {
  const TimeEntry({
    required this.id,
    required this.organizationId,
    required this.venueId,
    required this.userId,
    this.shiftId,
    required this.clockInAt,
    this.clockInLat,
    this.clockInLng,
    this.clockInAccuracyM,
    this.clockInMocked = false,
    this.clockOutAt,
    this.clockOutLat,
    this.clockOutLng,
    this.clockOutAccuracyM,
    this.clockOutMocked,
    required this.isOpen,
    this.breaks = const [],
    this.locationAnomaly,
    this.clockInAttested = false,
    this.clockOutAttested = false,
    this.punchSource = 'direct',
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String organizationId;
  final String venueId;
  final String userId;
  final String? shiftId;
  final DateTime clockInAt;
  // Raw punch coordinates are NULLed by the backend on finished entries after 365 days, so
  // every GPS field is nullable; display code must cope with a purged fix.
  final double? clockInLat;
  final double? clockInLng;
  final double? clockInAccuracyM;
  final bool clockInMocked;
  final DateTime? clockOutAt;
  final double? clockOutLat;
  final double? clockOutLng;
  final double? clockOutAccuracyM;
  final bool? clockOutMocked;
  final bool isOpen;
  final List<TimeBreak> breaks;
  final String? locationAnomaly;

  /// Whether the device proved (App Attest / Play Integrity) that this end of the punch came from
  /// the genuine app. False for punches recorded without proof; managers review those.
  final bool clockInAttested;
  final bool clockOutAttested;

  /// `attested` when the punch went through the verified path, `direct` otherwise.
  final String punchSource;
  final DateTime createdAt;
  final DateTime updatedAt;

  /// True when every recorded end of this punch carries device proof (an open punch only needs
  /// its clock-in proven).
  bool get isFullyAttested => clockInAttested && (isOpen || clockOutAttested);

  /// False once the backend has purged this entry's raw GPS (closed entries older than a year).
  bool get hasClockInFix => clockInLat != null && clockInLng != null;

  bool get isOnBreak => breaks.any((b) => b.isOpen);

  /// Minutes actually worked within [from, to), clipping this entry's clock-in/out to the
  /// window and subtracting any unpaid break time that overlaps it. Paid breaks are not
  /// subtracted. [to] defaults to now, for an entry that's still open.
  int netWorkedMinutesWithin(DateTime from, DateTime to) {
    final start = clockInAt.isAfter(from) ? clockInAt : from;
    final end = (clockOutAt ?? DateTime.now());
    final clippedEnd = end.isBefore(to) ? end : to;
    if (!clippedEnd.isAfter(start)) return 0;

    var worked = clippedEnd.difference(start);
    for (final b in breaks) {
      if (b.type != 'unpaid') continue;
      final bStart = b.startAt;
      final bEnd = b.endAt ?? DateTime.now();
      final overlapStart = bStart.isAfter(start) ? bStart : start;
      final overlapEnd = bEnd.isBefore(clippedEnd) ? bEnd : clippedEnd;
      if (overlapEnd.isAfter(overlapStart)) {
        worked -= overlapEnd.difference(overlapStart);
      }
    }
    return worked.isNegative ? 0 : worked.inMinutes;
  }

  TimeBreak? get activeBreak => breaks.cast<TimeBreak?>().firstWhere(
        (b) => b != null && b.isOpen,
        orElse: () => null,
      );

  Duration get totalElapsed {
    final end = clockOutAt ?? DateTime.now();
    return end.isAfter(clockInAt) ? end.difference(clockInAt) : Duration.zero;
  }

  /// Unpaid break time inside this entry. A break is clipped to the entry, and a break that was
  /// never ended stops at the clock-out: a manager correction can close an entry while its
  /// last break is still open, and that break must not keep growing with the wall clock.
  Duration get unpaidBreakDuration {
    final entryEnd = clockOutAt ?? DateTime.now();
    var total = Duration.zero;
    for (final b in breaks) {
      if (b.type != 'unpaid') continue;
      final start = b.startAt.isAfter(clockInAt) ? b.startAt : clockInAt;
      final breakEnd = b.endAt ?? entryEnd;
      final end = breakEnd.isBefore(entryEnd) ? breakEnd : entryEnd;
      if (end.isAfter(start)) total += end.difference(start);
    }
    return total;
  }

  Duration get workedDuration {
    final raw = totalElapsed - unpaidBreakDuration;
    return raw.isNegative ? Duration.zero : raw;
  }

  factory TimeEntry.fromJson(Map<String, dynamic> json) {
    final rawBreaks = json['breaks'] as List<dynamic>? ?? const [];
    return TimeEntry(
      id: json['id'] as String,
      organizationId: json['organization_id'] as String,
      venueId: json['venue_id'] as String,
      userId: json['user_id'] as String,
      shiftId: json['shift_id'] as String?,
      clockInAt: DateTime.parse(json['clock_in_at'] as String),
      clockInLat: (json['clock_in_lat'] as num?)?.toDouble(),
      clockInLng: (json['clock_in_lng'] as num?)?.toDouble(),
      clockInAccuracyM: (json['clock_in_accuracy_m'] as num?)?.toDouble(),
      clockInMocked: json['clock_in_mocked'] as bool? ?? false,
      clockOutAt: json['clock_out_at'] != null
          ? DateTime.parse(json['clock_out_at'] as String)
          : null,
      clockOutLat: (json['clock_out_lat'] as num?)?.toDouble(),
      clockOutLng: (json['clock_out_lng'] as num?)?.toDouble(),
      clockOutAccuracyM: (json['clock_out_accuracy_m'] as num?)?.toDouble(),
      clockOutMocked: json['clock_out_mocked'] as bool?,
      isOpen: json['is_open'] as bool? ?? false,
      breaks: rawBreaks
          .map((b) => TimeBreak.fromJson(b as Map<String, dynamic>))
          .toList(growable: false),
      locationAnomaly: json['location_anomaly'] as String?,
      clockInAttested: json['clock_in_attested'] as bool? ?? false,
      clockOutAttested: json['clock_out_attested'] as bool? ?? false,
      punchSource: json['punch_source'] as String? ?? 'direct',
      createdAt: DateTime.parse(json['created_at'] as String),
      updatedAt: DateTime.parse(json['updated_at'] as String),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'organization_id': organizationId,
        'venue_id': venueId,
        'user_id': userId,
        if (shiftId != null) 'shift_id': shiftId,
        'clock_in_at': clockInAt.toUtc().toIso8601String(),
        if (clockInLat != null) 'clock_in_lat': clockInLat,
        if (clockInLng != null) 'clock_in_lng': clockInLng,
        if (clockInAccuracyM != null) 'clock_in_accuracy_m': clockInAccuracyM,
        'clock_in_mocked': clockInMocked,
        if (clockOutAt != null)
          'clock_out_at': clockOutAt!.toUtc().toIso8601String(),
        if (clockOutLat != null) 'clock_out_lat': clockOutLat,
        if (clockOutLng != null) 'clock_out_lng': clockOutLng,
        if (clockOutAccuracyM != null)
          'clock_out_accuracy_m': clockOutAccuracyM,
        if (clockOutMocked != null) 'clock_out_mocked': clockOutMocked,
        'is_open': isOpen,
        'breaks': breaks.map((b) => b.toJson()).toList(),
        if (locationAnomaly != null) 'location_anomaly': locationAnomaly,
        'clock_in_attested': clockInAttested,
        'clock_out_attested': clockOutAttested,
        'punch_source': punchSource,
        'created_at': createdAt.toUtc().toIso8601String(),
        'updated_at': updatedAt.toUtc().toIso8601String(),
      };
}
