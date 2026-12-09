import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/network/supabase_providers.dart';
import '../data/availability_repository.dart';
import '../domain/staff_availability.dart';

typedef AvailabilityWindowKey = ({String venueId, String startDateKey});

final availabilityRepositoryProvider = Provider<AvailabilityRepository>((ref) {
  return SupabaseAvailabilityRepository(ref.watch(supabaseClientProvider));
});

/// Current user's 14-day availability for a venue + starting Monday (`YYYY-MM-DD`).
final myAvailabilityProvider = FutureProvider.autoDispose
    .family<List<StaffAvailability>, AvailabilityWindowKey>((ref, key) async {
  final start = parseIsoDate(key.startDateKey)!;
  final end = DateTime(start.year, start.month, start.day + 13);
  return ref.watch(availabilityRepositoryProvider).listMyAvailability(
        venueId: key.venueId,
        fromDate: start,
        toDate: end,
      );
});

/// All venue staff availability for a 14-day window (supervisors, managers, admins).
final venueAvailabilityProvider = FutureProvider.autoDispose
    .family<List<StaffAvailability>, AvailabilityWindowKey>((ref, key) async {
  final start = parseIsoDate(key.startDateKey)!;
  final end = DateTime(start.year, start.month, start.day + 13);
  return ref.watch(availabilityRepositoryProvider).listVenueAvailability(
        venueId: key.venueId,
        fromDate: start,
        toDate: end,
      );
});
