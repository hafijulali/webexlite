import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:collection/collection.dart';
import 'package:hive_ce/hive.dart';

import 'history_segments.dart';
import 'legacy_database_policy.dart';
import 'protected_database_box.dart';
import 'history_storage.dart';
import '../accounts/account_storage.dart';
import 'database_backup_export.dart';

class _RestoreOwnershipLost implements Exception {
  const _RestoreOwnershipLost();
}

/// Only a complete validated rollback permits removing the durable crash fence.
class DatabaseRestoreFailure extends StateError {
  DatabaseRestoreFailure(super.message, {required this.rolledBack});
  final bool rolledBack;
}

/// Validates and restores the versioned WebexLite database ZIP format.
class DatabaseBackupImporter {
  static const _compressedLimit = 64 * 1024 * 1024;
  static const _expandedLimit = 256 * 1024 * 1024;
  static const _depthLimit = 100;
  static final _boxName = RegExp(r'^[a-z0-9_]+$', caseSensitive: false);
  static final _integer = RegExp(r'^-?(0|[1-9][0-9]*)$');
  bool _restoring = false;

  /// No archive paths are ever extracted, and no database is touched here.
  Map<String, Map<dynamic, dynamic>> decode(Uint8List bytes) {
    if (bytes.length > _compressedLimit) {
      throw const FormatException('Database ZIP exceeds the 64 MiB limit.');
    }
    try {
      // ZipDecoder coalesces duplicate names and eagerly reads symlinks. Inspect
      // the central directory first, while all payloads are still compressed.
      final directory = ZipDirectory()..read(InputMemoryStream(bytes));
      if (directory.filePosition < 0 ||
          directory.numberOfThisDisk != 0 ||
          directory.diskWithTheStartOfTheCentralDirectory != 0 ||
          directory.totalCentralDirectoryEntries != 1 ||
          directory.totalCentralDirectoryEntriesOnThisDisk != 1 ||
          directory.fileHeaders.length != 1) {
        throw const FormatException('ZIP must contain only database.json.');
      }
      final header = directory.fileHeaders.single;
      final file = header.file;
      final mode = (header.externalFileAttributes >> 16) & 0xf000;
      if (header.filename != 'database.json' ||
          file == null ||
          file.filename != 'database.json' ||
          (mode != 0 && mode != 0x8000) ||
          (header.externalFileAttributes & 0x10) != 0 ||
          (header.generalPurposeBitFlag & 1) != 0 ||
          (file.flags & 1) != 0 ||
          header.localHeaderOffset != 0 ||
          (header.compressionMethod != 0 && header.compressionMethod != 8)) {
        throw const FormatException(
            'ZIP member is not a regular database.json file.');
      }
      if (header.uncompressedSize < 0 ||
          header.uncompressedSize > _expandedLimit ||
          file.uncompressedSize != header.uncompressedSize ||
          header.compressedSize > bytes.length ||
          file.compressedSize != header.compressedSize) {
        throw const FormatException('Invalid or oversized database JSON.');
      }
      final archive = ZipDecoder().decodeBytes(bytes, verify: true);
      final entry = archive.single;
      if (!entry.isFile ||
          entry.isSymbolicLink ||
          entry.size > _expandedLimit) {
        throw const FormatException('Invalid database ZIP member.');
      }
      // archive 4.0.9 ignores verify:true. Also avoid .content, whose native
      // decoder can allocate unlimited output when the declared size is false.
      final output = _BoundedOutput(header.uncompressedSize);
      if (header.compressionMethod == 8) {
        Inflate(file.getRawContent(), output: output);
      } else {
        output.writeBytes(file.getRawContent());
      }
      final content = output.getBytes();
      if (content.length != header.uncompressedSize ||
          getCrc32(content) != header.crc32 ||
          getCrc32(content) != entry.crc32) {
        throw const FormatException('Database ZIP size or CRC is invalid.');
      }
      final json = utf8.decode(content);
      _JsonStructureCheck(json).check();
      final envelope = jsonDecode(json);
      if (envelope is! Map ||
          envelope['format'] != 'webexlite-database' ||
          envelope['version'] is! int ||
          !const [1, 2].contains(envelope['version']) ||
          envelope['createdAt'] is! String ||
          !(envelope['createdAt'] as String).endsWith('Z') ||
          DateTime.tryParse(envelope['createdAt'] as String) == null ||
          envelope['boxes'] is! Map) {
        throw const FormatException('Unsupported database backup format.');
      }
      final result = <String, Map<dynamic, dynamic>>{};
      for (final box in (envelope['boxes'] as Map).entries) {
        final name = _normalizeName(box.key);
        if (envelope['version'] == 2 && box.key != name) {
          throw const FormatException('Noncanonical namespace name.');
        }
        if (result.containsKey(name)) {
          throw const FormatException('Duplicate database box.');
        }
        final entries = _decodeEntries(box.value, 0, hiveKeys: true);
        result[name] = entries;
      }
      final v2 = envelope['version'] == 2;
      final fields = {
        'format',
        'version',
        'createdAt',
        'boxes',
        if (v2) 'manifest'
      };
      if (envelope.length != fields.length ||
          !envelope.keys.every(fields.contains) ||
          result.containsKey(DatabaseBackupV2.metadataBox)) {
        throw const FormatException('Unsupported database backup fields.');
      }
      if (v2) {
        final manifest = envelope['manifest'];
        if (manifest is! Map) {
          throw const FormatException('Missing namespace manifest.');
        }
        DatabaseBackupV2.validate(result, manifest,
            allowLegacyDrafts: true, allowLegacyUpdatePreferences: true);
        // Promote only validated, unambiguous portable flags from old V2 ZIPs.
        final quarantinedSettings = result['quarantine_settings']!;
        for (final key
            in DatabaseBackupV2.legacyQuarantinedUpdatePreferenceKeys) {
          if (quarantinedSettings.containsKey(key)) {
            result['settings']![key] = quarantinedSettings.remove(key);
          }
        }
        // Only a fully validated old eleven-store manifest may gain drafts.
        // Partial manifests and unlisted/foreign physical stores failed above.
        final accounts = Map<String, dynamic>.from(manifest['accounts'] as Map);
        for (final uid in accounts.keys) {
          final names = Map<String, dynamic>.from(accounts[uid] as Map);
          if (!names.containsKey('drafts')) {
            final name = AccountStorage.namespace(uid, 'drafts');
            names['drafts'] = name;
            result[name] = <dynamic, dynamic>{};
          }
          accounts[uid] = names;
        }
        final normalized = Map<String, dynamic>.from(manifest)
          ..['accounts'] = accounts;
        DatabaseBackupV2.validate(result, normalized);
        result[DatabaseBackupV2.metadataBox] = {'manifest': normalized};
      }
      return result;
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('Invalid or corrupt database ZIP.');
    }
  }

