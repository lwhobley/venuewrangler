import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/app_error.dart';
import '../../../core/errors/server_denials.dart';
import '../../../core/network/fetch_all_pages.dart';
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

  Future<List<ToastEmployee>> fetchEmployees(String connectionId);

  /// Clock-ins that started in the last [days] days, newest first.
  Future<List<ToastTimeEntry>> fetchRecentTimeEntries(
    String connectionId, {
    int days = 14,
  });

  /// Pulls employees and the last 30 days of hours from Toast.
  Future<void> syncNow(String venueId);

  /// Sales, tips and wages per employee and per day for [from]..[to] (inclusive). Venue managers
  /// only: anyone else gets a [PermissionDeniedError].
  Future<ToastSalesReport> fetchSalesReport({
    required String venueId,
    required DateTime from,
    required DateTime to,
  });

  /// Links [employeeGuid] to [staffId], or unlinks it when [staffId] is null.
  Future<void> link({
    required String venueId,
    required String employeeGuid,
    required String? staffId,
  });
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
          'restaurant_guid, last_verified_at, last_error, last_sync_at, last_sync_status, last_successful_sync_at',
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

  @override
  Future<List<ToastEmployee>> fetchEmployees(String connectionId) async {
    final rows = await fetchAllPages<Map<String, dynamic>>(
      (from, to) async => _client
          .from('toast_employees')
          .select(
            'employee_guid, first_name, last_name, chosen_name, email, deleted, '
            'mapping:toast_employee_mappings(staff_id, auto_linked)',
          )
          .eq('connection_id', connectionId)
          .order('employee_guid', ascending: true)
          .range(from, to),
    );
    final employees = [
      for (final row in rows)
        ToastEmployee.fromJson(
          row,
          mapping: row['mapping'] as Map<String, dynamic>?,
        ),
    ];
    employees.sort(
      (a, b) =>
          a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase()),
    );
    return employees;
  }

  @override
  Future<List<ToastTimeEntry>> fetchRecentTimeEntries(
    String connectionId, {
    int days = 14,
  }) async {
    final since =
        DateTime.now().toUtc().subtract(Duration(days: days)).toIso8601String();
    final rows = await fetchAllPages<Map<String, dynamic>>(
      (from, to) async => _client
          .from('toast_time_entries')
          .select(
            'time_entry_guid, employee_guid, business_date, clock_in_at, clock_out_at, '
            'regular_hours, overtime_hours, break_minutes',
          )
          .eq('connection_id', connectionId)
          .gte('clock_in_at', since)
          .order('clock_in_at', ascending: false)
          .order('time_entry_guid', ascending: true)
          .range(from, to),
    );
    return rows.map(ToastTimeEntry.fromJson).toList(growable: false);
  }

  @override
  Future<ToastSalesReport> fetchSalesReport({
    required String venueId,
    required DateTime from,
    required DateTime to,
  }) async {
    final params = {
      'p_venue_id': venueId,
      'p_from': _isoDate(from),
      'p_to': _isoDate(to),
    };
    try {
      final results = await Future.wait([
        _client.rpc('toast_sales_summary', params: params),
        _client.rpc('toast_sales_daily', params: params),
      ]);
      List<Map<String, dynamic>> rows(Object? data) =>
          (data as List).cast<Map<String, dynamic>>();
      return ToastSalesReport(
        rows: rows(results[0]).map(ToastSalesRow.fromJson).toList(),
        daily: rows(results[1]).map(ToastDailySales.fromJson).toList(),
      );
    } on PostgrestException catch (error) {
      // 42501: the server refused a caller who is not a venue manager.
      if (error.code == '42501') {
        throw const PermissionDeniedError(
          'Only a venue manager can see sales, tips and wages.',
        );
      }
      rethrow;
    }
  }

  static String _isoDate(DateTime date) =>
      '${date.year.toString().padLeft(4, '0')}-'
      '${date.month.toString().padLeft(2, '0')}-'
      '${date.day.toString().padLeft(2, '0')}';

  @override
  Future<void> syncNow(String venueId) =>
      _invoke('sync', {'venue_id': venueId});

  @override
  Future<void> link({
    required String venueId,
    required String employeeGuid,
    required String? staffId,
  }) =>
      _invoke('link', {
        'venue_id': venueId,
        'employee_guid': employeeGuid,
        'staff_id': staffId,
      });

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
    'toast_sync_invalid_credentials' ||
    'toast_sync_forbidden' =>
      const UnknownError(
        'Toast rejected the stored credentials. Reconnect Toast with new credentials.',
      ),
    'toast_sync_empty_snapshot' => const UnknownError(
        'Toast returned no shifts. Previous data was kept.',
      ),
    'toast_sync_incomplete_snapshot' => const UnknownError(
        'Toast returned incomplete data. Previous data was kept.',
      ),
    'toast_sync_upstream_error' ||
    'toast_sync_bad_response' =>
      const NetworkError('Could not read from Toast. Try again shortly.'),
    'sync_in_progress' =>
      const UnknownError('A sync is already running. Try again shortly.'),
    'not_connected' => const NotFoundError('Toast is not connected.'),
    'unknown_toast_employee' => const NotFoundError(
        'That Toast employee was not found. Pull to refresh and try again.',
      ),
    'not_a_venue_member' =>
      const UnknownError('That person is not a member of this venue.'),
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
