import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:collection/collection.dart';
import 'package:cryptography/dart.dart' show DartSha256;
import 'package:hive_ce/hive.dart';
import 'package:path/path.dart' as paths;

import 'database_capacity.dart';
import 'android_storage_budget.dart';
import 'history_segments.dart';
import 'history_storage_guard_native.dart';
import 'history_storage_limits.dart';

SegmentedHistoryBox openSegmentedHistory(String directory, String name,
    Future<BoxBase<dynamic>?> Function() legacy) {
  if (!_NativeHistory._allowedName.hasMatch(name)) {
    throw ArgumentError.value(name, 'name', 'Unknown history namespace');
  }
  return _NativeHistory(directory, name, legacy);
}

typedef _Bank = ({int slot, String revision});

class _Manifest {
  const _Manifest(this.legacy, this.banks);

  /// Null masks a legacy key. Slots 0 and 1 use fixed names, and slot 2
  /// identifies a revision-named bank when both fixed names are occupied.
  final Map<dynamic, _Bank?> banks;
  final bool legacy;
}

typedef _CachedIndex = ({String generation, _Manifest manifest, int cost});

class _NativeHistory implements SegmentedHistoryBox {
  _NativeHistory(String directory, this.name, this._legacy)
      : path = paths.normalize(
            paths.absolute(paths.join(directory, 'history-segments-v1', name)));

  static const _manifestBytes = 4 * 1024 * 1024;
  static const _manifestKeys = 32768;
  static const _maxFiles = _manifestKeys * 2;
  static const _generationBytes = 25;
  static const _indexCacheBytes = 8 * 1024 * 1024;
  static const _indexCacheLimit = 16;
  static final _indexCache = <String, _CachedIndex>{};
  static int _cachedIndexCost = 0;

  static const _dataKey = 'record';
  static const _recoverySlot = 2;
  static final _revisions = Random.secure();
  static final _validRevision = RegExp(r'^[A-Za-z0-9_-]{24}$');
  static final _allowedName = RegExp(
      r'^(acct_[a-f0-9]{32}_)?(rooms|messages|people|calls|meetings|teams|search|webexlite)$');

  /// Hive's registry is keyed by box name, including across different paths.
  /// Serialize same-named namespaces even when an isolated fixture relocates it.
  static final _operations = <String, Future<void>>{};

  // Restore checkpoints protect exact filenames, shared by all handles to the
  // same physical namespace, until the restore coordinator releases them.
  static final _pins = <String, Map<String, int>>{};

  final Future<BoxBase<dynamic>?> Function() _legacy;
  @override
  final String name;
  @override
  final String path;

  @override
  bool isOpen = true;
  @override
  bool get lazy => true;

  File get _manifestFile => File(paths.join(path, 'index.json'));
  String get _stagingName => '${name}_stage';
  File _bankFile(String boxName) => File(paths.join(path, '$boxName.hive'));

  Future<T> _run<T>(Future<T> Function() action,
      {bool requireOpen = true}) async {
    final before = _operations[name] ?? Future<void>.value();
    final result = before.then((_) async {
      if (requireOpen && !isOpen) {
        throw StateError('History namespace is closed.');
      }
      return action();
    });
    final completed =
        result.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    _operations[name] = completed;
    try {
      return await result;
    } finally {
      if (identical(_operations[name], completed)) _operations.remove(name);
    }
  }

  static bool _validKey(dynamic key) =>
      (key is int && key >= 0 && key <= 0xffffffff) ||
      (key is String && utf8.encode(key).length <= 255);

  static String _hex(List<int> bytes) =>
      bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

  String _bankName(dynamic key, _Bank bank) {
    final digest = const DartSha256().hashSync(utf8.encode(jsonEncode(key)));
    final suffix = bank.slot == _recoverySlot
        // Hive normalizes names to lowercase. Decode before encoding as hex
        // so revisions that differ only by case still name distinct banks.
        ? 'g_${_hex(base64Url.decode(bank.revision))}'
        : '${bank.slot}';
    return '${name}_${_hex(digest.bytes)}_$suffix';
  }

