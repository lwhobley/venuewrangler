/// See the note in features/organizations/domain/organization.dart about why this is a
/// hand-written model rather than `freezed` for now.
enum ShiftStatus {
  scheduled,
  completed,
  cancelled;

  static ShiftStatus fromDb(String value) => switch (value) {
        'scheduled' => ShiftStatus.scheduled,
        'completed' => ShiftStatus.completed,
        'cancelled' => ShiftStatus.cancelled,
        _ => throw ArgumentError('Unknown shift status: $value'),
      };

  String toDb() => name;
}

class Shift {
  const Shift({
    required this.id,
    required this.venueId,
    this.staffId,
    this.roleLabel,
    this.section,
    required this.startTime,
    required this.endTime,
    required this.status,
  });

  final String id;
  final String venueId;
  final String? staffId;
  final String? roleLabel;

  /// Floor section worked on this shift (matches FloorTable.section), set by managers.
  final String? section;

  /// Instants (UTC) exactly as stored in the database. They are not in any timezone until a
  /// `VenueClock` turns them into the venue's wall time for display or editing; never format
  /// them with the device's local time.
  final DateTime startTime;
  final DateTime endTime;
  final ShiftStatus status;

  bool canSwap(DateTime now) =>
      status == ShiftStatus.scheduled && !hasEnded(now);

  bool hasEnded(DateTime now) => !endTime.isAfter(now);

  Shift copyWith({
    String? staffId,
    bool clearStaff = false,
    String? roleLabel,
    String? section,
    DateTime? startTime,
    DateTime? endTime,
    ShiftStatus? status,
  }) =>
      Shift(
        id: id,
        venueId: venueId,
        staffId: clearStaff ? null : (staffId ?? this.staffId),
        roleLabel: roleLabel ?? this.roleLabel,
        section: section ?? this.section,
        startTime: startTime ?? this.startTime,
        endTime: endTime ?? this.endTime,
        status: status ?? this.status,
      );

  factory Shift.fromJson(Map<String, dynamic> json) => Shift(
        id: json['id'] as String,
        venueId: json['venue_id'] as String,
        staffId: json['staff_id'] as String?,
        roleLabel: json['role_label'] as String?,
        section: json['section'] as String?,
        startTime: DateTime.parse(json['start_time'] as String).toUtc(),
        endTime: DateTime.parse(json['end_time'] as String).toUtc(),
        status: ShiftStatus.fromDb(json['status'] as String),
      );

  /// Parses a shift row, or returns null when its status is unknown so one row from a newer
  /// server cannot fail the whole schedule.
  static Shift? tryFromJson(Map<String, dynamic> json) {
    try {
      return Shift.fromJson(json);
    } on ArgumentError {
      return null;
    }
  }

  @override
  bool operator ==(Object other) => other is Shift && other.id == id;

  @override
  int get hashCode => id.hashCode;
}

/// `claimed`: a teammate has offered to take the shift and a manager must approve it before
/// the shift moves. `accepted`: approved, and the shift now belongs to `acceptedBy`.
enum ShiftSwapStatus {
  pending,
  claimed,
  accepted,
  declined,
  cancelled;

  /// Still open: nobody has taken it yet, or someone has and a manager hasn't decided.
  bool get isOpen =>
      this == ShiftSwapStatus.pending || this == ShiftSwapStatus.claimed;

  static ShiftSwapStatus fromDb(String value) => switch (value) {
        'pending' => ShiftSwapStatus.pending,
        'claimed' => ShiftSwapStatus.claimed,
        'accepted' => ShiftSwapStatus.accepted,
        'declined' => ShiftSwapStatus.declined,
        'cancelled' => ShiftSwapStatus.cancelled,
        _ => throw ArgumentError('Unknown shift swap status: $value'),
      };
}

/// A request from `shift_id`'s current assignee to give it up — to anyone (`offeredTo` is
/// null) or to one named person. A teammate offers to take it (status claimed, `acceptedBy`
/// set) and a manager approves it (accepted). See
/// supabase/migrations/20261209150000_shift_swap_approval_and_notifications.sql for who may
/// do what; this app never applies the reassignment itself, the database trigger does it the
/// moment a swap's status becomes accepted.
class ShiftSwap {
  const ShiftSwap({
    required this.id,
    required this.venueId,
    required this.shiftId,
    required this.requestedBy,
    this.offeredTo,
    required this.status,
    this.acceptedBy,
  });

  final String id;
  final String venueId;
  final String shiftId;
  final String requestedBy;
  final String? offeredTo;
  final ShiftSwapStatus status;
  final String? acceptedBy;

  factory ShiftSwap.fromJson(Map<String, dynamic> json) => ShiftSwap(
        id: json['id'] as String,
        venueId: json['venue_id'] as String,
        shiftId: json['shift_id'] as String,
        requestedBy: json['requested_by'] as String,
        offeredTo: json['offered_to'] as String?,
        status: ShiftSwapStatus.fromDb(json['status'] as String),
        acceptedBy: json['accepted_by'] as String?,
      );

  /// Parses a swap row, or returns null when its status is unknown so one row from a newer
  /// server cannot fail the whole list.
  static ShiftSwap? tryFromJson(Map<String, dynamic> json) {
    try {
      return ShiftSwap.fromJson(json);
    } on ArgumentError {
      return null;
    }
  }
}