  /// Restores a coordinator-validated physical store set. Catalog rows and the
  /// selection are written last, through already-open destination box handles
  /// (and therefore with the destination's existing encryption key).
  Future<void> restoreAll(
    Map<String, Map<dynamic, dynamic>> snapshot,
    Map<String, BoxBase<dynamic>> boxes, {
    required String settingsBoxName,
    required String catalogBoxName,
    Map<String, Map<dynamic, dynamic>> historyOriginals = const {},
    void Function()? checkAuthority,
    void Function()? beforePublish,
  }) async {
    if (_restoring) throw StateError('A database restore is already running.');
    _restoring = true;
    final checkpoints = <String, SegmentedHistoryCheckpoint>{};
    final publishedSegments = <String>{};
    var reclaimSegments = false;
    try {
      if (!boxes.containsKey(settingsBoxName) ||
          !boxes.containsKey(catalogBoxName) ||
          boxes.values.any((box) => !box.isOpen) ||
          snapshot.length != boxes.length ||
          !snapshot.keys.every(boxes.containsKey)) {
        throw const FormatException('Incomplete account restore store set.');
      }
      final replacement = {
        for (final entry in snapshot.entries)
          entry.key: _copyMap(entry.value, 0, hiveKeys: true)
      };
      final history = HistorySnapshotBudget();
      final original = {
        for (final entry in boxes.entries)
          entry.key: _copyMap(
              historyOriginals[entry.key] ?? await history.read(entry.value), 0,
              hiveKeys: true)
      };
      for (final entry in boxes.entries) {
        preflightHiveReplacement(entry.value, original[entry.key]!);
        preflightHiveReplacement(entry.value, replacement[entry.key]!);
      }
      const equality = DeepCollectionEquality();
      Map<dynamic, dynamic> protected(
              String name, Map<dynamic, dynamic> data) =>
          name == settingsBoxName
              ? {
                  for (final key in ['accountState', if (useLegacyDatabases) 'Token'])
                    if (data.containsKey(key)) key: data[key]
                }
              : name == catalogBoxName
                  ? data
                  : {};
      final expected = {
        for (final name in [settingsBoxName, catalogBoxName])
          name: _copyMap(protected(name, original[name]!), 0, hiveKeys: true)
      };
      void check() {
        try {
          checkAuthority?.call();
        } catch (_) {
          throw const _RestoreOwnershipLost();
        }
        for (final entry in expected.entries) {
          if (!equality.equals(
              entry.value,
              protected(
                  entry.key, (boxes[entry.key]! as Box<dynamic>).toMap()))) {
            throw const _RestoreOwnershipLost();
          }
        }
      }

      Future<void> mutate(String name, Future<void> Function() action,
          Map<dynamic, dynamic> after, Map<dynamic, dynamic> partial) async {
        check();
        if (expected.containsKey(name)) {
          expected[name] = _copyMap(protected(name, after), 0, hiveKeys: true);
        }
        try {
          await action();
        } catch (_) {
          if (expected.containsKey(name)) {
            final actual =
                protected(name, (boxes[name]! as Box<dynamic>).toMap());
            final allowed = protected(name, partial);
            if (!actual.entries.every((entry) =>
                allowed.containsKey(entry.key) &&
                equality.equals(entry.value, allowed[entry.key]))) {
              throw const _RestoreOwnershipLost();
            }
            expected[name] = _copyMap(actual, 0, hiveKeys: true);
          }
          check();
          rethrow;
        }
        check();
      }

      final order = [
        ...boxes.keys
            .where((name) => name != settingsBoxName && name != catalogBoxName),
        catalogBoxName,
        settingsBoxName,
      ];
      bool ownsRestore() {
        check();
        return true;
      }

      Future<void> replace(String name, Map<dynamic, dynamic> values) async {
        final box = boxes[name]!;
        if (box is SegmentedHistoryBox) {
          check();
          checkpoints[name] = await box.captureRestoreRollback();
          await box.publish(values, replace: true, isCurrent: ownsRestore);
          publishedSegments.add(name);
          check();
          return;
        }
        final before = expected.containsKey(name)
            ? (box as Box<dynamic>).toMap()
            : const <dynamic, dynamic>{};
        await mutate(name, box.clear, {}, before);
        await mutate(name, () => HistorySnapshotBudget.putAll(box, values),
            values, values);
        await mutate(name, box.flush, values, values);
      }

      try {
        check();
        for (final name in order) {
          await replace(name, replacement[name]!);
        }
        check();
        beforePublish?.call();
        check();
        reclaimSegments = true;
      } on _RestoreOwnershipLost {
        throw StateError(
            'Account ownership changed during restore. Further writes '
            'and rollback were stopped to protect the newer account.');
      } catch (_) {
        final failures = <String>[];
        try {
          for (final name in order) {
            try {
              if (boxes[name] is SegmentedHistoryBox) {
                // The prior banks already hold the rollback records. A failed
                // atomic publication needs no rollback for that namespace.
                if (publishedSegments.contains(name)) {
                  check();
                  await checkpoints[name]!.rollback(ownsRestore);
                  check();
                }
              } else {
                await replace(name, original[name]!);
              }
            } on _RestoreOwnershipLost {
              rethrow;
            } catch (_) {
              failures.add(name);
            }
          }
          check();
        } on _RestoreOwnershipLost {
          throw StateError('Account ownership changed during rollback. '
              'Further writes were stopped to protect the newer account.');
        }
        if (failures.isNotEmpty) {
          throw DatabaseRestoreFailure(
              'Account restore and rollback failed. Local data may be incomplete.',
              rolledBack: false);
        }
        reclaimSegments = true;
        throw DatabaseRestoreFailure(
            'Account restore failed; original database data was restored.',
            rolledBack: true);
      }
    } finally {
      for (final checkpoint in checkpoints.values) {
        try {
          await checkpoint.release(reclaim: reclaimSegments);
        } catch (_) {
          // Reclamation is optional after the restore has a known outcome.
        }
      }
      _restoring = false;
    }
  }

