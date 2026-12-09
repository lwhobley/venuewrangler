import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/network/supabase_providers.dart';
import '../data/schedules_repository.dart';
import '../domain/shift.dart';
import '../../workforce/domain/workforce_models.dart';

final schedulesRepositoryProvider = Provider<SchedulesRepository>((ref) {
  final client = ref.watch(supabaseClientProvider);
  return SupabaseSchedulesRepository(client);
});

final shiftsForVenueProvider =
    FutureProvider.autoDispose.family<List<Shift>, String>((ref, venueId) {
  final repo = ref.watch(schedulesRepositoryProvider);
  if (repo is SupabaseSchedulesRepository) {
    final changes =
        repo.watchShifts(venueId).listen((_) => ref.invalidateSelf());
    ref.onDispose(() {
      changes.cancel();
    });
  }
  return repo.fetchShiftsForVenue(venueId);
});

final scheduleRosterForVenueProvider = FutureProvider.autoDispose
    .family<List<RosterMember>, String>((ref, venueId) async {
  final rows = await ref.watch(supabaseClientProvider).rpc(
    'venue_schedule_roster',
    params: {'p_venue_id': venueId},
  ) as List<dynamic>;
  return rows.cast<Map<String, dynamic>>().map(RosterMember.fromJson).toList();
});

final shiftSwapsForVenueProvider =
    FutureProvider.autoDispose.family<List<ShiftSwap>, String>((ref, venueId) {
  return ref.watch(schedulesRepositoryProvider).fetchSwapsForVenue(venueId);
});

/// user id → the job roles they hold at the venue (e.g. Server, Bartender).
final venueJobRolesProvider = FutureProvider.autoDispose
    .family<Map<String, List<String>>, String>((ref, venueId) {
  return ref.watch(schedulesRepositoryProvider).fetchJobRoles(venueId);
});
