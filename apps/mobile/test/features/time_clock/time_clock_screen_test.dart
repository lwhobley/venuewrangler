import 'package:venuewrangler_mobile/features/schedules/application/schedules_providers.dart';
import 'package:venuewrangler_mobile/features/workforce/domain/workforce_models.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/errors/app_error.dart';
import 'package:venuewrangler_mobile/core/location/location_service.dart';
import 'package:venuewrangler_mobile/features/time_clock/application/time_clock_providers.dart';
import 'package:venuewrangler_mobile/features/time_clock/data/time_clock_repository.dart';
import 'package:venuewrangler_mobile/features/time_clock/domain/time_entry.dart';
import 'package:venuewrangler_mobile/features/time_clock/presentation/time_clock_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venue_clock.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';

class _FakeTimeClockRepository implements TimeClockRepository {
  _FakeTimeClockRepository({
    this.activeEntry,
    List<TimeEntry>? entries,
  }) : entries = entries ?? [];

  TimeEntry? activeEntry;

  /// An open entry at a different venue (the user's one open entry when [activeEntry] is null).
  TimeEntry? openElsewhere;
  List<TimeEntry> entries;

  /// Thrown by [clockIn] after the entry is recorded: the reply was lost.
  Object? clockInError;

  bool clockInCalled = false;
  bool clockOutCalled = false;
  bool startBreakCalled = false;
  bool endBreakCalled = false;
  int openEntryQueries = 0;

  @override
  Future<TimeEntry?> getOpenEntry() async {
    openEntryQueries++;
    return activeEntry ?? openElsewhere;
  }

  @override
  Future<List<TimeEntry>> getMyEntries({
    required String venueId,
    int limit = 20,
  }) async =>
      entries;

  @override
  Future<List<TimeEntry>> getVenueEntries({
    required String venueId,
  }) async =>
      activeEntry != null ? [activeEntry!, ...entries] : entries;

  @override
  Future<TimeEntry> clockIn({
    required String venueId,
    String? shiftId,
    required double lat,
    required double lng,
    required double accuracyM,
    bool mocked = false,
  }) async {
    clockInCalled = true;
    final newEntry = TimeEntry(
      id: 'e-new',
      organizationId: 'o1',
      venueId: venueId,
      userId: 'user-12345678',
      clockInAt: DateTime.now(),
      clockInLat: lat,
      clockInLng: lng,
      clockInAccuracyM: accuracyM,
      isOpen: true,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    );
    activeEntry = newEntry;
    if (clockInError != null) throw clockInError!;
    return newEntry;
  }

  @override
  Future<TimeEntry> clockOut({
    required String entryId,
    required double lat,
    required double lng,
    required double accuracyM,
    bool mocked = false,
  }) async {
    clockOutCalled = true;
    final closed = activeEntry!.copyWith(
      isOpen: false,
      clockOutAt: DateTime.now(),
      clockOutLat: lat,
      clockOutLng: lng,
      clockOutAccuracyM: accuracyM,
    );
    entries.insert(0, closed);
    activeEntry = null;
    return closed;
  }

  @override
  Future<TimeEntry> startBreak({
    required TimeEntry entry,
    required String type,
  }) async {
    startBreakCalled = true;
    final updatedBreaks = List<TimeBreak>.from(entry.breaks)
      ..add(TimeBreak(type: type, startAt: DateTime.now()));
    final updated = entry.copyWith(breaks: updatedBreaks);
    activeEntry = updated;
    return updated;
  }

  @override
  Future<TimeEntry> endBreak({required TimeEntry entry}) async {
    endBreakCalled = true;
    final updatedBreaks = entry.breaks.map((b) {
      if (b.isOpen) {
        return TimeBreak(
          type: b.type,
          startAt: b.startAt,
          endAt: DateTime.now(),
        );
      }
      return b;
    }).toList();
    final updated = entry.copyWith(breaks: updatedBreaks);
    activeEntry = updated;
    return updated;
  }
}

