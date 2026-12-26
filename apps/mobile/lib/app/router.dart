import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../core/auth/auth_providers.dart';
import 'app_shell.dart';
import '../features/auth/reset_password_screen.dart';
import '../features/auth/sign_in_screen.dart';
import '../features/auth/sign_up_screen.dart';
import '../features/billing/presentation/billing_screen.dart';
import '../features/checklists/domain/checklist_template.dart';
import '../features/checklists/presentation/checklist_completion_screen.dart';
import '../features/checklists/presentation/checklist_list_screen.dart';
import '../features/chat/presentation/chat_screen.dart';
import '../features/crm/presentation/crm_screen.dart';
import '../features/documents/presentation/documents_screen.dart';
import '../features/ai/domain/ai_access.dart';
import '../features/ai/presentation/wrangler_assistant_screen.dart';
import '../features/dashboard/presentation/dashboard_screen.dart';
import '../features/dashboard/presentation/more_screen.dart';
import '../features/employee/presentation/employee_home_screen.dart';
import '../features/employee/presentation/profile_screen.dart';
import '../features/events/presentation/event_list_screen.dart';
import '../features/floor/presentation/floor_plan_editor_screen.dart';
import '../features/floor_studio/presentation/floor_studio_screen.dart';
import '../features/floor/presentation/floor_plan_screen.dart';
import '../features/guests_reservations/presentation/reservations_screen.dart';
import '../features/incidents/presentation/incident_list_screen.dart';
import '../features/insights/presentation/shift_insights_screen.dart';
import '../features/integrations/presentation/toast_sales_screen.dart';
import '../features/integrations/presentation/toast_screen.dart';
import '../features/integrations/presentation/integration_complete_screen.dart';
import '../features/integrations/presentation/integrations_screen.dart';
import '../features/integrations/presentation/review_mentions_screen.dart';
import '../features/invites/application/invites_providers.dart';
import '../features/invites/presentation/pending_invites_screen.dart';
import '../features/inventory/presentation/inventory_list_screen.dart';
import '../features/auth/pin_settings_screen.dart';
import '../features/mfa/presentation/mfa_challenge_screen.dart';
import '../features/mfa/presentation/mfa_settings_screen.dart';
import '../features/notifications/application/notification_routing.dart';
import '../features/notifications/application/notifications_providers.dart';
import '../features/notifications/presentation/notifications_screen.dart';
import '../features/organizations/presentation/organization_venue_switcher_screen.dart';
import '../features/pos/presentation/pos_management_screen.dart';
import '../features/availability/presentation/availability_screen.dart';
import '../features/schedules/presentation/schedule_list_screen.dart';
import '../features/schedules/presentation/schedule_timeline_screen.dart';
import '../features/settings/presentation/settings_screen.dart';
import '../features/shift_mode/presentation/shift_mode_screen.dart';
import '../features/staff_requests/presentation/staff_requests_screen.dart';
import '../features/tasks/presentation/task_board_screen.dart';
import '../features/tasks/presentation/task_list_screen.dart';
import '../features/team/domain/team_member.dart';
import '../features/team/presentation/team_screen.dart';
import '../features/time_clock/presentation/time_clock_screen.dart';
import '../features/venues/application/venues_providers.dart';
// Re-export role helpers so existing `import '.../router.dart'` call sites keep working.
export '../features/venues/application/venues_providers.dart'
    show managerShellRoles, usesEmployeeShell, isEmployeeRole;
import '../features/venues/domain/venue.dart';
import '../features/workforce/presentation/workforce_roster_screen.dart';

/// Redirects between the auth flow, venue selection, and the authenticated app shell based
/// on [isSignedInProvider] and [activeVenueProvider]. Feature routes are added here as
/// Phase 2 builds them; this is deliberately the only router in the app so deep links and
/// push-notification routing (ported from the reference app's notification-to-tab mapping)
/// have one place to register.
/// Listenable notifier used by [routerProvider] to trigger redirects on auth/venue/role
/// updates without recreating the entire [GoRouter] and [NavigatorState] key.
class RouterRefreshNotifier extends ChangeNotifier {
  void notify() => notifyListeners();
}

