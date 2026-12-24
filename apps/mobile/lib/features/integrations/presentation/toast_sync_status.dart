import 'package:flutter/material.dart';

import '../domain/toast_models.dart';

String toastSyncStatus(BuildContext context, ToastConnection connection) {
  final synced = connection.lastSuccessfulSyncAt?.toLocal();
  final local = MaterialLocalizations.of(context);
  final previous = synced == null
      ? 'No successful refresh recorded.'
      : 'Last successful refresh: ${local.formatShortDate(synced)} '
          '${local.formatTimeOfDay(TimeOfDay.fromDateTime(synced))}';
  final warning = connection.lastError ??
      switch (connection.lastSyncStatus) {
        'partial' => 'Toast data was incomplete. Previous data was kept.',
        'failed' => 'Toast sync failed.',
        _ when connection.isBehind(DateTime.now()) =>
          'The hourly sync has stopped, so recent hours, tips and sales may be missing. Tap Sync on the Toast screen.',
        _ => null,
      };
  if (warning != null) return '$warning $previous';
  return synced == null
      ? 'Connected. Syncs every hour. Tap Sync to pull hours now.'
      : previous;
}
