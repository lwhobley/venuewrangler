import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/network/supabase_providers.dart';
import '../data/workforce_repository.dart';
import '../domain/workforce_models.dart';

final workforceRepositoryProvider = Provider<WorkforceRepository>((ref) {
  final client = ref.watch(supabaseClientProvider);
  return SupabaseWorkforceRepository(client);
});

final rosterForVenueProvider = FutureProvider.autoDispose
    .family<List<RosterMember>, String>((ref, venueId) {
  return ref.watch(workforceRepositoryProvider).fetchRosterForVenue(venueId);
});

final invitesForVenueProvider =
    FutureProvider.autoDispose.family<List<Invite>, String>((ref, venueId) {
  return ref.watch(workforceRepositoryProvider).fetchInvitesForVenue(venueId);
});

final staffPinStatusForVenueProvider = FutureProvider.autoDispose
    .family<Map<String, StaffPinStatus>, String>((ref, venueId) async {
  final statuses =
      await ref.watch(workforceRepositoryProvider).fetchStaffPinStatus(venueId);
  return {for (final status in statuses) status.userId: status};
});