final routerRefreshNotifierProvider = Provider<RouterRefreshNotifier>((ref) {
  final notifier = RouterRefreshNotifier();
  ref.listen(isSignedInProvider, (_, __) => notifier.notify());
  ref.listen(activeVenueProvider, (_, __) => notifier.notify());
  ref.listen(passwordRecoveryPendingProvider, (_, __) => notifier.notify());
  ref.listen(mustChangePasswordProvider, (_, __) => notifier.notify());
  ref.listen(myVenueRoleProvider, (_, __) => notifier.notify());
  ref.listen(mfaChallengeRequiredProvider, (_, __) => notifier.notify());
  ref.listen(reauthInProgressProvider, (_, __) => notifier.notify());
  ref.listen(invitesPromptDueProvider, (_, __) => notifier.notify());
  ref.onDispose(notifier.dispose);
  return notifier;
});

final isEmployeeRoleProvider = Provider<bool>((ref) {
  final isSignedIn = ref.watch(isSignedInProvider);
  final hasActiveVenue = ref.watch(activeVenueProvider) != null;
  if (!isSignedIn || !hasActiveVenue) return false;
  final roleAsync = ref.watch(myVenueRoleProvider);
  // Role not resolved yet: keep the structure the router already has (the redirect holds the
  // user on /loading) instead of building one shell now and swapping it a moment later.
  if (_roleLoading(roleAsync)) return false;
  if (roleAsync.hasError) return true;
  return usesEmployeeShell(roleAsync.valueOrNull);
});

/// True until the role for the venue just chosen is known. Choosing a venue reloads
/// [myVenueRoleProvider] through a dependency change, and Riverpod carries the previous result
/// (null with no venue, or the last venue's role or error) on that [AsyncLoading], so `hasValue`
/// says nothing here. A refresh of the same venue's role is not an [AsyncLoading] and keeps
/// its value.
bool _roleLoading(AsyncValue<String?> role) => role is AsyncLoading;

/// The custom URL scheme the OAuth callbacks return to (AndroidManifest.xml, Info.plist, and
/// PAYROLL_OAUTH_SUCCESS_URL / PAYROLL_OAUTH_ERROR_URL in supabase/.env.example).
const appUrlScheme = 'venuewrangler';

/// Maps a custom-scheme deep link onto the in-app location it names.
///
/// The platform hands the router the whole URL. In `venuewrangler://integrations/connected` the
/// first segment parses as the URI host, and go_router matches on the path alone, so it would
/// look for `/connected` and fail. This folds the host back into the path:
/// `venuewrangler://integrations/connected?provider=square` becomes
/// `/integrations/connected?provider=square`. Returns null for any other scheme (https App and
/// Universal Links already carry the full path).
String? appSchemeLocation(Uri uri) {
  if (uri.scheme != appUrlScheme) return null;
  final segments = [
    if (uri.host.isNotEmpty) uri.host,
    ...uri.pathSegments.where((segment) => segment.isNotEmpty),
  ];
  return Uri(
    path: '/${segments.join('/')}',
    query: uri.hasQuery ? uri.query : null,
  ).toString();
}

