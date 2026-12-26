import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../storage/app_secure_storage.dart';
import '../storage/secure_session_storage.dart';
import 'pending_mutation.dart';

/// Legacy file-backed store retained for focused tests and secure-store migration recovery.
/// Production uses [SecureStorageOfflineQueueStore] so incident narratives and queued payloads
/// are not persisted as plaintext JSON.
abstract interface class OfflineQueueStore {
  Future<List<PendingMutation>> loadAll();

  Future<void> saveAll(List<PendingMutation> mutations);
}

/// Decodes a stored queue. An entry whose shape cannot be read is dropped on its own, so one
/// bad entry never costs the rest of the queue. Throws only when [raw] is not a JSON list.
List<PendingMutation> _decodeQueue(String raw) {
  final queue = <PendingMutation>[];
  for (final entry in jsonDecode(raw) as List<dynamic>) {
    try {
      queue.add(PendingMutation.fromJson(entry as Map<String, dynamic>));
    } catch (error) {
      debugPrint('Offline queue entry could not be read; dropped: $error');
    }
  }
  return queue;
}

class FileOfflineQueueStore implements OfflineQueueStore {
  FileOfflineQueueStore({
    this.fileName = 'offline_mutation_queue.json',
    this.directory,
  });

  final String fileName;
  final Directory? directory;

  Future<File> _file() async {
    final dir = directory ?? await getApplicationSupportDirectory();
    return File('${dir.path}/$fileName');
  }

  @override
  Future<List<PendingMutation>> loadAll() async {
    final file = await _file();
    final backup = File('${file.path}.bak');
    if (!await file.exists() && !await backup.exists()) return const [];

    Future<List<PendingMutation>> decode(File source) async =>
        _decodeQueue(await source.readAsString());

    if (await file.exists()) {
      try {
        return await decode(file);
      } on FormatException {
        if (!await backup.exists()) rethrow;
      } on TypeError {
        if (!await backup.exists()) rethrow;
      }
    }
    // A process kill between replacing the original and renaming the new file
    // leaves the previous complete queue here. Never silently discard it.
    return decode(backup);
  }

  @override
  Future<void> saveAll(List<PendingMutation> mutations) async {
    final file = await _file();
    final temp = File('${file.path}.tmp');
    final backup = File('${file.path}.bak');
    final encoded = jsonEncode(mutations.map((m) => m.toJson()).toList());
    await temp.writeAsString(encoded, flush: true);
    if (await file.exists()) {
      await file.copy(backup.path);
      await file.delete();
    }
    await temp.rename(file.path);
  }
}

/// Encrypted queue store used in production on native and web. On native it can import the
/// previous plaintext file/backup once; successful secure persistence precedes deleting those
/// copies. Values are cleared with the rest of secure session storage on sign-out.
class SecureStorageOfflineQueueStore implements OfflineQueueStore {
  const SecureStorageOfflineQueueStore({
    FlutterSecureStorage storage = const AppSecureStorage(),
    this.key = offlineMutationQueueStorageKey,
    this.migrateLegacyFile = false,
  }) : _storage = storage;

  final FlutterSecureStorage _storage;
  final String key;
  final bool migrateLegacyFile;

  @override
  Future<List<PendingMutation>> loadAll() async {
    final String? raw;
    try {
      raw = await _storage.read(key: key);
    } catch (error) {
      // A browser that cannot decrypt it never will: the key it was saved with is gone. Anything
      // else may pass, and the queue is not saved over until it can be read.
      if (!kIsWeb || !'$error'.contains('OperationError')) rethrow;
      debugPrint('Offline queue can no longer be decrypted; dropped: $error');
      await _storage.delete(key: key);
      return const [];
    }
    if (raw == null || raw.trim().isEmpty) {
      if (migrateLegacyFile) return _importLegacyFile();
      return const [];
    }
    final queue = await _decodeStored(raw);
    if (migrateLegacyFile) await _removeLegacyFiles();
    return queue;
  }

  /// Decodes the encrypted blob. A corrupt blob is never fatal: the raw text is kept under a
  /// single `<key>.corrupt.latest` key (best effort) for diagnosis, the corrupt primary key is
  /// cleared so subsequent reads do not repeat recovery, and the queue starts empty.
  Future<List<PendingMutation>> _decodeStored(String raw) async {
    try {
      return _decodeQueue(raw);
    } on FormatException catch (error) {
      await _backUpCorrupt(raw, error);
      return const [];
    } on TypeError catch (error) {
      await _backUpCorrupt(raw, error);
      return const [];
    }
  }

  Future<void> _backUpCorrupt(String raw, Object error) async {
    debugPrint('Offline queue blob is unreadable; starting empty: $error');
    try {
      await _storage.write(
        key: '$key.corrupt.latest',
        value: raw,
      );
      await _storage.write(key: key, value: '[]');
    } catch (backupError) {
      debugPrint(
        'Offline queue corrupt blob could not be backed up: $backupError',
      );
    }
  }

  Future<List<PendingMutation>> _importLegacyFile() async {
    final dir = await getApplicationSupportDirectory();
    final file = File('${dir.path}/offline_mutation_queue.json');
    final backup = File('${file.path}.bak');
    File? source = await file.exists() ? file : null;
    source ??= await backup.exists() ? backup : null;
    if (source == null) return const [];

    List<PendingMutation> queue;
    try {
      queue = _decodeQueue(await source.readAsString());
    } on FormatException {
      if (source.path == backup.path || !await backup.exists()) rethrow;
      queue = _decodeQueue(await backup.readAsString());
    } on TypeError {
      if (source.path == backup.path || !await backup.exists()) rethrow;
      queue = _decodeQueue(await backup.readAsString());
    }
    // Persist encrypted data before removing either plaintext copy. If secure storage fails,
    // leave the recoverable legacy files untouched and surface the error to the caller.
    await saveAll(queue);
    await _removeLegacyFiles();
    return queue;
  }

  Future<void> _removeLegacyFiles() async {
    final dir = await getApplicationSupportDirectory();
    for (final suffix in ['', '.bak', '.tmp']) {
      final file = File('${dir.path}/offline_mutation_queue.json$suffix');
      if (await file.exists()) await file.delete();
    }
  }

  @override
  Future<void> saveAll(List<PendingMutation> mutations) async {
    await _storage.write(
      key: key,
      value: jsonEncode(mutations.map((m) => m.toJson()).toList()),
    );
  }
}