  static String _newRevision() =>
      base64UrlEncode(List<int>.generate(18, (_) => _revisions.nextInt(256)));

  void _forgetIndex() {
    _cachedIndexCost -= _indexCache.remove(path)?.cost ?? 0;
  }

  void _rememberIndex(String generation, _Manifest manifest, int bytes) {
    _forgetIndex();
    final cost = bytes + 96 * manifest.banks.length + 128;
    if (cost > _indexCacheBytes) return;
    while (_cachedIndexCost + cost > _indexCacheBytes ||
        _indexCache.length >= _indexCacheLimit) {
      final oldest = _indexCache.keys.first;
      _cachedIndexCost -= _indexCache.remove(oldest)!.cost;
    }
    _indexCache[path] =
        (generation: generation, manifest: manifest, cost: cost);
    _cachedIndexCost += cost;
  }

  Future<_Manifest> _readManifest() async {
    final file = _manifestFile;
    if (!await file.exists()) {
      _forgetIndex();
      return const _Manifest(true, {});
    }
    final handle = await file.open();
    final List<int> bytes;
    final String generation;
    try {
      final length = await handle.length();
      if (length <= _generationBytes || length > _manifestBytes) {
        throw const FormatException('History index has an invalid size.');
      }
      final prefix = await handle.read(_generationBytes);
      if (prefix.length != _generationBytes || prefix.last != 10) {
        throw const FormatException('Invalid history index generation.');
      }
      generation = utf8.decode(prefix.sublist(0, _generationBytes - 1));
      if (!_validRevision.hasMatch(generation)) {
        throw const FormatException('Invalid history index generation.');
      }
      final cached = _indexCache[path];
      if (cached != null && cached.generation == generation) {
        // Every atomic publication gets a new generation. A repeated lookup
        // reads only the fixed-size prefix and its requested data bank.
        _indexCache.remove(path);
        _indexCache[path] = cached;
        return cached.manifest;
      }
      final remaining = length - _generationBytes;
      bytes = await handle.read(remaining + 1);
      if (bytes.length != remaining) {
        throw const FormatException('History index length changed.');
      }
    } finally {
      await handle.close();
    }
    final raw = jsonDecode(utf8.decode(bytes));
    if (raw is! Map ||
        raw['version'] != 1 ||
        raw['legacy'] is! bool ||
        raw['keys'] is! List ||
        (raw['keys'] as List).length > _manifestKeys) {
      throw const FormatException('Invalid history segment index.');
    }
    final banks = <dynamic, _Bank?>{};
    for (final row in raw['keys'] as List) {
      if (row is! List ||
          row.length != 2 ||
          !_validKey(row[0]) ||
          banks.containsKey(row[0])) {
        throw const FormatException('Invalid history segment pointer.');
      }
      final bank = row[1];
      if (bank == null) {
        banks[row[0]] = null;
      } else if (bank is List &&
          bank.length == 2 &&
          bank[0] is int &&
          (bank[0] == 0 || bank[0] == 1 || bank[0] == _recoverySlot) &&
          bank[1] is String &&
          _validRevision.hasMatch(bank[1] as String)) {
        banks[row[0]] = (slot: bank[0] as int, revision: bank[1] as String);
      } else {
        throw const FormatException('Invalid history segment pointer.');
      }
    }
    final manifest = _Manifest(raw['legacy'] as bool, banks);
    _rememberIndex(generation, manifest, bytes.length);
    return manifest;
  }

  List<int> _encodeManifest(_Manifest manifest) {
    if (manifest.banks.length > _manifestKeys) {
      throw const FormatException('History index exceeds its key budget.');
    }
    final encoded = utf8.encode(jsonEncode({
      'version': 1,
      'legacy': manifest.legacy,
      'keys': [
        for (final entry in manifest.banks.entries)
          [
            entry.key,
            if (entry.value case final bank?)
              [bank.slot, bank.revision]
            else
              null,
          ],
      ],
    }));
    if (encoded.length + _generationBytes > _manifestBytes) {
      throw const FormatException('History index exceeds its byte budget.');
    }
    return encoded;
  }

