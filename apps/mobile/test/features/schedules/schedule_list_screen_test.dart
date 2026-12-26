import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';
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
  final createRequestIds = <String?>[];
  final swapCalls = <String>[];

  /// Who is taking the swap on the server, when that is not who the screen shows.
  String? currentTaker;

  /// Thrown by every write when set.
  Object? failWith;

  /// Keeps approve and claim requests in flight until completed.
  Completer<void>? hold;

  Future<void> _write(String call) async {
    if (failWith != null) throw failWith!;
    swapCalls.add(call);
    await hold?.future;
  }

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
  }) =>
      _write('claim $swapId by $accepterUserId');

  @override
  Future<void> approveSwap(String swapId, {required String claimedBy}) async {
    if (currentTaker != null && currentTaker != claimedBy) {
      throw const SwapChanged();
    }
    await _write('approve $swapId');
  }

  @override
  Future<void> reopenSwap(String swapId, {required String? claimedBy}) =>
      _write('reopen $swapId');

  @override
  Future<void> cancelSwap(String swapId) => _write('cancel $swapId');

  @override
  Future<void> requestSwap({required String shiftId, String? offeredTo}) =>
      _write('request $shiftId');

  @override
  Future<void> deleteShift(String shiftId) => _write('delete $shiftId');

  @override
  Future<void> createShift({
    String? requestId,
    required String venueId,
    String? staffId,
    String? roleLabel,
    String? section,
    required DateTime startTime,
    required DateTime endTime,
  }) async {
    createRequestIds.add(requestId);
    if (failWith != null) throw failWith!;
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
  for (final scenario in ['cancelled', 'past']) {
    final start =
        DateTime.now().toUtc().add(Duration(days: scenario == 'past' ? -2 : 2));
    final shift = Shift(
      id: 'bar-1',
      venueId: 'venue-1',
      staffId: 'alice-id',
      roleLabel: 'Bartender',
      startTime: start,
      endTime: start.add(const Duration(hours: 5)),
      status:
          scenario == 'past' ? ShiftStatus.scheduled : ShiftStatus.cancelled,
    );
    if (scenario == 'cancelled') {
      testWidgets('cannot request a swap on a cancelled shift', (tester) async {
        await _pump(
          tester,
          userId: 'alice-id',
          canManage: false,
          shifts: [shift],
        );
        expect(find.byTooltip('Request a swap'), findsNothing);
      });
    }
    testWidgets('take unavailable for $scenario shift', (tester) async {
      final repo = await _pump(
        tester,
        userId: 'bob-id',
        canManage: false,
        shifts: [
          shift,
        ],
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
      expect(find.widgetWithText(FilledButton, 'Take shift'), findsNothing);
      expect(repo.swapCalls, isEmpty);
    });
    testWidgets('approval unavailable for $scenario shift', (tester) async {
      final repo = await _pump(
        tester,
        shifts: [
          shift,
        ],
        swaps: const [
          ShiftSwap(
            id: 'swap-1',
            venueId: 'venue-1',
            shiftId: 'bar-1',
            requestedBy: 'alice-id',
            acceptedBy: 'bob-id',
            status: ShiftSwapStatus.claimed,
          ),
        ],
      );
      expect(find.widgetWithText(FilledButton, 'Approve'), findsNothing);
      expect(repo.swapCalls, isEmpty);
    });
  }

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
    // The row id is chosen by the form, so the repository's retry cannot add a second shift.
    expect(repo.createRequestIds.single, isNotNull);
  });

  testWidgets(
      'scheduling someone marked Off warns first; Go back saves nothing',
      (tester) async {
    final repo = await _pump(tester, offUserId: 'alice-id');

    // Not pumpAndSettle: the form behind the warning shows a spinner until it is answered.
    Future<void> tapAdd() async {
      await tester.tap(find.widgetWithText(FilledButton, 'Add'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }

    Future<void> addForAlice() async {
      await tester.tap(find.text('Add shift'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButtonFormField<String?>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Alice Adams').last);
      await tester.pumpAndSettle();
      await tapAdd();
    }

    await addForAlice();
    expect(find.text('Availability conflict'), findsOneWidget);
    expect(find.textContaining('Alice Adams marked'), findsOneWidget);
    expect(find.textContaining('Family event'), findsOneWidget);

    await tester.tap(find.text('Go back'));
    await tester.pumpAndSettle();
    expect(repo.created, isEmpty);
    // The form is still there, with what was chosen.
    expect(find.text('Choose another time or team member.'), findsOneWidget);
    expect(find.text('Alice Adams'), findsWidgets);

    await tapAdd();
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

  testWidgets('an overlapping shift is refused with its reason',
      (tester) async {
    final repo = await _pump(tester);
    repo.failWith = const PostgrestException(
      message: 'This person already has an overlapping shift',
      code: '23P01',
    );

    await tester.tap(find.text('Add shift'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();

    expect(
      find.text('This person already has an overlapping shift.'),
      findsOneWidget,
    );
  });

  testWidgets('a lost reply keeps the form open and retries with the same id',
      (tester) async {
    final repo = await _pump(tester);
    repo.failWith = TimeoutException('lost reply');

    await tester.tap(find.text('Add shift'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Bartender');
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();
    expect(find.text('Bartender'), findsOneWidget);
    expect(find.textContaining('Please try again'), findsOneWidget);

    repo.failWith = null;
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();

    expect(repo.created, hasLength(1));
    expect(repo.createRequestIds, hasLength(2));
    expect(repo.createRequestIds.toSet(), hasLength(1));
    expect(find.text('Assigned to'), findsNothing);
  });

  testWidgets('shifts are listed in venue time with the person named',
      (tester) async {
    const clock = VenueClock('Africa/Johannesburg');
    final start =
        clock.instant(DateTime.utc(DateTime.now().year + 1, 10, 20, 9));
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

    expect(
      find.textContaining('Oct 20, ${start.year} 9:00 AM'),
      findsOneWidget,
    );
    expect(find.textContaining('Staff: Alice Adams'), findsOneWidget);
  });

  testWidgets('past shifts sit behind a toggle and cannot be swapped',
      (tester) async {
    final now = DateTime.now().toUtc();
    Shift shift(String id, String role, int startsInHours) => Shift(
          id: id,
          venueId: 'venue-1',
          staffId: 'alice-id',
          roleLabel: role,
          startTime: now.add(Duration(hours: startsInHours)),
          endTime: now.add(Duration(hours: startsInHours + 4)),
          status: ShiftStatus.scheduled,
        );
    await _pump(
      tester,
      userId: 'alice-id',
      canManage: false,
      shifts: [
        shift('old', 'Oldest', -72),
        shift('recent', 'Recent', -24),
        shift('now', 'Current', -1),
        shift('next', 'Upcoming', 24),
      ],
    );

    expect(find.textContaining('Current'), findsOneWidget);
    expect(find.textContaining('Upcoming'), findsOneWidget);
    expect(find.textContaining('Recent'), findsNothing);
    expect(find.byTooltip('Request a swap'), findsNWidgets(2));

    await tester.tap(find.text('Show past shifts'));
    await tester.pumpAndSettle();

    double top(String role) => tester.getTopLeft(find.textContaining(role)).dy;
    expect(top('Upcoming'), lessThan(top('Recent')));
    expect(top('Recent'), lessThan(top('Oldest')));
    expect(find.byTooltip('Request a swap'), findsNWidgets(2));

    await tester.tap(find.text('Hide past shifts'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Recent'), findsNothing);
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

    testWidgets('approving a swap someone else has taken since does nothing',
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
      repo.currentTaker = 'carol-id';
      await tester.tap(find.widgetWithText(FilledButton, 'Approve'));
      await tester.pumpAndSettle();
      expect(repo.swapCalls, isEmpty);
      expect(find.textContaining('This swap changed'), findsOneWidget);
    });

    testWidgets('a second tap while a swap request is in flight sends nothing',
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
          ShiftSwap(
            id: 'swap-2',
            venueId: 'venue-1',
            shiftId: 'bus-1',
            requestedBy: 'bob-id',
            status: ShiftSwapStatus.pending,
          ),
        ],
      );
      repo.hold = Completer<void>();

      await tester.tap(find.widgetWithText(FilledButton, 'Approve'));
      await tester.tap(find.widgetWithText(FilledButton, 'Approve'));
      await tester.pump();
      expect(repo.swapCalls, ['approve swap-1']);

      for (var i = 0; i < 2; i++) {
        await tester.tap(find.widgetWithText(FilledButton, 'Take shift'));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, 'Take shift').last);
        await tester.pumpAndSettle();
      }
      expect(repo.swapCalls, ['approve swap-1', 'claim swap-2 by boss']);

      repo.hold!.complete();
      await tester.pumpAndSettle();
    });

    testWidgets(
        'a second tap while a swap is being rejected, cancelled or requested '
        'sends nothing', (tester) async {
      final repo = await _pump(
        tester,
        shifts: [
          barShift,
          Shift(
            id: 'boss-1',
            venueId: 'venue-1',
            staffId: 'boss',
            roleLabel: 'Manager',
            startTime: start.add(const Duration(days: 2)),
            endTime: start.add(const Duration(days: 2, hours: 4)),
            status: ShiftStatus.scheduled,
          ),
        ],
        swaps: const [
          ShiftSwap(
            id: 'swap-1',
            venueId: 'venue-1',
            shiftId: 'bar-1',
            requestedBy: 'alice-id',
            status: ShiftSwapStatus.claimed,
            acceptedBy: 'bob-id',
          ),
          ShiftSwap(
            id: 'swap-3',
            venueId: 'venue-1',
            shiftId: 'boss-1',
            requestedBy: 'boss',
            status: ShiftSwapStatus.pending,
          ),
        ],
      );
      final reject = find.widgetWithText(TextButton, 'Reject');
      final cancel = find.widgetWithText(TextButton, 'Cancel swap');
      final request = find.byTooltip('Request a swap');

      Future<void> clearSnackBars() async {
        tester
            .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
            .clearSnackBars();
        await tester.pumpAndSettle();
      }

      repo.hold = Completer<void>();
      for (final action in [reject, cancel, request]) {
        await tester.tap(action);
        await tester.tap(action);
        await tester.pump();
      }
      // Approving would race the reject already in flight for the same swap.
      await tester.tap(find.widgetWithText(FilledButton, 'Approve'));
      await tester.pump();
      expect(
        repo.swapCalls,
        ['reopen swap-1', 'cancel swap-3', 'request boss-1'],
      );

      // Once the requests finish, each control works again.
      repo.hold!.complete();
      repo.hold = null;
      await tester.pumpAndSettle();
      await clearSnackBars();
      repo.swapCalls.clear();
      for (final action in [reject, cancel, request]) {
        await tester.tap(action);
        await tester.pumpAndSettle();
        await clearSnackBars();
      }
      expect(
        repo.swapCalls,
        ['reopen swap-1', 'cancel swap-3', 'request boss-1'],
      );

      // And after a failure too.
      repo.swapCalls.clear();
      repo.failWith = http.ClientException('offline');
      for (final action in [reject, cancel, request]) {
        await tester.tap(action);
        await tester.pumpAndSettle();
        await clearSnackBars();
      }
      repo.failWith = null;
      for (final action in [reject, cancel, request]) {
        await tester.tap(action);
        await tester.pumpAndSettle();
        await clearSnackBars();
      }
      expect(
        repo.swapCalls,
        ['reopen swap-1', 'cancel swap-3', 'request boss-1'],
      );
    });

    testWidgets('a network failure on any swap or shift action is reported',
        (tester) async {
      final repo = await _pump(
        tester,
        shifts: [
          barShift,
          bobBusserShift,
          Shift(
            id: 'boss-1',
            venueId: 'venue-1',
            staffId: 'boss',
            roleLabel: 'Manager',
            startTime: start.add(const Duration(days: 2)),
            endTime: start.add(const Duration(days: 2, hours: 4)),
            status: ShiftStatus.scheduled,
          ),
        ],
        swaps: const [
          ShiftSwap(
            id: 'swap-1',
            venueId: 'venue-1',
            shiftId: 'bar-1',
            requestedBy: 'alice-id',
            status: ShiftSwapStatus.claimed,
            acceptedBy: 'bob-id',
          ),
          ShiftSwap(
            id: 'swap-2',
            venueId: 'venue-1',
            shiftId: 'bus-1',
            requestedBy: 'bob-id',
            status: ShiftSwapStatus.pending,
          ),
          ShiftSwap(
            id: 'swap-3',
            venueId: 'venue-1',
            shiftId: 'boss-1',
            requestedBy: 'boss',
            status: ShiftSwapStatus.pending,
          ),
        ],
      );
      repo.failWith = http.ClientException('offline');

      Future<void> expectReported(Finder action) async {
        await tester.ensureVisible(action);
        await tester.tap(action);
        await tester.pumpAndSettle();
        expect(
          find.text('Something went wrong. Please try again.'),
          findsOneWidget,
        );
        tester
            .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
            .removeCurrentSnackBar();
        await tester.pumpAndSettle();
      }

      await expectReported(find.widgetWithText(FilledButton, 'Approve'));
      await expectReported(find.widgetWithText(TextButton, 'Reject'));
      await expectReported(find.widgetWithText(TextButton, 'Cancel swap'));
      await expectReported(find.byTooltip('Request a swap'));
      await expectReported(find.byTooltip('Remove or cancel shift').first);

      await tester.tap(find.widgetWithText(FilledButton, 'Take shift'));
      await tester.pumpAndSettle();
      await expectReported(
        find.widgetWithText(FilledButton, 'Take shift').last,
      );
      expect(repo.swapCalls, isEmpty);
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
