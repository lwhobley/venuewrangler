import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/theme/app_theme.dart';
import 'package:venuewrangler_mobile/features/dashboard/presentation/dashboard_screen.dart';
import 'package:venuewrangler_mobile/features/events/application/events_providers.dart';
import 'package:venuewrangler_mobile/features/inventory/application/inventory_providers.dart';
import 'package:venuewrangler_mobile/features/notifications/application/notifications_providers.dart';
import 'package:venuewrangler_mobile/features/schedules/application/schedules_providers.dart';
import 'package:venuewrangler_mobile/features/schedules/data/schedules_repository.dart';
import 'package:venuewrangler_mobile/features/schedules/domain/shift.dart';
import 'package:venuewrangler_mobile/features/tasks/application/tasks_providers.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';

class _Schedules implements SchedulesRepository {
  _Schedules(this.shifts);

  List<Shift> shifts;

  @override
  Future<List<Shift>> fetchShiftsForVenue(String venueId) async => shifts;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

void main() {
  testWidgets("today's shift count leaves out cancelled shifts",
      (tester) async {
    tester.view.physicalSize = const Size(800, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final now = DateTime.now().toUtc();
    Shift shift(String id, ShiftStatus status) => Shift(
          id: id,
          venueId: 'venue-1',
          staffId: 'alice',
          startTime: now,
          endTime: now.add(const Duration(hours: 4)),
          status: status,
        );

    final schedules = _Schedules([
      shift('s1', ShiftStatus.scheduled),
      shift('s2', ShiftStatus.cancelled),
    ]);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith(
            (ref) => Venue(
              id: 'venue-1',
              organizationId: 'org',
              name: 'Venue',
              timezone: 'UTC',
              createdAt: DateTime(2026),
            ),
          ),
          schedulesRepositoryProvider.overrideWithValue(
            schedules,
          ),
          tasksForVenueProvider.overrideWith((ref, id) async => const []),
          eventsForVenueProvider.overrideWith((ref, id) async => const []),
          inventoryForVenueProvider.overrideWith((ref, id) async => const []),
          unreadNotificationsCountProvider.overrideWithValue(0),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const DashboardScreen(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text("Today's shifts"), findsOneWidget);
    expect(find.text('1'), findsOneWidget);
    expect(find.text('2'), findsNothing);

    // Back in the app after a while: what is shown is loaded again.
    schedules.shifts = [
      for (final id in ['s1', 's2', 's3']) shift(id, ShiftStatus.scheduled),
    ];
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(find.text('3'), findsOneWidget);
  });
}
