import 'dart:io';
import 'dart:math' as math;

import 'package:hive_ce/hive.dart';

import 'database_capacity.dart';
import 'android_storage_budget.dart';
import 'settings_journal_recovery.dart' show measureLiveHiveBytes;

/// Nominal cap applies to new writes. A verified older journal can still be
/// read within the legacy decoder's separate admission budget.
Future<void> guardHiveOpen(String? directory, String name) async {
  if (directory == null) return;
  final source = File('$directory/$name.hive');
  final companion = File('${source.path}c');
  final active = await source.exists() ? await source.length() : 0;
  if (await companion.exists()) {
    rejectDatabaseGrowth(DatabaseCapacityFailure(
        name, DatabaseCapacityReason.interruptedCompaction,
        active: active,
        projected: active,
        temporary: await companion.length()));
  }
  const legacyReadLimit = 256 * 1024 * 1024;
  if (active > legacyReadLimit) {
    rejectDatabaseGrowth(DatabaseCapacityFailure(
        name, DatabaseCapacityReason.legacyJournalNeedsRecovery,
        active: active, projected: active, limit: legacyReadLimit));
  }
  if (active > activeDatabaseByteLimit) {
    onDatabaseCapacityDiagnostic
        ?.call('Existing journal store=${databaseStoreLabel(name)} '
            'activeBytes=$active limitBytes=$activeDatabaseByteLimit. '
            'Growth requires verified compaction.');
  }
}

/// Serializes physical admission with each actual Hive append or compaction.
/// The application already owns the cross-process profile lock.
class HiveCapacity {
  HiveCapacity(
    this.box, {
    this.limit = activeDatabaseByteLimit,
    int? compactAt,
  })  : _nextCheck = compactAt ?? (limit * 8 ~/ 10),
        _compactAt = compactAt ?? (limit * 8 ~/ 10);

  final BoxBase<dynamic> box;
  final int limit;
  final int _compactAt;
  int _nextCheck;
  Future<void> _tail = Future<void>.value();
  static const _frameReserve = 1024 * 1024;

  int _project(Map<dynamic, dynamic> entries, int budget, int active) {
    if (box.name == 'settings') {
      const frameLimit = 40 * 1024 * 1024;
      for (final entry in entries.entries) {
        try {
          projectedHiveAppend({entry.key: entry.value}, frameLimit);
        } on HiveAppendLimit catch (error) {
          rejectDatabaseGrowth(DatabaseCapacityFailure(
              box.name, DatabaseCapacityReason.protectedDataWouldExceedLimit,
              active: active,
              projected: error.minimumBytes,
              limit: frameLimit));
        }
      }
    }
    return projectedHiveAppend(entries, budget);
  }

  Future<T> _serialize<T>(Future<T> Function() operation) {
    final next = _tail.then((_) => operation());
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return next;
  }

  Future<T> run<T>(
    Future<T> Function() operation, {
    Map<dynamic, dynamic> Function()? values,
    Iterable<dynamic> Function()? deletions,
  }) =>
      _serialize(() async {
        final path = box.path;
        if ((values != null || deletions != null) && path != null) {
          final file = File(path);
          final entries = values?.call();
          final keys = deletions?.call();
          final actual = await file.length();
          int growth;
          try {
            growth = entries != null
                ? _project(entries, limit, actual)
                : (keys?.fold<int>(
                        0,
                        (sum, key) =>
                            sum + 16 + (key is String ? key.length * 3 : 0)) ??
                    0);
          } on HiveAppendLimit catch (error) {
            if (entries == null) rethrow;
            return rejectDatabaseGrowth(DatabaseCapacityFailure(
                box.name, DatabaseCapacityReason.activeAppendWouldExceedLimit,
                active: actual,
                projected: actual + error.minimumBytes,
                limit: limit));
          }
          await _admit(file, actual, growth, deleting: entries == null);
          if (entries != null) {
            int finalGrowth;
            try {
              finalGrowth = _project(entries, growth, actual);
            } on HiveAppendLimit catch (error) {
              finalGrowth = error.minimumBytes;
            }
            if (finalGrowth > growth) {
              rejectDatabaseGrowth(DatabaseCapacityFailure(
                  box.name, DatabaseCapacityReason.activeAppendWouldExceedLimit,
                  active: file.lengthSync(),
                  projected: file.lengthSync() + finalGrowth,
                  limit: limit));
            }
          }
          return reserveAndroidStorage(growth, operation);
        }
        return operation();
      });

