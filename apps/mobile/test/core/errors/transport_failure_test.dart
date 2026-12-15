import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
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
