import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/floor/application/floor_providers.dart';
import 'package:venuewrangler_mobile/features/floor/data/floor_repository.dart';
import 'package:venuewrangler_mobile/features/floor/domain/editor_table.dart';
import 'package:venuewrangler_mobile/features/floor/domain/floor_permissions.dart';
import 'package:venuewrangler_mobile/features/floor/domain/floor_plan.dart';
import 'package:venuewrangler_mobile/features/floor/domain/floor_table.dart';
import 'package:venuewrangler_mobile/features/floor/presentation/floor_plan_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';
import 'package:venuewrangler_mobile/features/guests_reservations/application/guests_reservations_providers.dart';
import 'package:venuewrangler_mobile/features/guests_reservations/domain/reservation.dart';

class _FakeFloorRepository implements FloorRepository {
  _FakeFloorRepository({List<FloorTable>? initialTables})
      : _tables = initialTables ?? [];

  final List<FloorTable> _tables;
  bool updateStatusCalled = false;
  String? lastUpdatedStatus;
  bool mergeTablesCalled = false;

  @override
  Future<List<FloorPlan>> getFloorPlans({required String venueId}) async => [];

  @override
  Future<List<FloorTable>> getFloorTables({
    required String floorPlanId,
  }) async =>
      _tables;

  @override
  Future<FloorPlan> createFloorPlan({
    required String venueId,
    required String name,
  }) =>
      throw UnimplementedError();

  @override
  Future<void> saveLayout({
    required String venueId,
    required String floorPlanId,
    required List<EditorTable> created,
    required List<EditorTable> updated,
    required List<String> removedIds,
    required Map<String, EditorTable> baseLayout,
  }) async {}

  @override
  Stream<List<FloorTable>> streamFloorTables({required String venueId}) async* {
    yield _tables;
  }

  @override
  Future<void> updateTableStatus({
    required String venueId,
    required String tableId,
    required String status,
  }) async {
    updateStatusCalled = true;
    lastUpdatedStatus = status;
    final idx = _tables.indexWhere((t) => t.id == tableId);
    if (idx != -1) {
      final old = _tables[idx];
      _tables[idx] = FloorTable(
        id: old.id,
        organizationId: old.organizationId,
        venueId: old.venueId,
        floorPlanId: old.floorPlanId,
        label: old.label,
        shape: old.shape,
        capacity: old.capacity,
        status: status,
        lastActivityAt: DateTime.now(),
        createdAt: old.createdAt,
        updatedAt: DateTime.now(),
      );
    }
  }

  @override
  Future<String> mergeTables({
    required String venueId,
    required List<String> tableIds,
    int? partySize,
  }) async {
    mergeTablesCalled = true;
    return 'merge-123';
  }

  @override
  Future<void> splitTables({
    required String venueId,
    required String mergeGroupId,
  }) async {}

  (String, String, String, DateTime?, DateTime?)? assignment;
  List<String>? assignedTableIds;

  @override
  Future<void> assignTables({
    required String venueId,
    required List<String> tableIds,
    required String reservationId,
    String holdType = 'seated',
    DateTime? startsAt,
    DateTime? endsAt,
  }) async {
    assignedTableIds = tableIds;
    assignment = (tableIds.first, reservationId, holdType, startsAt, endsAt);
  }

  final moves = <(String, List<String>)>[];
  Object? moveError;

  @override
  Future<void> moveSeatedReservation({
    required String venueId,
    required List<String> tableIds,
    required String reservationId,
  }) async {
    if (moveError != null) throw moveError!;
    moves.add((reservationId, tableIds));
  }
}

