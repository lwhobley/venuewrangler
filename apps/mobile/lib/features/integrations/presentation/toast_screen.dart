import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/auth/mfa_step_up.dart';
import '../../../core/errors/app_error.dart';
import '../../../core/privacy/screen_security.dart';
import '../../venues/application/venues_providers.dart';
import '../application/toast_providers.dart';
import '../domain/toast_models.dart';

/// Toast API connection: credentials in, verified against Toast, stored encrypted. Nothing is
/// read from or written to Toast yet. Routed at `/integrations/toast`.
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
  const ToastConnectForm({super.key, required this.venueId});

  final String venueId;

  @override
  ConsumerState<ToastConnectForm> createState() => _ToastConnectFormState();
}

class _ToastConnectFormState extends ConsumerState<ToastConnectForm> {
  final _hostname = TextEditingController(text: 'ws-api.toasttab.com');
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
    final guid = _guid.text.trim();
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
        const SnackBar(content: Text('Toast connected.')),
      );
      container.invalidate(toastConnectionProvider(widget.venueId));
    } catch (error) {
      if (mounted) _showError(context, error);
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          'Connect this venue to the Toast API with your API credentials.',
          style: theme.textTheme.bodyLarge,
        ),
        const SizedBox(height: 8),
        Text(
          'The app checks the login with Toast. It does not read or change any Toast data yet.',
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
              : const Text('Connect'),
        ),
      ],
    );
  }
}

class _ConnectedView extends ConsumerWidget {
  const _ConnectedView({required this.venueId, required this.connection});

  final String venueId;
  final ToastConnection connection;

  Future<void> _disconnect(BuildContext context, WidgetRef ref) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Disconnect Toast?'),
        content: const Text(
          'This removes the stored Toast credentials from this venue. To fully revoke '
          'access, also rotate or delete the API credentials in Toast Web.',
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
    if (confirmed != true) return;
    try {
      if (!context.mounted) return;
      await runWithMfaStepUp(
        context,
        ref,
        () => container.read(toastRepositoryProvider).disconnect(venueId),
      );
      container.invalidate(toastConnectionProvider(venueId));
    } catch (error) {
      if (context.mounted) _showError(context, error);
    }
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final verified = connection.lastVerifiedAt;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Toast'),
        actions: [
          PopupMenuButton<String>(
            onSelected: (value) {
              if (value == 'disconnect') _disconnect(context, ref);
            },
            itemBuilder: (context) => const [
              PopupMenuItem(value: 'disconnect', child: Text('Disconnect')),
            ],
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          ListTile(
            leading: Icon(
              connection.hasCredentialError
                  ? Icons.error_outline
                  : Icons.check_circle_outline,
            ),
            title: Text(
              connection.hasCredentialError ? 'Needs attention' : 'Connected',
            ),
            subtitle: Text(
              connection.lastError ??
                  (verified == null
                      ? 'Credentials saved.'
                      : 'Verified ${verified.toLocal()}'),
            ),
          ),
          const Divider(),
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
      ),
    );
  }
}