  Future<void> restore(
    Map<String, Map<dynamic, dynamic>> snapshot,
    Map<String, Box<dynamic>> boxes, {
    required String settingsBoxName,
    required String tokenKey,
    void Function()? beforeTokenPublish,
  }) async {
    if (_restoring) throw StateError('A database restore is already running.');
    _restoring = true;
    try {
      if (!boxes.containsKey(settingsBoxName) ||
          boxes.values.any((box) => !box.isOpen)) {
        throw StateError('All database boxes must be open before restoring.');
      }
      final settings = boxes[settingsBoxName]!;
      if (settings.get(tokenKey) != null) {
        throw StateError('Sign out before importing a database backup.');
      }
      final replacement = <String, Map<dynamic, dynamic>>{};
      for (final entry in snapshot.entries) {
        final name = _normalizeName(entry.key);
        if (replacement.containsKey(name)) {
          throw const FormatException('Duplicate database box.');
        }
        replacement[name] = _copyMap(entry.value, 0, hiveKeys: true);
      }
      if (replacement.length != boxes.length ||
          !replacement.keys.toSet().containsAll(boxes.keys)) {
        throw const FormatException(
            'Backup must contain the exact known database box set.');
      }
      // Take independent copies before the first await/write. Caller edits to a
      // supplied snapshot cannot affect the validated replacement or rollback.
      final original = {
        for (final entry in boxes.entries)
          entry.key: _copyMap(entry.value.toMap(), 0, hiveKeys: true),
      };
      for (final entry in boxes.entries) {
        preflightHiveReplacement(entry.value, original[entry.key]!);
        preflightHiveReplacement(entry.value, replacement[entry.key]!);
      }
      final incomingSettings = replacement[settingsBoxName]!;
      final hasToken = incomingSettings.containsKey(tokenKey);
      final importedToken = incomingSettings.remove(tokenKey);
      incomingSettings.remove('oauth_pending_login');
      incomingSettings.remove('code_verifier');
      final order = [
        ...boxes.keys.where((name) => name != settingsBoxName),
        settingsBoxName,
      ];
      var publishingToken = false;
      void requireSignedOut() {
        if (settings.get(tokenKey) != null) throw _ConcurrentLogin();
      }

      try {
        for (final name in order) {
          requireSignedOut();
          await boxes[name]!.clear();
          requireSignedOut();
          await boxes[name]!.putAll(replacement[name]!);
          requireSignedOut();
          await boxes[name]!.flush();
          requireSignedOut();
        }
        // Refresh synchronous, process-cached settings only after all stored
        // data is ready, but before publishing credentials to observers.
        beforeTokenPublish?.call();
        requireSignedOut();
        if (hasToken) {
          publishingToken = true;
          await settings.put(tokenKey, importedToken);
          await settings.flush();
        }
      } catch (error) {
        final currentToken = settings.get(tokenKey);
        if (error is _ConcurrentLogin ||
            (currentToken != null &&
                !(publishingToken && currentToken == importedToken))) {
          // Another process/tab can bypass the UI's auth gate. Do not erase
          // that account's token or data in an attempted rollback.
          throw _concurrentLoginError();
        }
        final failures = <String>[];
        var allowPublishedToken = publishingToken;
        void requireRollbackOwnership() {
          final token = settings.get(tokenKey);
          if (token != null &&
              !(allowPublishedToken && token == importedToken)) {
            throw _ConcurrentLogin();
          }
        }

        try {
          for (final name in order.reversed) {
            try {
              requireRollbackOwnership();
              await boxes[name]!.clear();
              // Our own publication may have succeeded before its flush
              // failed. It can be removed, but only until this clear returns.
              if (name == settingsBoxName) allowPublishedToken = false;
              requireRollbackOwnership();
              await boxes[name]!.putAll(original[name]!);
              requireRollbackOwnership();
              await boxes[name]!.flush();
              requireRollbackOwnership();
            } on _ConcurrentLogin {
              rethrow;
            } catch (_) {
              // An awaited write can both fail and allow another login to
              // arrive. Check ownership even on that exceptional boundary.
              requireRollbackOwnership();
              failures.add(name);
            }
          }
        } on _ConcurrentLogin {
          throw _concurrentLoginError();
        }
        if (failures.isNotEmpty) {
          throw StateError('Database restore failed and rollback failed for '
              '${failures.join(', ')}. Local data may be incomplete.');
        }
        throw StateError(
            'Database restore failed; original database data was restored.');
      }
    } finally {
      _restoring = false;
    }
  }

