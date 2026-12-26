/// Runs [body] while no other browser tab of this app runs one with the same [name]. A phone has
/// one copy of the app, so there it just runs.
Future<T> inOneTabAtATime<T>(
  String name,
  Future<T> Function() body, {
  Duration patience = const Duration(seconds: 5),
}) =>
    body();

/// The names of everything in secure storage, without reading any value, or null where the
/// platform has no way to list them.
Iterable<String>? storedKeyNames() => null;
