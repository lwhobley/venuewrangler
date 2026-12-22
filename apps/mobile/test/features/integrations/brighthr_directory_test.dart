import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/integrations/data/brighthr_repository.dart';

void main() {
  test('loads all directory pages and each employee’s mapping', () async {
    final ids = List.generate(1002, (i) => i.toString().padLeft(4, '0'));
    final client = SupabaseClient(
      'https://example.test',
      'test',
      httpClient: MockClient((request) async {
        final params = request.url.queryParameters;
        expect(params['connection_id'], 'eq.connection');
        expect(
          params['select'],
          contains('mapping:brighthr_employee_mappings'),
        );
        final cursor = params['external_employee_id']?.substring(3);
        final page = ids
            .where((id) => cursor == null || id.compareTo(cursor) > 0)
            .take(int.parse(params['limit']!));
        return http.Response(
          jsonEncode(
            [
              for (final id in page)
                {
                  'external_employee_id': id,
                  'mapping': id == ids.last ? {'staff_id': 'linked'} : null,
                },
            ],
          ),
          200,
          request: request,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(client.dispose);
    final employees =
        await SupabaseBrightHrRepository(client).fetchEmployees('connection');
    expect(employees.map((employee) => employee.externalEmployeeId), ids);
    expect(employees.last.linkedStaffId, 'linked');
  });

  test('clock-ins past the first page are loaded too', () async {
    final client = SupabaseClient(
      'https://example.test',
      'test',
      httpClient: MockClient((request) async {
        final params = request.url.queryParameters;
        // A unique tie-breaker keeps the pages stable.
        expect(params['order'], contains(',external_clocking_id.'));
        final offset = int.parse(params['offset']!);
        final limit = int.parse(params['limit']!);
        return http.Response(
          jsonEncode([
            for (var i = offset; i < offset + limit && i < 1203; i++)
              {
                'external_clocking_id': 'clocking-$i',
                'external_employee_id': 'employee-1',
                'clock_in_at': '2026-12-09T09:00:00Z',
                'clock_out_at': null,
                'break_periods': <Object?>[],
              },
          ]),
          200,
          request: request,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    addTearDown(client.dispose);
    final clockings = await SupabaseBrightHrRepository(client)
        .fetchRecentClockings('connection');
    expect(clockings, hasLength(1203));
  });
}