  static StateError _concurrentLoginError() => StateError(
      'Concurrent login detected during database restore. Further import and '
      'rollback writes were stopped to protect the newer account; '
      'local data may be partially restored.');

  static String _normalizeName(dynamic value) {
    if (value is! String || _boxName.firstMatch(value)?.end != value.length) {
      throw const FormatException('Invalid database box name.');
    }
    return value.toLowerCase();
  }

  static void _checkDepth(int depth) {
    if (depth > _depthLimit) {
      throw const FormatException('Database value exceeds the nesting limit.');
    }
  }

  static void _checkHiveKey(dynamic key) {
    if ((key is String &&
            (key.length > 255 || utf8.encode(key).length > 255)) ||
        (key is! String && (key is! int || key < 0 || key > 0xffffffff))) {
      throw const FormatException('Invalid Hive database key.');
    }
  }

  static Map<dynamic, dynamic> _decodeEntries(dynamic entries, int depth,
      {bool hiveKeys = false}) {
    _checkDepth(depth);
    if (entries is! List) {
      throw const FormatException('Invalid database map entries.');
    }
    final result = <dynamic, dynamic>{};
    final encodedKeys = <String>{};
    for (final entry in entries) {
      if (entry is! List || entry.length != 2) {
        throw const FormatException('Invalid database map entry.');
      }
      final key = _decodeValue(entry[0], depth);
      if (hiveKeys) _checkHiveKey(key);
      if (result.containsKey(key) || !encodedKeys.add(jsonEncode(entry[0]))) {
        throw const FormatException('Duplicate database map key.');
      }
      result[key] = _decodeValue(entry[1], depth);
    }
    return result;
  }