final routerProvider = Provider<GoRouter>((ref) {
  // Only watch the employee boolean so the router structure stays completely stable across
  // ordinary venue switches, background refreshes, and role syncs.
  final employee = ref.watch(isEmployeeRoleProvider);
  final refreshNotifier = ref.watch(routerRefreshNotifierProvider);

  // Fresh per router instance.
  final rootKey = GlobalKey<NavigatorState>(debugLabel: 'root');

  final router = GoRouter(
    navigatorKey: rootKey,
    initialLocation: '/',
    refreshListenable: refreshNotifier,
    redirect: (context, state) {
      // Runs before every other rule. The returned location goes through this redirect again,
      // so the sign-in, venue and MFA gates still apply to the deep link's real destination.
      final appLink = appSchemeLocation(state.uri);
      if (appLink != null) return appLink;

      final isSignedIn = ref.read(isSignedInProvider);
      final hasActiveVenue = ref.read(activeVenueProvider) != null;
      // A reset link, or an admin-created account still on its starting password.
      final recoveringPassword = ref.read(passwordRecoveryPendingProvider) ||
          ref.read(mustChangePasswordProvider);
      final roleAsync = isSignedIn && hasActiveVenue
          ? ref.read(myVenueRoleProvider)
          : const AsyncValue<String?>.data(null);
      final roleLoading = _roleLoading(roleAsync);
      final isEmployee =
          roleAsync.hasError || usesEmployeeShell(roleAsync.valueOrNull);

      final goingToSignIn = state.matchedLocation == '/sign-in';
      final goingToSignUp = state.matchedLocation == '/sign-up';
      final goingToSelectVenue = state.matchedLocation == '/select-venue';
      final goingToReset = state.matchedLocation == '/reset-password';
      final goingToMfaChallenge = state.matchedLocation == '/mfa-challenge';
      final goingToInvites = state.matchedLocation == '/invites';

      // A verified authenticator exists but this session only passed the password: nothing
      // else (not even a password-reset) until the code is entered. Suspended while a
      // step-up reauth dialog is restoring AAL2 after signInWithPassword (H6).
      if (isSignedIn &&
          ref.read(mfaChallengeRequiredProvider) &&
          !ref.read(reauthInProgressProvider)) {
        return goingToMfaChallenge ? null : '/mfa-challenge';
      }
      if (goingToMfaChallenge && !ref.read(reauthInProgressProvider)) {
        return '/';
      }

      // Opened a reset link: nothing else until a new password is set.
      if (isSignedIn && recoveringPassword) {
        return goingToReset ? null : '/reset-password';
      }
      if (goingToReset) return '/';

      if (!isSignedIn) {
        return (goingToSignIn || goingToSignUp) ? null : '/sign-in';
      }
      if (isSignedIn && (goingToSignIn || goingToSignUp)) return '/';
      if (!hasActiveVenue) {
        if (goingToInvites) return null;
        if (!goingToSelectVenue) return '/select-venue';
        // Invites no longer auto-join at sign-up: someone invited who has no workspace yet is
        // shown them here once (until they decide later or accept).
        return ref.read(invitesPromptDueProvider) ? '/invites' : null;
      }

      // Choosing a venue (or creating a workspace) only sets the active venue; this router is
      // not rebuilt for it, so leave the switcher here. Stay only while a tapped notification
      // for a different venue is waiting for the person to switch to it.
      if (goingToSelectVenue) {
        final pending = ref.read(pendingNotificationRouteProvider);
        final awaitingSwitch = pending?.venueId != null &&
            pending!.venueId != ref.read(activeVenueProvider)?.id;
        if (!awaitingSwitch) return roleLoading ? '/loading' : '/';
        return null;
      }

      final path = state.uri.path;
      if (roleLoading) return path == '/loading' ? null : '/loading';
      if (path == '/loading') return '/';
      if (path == '/billing' &&
          roleAsync.valueOrNull != 'organization_owner' &&
          roleAsync.valueOrNull != 'organization_admin') {
        return '/';
      }
      if (path == '/team' &&
          !teamManagerRoles.contains(roleAsync.valueOrNull)) {
        return '/';
      }
      // The assistant is manager-only on the server (403 not_a_venue_manager).
      if (path == '/wrangler' &&
          !canUseWranglerAssistant(roleAsync.valueOrNull)) {
        return '/';
      }
      // Toast is manager-only on the server too (403 not_a_venue_manager, and RLS hides the
      // connection from everyone else).
      if ((path == '/integrations/toast' ||
              path == '/integrations/toast/sales') &&
          !teamManagerRoles.contains(roleAsync.valueOrNull)) {
        return '/';
      }
      if (isEmployee && !employeeCanOpen(path)) return '/';
      return null;
    },
    routes: [
      // Outside the tab shell: auth, venue choice, and full-screen editors.
      GoRoute(
        path: '/sign-in',
        builder: (context, state) => const SignInScreen(),
      ),
      GoRoute(
        path: '/sign-up',
        builder: (context, state) =>
            SignUpScreen(joiningTeam: state.uri.queryParameters['join'] == '1'),
      ),
      GoRoute(
        path: '/reset-password',
        builder: (context, state) => const ResetPasswordScreen(),
      ),
      GoRoute(
        path: '/select-venue',
        builder: (context, state) => const OrganizationVenueSwitcherScreen(),
      ),
      GoRoute(
        path: '/loading',
        builder: (context, state) => const _LoadingScreen(),
      ),
      GoRoute(
        path: '/invites',
        builder: (context, state) => const PendingInvitesScreen(),
      ),
      GoRoute(
        path: '/mfa',
        builder: (context, state) => const MfaSettingsScreen(),
      ),
      GoRoute(
        path: '/pin',
        builder: (context, state) => const PinSettingsScreen(),
      ),
      GoRoute(
        path: '/mfa-challenge',
        builder: (context, state) => const MfaChallengeScreen(),
      ),
      if (employee) _employeeShell(rootKey) else _fullShell(rootKey),
    ],
  );
  ref.onDispose(router.dispose);
  return router;
});

