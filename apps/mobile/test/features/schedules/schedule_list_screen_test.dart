import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/features/availability/application/availability_providers.dart';
import 'package:venuewrangler_mobile/features/availability/data/availability_repository.dart';
import 'package:venuewrangler_mobile/features/availability/domain/staff_availability.dart';
import 'package:venuewrangler_mobile/features/schedules/application/schedules_providers.dart';
import 'package:venuewrangler_mobile/features/schedules/data/schedules_repository.dart';
import 'package:venuewrangler_mobile/features/schedules/domain/shift.dart';
import 'package:venuewrangler_mobile/features/schedules/presentation/schedule_list_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venue_clock.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';
import 'package:venuewrangler_mobile/features/workforce/domain/workforce_models.dart';

class _Repo implements SchedulesRepository {
  _Repo(this.shifts, {this.swaps = const [], this.jobRoles = const {}});

  final List<Shift> shifts;
  final List<ShiftSwap> swaps;
  final Map<String, List<String>> jobRoles;
  final created = <({String? staffId, DateTime start, DateTime end})>[];
  final swapCalls = <String>[];

  @override
  Future<List<Shift>> fetchShiftsForVenue(String venueId) async => shifts;

  @override
  Future<List<ShiftSwap>> fetchSwapsForVenue(String venueId) async => swaps;

  @override
  Future<Map<String, List<String>>> fetchJobRoles(String venueId) async =>
      jobRoles;

  @override
  Future<void> acceptSwap({
    required String swapId,
    required String accepterUserId,
  }) async =>
      swapCalls.add('claim $swapId by $accepterUserId');

  @override
  Future<void> approveSwap(String swapId) async =>
      swapCalls.add('approve $swapId');

  @override
  Future<void> reopenSwap(String swapId) async =>
      swapCalls.add('reopen $swapId');

