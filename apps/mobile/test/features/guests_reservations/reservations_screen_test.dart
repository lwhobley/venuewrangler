import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;
import 'package:venuewrangler_mobile/features/floor/application/floor_providers.dart';
import 'package:venuewrangler_mobile/features/floor/data/floor_repository.dart';
import 'package:venuewrangler_mobile/features/floor/domain/floor_table.dart';
import 'package:venuewrangler_mobile/features/guests_reservations/application/guests_reservations_providers.dart';
import 'package:venuewrangler_mobile/features/guests_reservations/data/guests_reservations_repository.dart';
import 'package:venuewrangler_mobile/features/guests_reservations/domain/guest.dart';
import 'package:venuewrangler_mobile/features/guests_reservations/domain/reservation.dart';
import 'package:venuewrangler_mobile/features/guests_reservations/presentation/reservations_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venue_clock.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue_timezone.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';

import 'spring_forward_gap.dart';

class _FakeGuestsReservationsRepository
    implements GuestsReservationsRepository {
  String? lastAssignedTo;

  @override
  Future<void> assignReservation({
    required String reservationId,
    String? userId,
  }) async {
    lastAssignedTo = userId;
  }

  _FakeGuestsReservationsRepository({List<Reservation>? initialReservations})
      : reservations = initialReservations ?? [];

  List<Reservation> reservations;
  bool updateStatusCalled = false;
  String? updatedReservationId;
  String? updatedStatus;
  bool createReservationCalled = false;

  /// Thrown by [updateReservationStatus] while set.
  Object? statusError;

  @override
  Future<Guest> createGuest({
    required String venueId,
    required String fullName,
    String? phone,
    String? email,
    String? notes,
    String? dietaryNotes,
    List<String> tags = const [],
  }) async {
    throw UnimplementedError();
  }

  @override
  Future<List<Reservation>> getReservations({
    required String venueId,
    DateTime? from,
    DateTime? to,
    int limit = 50,
  }) async =>
      reservations;

  @override
  Future<Reservation> createReservation({
    String? requestId,
    required String venueId,
    String? guestId,
    required String guestName,
    String? guestPhone,
    String? guestEmail,
    required int partySize,
    required DateTime reservationTime,
    int durationMinutes = 90,
    String source = 'direct',
    String? specialRequests,
    int? depositDueCents,
  }) async {
    createReservationCalled = true;
    final r = Reservation(
      id: 'res-new-1',
      organizationId: 'org-1',
      venueId: venueId,
      guestName: guestName,
      partySize: partySize,
      reservationTime: reservationTime,
      source: source,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    );
    reservations.add(r);
    return r;
  }

  @override
  Future<void> updateReservationStatus({
    required String reservationId,
    required String status,
  }) async {
    if (statusError != null) throw statusError!;
    updateStatusCalled = true;
    updatedReservationId = reservationId;
    updatedStatus = status;
    final idx = reservations.indexWhere((r) => r.id == reservationId);
    if (idx != -1) {
      final old = reservations[idx];
      reservations[idx] = Reservation(
        id: old.id,
        organizationId: old.organizationId,
        venueId: old.venueId,
        guestId: old.guestId,
        guestName: old.guestName,
        partySize: old.partySize,
        reservationTime: old.reservationTime,
        durationMinutes: old.durationMinutes,
        source: old.source,
        status: status,
        createdAt: old.createdAt,
        updatedAt: DateTime.now(),
      );
    }
  }
}

class _FakeFloorRepository extends Fake implements FloorRepository {
  /// How many times the live table list was opened.
  int streams = 0;

  @override
  Stream<List<FloorTable>> streamFloorTables({required String venueId}) {
    streams++;
    return Stream.value(const []);
  }
}

