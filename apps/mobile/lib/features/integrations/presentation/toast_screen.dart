import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/auth/mfa_step_up.dart';
import '../../../core/errors/app_error.dart';
import '../../../core/privacy/screen_security.dart';
import '../../venues/application/venues_providers.dart';
import '../../workforce/application/workforce_providers.dart';
import '../../workforce/domain/workforce_models.dart';
import '../application/toast_providers.dart';
import '../domain/toast_models.dart';
import 'toast_sync_status.dart';

/// Toast API connection: credentials in, verified against Toast, stored encrypted. Syncing reads
/// hours, wages, tips and sales for people already in the app; nothing is written to Toast.
/// Routed at `/integrations/toast`.
class ToastScreen extends ConsumerWidget {
  const ToastScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final venue = ref.watch(activeVenueProvider);
    if (venue == null) {
      return const Scaffold(body: Center(child: Text('No venue selected.')));
    }
    final connectionAsync = ref.watch(toastConnectionProvider(venue.id));

    return SecureScreen(
      child: connectionAsync.when(
        loading: () => Scaffold(
          appBar: AppBar(title: const Text('Toast')),
          body: const Center(child: CircularProgressIndicator()),
        ),
        error: (_, __) => Scaffold(
          appBar: AppBar(title: const Text('Toast')),
          body: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('Could not load the Toast connection.'),
                TextButton(
                  onPressed: () =>
                      ref.invalidate(toastConnectionProvider(venue.id)),
                  child: const Text('Retry'),
                ),
              ],
            ),
          ),
        ),
        data: (connection) => connection == null
            ? Scaffold(
                appBar: AppBar(title: const Text('Connect Toast')),
                body: ToastConnectForm(venueId: venue.id),
              )
            : _ConnectedView(venueId: venue.id, connection: connection),
      ),
    );
  }
}

void _showError(BuildContext context, Object error) {
  if (!context.mounted) return;
  final message = error is AppError
      ? error.message
      : 'Something went wrong. Try again when online.';
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
}

/// The only user access type the `toast` function accepts today.
const kToastMachineClient = 'TOAST_MACHINE_CLIENT';

class ToastConnectForm extends ConsumerStatefulWidget {
  const ToastConnectForm({super.key, required this.venueId, this.connection});

  final String venueId;

  /// The venue's existing connection when the form replaces its credentials; null when
  /// connecting for the first time. The restaurant GUID is then fixed to the connected one:
  /// the server keeps employee links, blocks and synced data only while it is unchanged.
  final ToastConnection? connection;

  @override
  ConsumerState<ToastConnectForm> createState() => _ToastConnectFormState();
}

class _ToastConnectFormState extends ConsumerState<ToastConnectForm> {
  late final _hostname = TextEditingController(
    text: widget.connection?.apiHostname ?? 'ws-api.toasttab.com',
  );
  final _clientId = TextEditingController();
  final _clientSecret = TextEditingController();
  final _guid = TextEditingController();
  bool _submitting = false;
  bool _obscure = true;