  static dynamic _decodeValue(dynamic value, int depth) {
    _checkDepth(depth);
    if (value is! List || value.isEmpty || value[0] is! String) {
      throw const FormatException('Invalid tagged database value.');
    }
    final tag = value[0];
    if (tag == 'null' && value.length == 1) return null;
    if (tag == 'date') {
      if (value.length != 3 || value[1] is! String || value[2] is! bool) {
        throw const FormatException('Invalid tagged database date.');
      }
      final epochString = value[1] as String;
      final epoch = int.tryParse(epochString);
      if (!_integer.hasMatch(epochString) ||
          epoch == null ||
          epoch.toString() != epochString) {
        throw const FormatException('Invalid database date epoch.');
      }
      return DateTime.fromMicrosecondsSinceEpoch(epoch,
          isUtc: value[2] as bool);
    }
    if (value.length != 2) {
      throw const FormatException('Invalid tagged database value arity.');
    }
    final payload = value[1];
    switch (tag) {
      case 'bool':
        if (payload is bool) return payload;
      case 'string':
        if (payload is String) return payload;
      case 'int':
        if (payload is String && _integer.hasMatch(payload)) {
          final integer = int.tryParse(payload);
          if (integer != null && integer.toString() == payload) return integer;
        }
      case 'double':
        if (payload is String) {
          final number = double.tryParse(payload);
          if (number != null && payload.trim() == payload) return number;
        }
      case 'bytes':
        if (payload is String) return base64Decode(payload);
      case 'list':
        if (payload is List) {
          return [for (final item in payload) _decodeValue(item, depth + 1)];
        }
      case 'map':
        return _decodeEntries(payload, depth + 1);
      case 'int32list':
      case 'int64list':
      case 'float32list':
      case 'float64list':
        if (payload is List) {
          final numbers = [
            for (final item in payload) _decodeValue(item, depth + 1)
          ];
          if (tag == 'int32list' || tag == 'int64list') {
            if (numbers.any((number) => number is! int)) break;
            final integers = numbers.cast<int>();
            if (tag == 'int64list') return Int64List.fromList(integers);
            if (integers
                .any((number) => number < -2147483648 || number > 2147483647)) {
              break;
            }
            return Int32List.fromList(integers);
          }
          if (numbers.any((number) => number is! double)) break;
          return tag == 'float32list'
              ? Float32List.fromList(numbers.cast<double>())
              : Float64List.fromList(numbers.cast<double>());
        }
    }
    throw const FormatException(
        'Invalid or unsupported tagged database value.');
  }

