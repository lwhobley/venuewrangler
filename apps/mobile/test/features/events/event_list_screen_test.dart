import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/features/events/application/events_providers.dart';
import 'package:venuewrangler_mobile/features/events/data/events_repository.dart';
import 'package:venuewrangler_mobile/features/events/domain/event.dart';
import 'package:venuewrangler_mobile/features/events/presentation/event_list_screen.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue_clock.dart';

import '../guests_reservations/spring_forward_gap.dart';

class _FakeEventsRepository implements EventsRepository {
  final created = <({DateTime start, DateTime end})>[];

  @override
  Future<List<VenueEvent>> fetchEventsForVenue(String venueId) async =>
      const [];

  @override
  Future<void> createEvent({
    String? requestId,
    required String venueId,
    required String name,
    required DateTime startTime,
    required DateTime endTime,
    String? notes,
  }) async {
    created.add((start: startTime, end: endTime));
  }

  @override
  Future<void> updateStatus(String eventId, EventStatus status) =>
      throw UnimplementedError();

  @override
  Future<void> deleteEvent(String eventId) => throw UnimplementedError();
}

void main() {
  testWidgets('an event time inside the spring-forward gap is refused',
      (tester) async {
    // Tall enough for the dialog, whose content does not scroll, plus the message.
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final gap = nextSpringForwardGap();
    final repo = _FakeEventsRepository();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          activeVenueProvider.overrideWith(
            (ref) => Venue(
              id: 'venue-1',
              organizationId: 'org-1',
              name: 'Venue 1',
              timezone: gap.zone,
              createdAt: DateTime(2026),
            ),
          ),
          eventsRepositoryProvider.overrideWithValue(repo),
        ],
        child: const MaterialApp(home: EventListScreen()),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add event'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, 'Event name'),
      'Gala',
    );

    // The end is a real time two hours after the start, which does not exist.
    final end = gap.wall.add(const Duration(hours: 2));
    await tester.tap(find.text('End'));
    await tester.pumpAndSettle();
    await enterPickedDateTime(tester, end);
    await tester.tap(find.text('Start'));
    await tester.pumpAndSettle();
    await enterPickedDateTime(tester, gap.wall);
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();

    expect(find.text(springForwardGapMessage), findsOneWidget);
    expect(repo.created, isEmpty);

    // An hour later the start exists, and the same form saves both instants.
    final start = gap.wall.add(const Duration(hours: 1));
    await tester.tap(find.text('Start'));
    await tester.pumpAndSettle();
    await enterPickedDateTime(tester, start);
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();

    final clock = VenueClock(gap.zone);
    expect(
      repo.created.single,
      (start: clock.instant(start), end: clock.instant(end)),
    );
  });
}
