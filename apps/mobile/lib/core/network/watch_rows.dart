import 'dart:async';

import 'package:supabase_flutter/supabase_flutter.dart';

/// Realtime invalidates a paged snapshot. A single PostgREST stream snapshot
/// would silently stop at the server row cap, including on reconnect.
Stream<List<T>> watchRows<T>(
  SupabaseClient client, {
  required String table,
  required String column,
  required String value,
  required Future<List<T>> Function() load,
}) {
  late StreamController<List<T>> controller;
  late RealtimeChannel channel;
  Timer? timer;
  var stopped = false;
  var loading = false;
  var again = false;

  Future<void> refresh() async {
    if (stopped) return;
    if (loading) {
      again = true;
      return;
    }
    loading = true;
    try {
      final result = await load();
      if (!stopped) controller.add(result);
    } catch (error, stack) {
      if (!stopped) controller.addError(error, stack);
    } finally {
      loading = false;
      if (again) {
        again = false;
        unawaited(refresh());
      }
    }
  }

  void changed(PostgresChangePayload _) {
    if (stopped || timer != null) return;
    timer = Timer(const Duration(milliseconds: 120), () {
      timer = null;
      unawaited(refresh());
    });
  }

  controller = StreamController<List<T>>(
    onListen: () {
      channel = client
          .channel('$table:$value:${DateTime.now().microsecondsSinceEpoch}');
      final filter = PostgresChangeFilter(
        type: PostgresChangeFilterType.eq,
        column: column,
        value: value,
      );
      for (final event in [
        PostgresChangeEvent.insert,
        PostgresChangeEvent.update,
      ]) {
        channel.onPostgresChanges(
          event: event,
          schema: 'public',
          table: table,
          filter: filter,
          callback: changed,
        );
      }
      // DELETE payloads may contain only the primary key.
      channel
          .onPostgresChanges(
        event: PostgresChangeEvent.delete,
        schema: 'public',
        table: table,
        callback: changed,
      )
          .subscribe((status, _) {
        if (status == RealtimeSubscribeStatus.subscribed) unawaited(refresh());
      });
      unawaited(refresh());
    },
    onCancel: () async {
      stopped = true;
      timer?.cancel();
      await client.removeChannel(channel);
    },
  );
  return controller.stream;
}
