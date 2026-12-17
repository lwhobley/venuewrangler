import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/integrations/application/toast_providers.dart';
import 'package:venuewrangler_mobile/features/venues/domain/venue_clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/errors/app_error.dart';
import 'package:venuewrangler_mobile/features/integrations/data/toast_repository.dart';
import 'package:venuewrangler_mobile/features/integrations/domain/toast_models.dart';

void main() {
  test('report dates follow the venue across midnight and spring DST', () {
    final wall =
        const VenueClock('America/Chicago').wall(DateTime.utc(2026, 3, 11, 3));
    final range = toastReportDates(wall, 7);
    expect(range.to, DateTime.utc(2026, 3, 10));
    expect(range.from, DateTime.utc(2026, 3, 4));
  });

  test('hours include all 1001 entries with tied clock-in times', () async {
    final offsets = <int>[];
    final client = SupabaseClient(
      'https://example.test',
      'key',
      httpClient: MockClient((request) async {
        final query = request.url.queryParameters;
        final offset = int.parse(query['offset']!);
        offsets.add(offset);
        expect(query['order'], contains('time_entry_guid.asc'));
        return http.Response(
          jsonEncode(
            List.generate(
              offset < 1000 ? 500 : 1,
              (i) => {
                'time_entry_guid': 't${offset + i}',
                'employee_guid': 'e1',
                'business_date': '2026-12-01',
                'clock_in_at': '2026-12-01T10:00:00Z',
                'regular_hours': 1,
                'overtime_hours': 0,
                'break_minutes': 0,
              },
            ),
          ),
          200,
          request: request,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(client.dispose);
    final entries =
        await SupabaseToastRepository(client).fetchRecentTimeEntries('c1');
    expect(offsets, [0, 500, 1000]);
    expect(entries.map((e) => e.guid).toSet(), hasLength(1001));
  });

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

  test('maps the labor sync errors', () {
    expect(
      mapToastFunctionError(502, {'error': 'toast_sync_invalid_credentials'})
          .message,
      contains('Reconnect'),
    );
    expect(
      mapToastFunctionError(502, {'error': 'toast_sync_upstream_error'}),
      isA<NetworkError>(),
    );
    expect(
      mapToastFunctionError(409, {'error': 'sync_in_progress'}).message,
      contains('already running'),
    );
    expect(
      mapToastFunctionError(404, {'error': 'unknown_toast_employee'}),
      isA<NotFoundError>(),
    );
  });

  test('ToastEmployee names prefer the chosen name', () {
    ToastEmployee employee({String? first, String? last, String? chosen}) =>
        ToastEmployee.fromJson({
          'employee_guid': 'e',
          'first_name': first,
          'last_name': last,
          'chosen_name': chosen,
        });
    expect(
      employee(first: 'Ada', last: 'Lovelace').displayName,
      'Ada Lovelace',
    );
    expect(
      employee(first: 'Adaline', last: 'Lovelace', chosen: 'Ada').displayName,
      'Ada Lovelace',
    );
    expect(employee(chosen: 'Ada').displayName, 'Ada');
    expect(employee().displayName, 'Unnamed employee');
  });

  test('ToastEmployee reads its link from the embedded mapping', () {
    final linked = ToastEmployee.fromJson(
      {'employee_guid': 'e', 'first_name': 'A', 'deleted': false},
      mapping: {'staff_id': 'staff-1', 'auto_linked': true},
    );
    expect(linked.linkedStaffId, 'staff-1');
    expect(linked.autoLinked, isTrue);
    expect(
      ToastEmployee.fromJson({'employee_guid': 'e'}).linkedStaffId,
      isNull,
    );
  });

  test('hours are totalled per employee, regular and overtime apart', () {
    ToastTimeEntry entry(String employee, double regular, double overtime) =>
        ToastTimeEntry.fromJson({
          'time_entry_guid': '$employee-$regular',
          'employee_guid': employee,
          'business_date': '2026-12-10',
          'clock_in_at': '2026-12-10T17:00:00Z',
          'clock_out_at': null,
          'regular_hours': regular,
          'overtime_hours': overtime,
          'break_minutes': 0,
        });
    final totals = toastHoursByEmployee([
      entry('a', 4, 0),
      entry('a', 3.5, 1),
      entry('b', 6, 0),
    ]);
    expect(totals['a']!.regular, 7.5);
    expect(totals['a']!.overtime, 1);
    expect(totals['b']!.regular, 6);
    expect(
      entry('a', 4, 1).totalHours,
      5,
    );
    expect(entry('a', 1, 0).isOpen, isTrue);
  });
}
