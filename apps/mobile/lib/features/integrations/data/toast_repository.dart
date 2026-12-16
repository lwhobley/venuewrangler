import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/app_error.dart';
import '../../../core/errors/server_denials.dart';
import '../domain/toast_models.dart';

/// Reads the venue's Toast connection directly (manager-tier RLS; the encrypted client secret is
/// never selectable) and calls the `toast` Edge Function for connect and disconnect.
abstract interface class ToastRepository {
  Future<ToastConnection?> fetchConnection(String venueId);

  Future<void> connect({
    required String venueId,
    required String apiHostname,
    required String clientId,
    required String clientSecret,
    required String userAccessType,
    required String restaurantGuid,
  });

  Future<void> disconnect(String venueId);
}

class SupabaseToastRepository implements ToastRepository {
  const SupabaseToastRepository(this._client);

  final SupabaseClient _client;

  @override
  Future<ToastConnection?> fetchConnection(String venueId) async {
    final row = await _client
        .from('toast_connections')
        .select(
          'id, venue_id, status, api_hostname, client_id, user_access_type, '
          'restaurant_guid, last_verified_at, last_error',
        )
        .eq('venue_id', venueId)
        .maybeSingle();
    return row == null ? null : ToastConnection.fromJson(row);
  }

  @override
  Future<void> connect({
    required String venueId,
    required String apiHostname,
    required String clientId,
    required String clientSecret,
    required String userAccessType,
    required String restaurantGuid,
  }) =>
      _invoke('connect', {
        'venue_id': venueId,
        'api_hostname': apiHostname,
        'client_id': clientId,
        'client_secret': clientSecret,
        'user_access_type': userAccessType,
        'restaurant_guid': restaurantGuid,
      });

  @override
  Future<void> disconnect(String venueId) =>
      _invoke('disconnect', {'venue_id': venueId});

  Future<void> _invoke(String route, Map<String, dynamic> body) async {
    try {
      await _client.functions.invoke('toast/$route', body: body);
    } on FunctionException catch (error) {
      throw mapToastFunctionError(error.status, error.details);
    }
  }
}

/// Maps a `toast` Edge Function error body to a user-facing [AppError].
AppError mapToastFunctionError(int status, Object? details) {
  final code = details is Map ? details['error'] as String? : null;
  return switch (code) {
    'toast_invalid_credentials' => const UnknownError(
        'Toast did not accept that Client ID and Secret. Check them and the user access type.',
      ),
    'toast_restaurant_not_found' => const UnknownError(
        'Toast does not know that restaurant GUID for these credentials.',
      ),
    'toast_unavailable' =>
      const NetworkError('Could not reach Toast. Try again shortly.'),
    'invalid_api_hostname' => const UnknownError(
        'Enter the Toast API hostname, for example ws-api.toasttab.com.',
      ),
    'invalid_user_access_type' =>
      const UnknownError('Choose a supported user access type.'),
    'invalid_restaurant_guid' => const UnknownError(
        'The restaurant GUID should look like a1b2c3d4-0000-4000-8000-000000000001.',
      ),
    'invalid_credentials_format' =>
      const UnknownError('Enter both the Client ID and the Client Secret.'),
    'not_a_venue_manager' => const PermissionDeniedError(
        'Only a venue manager or organization admin can manage integrations.',
      ),
    // 403: connecting or disconnecting Toast needs an authenticator-verified session.
    mfaRequiredCode => const MfaRequiredError(),
    mfaCheckUnavailableCode => const NetworkError(mfaCheckUnavailableMessage),
    'rate_limited' => const UnknownError(
        'Too many attempts. Wait a few minutes and try again.',
      ),
    'invalid_or_expired_session' =>
      const AuthError('Your session has expired. Please sign in again.'),
    _ => status >= 500
        ? const UnknownError('Toast is temporarily unavailable.')
        : const UnknownError('Something went wrong. Please try again.'),
  };
}
