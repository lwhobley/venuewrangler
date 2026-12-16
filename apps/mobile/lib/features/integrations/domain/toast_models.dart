/// Toast connection model. The client only ever sees the non-secret columns of
/// `toast_connections`; the encrypted client secret is excluded by a column-level grant
/// (supabase/migrations/20261219100000_toast_connections.sql).
class ToastConnection {
  const ToastConnection({
    required this.id,
    required this.venueId,
    required this.status,
    required this.apiHostname,
    required this.clientId,
    required this.userAccessType,
    required this.restaurantGuid,
    this.lastVerifiedAt,
    this.lastError,
  });

  final String id;
  final String venueId;

  /// `connected` or `error` (Toast rejected the stored credentials).
  final String status;
  final String apiHostname;
  final String clientId;
  final String userAccessType;
  final String restaurantGuid;
  final DateTime? lastVerifiedAt;
  final String? lastError;

  bool get hasCredentialError => status == 'error';

  /// Client IDs are not secret, but there is no reason to show the whole value either.
  String get maskedClientId => clientId.length <= 4
      ? clientId
      : '••••${clientId.substring(clientId.length - 4)}';

  factory ToastConnection.fromJson(Map<String, dynamic> json) =>
      ToastConnection(
        id: json['id'] as String,
        venueId: json['venue_id'] as String,
        status: json['status'] as String,
        apiHostname: json['api_hostname'] as String,
        clientId: json['client_id'] as String,
        userAccessType: json['user_access_type'] as String,
        restaurantGuid: json['restaurant_guid'] as String,
        lastVerifiedAt: json['last_verified_at'] == null
            ? null
            : DateTime.tryParse(json['last_verified_at'] as String),
        lastError: json['last_error'] as String?,
      );
}
