import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/core/errors/app_error.dart';
import 'package:venuewrangler_mobile/features/ai/data/ai_repository.dart';
import 'package:venuewrangler_mobile/features/chat/data/chat_repository.dart';
import 'package:venuewrangler_mobile/features/crm/data/crm_repository.dart';
import 'package:venuewrangler_mobile/features/insights/data/insights_repository.dart';
import 'package:venuewrangler_mobile/features/inventory/data/inventory_repository.dart';

/// Answers like PostgREST 14: a list, or for a single-object request (which a write must not
/// make) the object, or 406 / PGRST116 when there is none. Its wording changed in PostgREST 12, so
/// `maybeSingle()` no longer turns that into null for a write. [rowStillExists] controls the
/// follow-up existence read.
SupabaseClient _client({
  required List<http.Request> requests,
  required bool writeApplies,
  bool rowStillExists = true,
}) {
  final client = SupabaseClient(
    'https://unapplied.test',
    'public-test-key',
    httpClient: MockClient((r) async {
      requests.add(r);
      final isWrite = r.method == 'DELETE' || r.method == 'PATCH';
      final hasRow = isWrite ? writeApplies : rowStillExists;
      final wantsObject =
          (r.headers['Accept'] ?? '').contains('vnd.pgrst.object');
      if (hasRow || !wantsObject) {
        const row = {'id': 'row'};
        return http.Response(
          jsonEncode(wantsObject ? row : [if (hasRow) row]),
          200,
          request: r,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response(
        jsonEncode({
          'code': 'PGRST116',
          'message': 'Cannot coerce the result to a single JSON object',
          'details': 'The result contains 0 rows',
          'hint': null,
        }),
        406,
        request: r,
        headers: {'content-type': 'application/json'},
      );
    }),
  );
  addTearDown(client.dispose);
  return client;
}

SupabaseInsightsRepository _insights(SupabaseClient client) =>
    SupabaseInsightsRepository(
      client: client,
      aiRepository: _NoAiRepository(),
    );

class _NoAiRepository implements AiRepository {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('not used by deleteInsight');
}

typedef _Delete = Future<void> Function(SupabaseClient client);

void main() {
  final cases = <String, _Delete>{
    'deleteBeoCharge': (c) =>
        SupabaseCrmRepository(c).deleteBeoCharge(chargeId: 'row'),
    'deleteItem': (c) => SupabaseInventoryRepository(c).deleteItem('row'),
    'deleteMessage': (c) =>
        SupabaseChatRepository(c).deleteMessage(messageId: 'row'),
  };

  for (final entry in cases.entries) {
    group(entry.key, () {
      test('succeeds when a row was affected', () async {
        final requests = <http.Request>[];
        await entry.value(_client(requests: requests, writeApplies: true));
        expect(requests, hasLength(1));
      });

      test('reports a policy denial when the row still exists', () async {
        final requests = <http.Request>[];
        await expectLater(
          entry.value(_client(requests: requests, writeApplies: false)),
          throwsA(
            isA<PostgrestException>().having((e) => e.code, 'code', '42501'),
          ),
        );
        expect(requests.last.method, 'GET');
      });

      test('reports not found when the row is already gone', () async {
        final requests = <http.Request>[];
        await expectLater(
          entry.value(
            _client(
              requests: requests,
              writeApplies: false,
              rowStillExists: false,
            ),
          ),
          throwsA(
            isA<PostgrestException>().having((e) => e.code, 'code', 'PGRST116'),
          ),
        );
      });
    });
  }

  group('deleteInsight', () {
    test('succeeds when a row was affected', () async {
      final requests = <http.Request>[];
      final client = _client(requests: requests, writeApplies: true);
      await _insights(client).deleteInsight(insightId: 'row');
      expect(requests, hasLength(1));
    });

    test('maps a policy denial to PermissionDeniedError', () async {
      final requests = <http.Request>[];
      final client = _client(requests: requests, writeApplies: false);
      await expectLater(
        _insights(client).deleteInsight(insightId: 'row'),
        throwsA(isA<PermissionDeniedError>()),
      );
    });

    test('surfaces an already-deleted row as an error', () async {
      final requests = <http.Request>[];
      final client = _client(
        requests: requests,
        writeApplies: false,
        rowStillExists: false,
      );
      await expectLater(
        _insights(client).deleteInsight(insightId: 'row'),
        throwsA(isA<UnknownError>()),
      );
    });
  });
}
