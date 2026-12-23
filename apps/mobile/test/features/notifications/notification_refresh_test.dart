import 'dart:ui' show AppLifecycleState;

import 'package:firebase_messaging/firebase_messaging.dart';
// The static message streams live on the platform interface; nothing else can feed them.
// ignore: depend_on_referenced_packages
import 'package:firebase_messaging_platform_interface/firebase_messaging_platform_interface.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show AuthState;
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/network/supabase_providers.dart';
import 'package:venuewrangler_mobile/features/notifications/application/notification_tap_service.dart';
import 'package:venuewrangler_mobile/features/notifications/application/notifications_providers.dart';
import 'package:venuewrangler_mobile/features/notifications/data/notifications_repository.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';

class _CountingNotificationsRepository implements NotificationsRepository {
  int unreadCountCalls = 0;

  @override
  Future<int> unreadCount({required String venueId}) async =>
      ++unreadCountCalls;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _FakeMessaging implements FirebaseMessaging {
  @override
  Future<RemoteMessage?> getInitialMessage() async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('resuming the app reloads the unread count', (tester) async {
    final repository = _CountingNotificationsRepository();
    final container = ProviderContainer(
      overrides: [
        authStateChangesProvider.overrideWith(
          (ref) => const Stream<AuthState>.empty(),
        ),
        currentUserIdProvider.overrideWithValue('user-1'),
        activeVenueProvider.overrideWith(
          (ref) => Venue(
            id: 'venue-1',
            organizationId: 'org-1',
            name: 'Venue One',
            createdAt: DateTime(2026),
          ),
        ),
        notificationsRepositoryProvider.overrideWithValue(repository),
      ],
    );
    addTearDown(container.dispose);
    container.read(pushRegistrationTriggerProvider);
    container.listen(venueUnreadCountProvider, (_, __) {});
    expect(await container.read(venueUnreadCountProvider.future), 1);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);

    expect(await container.read(venueUnreadCountProvider.future), 2);
    // Riverpod schedules its own follow-up on a timer; let it run before the test ends.
    await tester.pump(const Duration(milliseconds: 1));
  });

  test('an iOS push that arrives while the app is open is reported', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const name = 'com.venuewrangler.app/push_notifications';
    final service =
        NotificationTapService(isIOS: () => true, isAndroid: () => false);
    addTearDown(service.dispose);
    var taps = 0;
    var arrivals = 0;
    await service.start((_) => taps++, onForegroundMessage: () => arrivals++);

    // What PushNotificationsPlugin.swift sends from willPresent.
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
      name,
      const StandardMethodCodec()
          .encodeMethodCall(const MethodCall('onForegroundNotification')),
      (_) {},
    );

    expect((taps, arrivals), (0, 1));
  });

  test('Android reports a push that arrives while the app is open', () async {
    final service = NotificationTapService(
      isIOS: () => false,
      isAndroid: () => true,
      firebaseMessaging: _FakeMessaging(),
    );
    addTearDown(service.dispose);
    var taps = 0;
    var arrivals = 0;
    await service.start((_) => taps++, onForegroundMessage: () => arrivals++);

    FirebaseMessagingPlatform.onMessage.add(const RemoteMessage());
    await Future<void>.delayed(Duration.zero);

    expect(arrivals, 1);
    expect(taps, 0);
  });
}
