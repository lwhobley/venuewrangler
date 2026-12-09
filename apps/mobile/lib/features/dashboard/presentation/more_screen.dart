import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/auth/sign_out_service.dart';
import '../../../core/theme/app_radii.dart';
import '../../../core/theme/ops_colors.dart';
import '../../ai/domain/ai_access.dart';
import '../../venues/application/venues_providers.dart';

class _Item {
  const _Item(this.icon, this.label, this.route, {this.tab});

  final IconData icon;
  final String label;
  final String route;

  /// Set for screens that live under another tab. They only show up in search results, and
  /// opening one switches to that tab rather than pushing onto More.
  final String? tab;
}

/// Screens registered under the More tab's branch in app/router.dart. Opening one pushes it,
/// so Back returns to this menu.
const _sections = <(String, List<_Item>)>[
  (
    'Service',
    [
      _Item(Icons.view_kanban_outlined, 'Tasks', '/tasks/board'),
      _Item(Icons.fact_check_outlined, 'Checklists', '/checklists'),
      _Item(Icons.report_outlined, 'Incidents', '/incidents'),
      _Item(Icons.rate_review_outlined, 'Review mentions', '/review-mentions'),
    ],
  ),
  (
    'Business',
    [
      _Item(Icons.event_outlined, 'Events', '/events'),
      _Item(Icons.inventory_2_outlined, 'Inventory', '/inventory'),
      _Item(Icons.handshake_outlined, 'CRM', '/crm'),
      _Item(Icons.folder_outlined, 'Documents', '/documents'),
      _Item(Icons.point_of_sale_outlined, 'POS', '/pos'),
    ],
  ),
  (
    'Account',
    [
      _Item(
        Icons.auto_awesome_outlined,
        'Ask Wrangler',
        '/wrangler',
        tab: 'Home',
      ),
      _Item(Icons.credit_card_outlined, 'Billing', '/billing'),
      _Item(Icons.extension_outlined, 'Integrations', '/integrations'),
      _Item(Icons.settings_outlined, 'Settings', '/settings'),
    ],
  ),
];

/// Screens in other tabs, so search can still find them from here.
const _elsewhere = [
  _Item(
    Icons.event_seat_outlined,
    'Reservations',
    '/reservations',
    tab: 'Floor',
  ),
  _Item(Icons.timer_outlined, 'Time clock', '/time-clock', tab: 'Schedule'),
  _Item(
    Icons.event_available_outlined,
    'Availability',
    '/availability',
    tab: 'Schedule',
  ),
  _Item(
    Icons.assignment_outlined,
    'Staff requests',
    '/staff-requests',
    tab: 'Schedule',
  ),
  _Item(Icons.groups_outlined, 'Staff', '/workforce', tab: 'Schedule'),
  _Item(
    Icons.lightbulb_outline,
    'Shift insights',
    '/shift-insights',
    tab: 'Schedule',
  ),
  _Item(Icons.chat_bubble_outline, 'Team chat', '/chat', tab: 'Chat'),
  _Item(
    Icons.notifications_outlined,
    'Notifications',
    '/notifications',
    tab: 'Home',
  ),
];

/// Everything that isn't one of the four main tabs, grouped by what it's for.
class MoreScreen extends ConsumerStatefulWidget {
  const MoreScreen({super.key});

  @override
  ConsumerState<MoreScreen> createState() => _MoreScreenState();
}

class _MoreScreenState extends ConsumerState<MoreScreen> {
  final _search = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _open(_Item item) {
    if (item.tab == null) {
      context.push(item.route);
    } else {
      context.go(item.route);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final venue = ref.watch(activeVenueProvider);
    final role = ref.watch(myVenueRoleProvider).valueOrNull;
    final canSeeBilling =
        role == 'organization_owner' || role == 'organization_admin';
    final canAskWrangler = canUseWranglerAssistant(role);
    bool visible(_Item item) =>
        (item.route != '/billing' || canSeeBilling) &&
        (item.route != '/wrangler' || canAskWrangler);

    Widget tile(_Item item, {bool showTab = false}) => ListTile(
          leading: Icon(item.icon, color: theme.colorScheme.primary),
          title: Text(item.label),
          subtitle: showTab && item.tab != null ? Text('In ${item.tab}') : null,
          trailing: const Icon(Icons.chevron_right),
          onTap: () => _open(item),
        );

    final query = _query.trim().toLowerCase();
    final results = query.isEmpty
        ? const <_Item>[]
        : [
            for (final (_, items) in _sections) ...items,
            ..._elsewhere,
          ]
            .where(visible)
            .where((i) => i.label.toLowerCase().contains(query))
            .toList();

    return Scaffold(
      appBar: AppBar(title: const Text('More')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: TextField(
              controller: _search,
              onChanged: (value) => setState(() => _query = value),
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: 'Find a screen',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: _query.isEmpty
                    ? null
                    : IconButton(
                        tooltip: 'Clear search',
                        icon: const Icon(Icons.close),
                        onPressed: () => setState(() {
                          _search.clear();
                          _query = '';
                        }),
                      ),
              ),
            ),
          ),
          if (query.isNotEmpty) ...[
            const SizedBox(height: 16),
            if (results.isEmpty)
              Padding(
                padding: const EdgeInsets.all(16),
                child: Text(
                  'Nothing matches "${_query.trim()}".',
                  style: theme.textTheme.bodyMedium,
                ),
              )
            else
              _Group(
                children: [
                  for (final item in results) tile(item, showTab: true),
                ],
              ),
          ] else ...[
            for (final (title, items) in _sections) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 16, 4, 8),
                child: Text(
                  title.toUpperCase(),
                  style:
                      theme.textTheme.labelSmall?.copyWith(letterSpacing: 0.8),
                ),
              ),
              _Group(
                children: [
                  for (final item in items)
                    if (visible(item)) tile(item),
                ],
              ),
            ],
            const SizedBox(height: 24),
            _Group(
              children: [
                ListTile(
                  leading: const Icon(Icons.swap_horiz),
                  title: const Text('Switch venue'),
                  subtitle: venue == null ? null : Text(venue.name),
                  onTap: () =>
                      ref.read(activeVenueProvider.notifier).state = null,
                ),
                ListTile(
                  leading: Icon(Icons.logout, color: context.ops.danger.fg),
                  title: Text(
                    'Sign out',
                    style: TextStyle(color: context.ops.danger.fg),
                  ),
                  onTap: () async {
                    final container =
                        ProviderScope.containerOf(context, listen: false);
                    try {
                      await signOutAndClearScopedData(container);
                    } catch (_) {
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text(
                            'Could not sign out right now. Check your connection and try again.',
                          ),
                        ),
                      );
                    }
                  },
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _Group extends StatelessWidget {
  const _Group({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(AppRadii.card),
        border: Border.all(color: context.ops.panelBorder),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0)
              Divider(height: 1, indent: 56, color: context.ops.panelBorder),
            children[i],
          ],
        ],
      ),
    );
  }
}
