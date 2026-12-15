import 'package:flutter/material.dart';

import '../offline/pending_mutation.dart';

/// Tells the person that a change they made offline was not saved, and why. [summary] names
/// the change; the reason is the one stored with the queued [mutation].
class OfflineConflictBanner extends StatelessWidget {
  const OfflineConflictBanner({
    super.key,
    required this.summary,
    required this.mutation,
    required this.onDismiss,
  });

  final String summary;
  final PendingMutation mutation;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final reason = mutation.conflictReason;
    return MaterialBanner(
      backgroundColor: Theme.of(context).colorScheme.errorContainer,
      content: Text(reason == null ? summary : '$summary $reason'),
      actions: [
        TextButton(onPressed: onDismiss, child: const Text('Dismiss')),
      ],
    );
  }
}