  Future<void> _admitIndex(_Manifest next, List<int> index) async {
    var active = _generationBytes + index.length;
    for (final bank in _committedBanks(next)) {
      final file = _bankFile(bank);
      if (await file.exists()) active += await file.length();
      if (active > historyFileBytes) {
        rejectDatabaseGrowth(DatabaseCapacityFailure(
            name, DatabaseCapacityReason.atomicPublicationNeedsHeadroom,
            active: active - index.length - _generationBytes,
            projected: active));
      }
    }
  }

  Future<bool> _commit(List<int> bytes, bool Function() current) =>
      reserveAndroidStorage(bytes.length + _generationBytes, () async {
        final target = _manifestFile;
        final staging = File('${target.path}.next');
        final generation = _newRevision();
        final handle = await staging.open(mode: FileMode.write);
        try {
          await handle.writeFrom([...ascii.encode(generation), 10]);
          await handle.writeFrom(bytes);
          await handle.flush();
        } finally {
          await handle.close();
        }
        // No async gap between the account fence and atomic pointer publication.
        if (!current()) return false;
        staging.renameSync(target.path);
        return true;
      });

  Future<dynamic> _readBank(dynamic key, _Bank bank) async {
    final boxName = _bankName(key, bank);
    final record = await _readRecord(boxName, key, bank.revision);
    return record[3];
  }

  Future<List> _readRecord(String boxName, dynamic key, String revision) async {
    final usage = await validateHistoryFile(path, boxName,
        fileBytes: historyRecordBytes, maxFrames: 1, checkChecksum: true);
    if (usage.frames != 1) {
      throw const FormatException('Indexed history record is missing.');
    }
    final box = await Hive.openLazyBox<dynamic>(boxName,
        path: path, crashRecovery: false, compactionStrategy: (_, __) => false);
    try {
      final raw = await box.get(_dataKey);
      if (raw is! List ||
          raw.length != 4 ||
          raw[0] != name ||
          raw[1] != key ||
          raw[2] != revision) {
        throw const FormatException(
            'Indexed history record has the wrong scope or revision.');
      }
      return raw;
    } finally {
      await box.close();
    }
  }

  @override
  Future<dynamic> get(dynamic key, {dynamic defaultValue}) => _run(() async {
        final manifest = await _readManifest();
        if (manifest.banks.containsKey(key)) {
          final bank = manifest.banks[key];
          return bank == null ? defaultValue : await _readBank(key, bank);
        }
        if (!manifest.legacy) return defaultValue;
        final box = await _legacy();
        if (box == null) return defaultValue;
        return box is Box<dynamic>
            ? box.get(key, defaultValue: defaultValue)
            : (box as LazyBox<dynamic>).get(key, defaultValue: defaultValue);
      });

  @override
  Future<bool> exists(dynamic key) => _run(() async {
        final manifest = await _readManifest();
        if (manifest.banks.containsKey(key)) {
          return manifest.banks[key] != null;
        }
        return manifest.legacy && (await _legacy())?.containsKey(key) == true;
      });

  @override
  Future<List<dynamic>> logicalKeys({bool includeLegacy = true}) =>
      _run(() async {
        final manifest = await _readManifest();
        final keys = <dynamic>[
          for (final entry in manifest.banks.entries)
            if (entry.value != null) entry.key,
        ];
        if (includeLegacy && manifest.legacy) {
          final old = await _legacy();
          for (final key in old?.keys ?? const []) {
            if (!manifest.banks.containsKey(key)) keys.add(key);
          }
        }
        return keys;
      });

  Set<String> _committedBanks(_Manifest manifest) => {
        for (final entry in manifest.banks.entries)
          if (entry.value case final bank?) _bankName(entry.key, bank),
      };

  bool _isPinned(String bank) => _pins[path]?.containsKey(bank) == true;

