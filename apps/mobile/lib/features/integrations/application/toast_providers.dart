import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/network/supabase_providers.dart';
import '../data/toast_repository.dart';
import '../domain/toast_models.dart';

final toastRepositoryProvider = Provider<ToastRepository>((ref) {
  return SupabaseToastRepository(ref.watch(supabaseClientProvider));
});

final toastConnectionProvider =
    FutureProvider.autoDispose.family<ToastConnection?, String>((ref, venueId) {
  return ref.watch(toastRepositoryProvider).fetchConnection(venueId);
});

final toastEmployeesProvider = FutureProvider.autoDispose
    .family<List<ToastEmployee>, String>((ref, connectionId) {
  return ref.watch(toastRepositoryProvider).fetchEmployees(connectionId);
});

final toastRecentTimeEntriesProvider = FutureProvider.autoDispose
    .family<List<ToastTimeEntry>, String>((ref, connectionId) {
  return ref
      .watch(toastRepositoryProvider)
      .fetchRecentTimeEntries(connectionId);
});

/// Sales, tips and wages for the last [days] days ending today. Managers only (the server checks).
final toastSalesReportProvider = FutureProvider.autoDispose
    .family<ToastSalesReport, ({String venueId, int days})>((ref, args) {
  final today = DateTime.now();
  final to = DateTime(today.year, today.month, today.day);
  final from = to.subtract(Duration(days: args.days - 1));
  return ref.watch(toastRepositoryProvider).fetchSalesReport(
        venueId: args.venueId,
        from: from,
        to: to,
      );
});
