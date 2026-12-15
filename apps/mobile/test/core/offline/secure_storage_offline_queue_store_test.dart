import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venuewrangler_mobile/core/offline/offline_queue_store.dart';
import 'package:venuewrangler_mobile/core/offline/pending_mutation.dart';

void main() {
  PendingMutation mutation(String id) => PendingMutation(
        id: id,
        kind: 'k',
        payload: {'value': id},
        createdAt: DateTime.utc(2026, 10, 7),
        userId: 'user-a',
      );

  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('an empty store loads as an empty queue', () async {
    expect(await const SecureStorageOfflineQueueStore().loadAll(), isEmpty);
  });

  test('saved mutations round-trip through storage in order', () async {
    const store = SecureStorageOfflineQueueStore();
    await store.saveAll([mutation('a'), mutation('b')]);

    final loaded = await const SecureStorageOfflineQueueStore().loadAll();

    expect(loaded.map((m) => m.id), ['a', 'b']);
    expect(loaded.first.userId, 'user-a');
    expect(loaded.first.payload, {'value': 'a'});
  });

  test('saving an empty list clears the queue', () async {
    const store = SecureStorageOfflineQueueStore();
    await store.saveAll([mutation('a')]);
    await store.saveAll(const []);

    expect(await store.loadAll(), isEmpty);
  });

  test('a corrupt stored blob loads as empty instead of throwing', () async {
    FlutterSecureStorage.setMockInitialValues(
      {'offline_mutation_queue': '[{"id": '},
    );

    expect(await const SecureStorageOfflineQueueStore().loadAll(), isEmpty);
  });

  test('an entry that cannot be read is dropped without losing the others',
      () async {
    const store = SecureStorageOfflineQueueStore();
    await store.saveAll([mutation('a'), mutation('b'), mutation('c')]);
    final stored =
        await const FlutterSecureStorage().read(key: 'offline_mutation_queue');
    final entries = (jsonDecode(stored!) as List<dynamic>)
      ..[0] = {'id': 'a', 'kind': 'k', 'payload': 'not a map'}
      ..[1] = {'id': 'b', 'kind': 'k', 'payload': {}, 'created_at': 'never'};
    FlutterSecureStorage.setMockInitialValues(
      {'offline_mutation_queue': jsonEncode(entries)},
    );

    final loaded = await store.loadAll();

    expect(loaded.map((m) => m.id), ['c']);
  });

  test('a corrupt blob is kept under a corrupt-backup key', () async {
    const corrupt = '[{"id": ';
    FlutterSecureStorage.setMockInitialValues(
      {'offline_mutation_queue': corrupt},
    );

    await const SecureStorageOfflineQueueStore().loadAll();

    final all = await const FlutterSecureStorage().readAll();
    final backups = all.entries.where(
      (e) => e.key.startsWith('offline_mutation_queue.corrupt.'),
    );
    expect(backups.map((e) => e.value), [corrupt]);
  });
}