  void checkReplacement(Map<dynamic, dynamic> entries) {
    final path = box.path;
    if (path == null) return;
    final bytes = File(path).lengthSync();
    try {
      _project(entries, limit - _reserve, bytes);
    } on HiveAppendLimit catch (error) {
      rejectDatabaseGrowth(DatabaseCapacityFailure(
          box.name, DatabaseCapacityReason.protectedDataWouldExceedLimit,
          active: bytes, projected: error.minimumBytes, limit: limit));
    }
  }

  Future<void> preflightSequence(
          List<Map<dynamic, dynamic>> frames, int tombstoneBytes) =>
      _serialize(() async {
        final path = box.path;
        if (path == null) return;
        final file = File(path);
        final size = await file.length();
        var projected = tombstoneBytes;
        try {
          for (final batch in frames) {
            projected += _project(batch, limit - projected, size);
          }
        } on HiveAppendLimit catch (error) {
          rejectDatabaseGrowth(DatabaseCapacityFailure(
              box.name, DatabaseCapacityReason.protectedDataWouldExceedLimit,
              active: size,
              projected: projected + error.minimumBytes,
              limit: limit));
        }
        await _admit(file, size, projected, deleting: false);
      });

  int get _reserve => databaseAppendReserve(limit);

  Future<void> _admit(File source, int active, int growth,
      {required bool deleting}) async {
    // Keep a small room for tombstones, with proportional headroom in tests.
    final ceiling = deleting ? limit : limit - _reserve;
    if (active + growth < _nextCheck && active + growth <= ceiling) return;
    final temp = File('${source.path}c');
    final tempBytes = await temp.exists() ? await temp.length() : null;
    if (tempBytes != null) {
      rejectDatabaseGrowth(await _failure(source,
          DatabaseCapacityReason.interruptedCompaction, active, growth, null));
    }
    int? live;
    try {
      live = await measureLiveHiveBytes(source.path, box.name == 'accounts');
      final enoughStale = active - live >= math.min(_frameReserve, limit ~/ 16);
      if (live < active && (active + growth > ceiling || enoughStale)) {
        // The same gated, already-open Hive handle only copies live frames.
        // Hive publishes its companion via same-directory rename.
        final before = active;
        await reserveAndroidStorage(live, () async {
          await box.compact();
          await box.flush();
        });
        active = await source.length();
        if (active < before) {
          onDatabaseCapacityDiagnostic
              ?.call('Database compacted store=${databaseStoreLabel(box.name)} '
                  'previousActiveBytes=$before activeBytes=$active '
                  'compactionStagedBytes=$live');
        }
      }
    } on AndroidStorageLimit {
      rethrow;
    } catch (_) {
      // A failed or interrupted compaction must not be followed by an append.
      rejectDatabaseGrowth(await _failure(
          source,
          DatabaseCapacityReason.compactionCouldNotBeValidated,
          active,
          growth,
          live));
    }
    _nextCheck =
        math.max(_compactAt, active + math.min(4 * _frameReserve, limit ~/ 16));
    if (active + growth > ceiling) {
      rejectDatabaseGrowth(await _failure(
          source,
          live + growth > ceiling
              ? DatabaseCapacityReason.protectedDataWouldExceedLimit
              : DatabaseCapacityReason.activeAppendWouldExceedLimit,
          active,
          growth,
          live));
    }
  }

  Future<DatabaseCapacityFailure> _failure(File source,
      DatabaseCapacityReason reason, int active, int growth, int? live) async {
    final temp = File('${source.path}c');
    final basename = source.uri.pathSegments.last;
    var archives = 0;
    var foundArchive = false;
    try {
      await for (final item in source.parent.list(followLinks: false)) {
        if (item is! File) continue;
        final name = item.uri.pathSegments.last;
        if (name == '$basename.pre-recovery' ||
            name.startsWith('$basename.before-repair-') ||
            name.startsWith('${basename}c.interrupted-')) {
          archives += await item.length();
          foundArchive = true;
        }
      }
    } on FileSystemException {
      // Diagnostics must not replace the write refusal itself.
    }
    return DatabaseCapacityFailure(box.name, reason,
        active: active,
        projected: active + growth,
        live: live,
        temporary: await temp.exists() ? await temp.length() : null,
        archive: foundArchive ? archives : null,
        limit: limit);
  }
}
