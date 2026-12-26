// Only compiled for web builds.
// ignore_for_file: avoid_web_libraries_in_flutter, deprecated_member_use
import 'dart:async';
import 'dart:html' as html;

final _owners = <Object>{};
StreamSubscription<html.Event>? _subscription;

/// Asks before the browser tab is reloaded or closed while [owner] has unsaved work. The
/// browser shows its own wording.
void setUnsavedWork(Object owner, {required bool unsaved}) {
  if (unsaved) {
    _owners.add(owner);
  } else {
    _owners.remove(owner);
  }
  if (_owners.isEmpty) {
    unawaited(_subscription?.cancel());
    _subscription = null;
    return;
  }
  _subscription ??= html.window.onBeforeUnload.listen((event) {
    event.preventDefault();
    (event as html.BeforeUnloadEvent).returnValue = 'unsaved';
  });
}
