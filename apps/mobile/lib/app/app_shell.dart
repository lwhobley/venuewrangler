import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../core/theme/app_radii.dart';
import '../features/notifications/application/notifications_providers.dart';

/// The five top-level destinations, always one tap away. Each tab keeps its own navigation
/// stack (StatefulShellRoute.indexedStack), so switching tabs and coming back returns you to
/// where you were.
class AppShell extends ConsumerWidget {
  const AppShell({
    super.key,
    required this.navigationShell,
    this.destinations = fullDestinations,
  });

  final StatefulNavigationShell navigationShell;

  /// Must match the shell's branches one-to-one, in order.
  final List<NavigationDestination> destinations;

  /// Supervisors and managers.
  static const fullDestinations = [
    NavigationDestination(
      icon: Icon(Icons.home_outlined),
      selectedIcon: Icon(Icons.home),
      label: 'Home',
    ),
    NavigationDestination(
      icon: Icon(Icons.table_restaurant_outlined),
      selectedIcon: Icon(Icons.table_restaurant),
      label: 'Floor',
    ),
    NavigationDestination(
      icon: Icon(Icons.calendar_month_outlined),
      selectedIcon: Icon(Icons.calendar_month),
      label: 'Schedule',
    ),
    NavigationDestination(
      icon: Icon(Icons.chat_bubble_outline),
      selectedIcon: Icon(Icons.chat_bubble),
      label: 'Chat',
    ),
    NavigationDestination(
      icon: Icon(Icons.apps_outlined),
      selectedIcon: Icon(Icons.apps),
      label: 'More',
    ),
  ];

  /// Team members (staff): only their own day, the clock, the schedule, the floor and chat.
  static const employeeDestinations = [
    NavigationDestination(
      icon: Icon(Icons.home_outlined),
      selectedIcon: Icon(Icons.home),
      label: 'Home',
    ),
    NavigationDestination(
      icon: Icon(Icons.timer_outlined),
      selectedIcon: Icon(Icons.timer),
      label: 'Clock',
    ),
    NavigationDestination(
      icon: Icon(Icons.calendar_month_outlined),
      selectedIcon: Icon(Icons.calendar_month),
      label: 'Schedule',
    ),
    NavigationDestination(
      icon: Icon(Icons.table_restaurant_outlined),
      selectedIcon: Icon(Icons.table_restaurant),
      label: 'Floor',
    ),
    NavigationDestination(
      icon: Icon(Icons.chat_bubble_outline),
      selectedIcon: Icon(Icons.chat_bubble),
      label: 'Chat',
    ),
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Home (always the first tab) carries the unread count, so new notifications are
    // visible from every tab, not only on the Home screen's bell.
    final unread = ref.watch(unreadNotificationsCountProvider);
    final shown = [
      for (var i = 0; i < destinations.length; i++)
        i == 0 && unread > 0
            ? NavigationDestination(
                icon: Badge(
                  label: Text(unread > 99 ? '99+' : '$unread'),
                  child: destinations[i].icon,
                ),
                selectedIcon: Badge(
                  label: Text(unread > 99 ? '99+' : '$unread'),
                  child: destinations[i].selectedIcon ?? destinations[i].icon,
                ),
                label: destinations[i].label,
                tooltip: '${destinations[i].label}, $unread unread',
              )
            : destinations[i],
    ];
    return Scaffold(
      body: navigationShell,
      // Floating frosted spatial-glass dock over the tinted Enish backdrop.
      // The outer SafeArea handles the home-indicator inset, so the bar itself drops its own.
      bottomNavigationBar: SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(AppRadii.pill),
          child: BackdropFilter(
            filter: ImageFilter.blur(sigmaX: 18, sigmaY: 18),
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(AppRadii.pill),
                border: Border.all(
                  color: Colors.white.withValues(alpha: 0.16),
                ),
              ),
              child: MediaQuery.removePadding(
                context: context,
                removeBottom: true,
                child: NavigationBar(
                  selectedIndex: navigationShell.currentIndex,
                  destinations: shown,
                  onDestinationSelected: (index) {
                    HapticFeedback.selectionClick();
                    // Re-tapping the current tab pops it back to its first screen.
                    navigationShell.goBranch(
                      index,
                      initialLocation: index == navigationShell.currentIndex,
                    );
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
