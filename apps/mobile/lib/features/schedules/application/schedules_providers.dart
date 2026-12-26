import 'dart:async';

import 'package:flutter/widgets.dart';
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
  ref.listen(_shiftChangesForVenueProvider(venueId), (_, next) {
    if (next.hasValue) ref.invalidateSelf();
  });
  return ref.watch(schedulesRepositoryProvider).fetchShiftsForVenue(venueId);
});

final _shiftChangesForVenueProvider =
    StreamProvider.autoDispose.family<int, String>((ref, venueId) {
  final repo = ref.watch(schedulesRepositoryProvider);
  if (repo is! SupabaseSchedulesRepository) return const Stream.empty();
  return _debounced(ref, repo.watchShifts(venueId));
});

final _swapChangesForVenueProvider =
    StreamProvider.autoDispose.family<int, String>((ref, venueId) {
  final repo = ref.watch(schedulesRepositoryProvider);
  if (repo is! SupabaseSchedulesRepository) return const Stream.empty();
  return _debounced(ref, repo.watchSwaps(venueId));
});

Stream<int> _debounced(Ref ref, Stream<void> source) {
  final events = StreamController<int>();
  Timer? debounce;
  var generation = 0;
  final changes = source.listen((_) {
    debounce?.cancel();
    debounce = Timer(const Duration(milliseconds: 250), () {
      events.add(++generation);
    });
  });
  ref.onDispose(() {
    debounce?.cancel();
    unawaited(changes.cancel());
    unawaited(events.close());
  });
  return events.stream;
}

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
  // The Schedule tab stays open, and a swap can be claimed or decided on another phone at any
  // time: follow changes, and look again when the person returns to the app.
  ref.listen(_swapChangesForVenueProvider(venueId), (_, next) {
    if (next.hasValue) ref.invalidateSelf();
  });
  final lifecycle = AppLifecycleListener(onResume: ref.invalidateSelf);
  ref.onDispose(lifecycle.dispose);
  return ref.watch(schedulesRepositoryProvider).fetchSwapsForVenue(venueId);
});

/// user id → the job roles they hold at the venue (e.g. Server, Bartender).
final venueJobRolesProvider = FutureProvider.autoDispose
    .family<Map<String, List<String>>, String>((ref, venueId) {
  return ref.watch(schedulesRepositoryProvider).fetchJobRoles(venueId);
});
