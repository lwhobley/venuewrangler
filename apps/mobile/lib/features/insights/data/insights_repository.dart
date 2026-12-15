import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/errors/app_error.dart';
import '../../../core/errors/transport_failure.dart';
import '../../../core/errors/unapplied_update.dart';
import '../../ai/data/ai_repository.dart';
import '../../ai/domain/ai_models.dart';
import '../domain/shift_insight.dart';

abstract interface class InsightsRepository {
  Future<List<ShiftInsight>> getInsights({
    required String venueId,
    String? shiftId,
    int limit = 20,
  });

  Future<ShiftInsight> saveInsight({
    required String venueId,
    String? shiftId,
    required ShiftInsightKind kind,
    required String title,
    required String body,
  });

  Future<ShiftInsightsResult> generateShiftInsights({
    required String venueId,
    required String shiftContext,
  });

  Future<void> publishShiftInsights({
    required String venueId,
    String? shiftId,
    required List<ShiftInsightItem> insights,
  });

  Future<void> deleteInsight({required String insightId});
}

class SupabaseInsightsRepository implements InsightsRepository {
  const SupabaseInsightsRepository({
    required SupabaseClient client,
    required AiRepository aiRepository,
  })  : _client = client,
        _aiRepository = aiRepository;

  final SupabaseClient _client;
  final AiRepository _aiRepository;

  @override
  Future<List<ShiftInsight>> getInsights({
    required String venueId,
    String? shiftId,
    int limit = 20,
  }) async {
    try {
      var query =
          _client.from('shift_insights').select().eq('venue_id', venueId);

      if (shiftId != null) {
        query = query.eq('shift_id', shiftId);
      }

      final rows =
          await query.order('created_at', ascending: false).limit(limit);
      return (rows as List<dynamic>)
          .map((row) => ShiftInsight.fromJson(row as Map<String, dynamic>))
          .toList(growable: false);
    } on PostgrestException catch (e) {
      throw _mapPostgrestException(e);
    } catch (error) {
      // Only genuine transport failures are "network" errors. Anything else (e.g. a parse
      // TypeError) is a bug and must surface unchanged instead of being relabelled.
      if (isTransportFailure(error)) throw const NetworkError();
      rethrow;
    }
  }

  @override
  Future<ShiftInsight> saveInsight({
    required String venueId,
    String? shiftId,
    required ShiftInsightKind kind,
    required String title,
    required String body,
  }) async {
    try {
      final row = await _client
          .from('shift_insights')
          .insert({
            'venue_id': venueId,
            if (shiftId != null) 'shift_id': shiftId,
            'kind': kind.toDb(),
            'title': title,
            'body': body,
          })
          .select()
          .single();

      return ShiftInsight.fromJson(row);
    } on PostgrestException catch (e) {
      throw _mapPostgrestException(e);
    } catch (error) {
      // Only genuine transport failures are "network" errors. Anything else (e.g. a parse
      // TypeError) is a bug and must surface unchanged instead of being relabelled.
      if (isTransportFailure(error)) throw const NetworkError();
      rethrow;
    }
  }

  @override
  Future<ShiftInsightsResult> generateShiftInsights({
    required String venueId,
    required String shiftContext,
  }) =>
      _aiRepository.generateShiftInsights(
        venueId: venueId,
        context: shiftContext,
      );

  @override
  Future<void> publishShiftInsights({
    required String venueId,
    String? shiftId,
    required List<ShiftInsightItem> insights,
  }) async {
    if (insights.isEmpty) return;
    try {
      await _client.from('shift_insights').insert([
        for (final item in insights)
          {
            'venue_id': venueId,
            if (shiftId != null) 'shift_id': shiftId,
            'kind': ShiftInsightKind.fromDb(item.kind).toDb(),
            'title': item.title,
            'body': item.body,
          },
      ]);
    } on PostgrestException catch (e) {
      throw _mapPostgrestException(e);
    } catch (error) {
      // Only genuine transport failures are "network" errors. Anything else (e.g. a parse
      // TypeError) is a bug and must surface unchanged instead of being relabelled.
      if (isTransportFailure(error)) throw const NetworkError();
      rethrow;
    }
  }

  @override
  Future<void> deleteInsight({required String insightId}) async {
    try {
      final row = await _client
          .from('shift_insights')
          .delete()
          .eq('id', insightId)
          .select('id')
          .maybeSingle();
      if (row == null) {
        await throwForUnappliedUpdate(
          rowExists: () => rowExistsById(_client, 'shift_insights', insightId),
          denialMessage: 'Insight deletion was not applied',
        );
      }
    } on PostgrestException catch (e) {
      throw _mapPostgrestException(e);
    } catch (error) {
      // Only genuine transport failures are "network" errors. Anything else (e.g. a parse
      // TypeError) is a bug and must surface unchanged instead of being relabelled.
      if (isTransportFailure(error)) throw const NetworkError();
      rethrow;
    }
  }

  AppError _mapPostgrestException(PostgrestException e) {
    if (e.code == '42501') {
      return const PermissionDeniedError(
        "You don't have permission to perform this insight action.",
      );
    }
    // Not e.message: raw PostgREST text is shown to the user by the insights screen.
    return const UnknownError('Something went wrong. Please try again.');
  }
}