  void _pin(Set<String> banks) {
    if (banks.isEmpty) return;
    final pinned = _pins.putIfAbsent(path, () => {});
    for (final bank in banks) {
      pinned.update(bank, (count) => count + 1, ifAbsent: () => 1);
    }
  }

  void _unpin(Set<String> banks) {
    final pinned = _pins[path];
    if (pinned == null) return;
    for (final bank in banks) {
      final count = pinned[bank];
      if (count == null) continue;
      if (count == 1) {
        pinned.remove(bank);
      } else {
        pinned[bank] = count - 1;
      }
    }
    if (pinned.isEmpty) _pins.remove(path);
  }

  bool _bankExists(String bank) =>
      FileSystemEntity.typeSync(_bankFile(bank).path, followLinks: false) !=
          FileSystemEntityType.notFound ||
      FileSystemEntity.typeSync(paths.join(path, '$bank.hivec'),
              followLinks: false) !=
          FileSystemEntityType.notFound;

  _Bank _selectBank(dynamic key, _Bank? active) {
    final revision = _newRevision();
    for (var slot = 0; slot <= _recoverySlot; slot++) {
      final candidate = (slot: slot, revision: revision);
      if (active != null && _sameBankPath(active, candidate)) continue;
      final bank = _bankName(key, candidate);
      // An inactive file left by an interrupted restore may still be needed
      // for recovery. Use a revision name when fixed slots cannot be reused.
      if (!_isPinned(bank) && !_bankExists(bank)) return candidate;
    }
    throw const FormatException(
        'No free history bank. Existing restore data was preserved.');
  }

  static bool _sameBankPath(_Bank first, _Bank? second) =>
      second != null &&
      first.slot == second.slot &&
      (first.slot != _recoverySlot || first.revision == second.revision);

  Future<void> _reclaimDropped(
          _Manifest before, _Manifest after, bool Function() isCurrent) =>
      _reclaim({
        for (final entry in before.banks.entries)
          if (entry.value case final bank?)
            if (!_sameBankPath(bank, after.banks[entry.key]))
              _bankName(entry.key, bank),
      }, isCurrent: isCurrent);

  Future<void> _reclaim(
    Set<String> unreferenced, {
    bool Function()? isCurrent,
  }) async {
    for (final bank in unreferenced) {
      if (_isPinned(bank)) continue;
      final file = _bankFile(bank);
      final companion = File(paths.join(path, '$bank.hivec'));
      try {
        if (await companion.exists() ||
            await FileSystemEntity.type(file.path, followLinks: false) !=
                FileSystemEntityType.file) {
          continue;
        }
        if (isCurrent?.call() == false) return;
        file.deleteSync();
      } catch (_) {
        // Cleanup is best effort once pointers are committed. Even an account
        // check throwing here cannot turn a successful publish into failure.
      }
    }
  }