  static Map<dynamic, dynamic> _copyMap(Map map, int depth,
      {bool hiveKeys = false}) {
    _checkDepth(depth);
    final result = <dynamic, dynamic>{};
    for (final entry in map.entries) {
      if (hiveKeys) {
        _checkHiveKey(entry.key);
      }
      result[_copyValue(entry.key, depth)] = _copyValue(entry.value, depth);
    }
    return result;
  }

  static dynamic _copyValue(dynamic value, int depth) {
    _checkDepth(depth);
    if (value == null ||
        value is bool ||
        value is String ||
        value is num ||
        value is DateTime) {
      return value;
    }
    if (value is Uint8List) return Uint8List.fromList(value);
    if (value is Int32List) return Int32List.fromList(value);
    if (value is Int64List) return Int64List.fromList(value);
    if (value is Float32List) return Float32List.fromList(value);
    if (value is Float64List) return Float64List.fromList(value);
    if (value is Map) return _copyMap(value, depth + 1);
    if (value is List) {
      return [for (final item in value) _copyValue(item, depth + 1)];
    }
    throw const FormatException('Unsupported database value.');
  }
}

class _ConcurrentLogin {}

/// Bound actual output, not merely the untrusted ZIP header's declared size.
class _BoundedOutput extends OutputMemoryStream {
  _BoundedOutput(this.limit);
  final int limit;
  void _check(int additional) {
    if (additional < 0 || length + additional > limit) {
      throw const FormatException(
          'Database ZIP expands beyond its declared size.');
    }
  }

  @override
  void writeByte(int value) {
    _check(1);
    super.writeByte(value);
  }

  @override
  void writeBytes(List<int> bytes, {int? length}) {
    _check(length ?? bytes.length);
    super.writeBytes(bytes, length: length);
  }

  @override
  void writeStream(InputStream stream) {
    _check(stream.length);
    super.writeStream(stream);
  }
}

/// jsonDecode silently accepts duplicate object keys. Scan syntax first to
/// reject those (including escaped aliases) and excessive parser nesting.
class _JsonStructureCheck {
  _JsonStructureCheck(this.source);
  final String source;
  int position = 0;
  void check() {
    _value(0);
    _space();
    if (position != source.length) _invalid();
  }

  Never _invalid() =>
      throw const FormatException('Invalid database JSON structure.');
  void _space() {
    while (position < source.length && ' \t\r\n'.contains(source[position])) {
      position++;
    }
  }

  String _string() {
    final start = position++;
    while (position < source.length) {
      final char = source[position++];
      if (char == '\\') {
        position++;
      } else if (char == '"') {
        return jsonDecode(source.substring(start, position)) as String;
      }
    }
    return _invalid();
  }

  void _value(int depth) {
    if (depth > 410) _invalid();
    _space();
    if (position >= source.length) _invalid();
    final char = source[position];
    if (char == '"') {
      _string();
      return;
    }
    if (char != '{' && char != '[') {
      final start = position;
      while (position < source.length &&
          !',]} \t\r\n'.contains(source[position])) {
        position++;
      }
      if (start == position) _invalid();
      return;
    }
    final object = char == '{';
    final end = object ? '}' : ']';
    final keys = <String>{};
    position++;
    _space();
    if (position < source.length && source[position] == end) {
      position++;
      return;
    }
    while (true) {
      _space();
      if (object) {
        if (position >= source.length || source[position] != '"') _invalid();
        if (!keys.add(_string())) {
          throw const FormatException('Duplicate database JSON object key.');
        }
        _space();
        if (position >= source.length || source[position++] != ':') _invalid();
      }
      _value(depth + 1);
      _space();
      if (position >= source.length) _invalid();
      final delimiter = source[position++];
      if (delimiter == end) return;
      if (delimiter != ',') _invalid();
    }
  }
}
