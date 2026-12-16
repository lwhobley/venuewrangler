import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/errors/app_error.dart';
import 'package:venuewrangler_mobile/features/integrations/data/toast_repository.dart';
import 'package:venuewrangler_mobile/features/integrations/domain/toast_models.dart';

void main() {
  test('maps Toast function errors to user-facing messages', () {
    expect(
      mapToastFunctionError(400, {'error': 'toast_invalid_credentials'}),
      isA<UnknownError>(),
    );
    expect(
      mapToastFunctionError(400, {'error': 'invalid_api_hostname'}).message,
      contains('toasttab.com'),
    );
    expect(
      mapToastFunctionError(403, {'error': 'not_a_venue_manager'}),
      isA<PermissionDeniedError>(),
    );
    expect(
      mapToastFunctionError(502, {'error': 'toast_unavailable'}),
      isA<NetworkError>(),
    );
    expect(mapToastFunctionError(500, null), isA<UnknownError>());
  });

  test('ToastConnection parses the non-secret columns and masks the client id',
      () {
    final connection = ToastConnection.fromJson({
      'id': 'c1',
      'venue_id': 'v1',
      'status': 'connected',
      'api_hostname': 'ws-api.toasttab.com',
      'client_id': 'abcdef123456',
      'user_access_type': 'TOAST_MACHINE_CLIENT',
      'restaurant_guid': 'a1b2c3d4-0000-4000-8000-000000000001',
      'last_verified_at': '2026-12-17T10:00:00Z',
      'last_error': null,
    });
    expect(connection.maskedClientId, '••••3456');
    expect(connection.hasCredentialError, isFalse);
    expect(connection.lastVerifiedAt, isNotNull);
    expect(
      ToastConnection.fromJson({
        'id': 'c1',
        'venue_id': 'v1',
        'status': 'error',
        'api_hostname': 'ws-api.toasttab.com',
        'client_id': 'ab',
        'user_access_type': 'TOAST_MACHINE_CLIENT',
        'restaurant_guid': 'g',
      }).hasCredentialError,
      isTrue,
    );
  });
}