/// Paths a team member may open; anything else sends them home.
@visibleForTesting
bool employeeCanOpen(String path) =>
    path.startsWith('/checklists/') ||
    const {
      '/',
      '/checklists',
      '/incidents',
      '/me',
      '/notifications',
      '/time-clock',
      '/schedules',
      '/schedules/timeline',
      '/floor',
      '/chat',
      '/staff-requests',
      '/availability',
      '/sign-in',
      '/sign-up',
      '/select-venue',
      '/reset-password',
      '/loading',
      '/invites',
      '/mfa',
      '/mfa-challenge',
      '/pin',
    }.contains(path);

class _LoadingScreen extends StatelessWidget {
  const _LoadingScreen();

  @override
  Widget build(BuildContext context) =>
      const Scaffold(body: Center(child: CircularProgressIndicator()));
}

/// Everyone at the venue ticks checklists and reports incidents, so both apps have these.
GoRoute _checklistsRoute(GlobalKey<NavigatorState> rootKey) => GoRoute(
      path: '/checklists',
      builder: (context, state) => const ChecklistListScreen(),
      routes: [
        GoRoute(
          path: ':templateId',
          parentNavigatorKey: rootKey,
          builder: (context, state) => ChecklistCompletionScreen(
            templateId: state.pathParameters['templateId']!,
            title: switch (state.extra) {
              final ChecklistTemplate template => template.title,
              final String title => title,
              _ => null,
            },
            perPerson: switch (state.extra) {
              final ChecklistTemplate template => template.perPerson,
              _ => false,
            },
          ),
        ),
      ],
    );

GoRoute _incidentsRoute() => GoRoute(
      path: '/incidents',
      builder: (context, state) => const IncidentListScreen(),
    );

StatefulShellRoute _employeeShell(GlobalKey<NavigatorState> rootKey) {
  return StatefulShellRoute.indexedStack(
    builder: (context, state, shell) => AppShell(
      navigationShell: shell,
      destinations: AppShell.employeeDestinations,
    ),
    branches: [
      StatefulShellBranch(
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) => const EmployeeHomeScreen(),
          ),
          GoRoute(
            path: '/me',
            builder: (context, state) => const ProfileScreen(),
          ),
          GoRoute(
            path: '/notifications',
            builder: (context, state) => const NotificationsScreen(),
          ),
          GoRoute(
            path: '/staff-requests',
            builder: (context, state) => const StaffRequestsScreen(),
          ),
          GoRoute(
            path: '/availability',
            builder: (context, state) => const AvailabilityScreen(),
          ),
          _checklistsRoute(rootKey),
          _incidentsRoute(),
        ],
      ),
      StatefulShellBranch(
        routes: [
          GoRoute(
            path: '/time-clock',
            builder: (context, state) => const TimeClockScreen(),
          ),
        ],
      ),
      StatefulShellBranch(
        initialLocation: '/schedules/timeline',
        routes: [
          GoRoute(
            path: '/schedules',
            builder: (context, state) => const ScheduleListScreen(),
            routes: [
              GoRoute(
                path: 'timeline',
                builder: (context, state) => const ScheduleTimelineScreen(),
              ),
            ],
          ),
        ],
      ),
      StatefulShellBranch(
        routes: [
          GoRoute(
            path: '/floor',
            builder: (context, state) => const FloorPlanScreen(),
          ),
        ],
      ),
      StatefulShellBranch(
        routes: [
          GoRoute(
            path: '/chat',
            builder: (context, state) => const ChatScreen(),
          ),
        ],
      ),
    ],
  );
}