  @override
  Future<void> publish(Map<dynamic, dynamic> values,
          {bool replace = false, bool Function()? isCurrent}) =>
      _run(() async {
        bool current() => isOpen && (isCurrent?.call() ?? true);
        if (!current() || (!replace && values.isEmpty)) return;
        final old = await _readManifest();
        final banks = <dynamic, _Bank?>{if (!replace) ...old.banks};
        for (final key in values.keys) {
          if (!_validKey(key)) {
            throw const FormatException('Invalid history record key.');
          }
          banks[key] = _selectBank(key, old.banks[key]);
        }
        final next = _Manifest(!replace && old.legacy, banks);
        final index = _encodeManifest(next);
        await Directory(path).create(recursive: true);
        if (values.isEmpty) {
          await _admitIndex(next, index);
          if (await _commit(index, current)) {
            await _reclaimDropped(old, next, current);
          }
          return;
        }
        await _removeUnpublishedStage();
        var usage = await _measureInWorker(path);
        final created = <File>[];
        var committed = false;
        try {
          for (final entry in values.entries) {
            if (!current()) return;
            final bank = banks[entry.key]!;
            final record = [name, entry.key, bank.revision, entry.value];
            final estimate = _admitRecord(record);
            final destination = _bankName(entry.key, bank);
            final projected =
                usage.bytes + estimate + index.length + _generationBytes;
            if (projected > historyFileBytes) {
              rejectDatabaseGrowth(DatabaseCapacityFailure(
                  name, DatabaseCapacityReason.atomicPublicationNeedsHeadroom,
                  active: usage.bytes, projected: projected));
            }
            if (usage.files >= _maxFiles) {
              throw const FormatException(
                  'History namespace exceeds its file budget.');
            }
            final bytes = await reserveAndroidStorage(estimate, () {
              if (!current()) return Future<int?>.value();
              return _stageRecord(
                  entry.key, bank.revision, record, destination, current);
            });
            if (bytes == null) return;
            created.add(_bankFile(destination));
            final actualProjection =
                usage.bytes + bytes + index.length + _generationBytes;
            if (actualProjection > historyFileBytes) {
              rejectDatabaseGrowth(DatabaseCapacityFailure(
                  name, DatabaseCapacityReason.atomicPublicationNeedsHeadroom,
                  active: usage.bytes, projected: actualProjection));
            }
            usage = (bytes: usage.bytes + bytes, files: usage.files + 1);
          }
          committed = await _commit(index, current);
          if (committed) {
            await _reclaimDropped(old, next, current);
          }
        } finally {
          if (!committed) {
            // These files had no older owner and no published index references.
            // Preserve prior inactive files and the legacy journal.
            for (final destination in created) {
              try {
                await destination.delete();
              } on FileSystemException {
                // Disk admission still counts a bank that could not be removed.
              }
            }
            try {
              await _removeUnpublishedStage();
            } on FileSystemException {
              // The fixed staging path is safe to retry on the next write.
            }
          }
        }
      });

  @override
  Future<SegmentedHistoryCheckpoint> captureRestoreRollback() => _run(() async {
        final previous = await _readManifest();
        final banks = _committedBanks(previous);
        final checkpoint = _NativeCheckpoint(
            this, banks, List<int>.unmodifiable(_encodeManifest(previous)));
        _pin(banks);
        return checkpoint;
      });

  Future<void> _removeUnpublishedStage() async {
    for (final extension in ['hive', 'hivec']) {
      final file = File(paths.join(path, '$_stagingName.$extension'));
      if (await file.exists()) await file.delete();
    }
  }

  Future<int?> _stageRecord(dynamic key, String revision, List record,
      String destination, bool Function() current) async {
    final box = await Hive.openLazyBox<dynamic>(_stagingName,
        path: path, crashRecovery: false, compactionStrategy: (_, __) => false);
    try {
      await box.put(_dataKey, record);
      await box.flush();
    } finally {
      await box.close();
    }
    final verified = await _readRecord(_stagingName, key, revision);
    if (!const DeepCollectionEquality().equals(verified, record)) {
      throw const FormatException('History segment verification failed.');
    }
    final staging = _bankFile(_stagingName);
    final size = await staging.length();
    if (!current()) return null;
    if (_bankExists(destination)) {
      throw const FormatException('History bank is already occupied.');
    }
    staging.renameSync(_bankFile(destination).path);
    return size;
  }

  // Keep the isolate closure in a static call frame so it cannot capture a
  // live Hive backend, account fence or legacy callback from a publication.
  static Future<({int bytes, int files})> _measureInWorker(String namespace) =>
      Isolate.run(() => _measure(namespace));

  static ({int bytes, int files}) _measure(String namespace) {
    var bytes = 0;
    var files = 0;
    for (final entity in Directory(namespace).listSync(followLinks: false)) {
      if (entity is! File ||
          (!entity.path.endsWith('.hive') && !entity.path.endsWith('.hivec'))) {
        continue;
      }
      bytes += entity.lengthSync();
      files++;
      if (files > _maxFiles) {
        throw const FormatException(
            'History namespace exceeds its file budget.');
      }
    }
    return (bytes: bytes, files: files);
  }

