import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:venuewrangler_mobile/app/app_shell.dart';
import 'package:venuewrangler_mobile/app/router.dart';
import 'package:venuewrangler_mobile/core/auth/auth_providers.dart';
import 'package:venuewrangler_mobile/core/theme/app_theme.dart';
import 'package:venuewrangler_mobile/core/widgets/tab_shortcuts.dart';
import 'package:venuewrangler_mobile/features/notifications/application/notifications_providers.dart';
import 'package:venuewrangler_mobile/features/venues/application/venues_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue.dart';

/// Every in-app link target (context.go/push, notification routing, More screen items).
/// If a screen is linked from somewhere, it has to exist in the router.
const _linked = [
  '/',
  '/shift',
  '/notifications',
  '/wrangler',
  '/floor',
  '/floor/edit',
  '/reservations',
  '/schedules',
  '/schedules/timeline',
  '/time-clock',
  '/availability',
  '/staff-requests',
  '/shift-insights',
  '/workforce',
  '/tasks',
  '/tasks/board',
  '/checklists',
  '/checklists/some-template',
  '/incidents',
  '/more',
  '/chat',
  '/inventory',
  '/events',
  '/crm',
  '/documents',
  '/pos',
  '/billing',
  '/integrations',
  '/integrations/connected',
  '/integrations/error',
  '/settings',
  '/sign-in',
  '/select-venue',
  '/reset-password',
  '/team',
  '/invites',
  '/mfa',
  '/mfa-challenge',
];