StatefulShellRoute _fullShell(GlobalKey<NavigatorState> rootKey) {
  return StatefulShellRoute.indexedStack(
    builder: (context, state, shell) => AppShell(navigationShell: shell),
    branches: [
      // Home
      StatefulShellBranch(
        routes: [
          GoRoute(
            path: '/',
            builder: (context, state) => const DashboardScreen(),
          ),
          GoRoute(
            path: '/shift',
            builder: (context, state) => const ShiftModeScreen(),
          ),
          GoRoute(
            path: '/notifications',
            builder: (context, state) => const NotificationsScreen(),
          ),
          GoRoute(
            path: '/wrangler',
            builder: (context, state) => const WranglerAssistantScreen(),
          ),
        ],
      ),
      // Floor
      StatefulShellBranch(
        routes: [
          GoRoute(
            path: '/floor',
            builder: (context, state) => const FloorPlanScreen(),
            routes: [
              GoRoute(
                path: 'edit',
                parentNavigatorKey: rootKey,
                builder: (context, state) => const FloorPlanEditorScreen(),
              ),
              GoRoute(
                path: 'studio',
                parentNavigatorKey: rootKey,
                builder: (context, state) => FloorStudioScreen(
                  venueId: state.uri.queryParameters['venue'],
                  floorPlanId: state.uri.queryParameters['plan'],
                ),
              ),
            ],
          ),
          GoRoute(
            path: '/reservations',
            builder: (context, state) => const ReservationsScreen(),
          ),
        ],
      ),
      // Schedule — opens on the board; /schedules is the list with swap requests.
      StatefulShellBranch(
        initialLocation: '/schedules/timeline',
        routes: [
          GoRoute(
            path: '/schedules',
            builder: (context, state) => const ScheduleListScreen(),
            routes: [
              GoRoute(
                path: 'timeline',
                builder: (context, state) => const ScheduleTimelineScreen(),
              ),
            ],
          ),
          GoRoute(
            path: '/time-clock',
            builder: (context, state) => const TimeClockScreen(),
          ),
          GoRoute(
            path: '/staff-requests',
            builder: (context, state) => const StaffRequestsScreen(),
          ),
          GoRoute(
            path: '/availability',
            builder: (context, state) => const AvailabilityScreen(),
          ),
          GoRoute(
            path: '/shift-insights',
            builder: (context, state) => ShiftInsightsScreen(
              shiftId: state.uri.queryParameters['shiftId'],
            ),
          ),
          GoRoute(
            path: '/workforce',
            builder: (context, state) => const WorkforceRosterScreen(),
          ),
        ],
      ),
      // Chat
      StatefulShellBranch(
        routes: [
          GoRoute(
            path: '/chat',
            builder: (context, state) => const ChatScreen(),
          ),
        ],
      ),
      // More — the menu, plus every screen it opens (pushed, so Back returns to the menu).
      // Tasks, checklists and incidents live here too; Home links to them as well.
      StatefulShellBranch(
        routes: [
          GoRoute(
            path: '/more',
            builder: (context, state) => const MoreScreen(),
          ),
          GoRoute(
            path: '/tasks',
            builder: (context, state) => const TaskListScreen(),
            routes: [
              GoRoute(
                path: 'board',
                builder: (context, state) => const TaskBoardScreen(),
              ),
            ],
          ),
          _checklistsRoute(rootKey),
          _incidentsRoute(),
          GoRoute(
            path: '/inventory',
            builder: (context, state) => const InventoryListScreen(),
          ),
          GoRoute(
            path: '/events',
            builder: (context, state) => const EventListScreen(),
          ),
          GoRoute(
            path: '/crm',
            builder: (context, state) => const CrmScreen(),
          ),
          GoRoute(
            path: '/documents',
            builder: (context, state) => const DocumentsScreen(),
          ),
          GoRoute(
            path: '/pos',
            builder: (context, state) => const PosManagementScreen(),
          ),
          GoRoute(
            path: '/billing',
            builder: (context, state) => const BillingScreen(),
          ),
          GoRoute(
            path: '/integrations',
            builder: (context, state) => const IntegrationsScreen(),
          ),
          GoRoute(
            path: '/integrations/toast',
            builder: (context, state) => const ToastScreen(),
          ),
          GoRoute(
            path: '/integrations/toast/sales',
            builder: (context, state) => const ToastSalesScreen(),
          ),
          GoRoute(
            path: '/review-mentions',
            builder: (context, state) => const ReviewMentionsScreen(),
          ),
          // Return links from the {provider}-oauth callbacks (venuewrangler://integrations/...).
          GoRoute(
            path: '/integrations/connected',
            builder: (context, state) => IntegrationCompleteScreen(
              provider: state.uri.queryParameters['provider'],
              nonce: state.uri.queryParameters['nonce'],
            ),
          ),
          GoRoute(
            path: '/integrations/error',
            builder: (context, state) => IntegrationErrorScreen(
              reason: state.uri.queryParameters['reason'],
            ),
          ),
          GoRoute(
            path: '/settings',
            builder: (context, state) => const SettingsScreen(),
          ),
          GoRoute(
            path: '/team',
            builder: (context, state) => const TeamScreen(),
          ),
        ],
      ),
    ],
  );
}

