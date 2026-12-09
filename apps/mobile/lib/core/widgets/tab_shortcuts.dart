import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../features/venues/application/venues_providers.dart';

/// A screen that lives in the same bottom-nav tab as the screen showing the shortcut.
class TabShortcut {
  const TabShortcut(this.icon, this.label, this.route);

  final IconData icon;
  final String label;
  final String route;
}

/// Must stay in the same router branch as the tab they're shown on (see app/router.dart).
const scheduleTabShortcuts = [
  TabShortcut(Icons.timer_outlined, 'Time clock', '/time-clock'),
  TabShortcut(Icons.event_available_outlined, 'Availability', '/availability'),
  TabShortcut(Icons.assignment_outlined, 'Staff requests', '/staff-requests'),
  TabShortcut(Icons.groups_outlined, 'Staff', '/workforce'),
  TabShortcut(Icons.lightbulb_outline, 'Shift insights', '/shift-insights'),
];

const floorTabShortcuts = [
  TabShortcut(Icons.event_seat_outlined, 'Reservations', '/reservations'),
];

const taskShortcuts = [
  TabShortcut(Icons.fact_check_outlined, 'Checklists', '/checklists'),
  TabShortcut(Icons.report_outlined, 'Incidents', '/incidents'),
];

/// A scrollable row of chips under a tab's app bar, linking to the other screens that live in
/// that tab. Each one is pushed onto the tab's own stack, so Back returns here and the tab bar
/// keeps the right tab highlighted.
///
/// Returns null for the employee app, whose tabs don't have these screens.
PreferredSizeWidget? tabShortcutsFor(WidgetRef ref, List<TabShortcut> items) {
  final role = ref.watch(myVenueRoleProvider).valueOrNull;
  if (usesEmployeeShell(role) || items.isEmpty) return null;
  return TabShortcuts(items: items);
}

class TabShortcuts extends StatelessWidget implements PreferredSizeWidget {
  const TabShortcuts({super.key, required this.items});

  final List<TabShortcut> items;

  @override
  Size get preferredSize => const Size.fromHeight(52);

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: preferredSize.height,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
        itemCount: items.length,
        separatorBuilder: (_, __) => const SizedBox(width: 8),
        itemBuilder: (context, i) {
          final item = items[i];
          return ActionChip(
            avatar: Icon(item.icon, size: 18),
            label: Text(item.label),
            onPressed: () => context.push(item.route),
          );
        },
      ),
    );
  }
}
