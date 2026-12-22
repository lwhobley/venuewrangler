import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' show ClientException;
import 'package:supabase_flutter/supabase_flutter.dart';

/// True when [error] means the write never got a definitive answer from the server: no
/// connectivity, a timeout, a dropped connection, or a transient server/gateway failure.
///
/// Only these may be queued for later sync. A deterministic rejection (RLS denial, constraint
/// violation, bad input) must be shown to the person instead; queueing it would retry forever
/// and report a failed change as "Saved offline".
bool isTransportFailure(Object error) {
  if (error is SocketException || error is TimeoutException) return true;
  // A failed TLS handshake (a captive portal answering in place of the server) reaches the
  // caller as is: the http client only wraps SocketException.
  if (error is TlsException) return true;
  // A type check also works with subclasses and minified release-web builds.
  if (error is ClientException) return true;
  // The access token expired and could not be refreshed (no network, or Auth answered 5xx):
  // the client throws this before sending the request.
  if (error is AuthRetryableFetchException) return true;
  // functions.invoke wraps whatever stopped the request from being answered in `details`.
  if (error is FunctionsFetchException) {
    final cause = error.details;
    return cause is! Object || isTransportFailure(cause);
  }
  if (error is StorageException) {
    // Storage or the gateway in front of it failed (5xx); any other status is its answer.
    final status = int.tryParse(error.statusCode ?? '');
    return status != null && status >= 500;
  }
  if (error is PostgrestException) {
    final code = error.code ?? '';
    // A body without an error code (e.g. a proxy's 502 page) carries the HTTP status instead.
    // SQLSTATEs have five characters, so a three-digit code is always a status.
    if (code.length == 3) {
      final status = int.tryParse(code);
      return status != null && (status == 408 || status >= 500);
    }
    // 08xxx: connection exception. 57xxx: operator intervention (shutdown, statement
    // timeout). PGRST000-003: PostgREST cannot reach the database, or timed out waiting for
    // a connection.
    return code.isEmpty ||
        code.startsWith('08') ||
        code.startsWith('57') ||
        const {'PGRST000', 'PGRST001', 'PGRST002', 'PGRST003'}.contains(code);
  }
  return false;
}

/// True when PostgREST/Postgres reports the RPC is absent (migration lag or an older
/// backend). Callers may treat this as "feature unavailable" rather than a hard failure.
bool isMissingRpc(Object error) {
  if (error is! PostgrestException) return false;
  final code = error.code ?? '';
  // PGRST202: not in schema cache. 42883: undefined_function.
  return code == 'PGRST202' || code == '42883';
}