void main() {
  test('every linked location resolves to a route', () async {
    final container = ProviderContainer(
      overrides: [
        isSignedInProvider.overrideWithValue(true),
        mfaChallengeRequiredProvider.overrideWithValue(false),
        myVenueRoleProvider.overrideWith((ref) async => 'venue_manager'),
        activeVenueProvider.overrideWith(
          (ref) => Venue(
            id: 'v',
            organizationId: 'o',
            name: 'Venue',
            createdAt: DateTime(2026),
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(myVenueRoleProvider.future);
    final router = container.read(routerProvider);

    for (final path in _linked) {
      final match = router.configuration.findMatch(Uri.parse(path));
      expect(match.isError, isFalse, reason: '$path has no route');
      expect(match.matches, isNotEmpty, reason: '$path has no route');
    }
  });

  group('OAuth return deep links', () {
    test('appSchemeLocation folds the URI host back into the path', () {
      expect(
        appSchemeLocation(
          Uri.parse(
            'venuewrangler://integrations/connected?provider=square&nonce=abc',
          ),
        ),
        '/integrations/connected?provider=square&nonce=abc',
      );
      expect(
        appSchemeLocation(
          Uri.parse('venuewrangler://integrations/error?reason=denied'),
        ),
        '/integrations/error?reason=denied',
      );
      expect(
        appSchemeLocation(Uri.parse('venuewrangler:///integrations/connected')),
        '/integrations/connected',
      );
      expect(appSchemeLocation(Uri.parse('venuewrangler://')), '/');
      expect(
        appSchemeLocation(Uri.parse('https://venuewrangler.com/billing')),
        isNull,
      );
      expect(appSchemeLocation(Uri.parse('/integrations')), isNull);
    });

    testWidgets('a full callback URL reaches its integrations route',
        (tester) async {
      final container = ProviderContainer(
        overrides: [
          isSignedInProvider.overrideWithValue(true),
          mfaChallengeRequiredProvider.overrideWithValue(false),
          myVenueRoleProvider.overrideWith((ref) async => 'venue_manager'),
          activeVenueProvider.overrideWith(
            (ref) => Venue(
              id: 'v',
              organizationId: 'o',
              name: 'Venue',
              createdAt: DateTime(2026),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(myVenueRoleProvider.future);
      final router = container.read(routerProvider);

      // The raw URL's path is `/connected`, which is the bug: no route has it.
      expect(
        router.configuration
            .findMatch(Uri.parse('venuewrangler://integrations/connected'))
            .isError,
        isTrue,
      );

      // `router.go` takes the same full URL the platform delivers.
      router.go('venuewrangler://integrations/error?provider=gusto&reason=x');
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp.router(routerConfig: router),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        router.routerDelegate.currentConfiguration.uri.toString(),
        '/integrations/error?provider=gusto&reason=x',
      );
    });
  });

  testWidgets('the tab bar switches sections and keeps each tab\'s place',
      (tester) async {
    Widget page(String name, {String? pushTo}) => Builder(
          builder: (context) => Scaffold(
            appBar: AppBar(title: Text(name)),
            body: pushTo == null
                ? const SizedBox()
                : TextButton(
                    onPressed: () => context.push(pushTo),
                    child: const Text('open detail'),
                  ),
          ),
        );

    final router = GoRouter(
      initialLocation: '/',
      routes: [
        StatefulShellRoute.indexedStack(
          builder: (context, state, shell) => AppShell(navigationShell: shell),
          branches: [
            StatefulShellBranch(
              routes: [GoRoute(path: '/', builder: (_, __) => page('Home'))],
            ),
            StatefulShellBranch(
              routes: [
                GoRoute(
                  path: '/floor',
                  builder: (_, __) => page('Floor page', pushTo: '/floor/x'),
                  routes: [
                    GoRoute(path: 'x', builder: (_, __) => page('Detail')),
                  ],
                ),
              ],
            ),
            StatefulShellBranch(
              routes: [
                GoRoute(path: '/s', builder: (_, __) => page('Schedule page')),
              ],
            ),
            StatefulShellBranch(
              routes: [
                GoRoute(path: '/t', builder: (_, __) => page('Tasks page')),
              ],
            ),
            StatefulShellBranch(
              routes: [
                GoRoute(path: '/m', builder: (_, __) => page('More page')),
              ],
            ),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [unreadNotificationsCountProvider.overrideWith((ref) => 0)],
        child: MaterialApp.router(theme: AppTheme.dark(), routerConfig: router),
      ),
    );
    expect(find.text('Home'), findsWidgets);
    expect(find.byType(Badge), findsNothing);
    expect(find.byType(NavigationBar), findsOneWidget);

    await tester.tap(find.text('Floor'));
    await tester.pumpAndSettle();
    expect(find.text('Floor page'), findsOneWidget);

    await tester.tap(find.text('open detail'));
    await tester.pumpAndSettle();
    expect(find.text('Detail'), findsOneWidget);
    // Pushed detail keeps the tab bar and gets a back arrow.
    expect(find.byType(NavigationBar), findsOneWidget);
    expect(find.byType(BackButton), findsOneWidget);

    await tester.tap(find.text('Schedule'));
    await tester.pumpAndSettle();
    expect(find.text('Schedule page'), findsOneWidget);

    // Returning to Floor restores where you were…
    await tester.tap(find.text('Floor'));
    await tester.pumpAndSettle();
    expect(find.text('Detail'), findsOneWidget);

    // …and tapping it again pops back to the tab's first screen.
    await tester.tap(find.text('Floor'));
    await tester.pumpAndSettle();
    expect(find.text('Floor page'), findsOneWidget);
  });

  testWidgets('manager tabs are Home, Floor, Schedule, Chat, More',
      (tester) async {
    expect(
      [for (final d in AppShell.fullDestinations) d.label],
      ['Home', 'Floor', 'Schedule', 'Chat', 'More'],
    );
  });

  testWidgets('the Home tab shows the unread notification count',
      (tester) async {
    final router = GoRouter(
      initialLocation: '/',
      routes: [
        StatefulShellRoute.indexedStack(
          builder: (context, state, shell) => AppShell(
            navigationShell: shell,
            destinations: AppShell.employeeDestinations,
          ),
          branches: [
            for (final p in ['/', '/c', '/s', '/f', '/ch'])
              StatefulShellBranch(
                routes: [
                  GoRoute(path: p, builder: (_, __) => const Scaffold()),
                ],
              ),
          ],
        ),
      ],
    );
    addTearDown(router.dispose);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [unreadNotificationsCountProvider.overrideWith((ref) => 3)],
        child: MaterialApp.router(theme: AppTheme.dark(), routerConfig: router),
      ),
    );
    expect(find.byType(Badge), findsOneWidget);
    expect(find.text('3'), findsOneWidget);
  });

  group('manager screens sit in the tab that shows them', () {
    Future<GoRouter> managerRouter() async {
      final container = ProviderContainer(
        overrides: [
          isSignedInProvider.overrideWithValue(true),
          mfaChallengeRequiredProvider.overrideWithValue(false),
          myVenueRoleProvider.overrideWith((ref) async => 'venue_manager'),
          activeVenueProvider.overrideWith(
            (ref) => Venue(
              id: 'v',
              organizationId: 'o',
              name: 'Venue',
              createdAt: DateTime(2026),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(myVenueRoleProvider.future);
      return container.read(routerProvider);
    }

    /// Index of the shell branch whose routes include [path].
    int branchOf(GoRouter router, String path) {
      final shell =
          router.configuration.routes.whereType<StatefulShellRoute>().single;
      for (var i = 0; i < shell.branches.length; i++) {
        bool has(List<RouteBase> routes, String prefix) => routes.any((r) {
              if (r is! GoRoute) return false;
              final full = r.path.startsWith('/')
                  ? r.path
                  : '${prefix == '/' ? '' : prefix}/${r.path}';
              return full == path || has(r.routes, full);
            });
        if (has(shell.branches[i].routes, '')) return i;
      }
      return -1;
    }

    test('tab shortcuts and More items stay inside their own tab', () async {
      final router = await managerRouter();
      // Indexes match AppShell.fullDestinations.
      const floor = 1, schedule = 2, chat = 3, more = 4;
      for (final s in floorTabShortcuts) {
        expect(branchOf(router, s.route), floor, reason: s.route);
      }
      for (final s in scheduleTabShortcuts) {
        expect(branchOf(router, s.route), schedule, reason: s.route);
      }
      for (final s in taskShortcuts) {
        expect(branchOf(router, s.route), more, reason: s.route);
      }
      expect(branchOf(router, '/tasks/board'), more);
      expect(branchOf(router, '/chat'), chat);
      for (final path in [
        '/events',
        '/inventory',
        '/crm',
        '/documents',
        '/pos',
        '/billing',
        '/integrations',
        '/settings',
      ]) {
        expect(branchOf(router, path), more, reason: path);
      }
    });
  });

  group('employee app', () {
    Future<GoRouter> employeeRouter() async {
      final container = ProviderContainer(
        overrides: [
          isSignedInProvider.overrideWithValue(true),
          mfaChallengeRequiredProvider.overrideWithValue(false),
          myVenueRoleProvider.overrideWith((ref) async => 'staff'),
          activeVenueProvider.overrideWith(
            (ref) => Venue(
              id: 'v',
              organizationId: 'o',
              name: 'Venue',
              createdAt: DateTime(2026),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(myVenueRoleProvider.future);
      return container.read(routerProvider);
    }

    test('has exactly the employee screens', () async {
      final router = await employeeRouter();
      for (final path in [
        '/',
        '/me',
        '/notifications',
        '/time-clock',
        '/schedules',
        '/schedules/timeline',
        '/floor',
        '/chat',
        '/staff-requests',
        '/checklists',
        '/checklists/template-1',
        '/incidents',
      ]) {
        expect(employeeCanOpen(path), isTrue, reason: path);
        expect(
          router.configuration.findMatch(Uri.parse(path)).isError,
          isFalse,
          reason: '$path should exist for employees',
        );
      }
      for (final path in [
        '/more',
        '/tasks/board',
        '/floor/edit',
        '/crm',
        '/billing',
        '/inventory',
        '/settings',
      ]) {
        expect(
          router.configuration.findMatch(Uri.parse(path)).matches,
          isEmpty,
          reason: '$path should not exist for employees',
        );
      }
    });

    test('anything outside the employee screens redirects home', () {
      expect(employeeCanOpen('/floor'), isTrue);
      expect(employeeCanOpen('/me'), isTrue);
      expect(employeeCanOpen('/floor/edit'), isFalse);
      expect(employeeCanOpen('/staff-requests'), isTrue);
      expect(employeeCanOpen('/more'), isFalse);
      expect(employeeCanOpen('/team'), isFalse);
      expect(employeeCanOpen('/invites'), isTrue);
      expect(employeeCanOpen('/mfa'), isTrue);
    });

    test('staff get the employee app; supervisors and up do not', () {
      expect(isEmployeeRole('staff'), isTrue);
      expect(isEmployeeRole('supervisor'), isFalse);
      expect(isEmployeeRole('venue_manager'), isFalse);
      expect(isEmployeeRole('organization_owner'), isFalse);
      // Fail-closed: unknown / null roles share usesEmployeeShell semantics.
      expect(isEmployeeRole(null), isTrue);
      expect(isEmployeeRole('platform_admin'), isTrue);
      expect(isEmployeeRole('staff'), usesEmployeeShell('staff'));
    });
  });
}
