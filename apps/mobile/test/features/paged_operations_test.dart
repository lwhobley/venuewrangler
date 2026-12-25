import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/features/crm/data/crm_repository.dart';
import 'package:venuewrangler_mobile/features/checklists/data/checklists_repository.dart';
import 'package:venuewrangler_mobile/features/floor/data/floor_repository.dart';

void main() {
  const now = '2026-12-10T00:00:00Z';
  SupabaseClient capped(List<Map<String, dynamic>> rows) {
    final client = SupabaseClient(
      'https://example.invalid',
      'test',
      httpClient: MockClient((r) async {
        final start = int.parse(r.url.queryParameters['offset'] ?? '0');
        final size = int.parse(r.url.queryParameters['limit'] ?? '1000');
        final page = rows.skip(start).take(size).take(1000).toList();
        return http.Response(
          jsonEncode(page),
          200,
          request: r,
          headers: {
            'content-type': 'application/json',
            'content-range': '$start-${start + page.length - 1}/*',
          },
        );
      }),
    );
    addTearDown(client.dispose);
    return client;
  }

  test('a discount on line 1001 is included in the recorded total', () async {
    final db = capped(
      List.generate(
        1001,
        (i) => {
          'id': '$i',
          'beo_id': 'b',
          'venue_id': 'v',
          'description': 'item',
          'category': i == 1000 ? 'discount' : 'food',
          'amount_cents': i == 1000 ? 25000 : 100,
        },
      ),
    );
    final rows = await SupabaseCrmRepository(db).getBeoCharges(beoId: 'b');
    expect(rows.fold<int>(0, (n, r) => n + r.signedAmountCents), 75000);
    expect(rows.length, 1001);
  });
  test('template includes item 1001', () async {
    final db = capped(
      List.generate(
        1001,
        (i) => {
          'id': '$i',
          'template_id': 't',
          'position': i,
          'label': 'step $i',
        },
      ),
    );
    final rows =
        await SupabaseChecklistsRepository(db).fetchItemsForTemplate('t');
    expect(rows.length, 1001);
  });
  test('floor editor includes table 1001', () async {
    final db = capped(
      List.generate(
        1001,
        (i) => {
          'id': '$i',
          'organization_id': 'o',
          'venue_id': 'v',
          'floor_plan_id': 'p',
          'label': 'T$i',
          'last_activity_at': now,
          'created_at': now,
          'updated_at': now,
        },
      ),
    );
    final rows =
        await SupabaseFloorRepository(db).getFloorTables(floorPlanId: 'p');
    expect(rows.length, 1001);
  });
}