void main() {
  final testVenue = Venue(
    id: 'venue-1',
    organizationId: 'org-1',
    name: 'Venue 1',
    createdAt: DateTime.now(),
  );

  testWidgets('renders empty state when no tables exist', (tester) async {
    final fakeRepo = _FakeFloorRepository(initialTables: []);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => testVenue),
          floorRepositoryProvider.overrideWithValue(fakeRepo),
          canManageActiveVenueProvider.overrideWith((ref) async => false),
        ],
        child: const MaterialApp(home: FloorPlanScreen()),
      ),
    );

    await tester.pumpAndSettle();

    expect(find.text('Floor Plan'), findsOneWidget);
    expect(find.text('No tables found for this venue'), findsOneWidget);
  });

  testWidgets('renders tables and allows updating status via action sheet',
      (tester) async {
    final fakeRepo = _FakeFloorRepository(
      initialTables: [
        FloorTable(
          id: 'tbl-1',
          organizationId: 'org-1',
          venueId: 'venue-1',
          floorPlanId: 'fp-1',
          label: 'T10',
          capacity: 4,
          status: 'available',
          lastActivityAt: DateTime.now(),
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ),
      ],
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => testVenue),
          floorRepositoryProvider.overrideWithValue(fakeRepo),
          canManageActiveVenueProvider.overrideWith((ref) async => false),
        ],
        child: const MaterialApp(home: FloorPlanScreen()),
      ),
    );

    await tester.pumpAndSettle();

    expect(find.text('T10'), findsOneWidget);
    expect(find.text('AVAILABLE'), findsOneWidget);

    // Tap table to open action sheet
    await tester.tap(find.text('T10'));
    await tester.pumpAndSettle();

    expect(find.text('Mark Seated'), findsOneWidget);

    // Tap Mark Seated
    await tester.tap(find.text('Mark Seated'));
    await tester.pumpAndSettle();

    expect(fakeRepo.updateStatusCalled, isTrue);
    expect(fakeRepo.lastUpdatedStatus, 'seated');
  });

  for (final seat in [true, false]) {
    testWidgets('assigns a reservation with its duration (seat now = $seat)',
        (tester) async {
      // Within the seat-now window, and still in the future for a later hold.
      final booking = DateTime.now().toUtc().add(const Duration(hours: 2));
      final fakeRepo = _FakeFloorRepository(
        initialTables: [
          FloorTable(
            id: 'tbl-1',
            organizationId: 'org-1',
            venueId: 'venue-1',
            floorPlanId: 'fp-1',
            label: 'T10',
            capacity: 4,
            status: 'available',
            lastActivityAt: DateTime.now(),
            createdAt: DateTime.now(),
            updatedAt: DateTime.now(),
          ),
        ],
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            reservationsListProvider.overrideWith(
              (ref) async => [
                Reservation(
                  id: 'r1',
                  organizationId: 'org-1',
                  venueId: 'venue-1',
                  guestName: 'Jordan',
                  partySize: 3,
                  reservationTime: booking,
                  durationMinutes: 75,
                  createdAt: booking,
                  updatedAt: booking,
                ),
              ],
            ),
            activeVenueProvider.overrideWith((ref) => testVenue),
            floorRepositoryProvider.overrideWithValue(fakeRepo),
            canManageActiveVenueProvider.overrideWith((ref) async => false),
          ],
          child: const MaterialApp(home: FloorPlanScreen()),
        ),
      );

      await tester.pumpAndSettle();

      expect(find.text('T10'), findsOneWidget);
      expect(find.text('AVAILABLE'), findsOneWidget);

      // Tap table to open action sheet
      await tester.tap(find.text('T10'));
      await tester.pumpAndSettle();

      await tester.tap(
        find.text(seat ? 'Seat reservation now' : 'Assign future reservation'),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.textContaining('Jordan'));
      await tester.pumpAndSettle();
      final a = fakeRepo.assignment!;
      expect(fakeRepo.assignedTableIds, ['tbl-1']);
      expect(a.$1, 'tbl-1');
      expect(a.$2, 'r1');
      expect(a.$3, seat ? 'seated' : 'reserved');
      expect(a.$5!.difference(a.$4!), const Duration(minutes: 75));
      if (!seat) expect(a.$4, booking);
      expect(fakeRepo.updateStatusCalled, isFalse);
    });
  }

  group('assigning a reservation from the table sheet', () {
    FloorTable table(String id, String label, {String? mergeGroupId}) =>
        FloorTable(
          id: id,
          organizationId: 'org-1',
          venueId: 'venue-1',
          floorPlanId: 'fp-1',
          label: label,
          capacity: 4,
          status: 'available',
          mergeGroupId: mergeGroupId,
          lastActivityAt: DateTime(2026),
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
        );

    Reservation reservation(
      String id,
      String guestName,
      DateTime time, {
      int partySize = 2,
      String status = 'confirmed',
    }) =>
        Reservation(
          id: id,
          organizationId: 'org-1',
          venueId: 'venue-1',
          guestName: guestName,
          partySize: partySize,
          reservationTime: time,
          status: status,
          createdAt: time,
          updatedAt: time,
        );

    Future<_FakeFloorRepository> pump(
      WidgetTester tester,
      List<Reservation> reservations,
    ) async {
      final fakeRepo = _FakeFloorRepository(
        initialTables: [
          table('t1', 'T1', mergeGroupId: 'm1'),
          table('t2', 'T2', mergeGroupId: 'm1'),
          table('t3', 'T3'),
        ],
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            reservationsListProvider.overrideWith((ref) async => reservations),
            activeVenueProvider.overrideWith((ref) => testVenue),
            floorRepositoryProvider.overrideWithValue(fakeRepo),
            canManageActiveVenueProvider.overrideWith((ref) async => false),
          ],
          child: const MaterialApp(home: FloorPlanScreen()),
        ),
      );
      await tester.pumpAndSettle();
      return fakeRepo;
    }

    Future<void> openSheet(
      WidgetTester tester,
      String tableLabel, {
      required bool seat,
    }) async {
      await tester.tap(find.text(tableLabel));
      await tester.pumpAndSettle();
      await tester.tap(
        find.text(seat ? 'Seat reservation now' : 'Assign future reservation'),
      );
      await tester.pumpAndSettle();
    }

    for (final seat in [true, false]) {
      testWidgets(
          'a merged group takes a party larger than one table and sends every '
          'table in the group (seat now = $seat)', (tester) async {
        final fakeRepo = await pump(tester, [
          reservation(
            'r1',
            'Jordan',
            DateTime.now().add(const Duration(hours: 1)),
            partySize: 7,
          ),
        ]);

        // A single table of 4 still refuses a party of 7.
        await openSheet(tester, 'T3', seat: seat);
        expect(find.text('Up to 4 guests · UTC'), findsOneWidget);
        expect(find.textContaining('Jordan'), findsNothing);
        await tester.tapAt(const Offset(10, 10));
        await tester.pumpAndSettle();

        await openSheet(tester, 'T2', seat: seat);
        expect(find.text('Up to 8 guests · UTC'), findsOneWidget);
        await tester.tap(find.textContaining('Jordan'));
        await tester.pumpAndSettle();

        expect(fakeRepo.assignedTableIds, unorderedEquals(['t1', 't2']));
        expect(fakeRepo.assignment!.$2, 'r1');
        expect(fakeRepo.assignment!.$3, seat ? 'seated' : 'reserved');
      });
    }

    testWidgets(
        'a party too large for the whole merged group is still not offered',
        (tester) async {
      await pump(tester, [
        reservation(
          'r1',
          'Jordan',
          DateTime.now().add(const Duration(hours: 1)),
          partySize: 9,
        ),
      ]);

      await openSheet(tester, 'T1', seat: true);
      expect(find.textContaining('Jordan'), findsNothing);
    });

    testWidgets(
        'seat now lists only reservations starting within 3 hours; assigning a '
        'future reservation still lists later ones', (tester) async {
      final now = DateTime.now();
      await pump(tester, [
        reservation(
          'started',
          'Started',
          now.subtract(const Duration(minutes: 30)),
        ),
        reservation('soon', 'Soon', now.add(const Duration(hours: 2))),
        reservation('later', 'Later', now.add(const Duration(hours: 4))),
        reservation('week', 'NextWeek', now.add(const Duration(days: 7))),
      ]);

      await openSheet(tester, 'T3', seat: true);
      expect(find.textContaining('Started'), findsOneWidget);
      expect(find.textContaining('Soon'), findsOneWidget);
      expect(find.textContaining('Later'), findsNothing);
      expect(find.textContaining('NextWeek'), findsNothing);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      await openSheet(tester, 'T3', seat: false);
      expect(find.textContaining('Started'), findsNothing);
      expect(find.textContaining('Soon'), findsOneWidget);
      expect(find.textContaining('Later'), findsOneWidget);
      expect(find.textContaining('NextWeek'), findsOneWidget);
    });

    testWidgets(
        'seat now also lists parties already seated, and picking one moves it',
        (tester) async {
      final fakeRepo = await pump(tester, [
        reservation('due', 'Due', DateTime.now()),
        // Seated long enough ago that its booked time is over.
        reservation(
          'seated',
          'Jordan',
          DateTime.now().subtract(const Duration(hours: 5)),
          partySize: 7,
          status: 'seated',
        ),
        reservation('done', 'Done', DateTime.now(), status: 'completed'),
      ]);

      // Not a future reservation, and too large for a single table.
      await openSheet(tester, 'T1', seat: false);
      expect(find.textContaining('Jordan'), findsNothing);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();
      await openSheet(tester, 'T3', seat: true);
      expect(find.textContaining('Jordan'), findsNothing);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      await openSheet(tester, 'T1', seat: true);
      expect(
        find.textContaining('Already seated · moves to T1 + T2'),
        findsOneWidget,
      );
      expect(find.textContaining('Due'), findsOneWidget);
      expect(find.textContaining('Done'), findsNothing);
      await tester.tap(find.textContaining('Jordan'));
      await tester.pumpAndSettle();

      final move = fakeRepo.moves.single;
      expect(move.$1, 'seated');
      expect(move.$2, unorderedEquals(['t1', 't2']));
      expect(fakeRepo.assignment, isNull);
      expect(find.text('Moved Jordan to T1 + T2.'), findsOneWidget);
    });

    testWidgets('a refused move says why', (tester) async {
      final fakeRepo = await pump(tester, [
        reservation('seated', 'Jordan', DateTime.now(), status: 'seated'),
      ]);
      fakeRepo.moveError = const PostgrestException(
        message: 'one or more selected tables are unavailable at this venue',
        code: '22023',
      );
      await openSheet(tester, 'T3', seat: true);
      await tester.tap(find.textContaining('Jordan'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'This table is unavailable for that time. Choose another table.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('seat now says why a later booking is not listed',
        (tester) async {
      await pump(tester, [
        reservation(
          'later',
          'Later',
          DateTime.now().add(const Duration(hours: 4)),
        ),
      ]);

      await openSheet(tester, 'T3', seat: true);
      expect(
        find.text(
          'No reservations starting in the next 3 hours fit this table.',
        ),
        findsOneWidget,
      );
    });
  });

  group('merge and split are supervisor and above', () {
    test('role check fails closed', () {
      for (final role in [
        'supervisor',
        'venue_manager',
        'organization_admin',
        'organization_owner',
      ]) {
        expect(canMergeOrSplitTables(role), isTrue, reason: role);
      }
      for (final role in ['staff', null, 'platform_admin']) {
        expect(canMergeOrSplitTables(role), isFalse, reason: '$role');
      }
    });

    test('a 42501 from merge or split explains the role requirement', () {
      const denied = PostgrestException(message: 'forbidden', code: '42501');
      expect(
        floorActionErrorMessage(denied, mergeOrSplit: true),
        'Only supervisors and managers can merge or split tables.',
      );
      expect(
        floorActionErrorMessage(denied),
        "You don't have permission to change this table.",
      );
      expect(
        floorActionErrorMessage(
          const PostgrestException(
            message: 'merge_booking_conflict: these tables are held',
            code: '23P01',
          ),
          mergeOrSplit: true,
        ),
        contains('booked by different parties'),
      );
      expect(
        floorActionErrorMessage(Exception('offline'), mergeOrSplit: true),
        'Could not update the floor. Please try again.',
      );
    });

    test('a table changed by someone else is not reported as a failure', () {
      const error = PostgrestException(
        message: 'table group changed, refresh the floor',
        code: 'PT409',
      );
      for (final merge in [true, false]) {
        expect(
          floorActionErrorMessage(error, mergeOrSplit: merge),
          contains('Someone else just changed this table'),
        );
      }
    });

    test('merge refusals say what is wrong with the selection', () {
      // Messages as raised by merge_floor_tables.
      expect(
        floorActionErrorMessage(
          const PostgrestException(
            message:
                'merge requires available unmerged tables from a single floor plan',
            code: '22023',
          ),
          mergeOrSplit: true,
        ),
        'Only available, unmerged tables on the same floor plan can be merged.',
      );
      expect(
        floorActionErrorMessage(
          const PostgrestException(
            message:
                'invalid_table_selection: one or more tables do not belong to this venue',
            code: '42501',
          ),
          mergeOrSplit: true,
        ),
        'One or more selected tables are no longer part of this venue. '
        'Refresh and select again.',
      );
      expect(
        floorActionErrorMessage(
          const PostgrestException(
            message: 'forbidden: insufficient venue permissions',
            code: '42501',
          ),
          mergeOrSplit: true,
        ),
        'Only supervisors and managers can merge or split tables.',
      );
      // A 22023 from a status change keeps the generic message.
      expect(
        floorActionErrorMessage(
          const PostgrestException(
            message: 'invalid_table_status',
            code: '22023',
          ),
        ),
        'Could not update the floor. Please try again.',
      );
    });

    test(
        'a refused assignment says whether it is seated or blocked by an event',
        () {
      // Messages as raised by assign_tables_to_reservation and the confirmed-event guard.
      expect(
        floorActionErrorMessage(
          const PostgrestException(
            message: 'reservation already assigned',
            code: '23505',
          ),
          assignment: true,
        ),
        'This reservation is already seated.',
      );
      expect(
        floorActionErrorMessage(
          const PostgrestException(
            message:
                'reservation_hold_conflict: the requested time overlaps a confirmed event',
            code: '23505',
          ),
          assignment: true,
        ),
        'This reservation overlaps a confirmed event.',
      );
    });

    FloorTable table(String id, String label, {String? mergeGroupId}) =>
        FloorTable(
          id: id,
          organizationId: 'org-1',
          venueId: 'venue-1',
          floorPlanId: 'fp-1',
          label: label,
          capacity: 4,
          status: 'available',
          mergeGroupId: mergeGroupId,
          lastActivityAt: DateTime(2026),
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
        );

    Future<void> pumpAs(WidgetTester tester, String role) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeVenueProvider.overrideWith((ref) => testVenue),
            floorRepositoryProvider.overrideWithValue(
              _FakeFloorRepository(
                initialTables: [
                  table('t1', 'T1', mergeGroupId: 'm1'),
                  table('t2', 'T2', mergeGroupId: 'm1'),
                  table('t3', 'T3'),
                ],
              ),
            ),
            canManageActiveVenueProvider.overrideWith((ref) async => false),
            myVenueRoleProvider.overrideWith((ref) async => role),
          ],
          child: const MaterialApp(home: FloorPlanScreen()),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('staff cannot select tables to merge or see split',
        (tester) async {
      await pumpAs(tester, 'staff');

      // No multi-select for staff: a long press just opens the table's actions.
      await tester.longPress(find.text('T3'));
      await tester.pumpAndSettle();
      expect(find.text('Table T3'), findsOneWidget);
      expect(find.byTooltip('Clear Selection'), findsNothing);
      expect(find.byTooltip('Merge Selected Tables'), findsNothing);
      await tester.tapAt(const Offset(10, 10));
      await tester.pumpAndSettle();

      await tester.tap(find.text('T1'));
      await tester.pumpAndSettle();
      expect(find.text('Mark Seated'), findsOneWidget);
      expect(find.text('Split Merged Tables'), findsNothing);
    });

    testWidgets('supervisors can merge and split', (tester) async {
      await pumpAs(tester, 'supervisor');

      await tester.longPress(find.text('T3'));
      await tester.longPress(find.text('T2'));
      await tester.pumpAndSettle();
      expect(find.byTooltip('Merge Selected Tables'), findsOneWidget);

      await tester.tap(find.byTooltip('Clear Selection'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('T1'));
      await tester.pumpAndSettle();
      expect(find.text('Split Merged Tables'), findsOneWidget);
    });
  });
}