  /// Conservative builtin-value admission before Hive allocates its frame.
  static int _admitRecord(List record) {
    var bytes = 64;
    var nodes = 0;
    void visit(dynamic value, int depth) {
      if (depth > 32 || ++nodes > 65536) {
        throw const FormatException('History record exceeds its value budget.');
      }
      bytes += 16;
      if (value is String) {
        bytes += value.length * 3;
      } else if (value is Uint8List) {
        bytes += value.length;
      } else if (value is BigInt) {
        bytes += value.bitLength ~/ 3;
      } else if (value is Map) {
        for (final entry in value.entries) {
          visit(entry.key, depth + 1);
          visit(entry.value, depth + 1);
        }
      } else if (value is List || value is Set) {
        for (final item in value as Iterable) {
          visit(item, depth + 1);
        }
      } else if (value != null &&
          value is! num &&
          value is! bool &&
          value is! DateTime &&
          value is! Duration) {
        throw const FormatException('Unsupported history segment value.');
      }
      if (bytes > historyRecordBytes) {
        throw const FormatException('History record exceeds its byte budget.');
      }
    }

    visit(record, 0);
    return bytes;
  }

  @override
  Future<void> mask(Iterable<dynamic> keys, {bool Function()? isCurrent}) =>
      _run(() async {
        bool current() => isOpen && (isCurrent?.call() ?? true);
        if (!current()) return;
        final old = await _readManifest();
        final banks = <dynamic, _Bank?>{...old.banks};
        var changed = false;
        for (final key in keys) {
          if (!_validKey(key)) continue;
          if (old.legacy) {
            if (!banks.containsKey(key) || banks[key] != null) {
              banks[key] = null;
              changed = true;
            }
          } else if (banks.remove(key) != null) {
            changed = true;
          }
        }
        if (!changed) return;
        final next = _Manifest(old.legacy, banks);
        final bytes = _encodeManifest(next);
        await Directory(path).create(recursive: true);
        await _admitIndex(next, bytes);
        if (current() && await _commit(bytes, current)) {
          await _reclaimDropped(old, next, current);
        }
      });

  @override
  Future<void> put(dynamic key, dynamic value) => publish({key: value});
  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) => publish(entries);
  @override
  Future<void> delete(dynamic key) => mask([key]);
  @override
  Future<void> deleteAll(Iterable<dynamic> keys) => mask(keys);
  @override
  Future<int> clear() async {
    final count = (await logicalKeys()).length;
    await publish({}, replace: true);
    return count;
  }

  @override
  Future<void> flush() => _run(() async {});

  @override
  Future<void> close() async {
    isOpen = false;
    await _operations[name];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Use the logical history operations.');
}

class _NativeCheckpoint implements SegmentedHistoryCheckpoint {
  _NativeCheckpoint(this._owner, this._pinned, this._previous);

  final _NativeHistory _owner;
  final Set<String> _pinned;
  final List<int> _previous;
  final _displaced = <String>{};
  bool _rolledBack = false;
  bool _released = false;

  @override
  Future<void> rollback(bool Function() isCurrent) => _owner._run(() async {
        bool current() => _owner.isOpen && isCurrent();
        if (_released || _rolledBack || !current()) return;
        final incoming = _owner._committedBanks(await _owner._readManifest());
        await Directory(_owner.path).create(recursive: true);
        if (current() && await _owner._commit(_previous, current)) {
          _rolledBack = true;
          _displaced.addAll(incoming.difference(_pinned));
        }
      });

  @override
  Future<void> release({required bool reclaim}) => _owner._run(() async {
        if (_released) return;
        _released = true;
        _owner._unpin(_pinned);
        if (reclaim && _owner.isOpen) {
          try {
            final committed =
                _owner._committedBanks(await _owner._readManifest());
            await _owner
                ._reclaim({..._pinned, ..._displaced}.difference(committed));
          } catch (_) {
            // A damaged manifest cannot prove a file is safe to delete.
          }
        }
      }, requireOpen: false);
}