  @override
  void dispose() {
    _hostname.dispose();
    _clientId.dispose();
    _clientSecret.dispose();
    _guid.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final hostname = _hostname.text.trim();
    final clientId = _clientId.text.trim();
    final clientSecret = _clientSecret.text.trim();
    final connection = widget.connection;
    final guid = connection?.restaurantGuid ?? _guid.text.trim();
    if (hostname.isEmpty ||
        clientId.isEmpty ||
        clientSecret.isEmpty ||
        guid.isEmpty) {
      _showError(
        context,
        const UnknownError('Fill in every field to connect Toast.'),
      );
      return;
    }
    setState(() => _submitting = true);
    final container = ProviderScope.containerOf(context, listen: false);
    try {
      // Connecting needs an authenticator-verified session (403 mfa_required).
      await runWithMfaStepUp(
        context,
        ref,
        () => container.read(toastRepositoryProvider).connect(
              venueId: widget.venueId,
              apiHostname: hostname,
              clientId: clientId,
              clientSecret: clientSecret,
              userAccessType: kToastMachineClient,
              restaurantGuid: guid,
            ),
      );
      if (!mounted) return;
      _clientSecret.clear();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            connection == null
                ? 'Toast connected.'
                : 'Toast credentials updated.',
          ),
        ),
      );
      container.invalidate(toastConnectionProvider(widget.venueId));
      if (connection != null) Navigator.of(context).pop(true);
    } catch (error) {
      if (mounted) _showError(context, error);
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final connection = widget.connection;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          connection == null
              ? 'Connect this venue to the Toast API with your API credentials.'
              : 'Enter new Toast API credentials for this venue. Employee links, blocks and '
                  'synced data are kept.',
          style: theme.textTheme.bodyLarge,
        ),
        const SizedBox(height: 8),
        Text(
          'The app checks the login with Toast. Syncing then stores hours, wages, tips and '
          'sales for people already in the app.',
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 24),
        TextField(
          controller: _hostname,
          enabled: !_submitting,
          autocorrect: false,
          enableSuggestions: false,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(
            labelText: 'API hostname',
            helperText: 'Must end in toasttab.com',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _clientId,
          enabled: !_submitting,
          autocorrect: false,
          enableSuggestions: false,
          decoration: const InputDecoration(
            labelText: 'Client ID',
            border: OutlineInputBorder(),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _clientSecret,
          enabled: !_submitting,
          obscureText: _obscure,
          autocorrect: false,
          enableSuggestions: false,
          decoration: InputDecoration(
            labelText: 'Client Secret',
            border: const OutlineInputBorder(),
            suffixIcon: IconButton(
              tooltip: _obscure ? 'Show secret' : 'Hide secret',
              icon: Icon(_obscure ? Icons.visibility : Icons.visibility_off),
              onPressed: () => setState(() => _obscure = !_obscure),
            ),
          ),
        ),
        const SizedBox(height: 12),
        InputDecorator(
          decoration: const InputDecoration(
            labelText: 'User access type',
            border: OutlineInputBorder(),
          ),
          child: const Text(kToastMachineClient),
        ),
        const SizedBox(height: 12),
        if (connection == null)
          TextField(
            controller: _guid,
            enabled: !_submitting,
            autocorrect: false,
            enableSuggestions: false,
            decoration: const InputDecoration(
              labelText: 'Restaurant GUID',
              border: OutlineInputBorder(),
            ),
            onSubmitted: (_) => _submit(),
          )
        else
          InputDecorator(
            decoration: const InputDecoration(
              labelText: 'Restaurant GUID',
              helperText:
                  'To use a different restaurant, disconnect Toast and connect again.',
              border: OutlineInputBorder(),
            ),
            child: Text(connection.restaurantGuid),
          ),
        const SizedBox(height: 8),
        Text(
          'The secret is encrypted and never shown again in the app.',
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: 24),
        FilledButton(
          onPressed: _submitting ? null : _submit,
          child: _submitting
              ? const SizedBox(
                  height: 20,
                  width: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(connection == null ? 'Connect' : 'Update credentials'),
        ),
      ],
    );
  }
}

class _ConnectedView extends ConsumerStatefulWidget {
  const _ConnectedView({required this.venueId, required this.connection});

  final String venueId;
  final ToastConnection connection;

  @override
  ConsumerState<_ConnectedView> createState() => _ConnectedViewState();
}

class _ConnectedViewState extends ConsumerState<_ConnectedView> {
  bool _syncing = false;

  String get _connectionId => widget.connection.id;

  Future<void> _refresh() async {
    ref
      ..invalidate(toastEmployeesProvider(_connectionId))
      ..invalidate(toastRecentTimeEntriesProvider(_connectionId))
      ..invalidate(toastConnectionProvider(widget.venueId));
    await ref.read(toastConnectionProvider(widget.venueId).future);
  }

