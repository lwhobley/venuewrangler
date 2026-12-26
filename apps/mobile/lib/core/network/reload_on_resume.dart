import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../errors/transport_failure.dart';

const kReloadRetryDelay = Duration(seconds: 15);

/// Runs [load] for a provider whose screen stays open behind the tab bar for days while other
/// people change what it shows: it loads again when the person returns to the app. A phone is
/// often unlocked before it is back on the network, so a load that got no answer is tried again
/// for as long as something is showing it.
Future<T> loadAndReloadOnResume<T>(Ref ref, Future<T> Function() load) async {
  Timer? retry;
  var disposed = false;
  final lifecycle = AppLifecycleListener(onResume: ref.invalidateSelf);
  ref.onDispose(() {
    disposed = true;
    retry?.cancel();
    lifecycle.dispose();
  });
  try {
    return await load();
  } catch (error) {
    if (!disposed && isTransportFailure(error)) {
      retry = Timer(kReloadRetryDelay, ref.invalidateSelf);
    }
    rethrow;
  }
}
