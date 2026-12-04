import 'dart:async';

import 'package:flutter/material.dart';

/// [showDialog] that also disposes [disposables] (typically the dialog's `TextEditingController`s)
/// once the dialog has fully left the screen.
///
/// `showDialog` completes when the route is popped, but the dialog keeps rebuilding through its
/// exit animation, and a disposed controller throws if a `TextField` builds with it. Disposal is
/// therefore deferred to the route's transition completing. The caller is not delayed, and may
/// still read `controller.text` after the future completes.
Future<T?> showDialogDisposing<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  required List<ChangeNotifier> disposables,
  bool barrierDismissible = true,
}) async {
  Future<void>? exited;
  var disposed = false;
  void disposeAll() {
    if (disposed) return;
    disposed = true;
    for (final item in disposables) {
      item.dispose();
    }
  }

  try {
    return await showDialog<T>(
      context: context,
      barrierDismissible: barrierDismissible,
      builder: (dialogContext) {
        exited ??= ModalRoute.of(dialogContext)?.completed;
        return builder(dialogContext);
      },
    );
  } finally {
    final pending = exited;
    if (pending == null) {
      disposeAll();
    } else {
      unawaited(pending.whenComplete(disposeAll));
    }
  }
}