/// Side-effect only, watched once at the app root (see app/app.dart) — starts
/// [NotificationTapService] and routes whatever `kind` it reports through
/// [routeForNotificationKind]. Lives here (not in notifications_providers.dart) specifically
/// so that file never has to import this one back: this router already depends on every
/// feature screen, including the notifications one.
class PendingNotificationRoute {
  const PendingNotificationRoute({
    required this.route,
    this.venueId,
    this.userId,
  });

  final String route;
  final String? venueId;

  /// Account that was signed in when the notification was tapped. Delivery and retention
  /// require this to match [currentUserIdProvider] so a deep link cannot jump the next
  /// person on a shared device into the previous notification's screen.
  final String? userId;
}

final pendingNotificationRouteProvider =
    StateProvider<PendingNotificationRoute?>((ref) => null);

final notificationTapRoutingProvider = Provider<void>((ref) {
  void clearPending() {
    ref.read(pendingNotificationRouteProvider.notifier).state = null;
  }

  /// Delivers the pending notification when its venue is active. [fromTap] is true only for a
  /// freshly tapped notification: a different venue then sends the person to the switcher once.
  /// Re-delivery after a venue or role change never forces the switcher open again.
  void deliverPending({bool fromTap = false}) {
    if (!ref.read(isSignedInProvider) ||
        ref.read(activeVenueProvider) == null) {
      return;
    }
    if (_roleLoading(ref.read(myVenueRoleProvider))) return;
    final pending = ref.read(pendingNotificationRouteProvider);
    if (pending == null) return;
    final userId = ref.read(currentUserIdProvider);
    if (pending.userId == null || pending.userId != userId) {
      clearPending();
      return;
    }
    final venue = ref.read(activeVenueProvider);
    if (pending.venueId != null && venue?.id != pending.venueId) {
      final router = ref.read(routerProvider);
      if (fromTap &&
          router.routeInformationProvider.value.uri.path != '/select-venue') {
        router.go('/select-venue');
      }
      return;
    }
    clearPending();
    ref.read(routerProvider).go(pending.route);
  }

  ref.listen<Venue?>(activeVenueProvider, (previous, next) {
    final pending = ref.read(pendingNotificationRouteProvider);
    // The person switched to a venue other than the one the notification belongs to: that
    // notification is no longer awaited, so drop it and let the switcher close.
    if (pending != null &&
        previous != null &&
        next != null &&
        pending.venueId != null &&
        next.id != pending.venueId) {
      clearPending();
      final router = ref.read(routerProvider);
      if (router.routeInformationProvider.value.uri.path == '/select-venue') {
        router.go('/');
      }
      return;
    }
    // Not delivered here: this listener runs before Riverpod marks myVenueRoleProvider as
    // stale, so the role still reads as the previous venue's (or as null from having no
    // venue). The role reloads for [next], and its listener below delivers once it is known.
  });
  ref.listen(myVenueRoleProvider, (_, __) => deliverPending());
  ref.listen(isSignedInProvider, (_, signedIn) {
    if (!signedIn) clearPending();
  });
  ref.listen<String?>(currentUserIdProvider, (previous, next) {
    final pending = ref.read(pendingNotificationRouteProvider);
    if (pending != null && pending.userId != next) {
      clearPending();
    }
  });
  // ignore: unawaited_futures
  ref.read(notificationTapServiceProvider).start(
    (data) {
      refreshNotifications(ref);
      final kind = data['kind'] as String? ?? '';
      // A kind with no screen of its own (every push is sent as "general") opens the inbox.
      final route = routeForNotificationKind(kind) ?? '/notifications';
      // Ignore taps while signed out: stashing them would hand the next account a deep link.
      if (!ref.read(isSignedInProvider)) return;
      final userId = ref.read(currentUserIdProvider);
      if (userId == null) return;
      final notification = PendingNotificationRoute(
        route: route,
        venueId: data['venue_id'] as String?,
        userId: userId,
      );
      ref.read(pendingNotificationRouteProvider.notifier).state = notification;
      if (ref.read(activeVenueProvider) == null) return;
      deliverPending(fromTap: true);
    },
    onForegroundMessage: () => refreshNotifications(ref),
  );
});