extension on TimeEntry {
  TimeEntry copyWith({
    String? id,
    String? organizationId,
    String? venueId,
    String? userId,
    DateTime? clockInAt,
    double? clockInLat,
    double? clockInLng,
    double? clockInAccuracyM,
    DateTime? clockOutAt,
    double? clockOutLat,
    double? clockOutLng,
    double? clockOutAccuracyM,
    bool? isOpen,
    List<TimeBreak>? breaks,
  }) =>
      TimeEntry(
        id: id ?? this.id,
        organizationId: organizationId ?? this.organizationId,
        venueId: venueId ?? this.venueId,
        userId: userId ?? this.userId,
        clockInAt: clockInAt ?? this.clockInAt,
        clockInLat: clockInLat ?? this.clockInLat,
        clockInLng: clockInLng ?? this.clockInLng,
        clockInAccuracyM: clockInAccuracyM ?? this.clockInAccuracyM,
        clockOutAt: clockOutAt ?? this.clockOutAt,
        clockOutLat: clockOutLat ?? this.clockOutLat,
        clockOutLng: clockOutLng ?? this.clockOutLng,
        clockOutAccuracyM: clockOutAccuracyM ?? this.clockOutAccuracyM,
        isOpen: isOpen ?? this.isOpen,
        breaks: breaks ?? this.breaks,
        createdAt: createdAt,
        updatedAt: updatedAt,
      );
}

final _testVenue = Venue(
  id: 'v1',
  organizationId: 'o1',
  name: 'Main Stage Venue',
  createdAt: DateTime(2026),
);

class _FakeLocationService implements LocationService {
  @override
  Future<LocationFix> currentFix() async =>
      const LocationFix(lat: 40.0, lng: -74.0, accuracyM: 8, mocked: false);
}

/// A venue clock the test advances by hand; the test binding's fake time does not move
/// `DateTime.now()`.
class _SteppedVenueClock extends VenueClock {
  _SteppedVenueClock(this.current) : super('UTC');

  DateTime current;

  @override
  DateTime get now => current;
}

TimeEntry _entry({
  required String id,
  String venueId = 'v1',
  required DateTime clockInAt,
  DateTime? clockOutAt,
}) =>
    TimeEntry(
      id: id,
      organizationId: 'o1',
      venueId: venueId,
      userId: 'user-12345678',
      clockInAt: clockInAt,
      clockOutAt: clockOutAt,
      isOpen: clockOutAt == null,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );

class _DeniedLocationService implements LocationService {
  @override
  Future<LocationFix> currentFix() async => throw const PermissionDeniedError(
        'Location permission is required to clock in or out.',
      );
}