  @override
  Future<void> createShift({
    required String venueId,
    String? staffId,
    String? roleLabel,
    String? section,
    required DateTime startTime,
    required DateTime endTime,
  }) async {
    created.add((staffId: staffId, start: startTime, end: endTime));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

/// Marks [offUserId] as Off on whatever date is asked for.
class _Availability implements AvailabilityRepository {
  _Availability(this.offUserId);

  final String? offUserId;

  @override
  Future<List<StaffAvailability>> listVenueAvailability({
    required String venueId,
    String? staffId,
    required DateTime fromDate,
    required DateTime toDate,
  }) async =>
      [
        if (offUserId != null)
          StaffAvailability(
            id: 'av-1',
            organizationId: 'org',
            venueId: venueId,
            userId: offUserId!,
            date: fromDate,
            status: AvailabilityStatus.unavailable,
            notes: 'Family event',
            updatedAt: DateTime(2026),
          ),
      ];

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

const _alice = RosterMember(
  userId: 'alice-id',
  role: 'staff',
  displayName: 'Alice Adams',
);

const _bob = RosterMember(
  userId: 'bob-id',
  role: 'staff',
  displayName: 'Bob Busser',
);

Future<_Repo> _pump(
  WidgetTester tester, {
  String timezone = 'America/Chicago',
  List<Shift> shifts = const [],
  List<ShiftSwap> swaps = const [],
  Map<String, List<String>> jobRoles = const {},
  String userId = 'boss',
  bool canManage = true,
  String? offUserId,
}) async {
  tester.view.physicalSize = const Size(900, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final repo = _Repo(shifts, swaps: swaps, jobRoles: jobRoles);
  final venue = Venue(
    id: 'venue-1',
    organizationId: 'org',
    name: 'Venue',
    timezone: timezone,
    createdAt: DateTime(2026),
  );
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        activeVenueProvider.overrideWith((ref) => venue),
        schedulesRepositoryProvider.overrideWithValue(repo),
        availabilityRepositoryProvider
            .overrideWithValue(_Availability(offUserId)),
        canManageActiveVenueProvider.overrideWith((ref) async => canManage),
        currentUserIdProvider.overrideWithValue(userId),
        scheduleRosterForVenueProvider
            .overrideWith((ref, venueId) async => const [_alice, _bob]),
      ],
      child: const MaterialApp(home: ScheduleListScreen()),
    ),
  );
  await tester.pumpAndSettle();
  return repo;
}

void main() {
  testWidgets('Add shift offers a roster picker, not a typed user id',
      (tester) async {
    final repo = await _pump(tester);

    await tester.tap(find.text('Add shift'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Staff user ID'), findsNothing);
    expect(find.text('Assigned to'), findsOneWidget);

    await tester.tap(find.byType(DropdownButtonFormField<String?>));
    await tester.pumpAndSettle();
    expect(find.text('Open shift (unassigned)'), findsWidgets);
    await tester.tap(find.text('Alice Adams').last);
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();

    final saved = repo.created.single;
    expect(saved.staffId, 'alice-id');
    expect(saved.start.isUtc, isTrue);
    expect(saved.end.difference(saved.start), const Duration(hours: 4));
  });

  testWidgets(
      'scheduling someone marked Off warns first; Go back saves nothing',
      (tester) async {
    final repo = await _pump(tester, offUserId: 'alice-id');

    Future<void> addForAlice() async {
      await tester.tap(find.text('Add shift'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButtonFormField<String?>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Alice Adams').last);
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Add'));
      await tester.pumpAndSettle();
    }

    await addForAlice();
    expect(find.text('Availability conflict'), findsOneWidget);
    expect(find.textContaining('Alice Adams marked'), findsOneWidget);
    expect(find.textContaining('Family event'), findsOneWidget);

    await tester.tap(find.text('Go back'));
    await tester.pumpAndSettle();
    expect(repo.created, isEmpty);

    await addForAlice();
    await tester.tap(find.text('Schedule anyway'));
    await tester.pumpAndSettle();
    expect(repo.created.single.staffId, 'alice-id');
  });

  testWidgets('open shifts and people without a clash are not asked',
      (tester) async {
    final repo = await _pump(tester, offUserId: 'bob-id');

    await tester.tap(find.text('Add shift'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(DropdownButtonFormField<String?>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Alice Adams').last);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();

    expect(find.text('Availability conflict'), findsNothing);
    expect(repo.created.single.staffId, 'alice-id');
  });

  testWidgets(
      'the saved start is the venue clock reading, not the device clock',
      (tester) async {
    final repo = await _pump(tester, timezone: 'Africa/Johannesburg');
    const clock = VenueClock('Africa/Johannesburg');
    final before = clock.now;

    await tester.tap(find.text('Add shift'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();

    final start = repo.created.single.start;
    final wall = clock.wall(start);
    // The dialog's default start is "now" on the venue's wall clock.
    expect(wall.difference(before).inMinutes.abs(), lessThanOrEqualTo(2));
    expect(repo.created.single.staffId, isNull); // open shift
  });

  testWidgets('shifts are listed in venue time with the person named',
      (tester) async {
    const clock = VenueClock('Africa/Johannesburg');
    final start = clock.instant(DateTime.utc(2026, 10, 20, 9));
    await _pump(
      tester,
      timezone: 'Africa/Johannesburg',
      shifts: [
        Shift(
          id: 's1',
          venueId: 'venue-1',
          staffId: 'alice-id',
          roleLabel: 'Bartender',
          startTime: start,
          endTime: start.add(const Duration(hours: 4)),
          status: ShiftStatus.scheduled,
        ),
      ],
    );

    expect(find.textContaining('Oct 20, 2026 9:00 AM'), findsOneWidget);
    expect(find.textContaining('Staff: Alice Adams'), findsOneWidget);
  });

  group('shift swaps', () {
    final start = DateTime.utc(2030, 1, 5, 22);
    final barShift = Shift(
      id: 'bar-1',
      venueId: 'venue-1',
      staffId: 'alice-id',
      roleLabel: 'Bartender',
      startTime: start,
      endTime: start.add(const Duration(hours: 6)),
      status: ShiftStatus.scheduled,
    );
    final bobBusserShift = Shift(
      id: 'bus-1',
      venueId: 'venue-1',
      staffId: 'bob-id',
      roleLabel: 'Busser',
      startTime: start.add(const Duration(days: 1)),
      endTime: start.add(const Duration(days: 1, hours: 4)),
      status: ShiftStatus.scheduled,
    );

    testWidgets(
        'a teammate offers to take an open swap; a manager must approve',
        (tester) async {
      final repo = await _pump(
        tester,
        userId: 'bob-id',
        canManage: false,
        shifts: [barShift, bobBusserShift],
        swaps: const [
          ShiftSwap(
            id: 'swap-1',
            venueId: 'venue-1',
            shiftId: 'bar-1',
            requestedBy: 'alice-id',
            status: ShiftSwapStatus.pending,
          ),
        ],
      );

      expect(find.text('Open to anyone'), findsOneWidget);
      expect(find.text('Approve'), findsNothing);

      await tester.tap(find.widgetWithText(FilledButton, 'Take shift'));
      await tester.pumpAndSettle();
      expect(find.textContaining('A manager has to approve'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilledButton, 'Take shift').last);
      await tester.pumpAndSettle();

      expect(repo.swapCalls, ['claim swap-1 by bob-id']);
      expect(find.text('Sent to your manager for approval.'), findsOneWidget);
    });

    testWidgets(
        'a manager sees a claimed swap with a new-to-role warning and approves it',
        (tester) async {
      final repo = await _pump(
        tester,
        shifts: [barShift, bobBusserShift],
        swaps: const [
          ShiftSwap(
            id: 'swap-1',
            venueId: 'venue-1',
            shiftId: 'bar-1',
            requestedBy: 'alice-id',
            status: ShiftSwapStatus.claimed,
            acceptedBy: 'bob-id',
          ),
        ],
      );

      expect(find.text('Needs manager approval'), findsOneWidget);
      expect(
        find.textContaining('Bob Busser wants to take it'),
        findsOneWidget,
      );
      expect(
        find.text(
          "Bob Busser isn't listed as a Bartender and hasn't worked one here before.",
        ),
        findsOneWidget,
      );
      expect(find.text('Take shift'), findsNothing);

      await tester.tap(find.widgetWithText(FilledButton, 'Approve'));
      await tester.pumpAndSettle();
      expect(repo.swapCalls, ['approve swap-1']);

      await tester.tap(find.widgetWithText(TextButton, 'Reject'));
      await tester.pumpAndSettle();
      expect(repo.swapCalls, ['approve swap-1', 'reopen swap-1']);
    });

    testWidgets('the person who claimed a swap can withdraw but not approve',
        (tester) async {
      final repo = await _pump(
        tester,
        userId: 'bob-id',
        canManage: false,
        shifts: [barShift],
        swaps: const [
          ShiftSwap(
            id: 'swap-1',
            venueId: 'venue-1',
            shiftId: 'bar-1',
            requestedBy: 'alice-id',
            status: ShiftSwapStatus.claimed,
            acceptedBy: 'bob-id',
          ),
        ],
      );

      expect(find.textContaining('You offered to take it'), findsOneWidget);
      expect(find.text('Approve'), findsNothing);
      // Only managers are warned about someone new to the role.
      expect(find.textContaining("hasn't worked"), findsNothing);

      await tester.tap(find.widgetWithText(TextButton, 'Withdraw'));
      await tester.pumpAndSettle();
      expect(repo.swapCalls, ['reopen swap-1']);
    });

    testWidgets('no new-to-role warning when the person holds that job role',
        (tester) async {
      await _pump(
        tester,
        shifts: [barShift, bobBusserShift],
        jobRoles: const {
          'bob-id': ['Busser', 'Bartender'],
        },
        swaps: const [
          ShiftSwap(
            id: 'swap-1',
            venueId: 'venue-1',
            shiftId: 'bar-1',
            requestedBy: 'alice-id',
            status: ShiftSwapStatus.claimed,
            acceptedBy: 'bob-id',
          ),
        ],
      );

      expect(find.text('Needs manager approval'), findsOneWidget);
      expect(find.textContaining("isn't listed"), findsNothing);
    });

    test('coversRole ignores case, the swapped shift itself and blank roles',
        () {
      final shifts = [barShift, bobBusserShift];
      expect(
        coversRole(
          shifts,
          userId: 'bob-id',
          roleLabel: 'busser',
          exceptShiftId: 'x',
        ),
        isTrue,
      );
      expect(
        coversRole(
          shifts,
          userId: 'alice-id',
          roleLabel: 'Bartender',
          exceptShiftId: 'bar-1',
        ),
        isFalse,
      );
      expect(
        coversRole(
          shifts,
          userId: 'bob-id',
          roleLabel: null,
          exceptShiftId: 'x',
        ),
        isTrue,
      );
      expect(
        coversRole(
          shifts,
          userId: 'bob-id',
          roleLabel: 'Bartender',
          exceptShiftId: 'x',
          jobRoles: const [' bartender '],
        ),
        isTrue,
      );
    });
  });

  testWidgets('an unsupported zone shows the banner and blocks Add shift',
      (tester) async {
    final repo = await _pump(tester, timezone: 'Mars/Olympus_Mons');

    expect(
      find.byKey(const ValueKey('unsupported-timezone-banner')),
      findsOneWidget,
    );

    await tester.tap(find.text('Add shift'));
    await tester.pumpAndSettle();

    expect(find.text('Assigned to'), findsNothing);
    expect(find.textContaining("isn't supported"), findsWidgets);
    expect(repo.created, isEmpty);
  });
}
