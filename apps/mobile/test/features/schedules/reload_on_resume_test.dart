import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/network/reload_on_resume.dart';
import 'package:venuewrangler_mobile/core/theme/app_theme.dart';
import 'package:venuewrangler_mobile/features/schedules/application/schedules_providers.dart';
import 'package:venuewrangler_mobile/features/schedules/data/schedules_repository.dart';
import 'package:venuewrangler_mobile/features/schedules/domain/shift.dart';
import 'package:venuewrangler_mobile/features/time_clock/application/time_clock_providers.dart';
import 'package:venuewrangler_mobile/features/time_clock/data/time_clock_repository.dart';
import 'package:venuewrangler_mobile/features/time_clock/domain/time_entry.dart';
import 'package:venuewrangler_mobile/features/time_clock/presentation/time_clock_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venue_location_providers.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';

class _Schedules implements SchedulesRepository {
  int reads = 0;

  @override
  Future<List<ShiftSwap>> fetchSwapsForVenue(String venueId) async {
    reads++;
    return const [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _Clock implements TimeClockRepository {
  int openReads = 0, boardReads = 0;
  bool offline = false;
  TimeEntry? open;

  @override
  Future<TimeEntry?> getOpenEntry() async {
    openReads++;
    if (offline) throw const SocketException('offline');
    return open;
  }

  @override
  Future<List<TimeEntry>> getVenueEntries({required String venueId}) async {
    boardReads++;
    return const [];
  }

  @override
  Future<List<TimeEntry>> getMyEntries({
    required String venueId,
    int limit = 50,
  }) async =>
      const [];

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

void leaveAndReturn(WidgetTester tester) {
  for (final state in [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
}

void main() {
  // These screens stay open behind the tab bar for days, while other people change what they show.
  testWidgets('swaps, clock status and the clock board reload on return',
      (tester) async {
    final schedules = _Schedules();
    final clock = _Clock();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          schedulesRepositoryProvider.overrideWithValue(schedules),
          timeClockRepositoryProvider.overrideWithValue(clock),
        ],
        child: Consumer(
          builder: (context, ref, _) {
            ref
              ..watch(shiftSwapsForVenueProvider('v'))
              ..watch(activeTimeEntryProvider('v'))
              ..watch(venueClockBoardProvider('v'));
            return const SizedBox();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect((schedules.reads, clock.openReads, clock.boardReads), (1, 1, 1));

    leaveAndReturn(tester);
    await tester.pumpAndSettle();
    expect((schedules.reads, clock.openReads, clock.boardReads), (2, 2, 2));
  });

  testWidgets('returning without a connection keeps the Clock Out button',
      (tester) async {
    tester.view.physicalSize = const Size(900, 2000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final start = DateTime.now().subtract(const Duration(hours: 1));
    final clock = _Clock()
      ..open = TimeEntry(
        id: 'e1',
        organizationId: 'o',
        venueId: 'v',
        userId: 'me',
        clockInAt: start,
        isOpen: true,
        createdAt: start,
        updatedAt: start,
      );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          timeClockRepositoryProvider.overrideWithValue(clock),
          timeClockPunchSupportedProvider.overrideWithValue(true),
          canManageActiveVenueProvider.overrideWith((ref) async => false),
          activeVenueMissingGeofenceProvider.overrideWith((ref) async => false),
          activeVenueProvider.overrideWith(
            (ref) => Venue(
              id: 'v',
              organizationId: 'o',
              name: 'Venue',
              createdAt: start,
            ),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.dark(),
          home: const TimeClockScreen(),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('Clock Out'), findsOneWidget);

    clock.offline = true;
    leaveAndReturn(tester);
    await tester.pump();
    await tester.pump();
    expect(find.text('Clock Out'), findsOneWidget);
    expect(find.textContaining('may be out of date'), findsOneWidget);

    // Back on the network: it catches up by itself.
    clock.offline = false;
    await tester.pump(kReloadRetryDelay);
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('may be out of date'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