void main() {
  testWidgets('renders CLOCKED OUT state and clocks in', (tester) async {
    final fakeRepo = _FakeTimeClockRepository();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          timeClockRepositoryProvider.overrideWithValue(fakeRepo),
          locationServiceProvider.overrideWithValue(_FakeLocationService()),
        ],
        child: const MaterialApp(home: TimeClockScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('CLOCKED OUT'), findsOneWidget);
    expect(find.text('Clock In'), findsOneWidget);

    await tester.tap(find.text('Clock In'));
    await tester.pumpAndSettle();

    expect(fakeRepo.clockInCalled, true);
    expect(find.text('CLOCKED IN'), findsOneWidget);
    expect(find.text('Take Break'), findsOneWidget);
    expect(find.text('Clock Out'), findsOneWidget);
  });

  testWidgets(
      'a punch that was recorded but reported as failed shows its state',
      (tester) async {
    final fakeRepo = _FakeTimeClockRepository()
      ..clockInError = const UnknownError('Check your time entries.');

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          timeClockRepositoryProvider.overrideWithValue(fakeRepo),
          locationServiceProvider.overrideWithValue(_FakeLocationService()),
        ],
        child: const MaterialApp(home: TimeClockScreen()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Clock In'));
    await tester.pumpAndSettle();

    expect(find.text('Check your time entries.'), findsOneWidget);
    expect(find.text('CLOCKED IN'), findsOneWidget);
    expect(find.text('Clock In'), findsNothing);
  });

  testWidgets('on web the punch buttons are replaced by a mobile-app notice',
      (tester) async {
    final fakeRepo = _FakeTimeClockRepository(
      entries: [
        TimeEntry(
          id: 'e-old',
          organizationId: 'o1',
          venueId: 'v1',
          userId: 'user-12345678',
          clockInAt: DateTime(2026, 1, 5, 9),
          clockOutAt: DateTime(2026, 1, 5, 17),
          clockInLat: 40.0,
          clockInLng: -74.0,
          clockInAccuracyM: 8,
          isOpen: false,
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
        ),
      ],
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          timeClockRepositoryProvider.overrideWithValue(fakeRepo),
          locationServiceProvider.overrideWithValue(_FakeLocationService()),
          timeClockPunchSupportedProvider.overrideWithValue(false),
        ],
        child: const MaterialApp(home: TimeClockScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.textContaining('Clock in/out requires the mobile app'),
      findsOneWidget,
    );
    expect(find.text('Clock In'), findsNothing);
    expect(find.text('Clock Out'), findsNothing);
    // History is still readable.
    expect(find.text('Recent Punches'), findsOneWidget);
    expect(find.textContaining('1/5'), findsOneWidget);
    expect(fakeRepo.clockInCalled, isFalse);
  });

  testWidgets('a closed punch whose GPS was purged still renders in history',
      (tester) async {
    final fakeRepo = _FakeTimeClockRepository(
      entries: [
        TimeEntry(
          id: 'e-purged',
          organizationId: 'o1',
          venueId: 'v1',
          userId: 'user-12345678',
          clockInAt: DateTime(2025, 1, 6, 9),
          clockOutAt: DateTime(2025, 1, 6, 17),
          isOpen: false,
          createdAt: DateTime(2025),
          updatedAt: DateTime(2025),
        ),
      ],
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          timeClockRepositoryProvider.overrideWithValue(fakeRepo),
          locationServiceProvider.overrideWithValue(_FakeLocationService()),
        ],
        child: const MaterialApp(home: TimeClockScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('1/6'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('clock in is blocked, not faked, when location is denied',
      (tester) async {
    final fakeRepo = _FakeTimeClockRepository();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          timeClockRepositoryProvider.overrideWithValue(fakeRepo),
          locationServiceProvider.overrideWithValue(_DeniedLocationService()),
        ],
        child: const MaterialApp(home: TimeClockScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Clock In'));
    await tester.pumpAndSettle();

    expect(fakeRepo.clockInCalled, false);
    expect(
      find.text('Location permission is required to clock in or out.'),
      findsOneWidget,
    );
    expect(find.text('CLOCKED OUT'), findsOneWidget);
  });

  testWidgets('an open entry at another venue is not shown as clocked in here',
      (tester) async {
    final fakeRepo = _FakeTimeClockRepository()
      ..openElsewhere = TimeEntry(
        id: 'e-other',
        organizationId: 'o1',
        venueId: 'v2',
        userId: 'user-12345678',
        clockInAt: DateTime.now().subtract(const Duration(hours: 1)),
        clockInLat: 40.0,
        clockInLng: -74.0,
        clockInAccuracyM: 8,
        isOpen: true,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
      );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          timeClockRepositoryProvider.overrideWithValue(fakeRepo),
          locationServiceProvider.overrideWithValue(_FakeLocationService()),
        ],
        child: const MaterialApp(home: TimeClockScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('CLOCKED OUT'), findsOneWidget);
    expect(find.textContaining('clocked in at another venue'), findsOneWidget);
    expect(find.text('Clock Out'), findsNothing);
    final clockIn = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Clock In'),
    );
    expect(clockIn.onPressed, isNull);
  });

  testWidgets('handles break workflow (start and end break)', (tester) async {
    final clockedInEntry = TimeEntry(
      id: 'e1',
      organizationId: 'o1',
      venueId: 'v1',
      userId: 'user-12345678',
      clockInAt: DateTime.now().subtract(const Duration(hours: 2)),
      clockInLat: 29.7604,
      clockInLng: -95.3698,
      clockInAccuracyM: 10.0,
      isOpen: true,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    );

    final fakeRepo = _FakeTimeClockRepository(activeEntry: clockedInEntry);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          timeClockRepositoryProvider.overrideWithValue(fakeRepo),
          locationServiceProvider.overrideWithValue(_FakeLocationService()),
        ],
        child: const MaterialApp(home: TimeClockScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('CLOCKED IN'), findsOneWidget);

    // Tap Take Break -> dialog opens
    await tester.tap(find.text('Take Break'));
    await tester.pumpAndSettle();

    expect(find.text('Paid Break (15 min)'), findsOneWidget);
    await tester.tap(find.text('Paid Break (15 min)'));
    await tester.pumpAndSettle();

    expect(fakeRepo.startBreakCalled, true);
    expect(find.text('ON BREAK'), findsOneWidget);
    expect(find.text('End Break'), findsOneWidget);

    // Tap End Break
    await tester.tap(find.text('End Break'));
    await tester.pumpAndSettle();

    expect(fakeRepo.endBreakCalled, true);
    expect(find.text('CLOCKED IN'), findsOneWidget);
  });

  testWidgets('clocks out from active punch', (tester) async {
    final clockedInEntry = TimeEntry(
      id: 'e1',
      organizationId: 'o1',
      venueId: 'v1',
      userId: 'user-12345678',
      clockInAt: DateTime.now().subtract(const Duration(hours: 4)),
      clockInLat: 29.7604,
      clockInLng: -95.3698,
      clockInAccuracyM: 10.0,
      isOpen: true,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    );

    final fakeRepo = _FakeTimeClockRepository(activeEntry: clockedInEntry);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          timeClockRepositoryProvider.overrideWithValue(fakeRepo),
          locationServiceProvider.overrideWithValue(_FakeLocationService()),
        ],
        child: const MaterialApp(home: TimeClockScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Clock Out'), findsOneWidget);

    await tester.tap(find.text('Clock Out'));
    await tester.pumpAndSettle();

    expect(fakeRepo.clockOutCalled, true);
    expect(find.text('CLOCKED OUT'), findsOneWidget);
  });

  testWidgets('switches to Clock Board tab and renders active staff',
      (tester) async {
    final activeStaffEntry = TimeEntry(
      id: 'e1',
      organizationId: 'o1',
      venueId: 'v1',
      userId: 'user-abcdef12',
      clockInAt: DateTime.now().subtract(const Duration(minutes: 45)),
      clockInLat: 29.7604,
      clockInLng: -95.3698,
      clockInAccuracyM: 10.0,
      isOpen: true,
      createdAt: DateTime.now(),
      updatedAt: DateTime.now(),
    );

    final fakeRepo = _FakeTimeClockRepository(activeEntry: activeStaffEntry);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          canManageActiveVenueProvider.overrideWith((ref) async => true),
          scheduleRosterForVenueProvider.overrideWith(
            (ref, venueId) async => const [
              RosterMember(
                userId: 'user-abcdef12',
                role: 'staff',
                displayName: 'Colin Frazier',
              ),
            ],
          ),
          timeClockRepositoryProvider.overrideWithValue(fakeRepo),
          locationServiceProvider.overrideWithValue(_FakeLocationService()),
        ],
        child: const MaterialApp(home: TimeClockScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Clock Board'));
    await tester.pumpAndSettle();

    expect(find.text('Active Staff on Duty'), findsOneWidget);
    expect(find.text('Colin Frazier'), findsOneWidget);
    expect(find.textContaining('user-abc'), findsNothing);
  });

  testWidgets(
      'a one-second tick advances the live times without rebuilding the screen',
      (tester) async {
    final clock = _SteppedVenueClock(DateTime.utc(2026, 1, 5, 9));
    final open = _entry(
      id: 'e-open',
      clockInAt: DateTime.now().subtract(const Duration(hours: 2)),
    );
    final fakeRepo = _FakeTimeClockRepository(
      activeEntry: open,
      entries: [
        open,
        _entry(
          id: 'e-closed',
          clockInAt: DateTime(2026, 1, 4, 9),
          clockOutAt: DateTime(2026, 1, 4, 17),
        ),
      ],
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          venueClockProvider.overrideWithValue(clock),
          timeClockRepositoryProvider.overrideWithValue(fakeRepo),
          locationServiceProvider.overrideWithValue(_FakeLocationService()),
        ],
        child: const MaterialApp(home: TimeClockScreen()),
      ),
    );
    await tester.pumpAndSettle();

    // A widget is only replaced when its parent rebuilds, so an identical instance after the
    // tick means the build that produced it did not run again.
    final elapsed = find.textContaining('Shift elapsed');
    final punchTitles = find.textContaining(' — ');
    expect(find.text('09:00:00'), findsOneWidget);
    expect(punchTitles, findsNWidgets(2));
    final scaffoldBefore = tester.widget(find.byType(Scaffold));
    final historyBefore = tester.widget(find.byType(ListView));
    final elapsedBefore = tester.widget(elapsed);
    final titlesBefore = tester.widgetList(punchTitles).toList();

    clock.current = clock.current.add(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('09:00:01'), findsOneWidget);
    expect(tester.widget(find.byType(Scaffold)), same(scaffoldBefore));
    expect(tester.widget(find.byType(ListView)), same(historyBefore));
    // Everything that reads the current time still ticks: the shift timer and the open punch.
    final titlesAfter = tester.widgetList(punchTitles).toList();
    expect(tester.widget(elapsed), isNot(same(elapsedBefore)));
    expect(titlesAfter[0], isNot(same(titlesBefore[0])));
    // A finished punch has a fixed duration and is left alone.
    expect(titlesAfter[1], same(titlesBefore[1]));
  });

  testWidgets('loading and refreshing the screen queries the open entry once',
      (tester) async {
    final fakeRepo = _FakeTimeClockRepository()
      ..openElsewhere = _entry(
        id: 'e-other',
        venueId: 'v2',
        clockInAt: DateTime.now().subtract(const Duration(hours: 1)),
      );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          timeClockRepositoryProvider.overrideWithValue(fakeRepo),
          locationServiceProvider.overrideWithValue(_FakeLocationService()),
        ],
        child: const MaterialApp(home: TimeClockScreen()),
      ),
    );
    await tester.pumpAndSettle();

    // Both the "clocked in here" and "clocked in elsewhere" states came from that one query.
    expect(find.text('CLOCKED OUT'), findsOneWidget);
    expect(find.textContaining('clocked in at another venue'), findsOneWidget);
    expect(fakeRepo.openEntryQueries, 1);

    await tester.tap(find.byTooltip('Refresh'));
    await tester.pumpAndSettle();

    expect(fakeRepo.openEntryQueries, 2);
  });

  test(
      'the open-entry providers share a query per load and refetch when either '
      'is invalidated', () async {
    final fakeRepo = _FakeTimeClockRepository()
      ..openElsewhere = _entry(
        id: 'e-other',
        venueId: 'v2',
        clockInAt: DateTime(2026, 1, 5, 9),
      );
    final container = ProviderContainer(
      overrides: [timeClockRepositoryProvider.overrideWithValue(fakeRepo)],
    );
    addTearDown(container.dispose);
    final active = activeTimeEntryProvider('v1');
    final elsewhere = openElsewhereTimeEntryProvider('v1');
    container.listen(active, (_, __) {});
    container.listen(elsewhere, (_, __) {});

    // Read together, as the time clock screen's build does.
    Future<List<TimeEntry?>> loadBoth() => Future.wait([
          container.read(active.future),
          container.read(elsewhere.future),
        ]);

    final first = await loadBoth();
    expect(first[0], isNull);
    expect(first[1]?.id, 'e-other');
    expect(fakeRepo.openEntryQueries, 1);

    // The time clock screen refreshes by invalidating both.
    container.invalidate(active);
    container.invalidate(elsewhere);
    await loadBoth();
    expect(fakeRepo.openEntryQueries, 2);

    // Shift mode and the employee home screen invalidate only the active entry, and must get
    // the entry as it is now rather than the result of the earlier load.
    fakeRepo
      ..openElsewhere = null
      ..activeEntry = _entry(id: 'e-here', clockInAt: DateTime(2026, 1, 5, 10));
    container.invalidate(active);
    expect((await container.read(active.future))?.id, 'e-here');
    expect(fakeRepo.openEntryQueries, 3);
  });

  testWidgets('clocking out on a break asks first', (tester) async {
    final now = DateTime.now();
    final fakeRepo = _FakeTimeClockRepository(
      activeEntry: TimeEntry(
        id: 'e1',
        organizationId: 'o1',
        venueId: 'v1',
        userId: 'user-12345678',
        clockInAt: now.subtract(const Duration(hours: 6)),
        breaks: [
          TimeBreak(
            type: 'unpaid',
            startAt: now.subtract(const Duration(hours: 3)),
          ),
        ],
        isOpen: true,
        createdAt: now,
        updatedAt: now,
      ),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith((ref) => _testVenue),
          timeClockRepositoryProvider.overrideWithValue(fakeRepo),
          locationServiceProvider.overrideWithValue(_FakeLocationService()),
        ],
        child: const MaterialApp(home: TimeClockScreen()),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Clock Out'));
    await tester.pumpAndSettle();
    expect(find.textContaining('running for 3.00 hours'), findsOneWidget);
    await tester.tap(find.text('Not yet'));
    await tester.pumpAndSettle();
    expect(fakeRepo.clockOutCalled, isFalse);

    await tester.tap(find.text('Clock Out'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Clock out'));
    await tester.pumpAndSettle();
    expect(fakeRepo.clockOutCalled, isTrue);
  });
}
