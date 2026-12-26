// Only compiled for web builds.
// ignore_for_file: avoid_web_libraries_in_flutter, deprecated_member_use
import 'dart:async';
import 'dart:html' as html;
import 'dart:js_interop';

@JS('navigator.locks')
external _LockManager? get _locks;

extension type _LockManager(JSObject _) implements JSObject {
  external JSPromise<JSAny?> request(String name, JSFunction callback);
}

/// A tab the browser has frozen can keep a lock. Nothing here takes this long otherwise.
const _patience = Duration(seconds: 5);

/// Runs [body] while no other browser tab of this app runs one with the same [name].
Future<T> inOneTabAtATime<T>(String name, Future<T> Function() body) {
  final locks = _locks;
  if (locks == null) return body(); // Browsers from before 2022.
  final done = Completer<T>();
  var started = false;
  Future<void> run() async {
    if (started) return;
    started = true;
    try {
      done.complete(await body());
    } catch (error, stack) {
      done.completeError(error, stack);
    }
  }

  final giveUp = Timer(_patience, run);
  unawaited(
    locks
        .request(name, ((JSAny? _) => run().toJS).toJS)
        .toDart
        .then<void>((_) {}, onError: (_) => run()),
  );
  return done.future.whenComplete(giveUp.cancel);
}

/// flutter_secure_storage_web keeps each item in localStorage under this prefix.
const _prefix = 'FlutterSecureStorage.';

/// The names of everything in secure storage, without reading any value.
Iterable<String>? storedKeyNames() => [
      for (final key in html.window.localStorage.keys)
        if (key.startsWith(_prefix)) key.substring(_prefix.length),
    ];