void main() {
  final testVenue = Venue(
    id: 'venue-1',
    organizationId: 'org-1',
    name: 'Venue 1',
    createdAt: DateTime.now(),
  );

  testWidgets('renders empty state when no reservations exist', (tester) async {
    final fakeRepo = _FakeGuestsReservationsRepository(initialReservations: []);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => testVenue),
          guestsReservationsRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: ReservationsScreen()),
      ),
    );

    await tester.pumpAndSettle();

    expect(find.text('Reservations'), findsOneWidget);
    expect(find.text('No reservations found'), findsOneWidget);
  });

  testWidgets('renders reservations list and filters by status',
      (tester) async {
    final fakeRepo = _FakeGuestsReservationsRepository(
      initialReservations: [
        Reservation(
          id: 'res-1',
          organizationId: 'org-1',
          venueId: 'venue-1',
          guestName: 'John Doe',
          partySize: 4,
          reservationTime: DateTime.now().add(const Duration(hours: 2)),
          status: 'confirmed',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ),
        Reservation(
          id: 'res-2',
          organizationId: 'org-1',
          venueId: 'venue-1',
          guestName: 'Jane Smith',
          partySize: 2,
          reservationTime: DateTime.now().add(const Duration(hours: 3)),
          status: 'seated',
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        ),
      ],
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => testVenue),
          guestsReservationsRepositoryProvider.overrideWithValue(fakeRepo),
        ],
        child: const MaterialApp(home: ReservationsScreen()),
      ),
    );

    await tester.pumpAndSettle();

    expect(find.text('John Doe'), findsOneWidget);
    expect(find.text('Jane Smith'), findsOneWidget);

    // Filter to 'Seated'
    await tester.tap(find.text('Seated'));
    await tester.pumpAndSettle();

    expect(find.text('John Doe'), findsNothing);
    expect(find.text('Jane Smith'), findsOneWidget);
  });

  group('status menu', () {
    Reservation booking({String status = 'confirmed', String? beoId}) =>
        Reservation(
          id: 'res-1',
          organizationId: 'org-1',
          venueId: 'venue-1',
          guestName: 'John Doe',
          partySize: 4,
          reservationTime: DateTime.now().add(const Duration(hours: 2)),
          status: status,
          beoId: beoId,
          createdAt: DateTime.now(),
          updatedAt: DateTime.now(),
        );

    Future<ProviderContainer> openMenu(
      WidgetTester tester,
      Reservation reservation, {
      FloorRepository? floor,
      Object? statusError,
    }) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeVenueProvider.overrideWith((ref) => testVenue),
            guestsReservationsRepositoryProvider.overrideWithValue(
              _FakeGuestsReservationsRepository(
                initialReservations: [reservation],
              )..statusError = statusError,
            ),
            if (floor != null) floorRepositoryProvider.overrideWithValue(floor),
          ],
          child: const MaterialApp(home: ReservationsScreen()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(Icons.more_vert));
      await tester.pumpAndSettle();
      return ProviderScope.containerOf(
        tester.element(find.byType(ReservationsScreen)),
        listen: false,
      );
    }

    testWidgets('seating a party reloads a floor that is already loaded',
        (tester) async {
      final floor = _FakeFloorRepository();
      final container = await openMenu(tester, booking(), floor: floor);
      // The floor tab is open behind this screen.
      final sub = container.listen(floorTablesStreamProvider, (_, __) {});
      addTearDown(sub.close);
      await tester.pumpAndSettle();
      expect(floor.streams, 1);

      await tester.tap(find.text('Seat'));
      await tester.pumpAndSettle();
      expect(floor.streams, 2);
    });

    testWidgets('a floor that is not loaded is left alone', (tester) async {
      final floor = _FakeFloorRepository();
      await openMenu(tester, booking(), floor: floor);
      await tester.tap(find.text('Seat'));
      await tester.pumpAndSettle();
      expect(floor.streams, 0);
    });

    testWidgets('a cancelled private event cannot be seated or completed',
        (tester) async {
      await openMenu(tester, booking(status: 'cancelled', beoId: 'beo-1'));
      expect(find.text('Assign to…'), findsOneWidget);
      expect(find.text('Seat'), findsNothing);
      expect(find.text('Complete'), findsNothing);
    });

    testWidgets('seating an event cancelled meanwhile says what to do',
        (tester) async {
      await openMenu(
        tester,
        booking(beoId: 'beo-1'),
        statusError: const PostgrestException(
          message: 'This event was cancelled. Confirm its event order again '
              'first.',
          code: '42501',
        ),
      );
      await tester.tap(find.text('Seat'));
      await tester.pumpAndSettle();
      expect(
        find.text(
          'This event was cancelled. A manager must confirm its event order '
          'again first.',
        ),
        findsOneWidget,
      );
    });

    testWidgets('other cancelled bookings and open private events still can',
        (tester) async {
      await openMenu(tester, booking(status: 'cancelled'));
      expect(find.text('Seat'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await openMenu(tester, booking(beoId: 'beo-1'));
      expect(find.text('Seat'), findsOneWidget);
    });

    testWidgets('cancelling asks first, and can be undone', (tester) async {
      final container = await openMenu(tester, booking());
      final repo = container.read(guestsReservationsRepositoryProvider)
          as _FakeGuestsReservationsRepository;
      expect(find.text('Back to confirmed'), findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Cancel John Doe?'), findsOneWidget);
      await tester.tap(find.text('Keep it'));
      await tester.pumpAndSettle();
      expect(repo.updateStatusCalled, isFalse);

      Future<void> choose(String action) async {
        await tester.tap(find.byIcon(Icons.more_vert));
        await tester.pumpAndSettle();
        await tester.tap(find.text(action));
        await tester.pumpAndSettle();
      }

      await choose('Cancel');
      await tester.tap(find.text('Cancel reservation'));
      await tester.pumpAndSettle();
      expect(repo.updatedStatus, 'cancelled');
      await choose('Back to confirmed');
      expect(repo.updatedStatus, 'confirmed');
    });

    testWidgets('cancelling an event says its event order goes too',
        (tester) async {
      await openMenu(tester, booking(status: 'seated', beoId: 'beo-1'));
      expect(find.text('Back to confirmed'), findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.textContaining('cancels its event order'), findsOneWidget);
    });

    test('the event order link is read from the row', () {
      expect(
        Reservation.fromJson({...booking().toJson(), 'beo_id': 'beo-1'}).beoId,
        'beo-1',
      );
    });
  });

  group('new reservation form uses the venue clock', () {
    Future<_FakeGuestsReservationsRepository> openForm(
      WidgetTester tester,
      String timezone,
    ) async {
      final repo = _FakeGuestsReservationsRepository();
      final venue = Venue(
        id: 'venue-1',
        organizationId: 'org-1',
        name: 'Venue 1',
        timezone: timezone,
        createdAt: DateTime.now(),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            activeVenueProvider.overrideWith((ref) => venue),
            guestsReservationsRepositoryProvider.overrideWithValue(repo),
          ],
          child: const MaterialApp(home: ReservationsScreen()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('New Reservation'));
      await tester.pumpAndSettle();
      return repo;
    }

    testWidgets('shows the venue wall time once, and saves its instant',
        (tester) async {
      const tz = 'Africa/Johannesburg'; // UTC+2: a double offset would show +4
      const clock = VenueClock(tz);
      final before = clock.now.add(const Duration(hours: 1));
      final repo = await openForm(tester, tz);

      // The form shows now+1h on the venue clock (not shifted a second time).
      final after = clock.now.add(const Duration(hours: 1));
      final shown = {
        VenueTimezone.formatWallTime(before),
        VenueTimezone.formatWallTime(after),
      };
      expect(
        shown.any((t) => find.text(t).evaluate().isNotEmpty),
        isTrue,
        reason: 'expected one of $shown on screen',
      );

      await tester.enterText(
        find.widgetWithText(TextField, 'Guest Name *'),
        'Ada',
      );
      await tester.tap(find.widgetWithText(ElevatedButton, 'Create'));
      await tester.pumpAndSettle();

      expect(repo.createReservationCalled, isTrue);
      final saved = repo.reservations.single.reservationTime;
      expect(saved.isUtc, isTrue);
      // The instant, read back on the venue clock, is the time that was displayed.
      expect(
        clock.wall(saved).difference(before).inMinutes.abs(),
        lessThanOrEqualTo(2),
      );
    });

    testWidgets('a time inside the spring-forward gap is refused, not shifted',
        (tester) async {
      final gap = nextSpringForwardGap();
      final repo = await openForm(tester, gap.zone);

      await tester.tap(find.text('Date and time'));
      await tester.pumpAndSettle();
      await enterPickedDateTime(tester, gap.wall);
      expect(
        find.text(VenueTimezone.formatWallTime(gap.wall)),
        findsOneWidget,
      );

      await tester.enterText(
        find.widgetWithText(TextField, 'Guest Name *'),
        'Ada',
      );
      await tester.tap(find.widgetWithText(ElevatedButton, 'Create'));
      await tester.pumpAndSettle();

      expect(find.text(springForwardGapMessage), findsOneWidget);
      expect(repo.createReservationCalled, isFalse);

      // An hour later the time exists, and the same form saves it.
      final valid = gap.wall.add(const Duration(hours: 1));
      await tester.tap(find.text('Date and time'));
      await tester.pumpAndSettle();
      await enterPickedDateTime(tester, valid);
      await tester.tap(find.widgetWithText(ElevatedButton, 'Create'));
      await tester.pumpAndSettle();

      expect(
        repo.reservations.single.reservationTime,
        VenueClock(gap.zone).instant(valid),
      );
    });

    testWidgets('an unsupported zone refuses to open the form', (tester) async {
      await openForm(tester, 'Mars/Olympus_Mons');

      expect(find.text('Guest Name *'), findsNothing);
      expect(find.textContaining("isn't supported"), findsWidgets);
    });
  });
}
