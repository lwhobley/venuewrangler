import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/app/router.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/features/notifications/application/notification_tap_service.dart';
import 'package:venuewrangler_mobile/features/notifications/application/notifications_providers.dart';
import 'package:venuewrangler_mobile/features/notifications/data/notifications_repository.dart';
import 'package:venuewrangler_mobile/features/notifications/domain/notification_event.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';

/// Hands the router's callbacks to the test instead of a platform push bridge.
class _FakeTapService extends NotificationTapService {
  void Function(Map<String, dynamic> data)? onTap;
  void Function()? onForegroundMessage;

  @override
  Future<void> start(
    void Function(Map<String, dynamic> data) onTap, {
    void Function()? onForegroundMessage,
  }) async {
    this.onTap = onTap;
    this.onForegroundMessage = onForegroundMessage;
  }
}

class _CountingNotificationsRepository implements NotificationsRepository {
  int unreadCountCalls = 0;
  int feedCalls = 0;

  @override
  Future<int> unreadCount({required String venueId}) async {
    unreadCountCalls++;
    return 0;
  }

  @override
  Future<List<NotificationEvent>> getNotifications({
    required String venueId,
    int limit = 50,
  }) async {
    feedCalls++;
    return const [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

void main() {
  final venue = Venue(
    id: 'venue-1',
    organizationId: 'org-1',
    name: 'Venue One',
    createdAt: DateTime(2026),
  );

  Future<
      ({
        ProviderContainer container,
        _FakeTapService taps,
        _CountingNotificationsRepository repository,
      })> pumpApp(WidgetTester tester, String role) async {
    final taps = _FakeTapService();
    final repository = _CountingNotificationsRepository();
    final container = ProviderContainer(
      overrides: [
        isSignedInProvider.overrideWithValue(true),
        currentUserIdProvider.overrideWithValue('user-1'),
        mfaChallengeRequiredProvider.overrideWithValue(false),
        myVenueRoleProvider.overrideWith((ref) async => role),
        activeVenueProvider.overrideWith((ref) => venue),
        notificationTapServiceProvider.overrideWithValue(taps),
        notificationsRepositoryProvider.overrideWithValue(repository),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: Consumer(
          builder: (context, ref, _) {
            ref.watch(notificationTapRoutingProvider);
            return MaterialApp.router(routerConfig: ref.watch(routerProvider));
          },
        ),
      ),
    );
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    return (container: container, taps: taps, repository: repository);
  }

  String location(ProviderContainer container) =>
      container.read(routerProvider).routeInformationProvider.value.uri.path;

  for (final role in ['venue_manager', 'staff']) {
    testWidgets(
        'tapping a push with no screen of its own opens the inbox and reloads '
        'the unread count ($role)', (tester) async {
      final app = await pumpApp(tester, role);
      expect(location(app.container), '/');
      final countsBefore = app.repository.unreadCountCalls;
      expect(countsBefore, greaterThan(0));

      // What every push carries: see supabase/functions/_shared/private-push.ts.
      app.taps.onTap!({'kind': 'general'});
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }

      expect(location(app.container), '/notifications');
      expect(app.repository.unreadCountCalls, greaterThan(countsBefore));
      expect(app.repository.feedCalls, greaterThan(0));
    });
  }

  testWidgets('a push tap for a known kind still opens that kind\'s screen',
      (tester) async {
    final app = await pumpApp(tester, 'staff');

    app.taps.onTap!({'kind': 'staff_request'});
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(location(app.container), '/staff-requests');
  });

  testWidgets('a push arriving while the app is open reloads the unread count',
      (tester) async {
    final app = await pumpApp(tester, 'venue_manager');
    final countsBefore = app.repository.unreadCountCalls;

    app.taps.onForegroundMessage!();
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(location(app.container), '/');
    expect(app.repository.unreadCountCalls, greaterThan(countsBefore));
  });
}