  Future<void> _sync() async {
    setState(() => _syncing = true);
    final container = ProviderScope.containerOf(context, listen: false);
    try {
      await container.read(toastRepositoryProvider).syncNow(widget.venueId);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Toast hours are up to date.')),
      );
      await _refresh();
    } catch (error) {
      if (mounted) {
        _showError(context, error);
        // A failed sync records its reason on the connection.
        container.invalidate(toastConnectionProvider(widget.venueId));
      }
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _updateCredentials() async {
    final updated = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (context) => SecureScreen(
          child: Scaffold(
            appBar: AppBar(title: const Text('Update Toast credentials')),
            body: ToastConnectForm(
              venueId: widget.venueId,
              connection: widget.connection,
            ),
          ),
        ),
      ),
    );
    if (updated != true || !mounted) return;
    try {
      await _refresh();
    } catch (error) {
      if (mounted) _showError(context, error);
    }
  }

  Future<void> _disconnect() async {
    final container = ProviderScope.containerOf(context, listen: false);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Disconnect Toast?'),
        content: const Text(
          'This removes the stored Toast credentials, employee links and all synced Toast '
          'hours from this venue. To fully revoke access, also rotate or delete the API '
          'credentials in Toast Web.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Disconnect'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      await runWithMfaStepUp(
        context,
        ref,
        () => container.read(toastRepositoryProvider).disconnect(
              widget.venueId,
            ),
      );
      container.invalidate(toastConnectionProvider(widget.venueId));
    } catch (error) {
      if (mounted) _showError(context, error);
    }
  }

  @override
  Widget build(BuildContext context) {
    final connection = widget.connection;
    return DefaultTabController(
      length: 3,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Toast'),
          actions: [
            // Sales, tips and wages: managers only (the page and the server both enforce it).
            if (ref.watch(canManageActiveVenueProvider).valueOrNull ?? false)
              IconButton(
                tooltip: 'Sales & tips',
                onPressed: () => context.push('/integrations/toast/sales'),
                icon: const Icon(Icons.attach_money),
              ),
            IconButton(
              tooltip: 'Sync now',
              onPressed: _syncing ? null : _sync,
              icon: _syncing
                  ? const SizedBox(
                      height: 20,
                      width: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.sync),
            ),
            PopupMenuButton<String>(
              onSelected: (value) {
                if (value == 'update') _updateCredentials();
                if (value == 'disconnect') _disconnect();
              },
              itemBuilder: (context) => const [
                PopupMenuItem(
                  value: 'update',
                  child: Text('Update credentials'),
                ),
                PopupMenuItem(value: 'disconnect', child: Text('Disconnect')),
              ],
            ),
          ],
          bottom: const TabBar(
            tabs: [
              Tab(text: 'Hours'),
              Tab(text: 'Employees'),
              Tab(text: 'Connection'),
            ],
          ),
        ),
        body: Column(
          children: [
            ListTile(
              dense: true,
              leading: Icon(
                connection.needsAttention(DateTime.now())
                    ? Icons.error_outline
                    : Icons.check_circle_outline,
              ),
              title: Text(
                connection.hasCredentialError
                    ? 'Needs attention'
                    : connection.lastSyncStatus == 'partial'
                        ? 'Refresh incomplete'
                        : connection.isBehind(DateTime.now())
                            ? 'Sync is behind'
                            : 'Connected',
              ),
              subtitle: Text(toastSyncStatus(context, connection)),
              trailing: connection.hasCredentialError
                  ? TextButton(
                      onPressed: _updateCredentials,
                      child: const Text('Update credentials'),
                    )
                  : null,
            ),
            Expanded(
              child: TabBarView(
                children: [
                  _HoursTab(
                    venueId: widget.venueId,
                    connectionId: _connectionId,
                    onRefresh: _refresh,
                  ),
                  _EmployeesTab(
                    venueId: widget.venueId,
                    connectionId: _connectionId,
                    onRefresh: _refresh,
                  ),
                  _ConnectionDetails(connection: connection),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ConnectionDetails extends StatelessWidget {
  const _ConnectionDetails({required this.connection});

  final ToastConnection connection;

  @override
  Widget build(BuildContext context) {
    return ListView(
      children: [
        ListTile(
          title: const Text('API hostname'),
          subtitle: Text(connection.apiHostname),
        ),
        ListTile(
          title: const Text('Client ID'),
          subtitle: Text(connection.maskedClientId),
        ),
        ListTile(
          title: const Text('User access type'),
          subtitle: Text(connection.userAccessType),
        ),
        ListTile(
          title: const Text('Restaurant GUID'),
          subtitle: Text(connection.restaurantGuid),
        ),
      ],
    );
  }
}

String _formatHours(double hours) => '${hours.toStringAsFixed(2)} h';

class _HoursTab extends ConsumerWidget {
  const _HoursTab({
    required this.venueId,
    required this.connectionId,
    required this.onRefresh,
  });

  final String venueId;
  final String connectionId;
  final Future<void> Function() onRefresh;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final entriesAsync =
        ref.watch(toastRecentTimeEntriesProvider(connectionId));
    final employees =
        ref.watch(toastEmployeesProvider(connectionId)).valueOrNull ??
            const <ToastEmployee>[];
    final roster = ref.watch(rosterForVenueProvider(venueId)).valueOrNull ??
        const <RosterMember>[];
    final rosterById = {for (final m in roster) m.userId: m};
    final employeesByGuid = {for (final e in employees) e.guid: e};

    return entriesAsync.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (_, __) => Center(
        child: TextButton(
          onPressed: onRefresh,
          child: const Text('Could not load hours. Retry'),
        ),
      ),
      data: (entries) {
        if (entries.isEmpty) {
          return RefreshIndicator(
            onRefresh: onRefresh,
            child: ListView(
              children: const [
                Padding(
                  padding: EdgeInsets.all(24),
                  child: Text(
                    'No Toast hours in the last 14 days yet. Tap the sync button to pull them.',
                  ),
                ),
              ],
            ),
          );
        }
        final totals = toastHoursByEmployee(entries);
        final guids = totals.keys.toList()
          ..sort((a, b) {
            final nameA = employeesByGuid[a]?.displayName ?? a;
            final nameB = employeesByGuid[b]?.displayName ?? b;
            return nameA.toLowerCase().compareTo(nameB.toLowerCase());
          });
        final totalHours = totals.values
            .fold<double>(0, (sum, t) => sum + t.regular + t.overtime);
        return RefreshIndicator(
          onRefresh: onRefresh,
          child: ListView(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                child: Text(
                  'Last 14 days: ${_formatHours(totalHours)} across ${guids.length} people.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              for (final guid in guids)
                () {
                  final employee = employeesByGuid[guid];
                  final total = totals[guid]!;
                  final linkedId = employee?.linkedStaffId;
                  final linked = linkedId == null ? null : rosterById[linkedId];
                  return ListTile(
                    title: Text(employee?.displayName ?? 'Unknown employee'),
                    subtitle: Text(
                      linked == null
                          ? 'Not linked to a team member'
                          : 'Team member: ${linked.displayName ?? 'Unnamed'}',
                    ),
                    trailing: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(_formatHours(total.regular + total.overtime)),
                        if (total.overtime > 0)
                          Text(
                            'OT ${_formatHours(total.overtime)}',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                      ],
                    ),
                  );
                }(),
            ],
          ),
        );
      },
    );
  }
}

class _EmployeesTab extends ConsumerWidget {
  const _EmployeesTab({
    required this.venueId,
    required this.connectionId,
    required this.onRefresh,
  });

  final String venueId;
  final String connectionId;
  final Future<void> Function() onRefresh;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final employeesAsync = ref.watch(toastEmployeesProvider(connectionId));
    final rosterAsync = ref.watch(rosterForVenueProvider(venueId));

    return employeesAsync.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (_, __) => Center(
        child: TextButton(
          onPressed: onRefresh,
          child: const Text('Could not load employees. Retry'),
        ),
      ),
      data: (all) {
        // Employees Toast has deleted are hidden unless they are still linked.
        final employees =
            all.where((e) => !e.deleted || e.linkedStaffId != null).toList();
        if (employees.isEmpty) {
          return RefreshIndicator(
            onRefresh: onRefresh,
            child: ListView(
              children: const [
                Padding(
                  padding: EdgeInsets.all(24),
                  child: Text(
                    'Nobody synced yet. Tap the sync button. Only people already in the app '
                    'who worked in the last 30 days are included.',
                  ),
                ),
              ],
            ),
          );
        }
        final roster = rosterAsync.valueOrNull ?? const <RosterMember>[];
        final rosterById = {for (final m in roster) m.userId: m};
        return RefreshIndicator(
          onRefresh: onRefresh,
          child: ListView.builder(
            itemCount: employees.length + 1,
            itemBuilder: (context, index) {
              if (index == 0) {
                return Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                  child: Text(
                    '${employees.length} people synced. Only people already in the app who '
                    'worked in the last 30 days are included; everyone else is left out.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                );
              }
              final employee = employees[index - 1];
              final linked = employee.linkedStaffId == null
                  ? null
                  : rosterById[employee.linkedStaffId];
              return ListTile(
                title: Text(employee.displayName),
                subtitle: employee.email == null && !employee.deleted
                    ? null
                    : Text(
                        [
                          if (employee.email != null) employee.email!,
                          if (employee.deleted) 'Removed in Toast',
                        ].join(' · '),
                      ),
                trailing: employee.linkedStaffId == null
                    ? const Text('Not linked')
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(
                              linked?.displayName ?? 'Linked',
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          const SizedBox(width: 4),
                          const Icon(Icons.link, size: 18),
                        ],
                      ),
                onTap: () => _pickMember(context, ref, employee, roster, all),
              );
            },
          ),
        );
      },
    );
  }

  Future<void> _pickMember(
    BuildContext context,
    WidgetRef ref,
    ToastEmployee employee,
    List<RosterMember> roster,
    List<ToastEmployee> all,
  ) async {
    // Each team member has at most one Toast employee: linking them here ends the other link.
    final others = {
      for (final e in all)
        if (e.linkedStaffId != null && e.guid != employee.guid)
          e.linkedStaffId!: e,
    };
    final container = ProviderScope.containerOf(context, listen: false);
    // `''` stands for "unlink"; null means the sheet was dismissed.
    final choice = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (context) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.7,
          ),
          child: ListView(
            shrinkWrap: true,
            children: [
              ListTile(
                title: Text(
                  'Link ${employee.displayName} to',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              if (employee.linkedStaffId != null)
                ListTile(
                  leading: const Icon(Icons.link_off),
                  title: const Text('Remove and block from syncing'),
                  subtitle: const Text(
                    'Deletes their synced hours, wages, sales and tips. They will not sync again.',
                  ),
                  onTap: () => Navigator.of(context).pop(''),
                ),
              if (roster.isEmpty)
                const ListTile(title: Text('No team members found.')),
              for (final member in roster)
                ListTile(
                  leading: Icon(
                    member.userId == employee.linkedStaffId
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked,
                  ),
                  title: Text(member.displayName ?? 'Unnamed member'),
                  subtitle: Text(
                    [
                      member.role.replaceAll('_', ' '),
                      if (others[member.userId] case final other?)
                        'linked to ${other.displayName} in Toast',
                    ].join(' · '),
                  ),
                  onTap: () => Navigator.of(context).pop(member.userId),
                ),
            ],
          ),
        ),
      ),
    );
    if (choice == null || choice == employee.linkedStaffId) return;
    if (choice.isEmpty) {
      if (!context.mounted) return;
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('Remove and block ${employee.displayName}?'),
          content: Text(
            'This deletes the synced Toast hours, wages, sales and tips for '
            '${employee.displayName} from this venue and blocks them from syncing again. '
            'It can only be undone by disconnecting Toast, which removes everything synced '
            'for this venue.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Remove and block'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    } else if (others[choice] case final other?) {
      if (!context.mounted) return;
      final name =
          roster.where((m) => m.userId == choice).firstOrNull?.displayName ??
              'This team member';
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('Move $name to ${employee.displayName}?'),
          content: Text(
            '$name is linked to ${other.displayName} in Toast. Moving the link leaves '
            '${other.displayName} unlinked, and the next sync deletes their synced hours, '
            'wages, sales and tips from this venue.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Move link'),
            ),
          ],
        ),
      );
      if (confirmed != true) return;
    }
    try {
      await container.read(toastRepositoryProvider).link(
            venueId: venueId,
            employeeGuid: employee.guid,
            staffId: choice.isEmpty ? null : choice,
          );
      container.invalidate(toastEmployeesProvider(connectionId));
      container.invalidate(toastRecentTimeEntriesProvider(connectionId));
    } catch (error) {
      if (context.mounted) _showError(context, error);
    }
  }
}
