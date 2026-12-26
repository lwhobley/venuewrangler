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
  /// The stored queue, or null when there is none: nothing was ever saved here, or what was is
  /// damaged for good. An empty list means that everything in it was finished with. Throws when
  /// it cannot be read now but may be later.
  Future<List<PendingMutation>?> loadAll();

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
  Future<List<PendingMutation>?> loadAll() async {
    final file = await _file();
    final backup = File('${file.path}.bak');
    if (!await file.exists() && !await backup.exists()) return null;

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
  Future<List<PendingMutation>?> loadAll() async {
    final String? raw;
    try {
      raw = await _storage.read(key: key);
    } catch (error) {
      // A browser that cannot decrypt it never will: the key it was saved with is gone. Anything
      // else may pass, and the queue is not saved over until it can be read.
      if (!kIsWeb || !'$error'.contains('OperationError')) rethrow;
      debugPrint('Offline queue can no longer be decrypted: $error');
      return null;
    }
    if (raw == null || raw.trim().isEmpty) {
      return migrateLegacyFile ? _importLegacyFile() : null;
    }
    final queue = _tryDecode(raw);
    if (queue == null) {
      await _backUpCorrupt(raw);
    } else if (migrateLegacyFile) {
      await _removeLegacyFiles();
    }
    return queue;
  }

  List<PendingMutation>? _tryDecode(String raw) {
    try {
      return _decodeQueue(raw);
    } on FormatException catch (error) {
      debugPrint('Offline queue is damaged: $error');
    } on TypeError catch (error) {
      debugPrint('Offline queue is damaged: $error');
    }
    return null;
  }

  /// Keeps damaged text under a single `<key>.corrupt.latest` key (best effort) for diagnosis.
  /// The queue itself is left for the next save to replace: another tab may be saving it now.
  Future<void> _backUpCorrupt(String raw) async {
    try {
      await _storage.write(key: '$key.corrupt.latest', value: raw);
    } catch (error) {
      debugPrint('Damaged offline queue could not be backed up: $error');
    }
  }

  Future<List<PendingMutation>?> _importLegacyFile() async {
    final dir = await getApplicationSupportDirectory();
    final path = '${dir.path}/offline_mutation_queue.json';
    String? damaged;
    for (final file in [File(path), File('$path.bak')]) {
      if (!await file.exists()) continue;
      final raw = utf8.decode(await file.readAsBytes(), allowMalformed: true);
      final queue = _tryDecode(raw);
      if (queue == null) {
        damaged ??= raw;
        continue;
      }
      // Persist encrypted data before removing either plaintext copy. If secure storage fails,
      // leave the recoverable legacy files untouched and surface the error to the caller.
      await saveAll(queue);
      await _removeLegacyFiles();
      return queue;
    }
    if (damaged != null) {
      await _backUpCorrupt(damaged);
      await _removeLegacyFiles();
    }
    return null;
  }

  /// Best effort: a file that cannot be deleted now is tried again at the next read.
  Future<void> _removeLegacyFiles() async {
    try {
      final dir = await getApplicationSupportDirectory();
      for (final suffix in ['', '.bak', '.tmp']) {
        final file = File('${dir.path}/offline_mutation_queue.json$suffix');
        if (await file.exists()) await file.delete();
      }
    } catch (error) {
      debugPrint('Old offline queue file could not be removed: $error');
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
