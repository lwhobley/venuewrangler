import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:venuewrangler_mobile/core/errors/transport_failure.dart';

void main() {
  group('isTransportFailure', () {
    test('a failed TLS handshake (captive portal) never reached the server',
        () {
      expect(isTransportFailure(const HandshakeException('bad cert')), isTrue);
      expect(isTransportFailure(const TlsException('reset')), isTrue);
    });

    test('a 5xx from Storage is transient; its other answers are final', () {
      expect(
        isTransportFailure(
          const StorageException('Bad Gateway', statusCode: '502'),
        ),
        isTrue,
      );
      expect(
        isTransportFailure(
          const StorageException('Internal', statusCode: '500', error: 'x'),
        ),
        isTrue,
      );
      expect(
        isTransportFailure(
          const StorageException('denied', statusCode: '403'),
        ),
        isFalse,
      );
      expect(isTransportFailure(const StorageException('no status')), isFalse);
    });
  });

  group('isTransportFailure: signed-in requests while offline', () {
    test('a token that could not be refreshed never reached the server', () {
      expect(
        isTransportFailure(AuthRetryableFetchException(message: 'offline')),
        isTrue,
      );
      expect(
        isTransportFailure(const AuthException('Invalid login credentials')),
        isFalse,
      );
    });

    test('an HTTP status in the Postgrest code is transient only for 408/5xx',
        () {
      bool transient(String code) =>
          isTransportFailure(PostgrestException(message: 'x', code: code));
      for (final code in [
        '408',
        '500',
        '502',
        '503',
        '504',
        '599',
        'PGRST001',
        'PGRST002',
        'PGRST003',
      ]) {
        expect(transient(code), isTrue, reason: code);
      }
      for (final code in [
        '400',
        '401',
        '404',
        '409',
        '429',
        '23505',
        '40001',
        '42501',
        '50000',
        'PGRST116',
        'PGRST301',
      ]) {
        expect(transient(code), isFalse, reason: code);
      }
    });

    test('a function call that got no answer depends on what stopped it', () {
      bool transient(Object? cause) =>
          isTransportFailure(FunctionsFetchException(details: cause));
      expect(transient(http.ClientException('offline')), isTrue);
      expect(
        transient(AuthRetryableFetchException(message: 'offline')),
        isTrue,
      );
      expect(transient(const AuthException('refresh refused')), isFalse);
    });
  });

  group('isMissingRpc', () {
    test('recognizes PostgREST schema-cache miss and undefined_function', () {
      expect(
        isMissingRpc(
          const PostgrestException(message: 'missing', code: 'PGRST202'),
        ),
        isTrue,
      );
      expect(
        isMissingRpc(
          const PostgrestException(message: 'missing', code: '42883'),
        ),
        isTrue,
      );
    });

    test('does not treat auth or RLS errors as missing RPC', () {
      expect(
        isMissingRpc(
          const PostgrestException(message: 'denied', code: '42501'),
        ),
        isFalse,
      );
      expect(isMissingRpc(Exception('offline')), isFalse);
    });
  });
}
