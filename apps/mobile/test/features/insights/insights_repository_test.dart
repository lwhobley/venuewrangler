import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/core/errors/app_error.dart';
import 'package:venuewrangler_mobile/features/ai/data/ai_repository.dart';
import 'package:venuewrangler_mobile/features/ai/domain/ai_models.dart';
import 'package:venuewrangler_mobile/features/insights/data/insights_repository.dart';

class _NoAi extends Fake implements AiRepository {}

void main() {
  test('a database rejection does not put its raw text in the user message',
      () async {
    final client = SupabaseClient(
      'https://insights.test',
      'public-test-key',
      httpClient: MockClient(
        (r) async => http.Response(
          jsonEncode({
            'code': '23514',
            'message': 'shift does not belong to the insight venue',
            'details': null,
            'hint': null,
          }),
          400,
          request: r,
          headers: {'content-type': 'application/json'},
        ),
      ),
    );
    addTearDown(client.dispose);
    final repo =
        SupabaseInsightsRepository(client: client, aiRepository: _NoAi());

    await expectLater(
      repo.publishShiftInsights(
        venueId: 'venue-1',
        shiftId: 'shift-1',
        insights: const [
          ShiftInsightItem(kind: 'rush_prep', title: 'Rush', body: 'Busy.'),
        ],
      ),
      throwsA(
        isA<UnknownError>().having(
          (e) => e.message,
          'message',
          'Something went wrong. Please try again.',
        ),
      ),
    );
  });
}
