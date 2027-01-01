import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:path/path.dart' as path;
import 'package:hive_ce/hive_ce.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import 'history_storage_guard_native.dart'
    show validateHistoryFile, validateStoredFrameValue;
import 'recovery_profiles.dart'
    show resolveRecoveryProfile, claimRecoveryRoot, releaseRecoveryRoot;
import 'settings_issue.dart';
import 'android_storage_budget.dart';
import 'startup_failure.dart' show StartupBreadcrumbs;

// Migration can temporarily hold both the legacy unread snapshot and its
// room records. Keep the normal compaction trigger below that recovery cap.
const _compactAtBytes = 32 * 1024 * 1024;
const _minReclaimableBytes = 8 * 1024 * 1024;
const _maxCompactBytes = 64 * 1024 * 1024;
const _maxKeys = 32768;
const _scanChunkBytes = 64 * 1024;
const _recordLimit = 40 * 1024 * 1024;
const _physicalScanLimit = 8 * 1024 * 1024 * 1024;
const _scanFrameLimit = 1000000;
const _valueLimit = 2000000;
const _rebuildableKey = 'app_update_ready';

typedef _FrameLocation = ({int offset, int length});
typedef _JournalScan = ({
  int physicalBytes,
  int liveBytes,
  List<_FrameLocation> frames,
  _FrameLocation? rebuildable,
  bool pendingRestore,
});

/// Called after acquiring native storage ownership and before Hive opens settings.
Future<void> recoverSettingsJournal(String directory,
    {int compactAboveBytes = _compactAtBytes,
    int minReclaimableBytes = _minReclaimableBytes,
    bool allowRoutineCompaction = true,
    bool requireExplicitRepair = false}) async {
  final source = File(path.join(directory, 'settings.hive'));
  final original = File('${source.path}.pre-recovery');
  final companion = File('${source.path}c');
  final hasCompanion = await companion.exists();
  if (!await source.exists()) {
    if (!hasCompanion && !await original.exists()) return;
    // An old backup or unfinished Hive compaction has no generation metadata.
    // Readability alone does not establish that it contains the latest login.
    throw const SettingsIssue(SettingsStep.authority, SettingsReason.noPrimary);
  }
  if (hasCompanion && requireExplicitRepair) {
    throw const SettingsIssue(
        SettingsStep.authority, SettingsReason.ambiguousCompanion);
  }
  if (hasCompanion) {
    debugPrint('WebexLite interrupted settings compaction: '
        'main=true companionBytes=${await companion.length()}');
  }
  final journalPath = source.path;
  final physicalBytes = await source.length();
  StartupBreadcrumbs.observeSettingsSize(physicalBytes);
  var repairRequired = hasCompanion || physicalBytes > _maxCompactBytes;
  Directory? staging;
  var step = SettingsStep.admission;
  try {
    if (!repairRequired &&
        (!allowRoutineCompaction || physicalBytes < compactAboveBytes)) {
      try {
        await _validateSettings(directory);
        return;
      } on FormatException {
        // A pending restore or low churn may defer maintenance. Neither makes
        // an inadmissible original safe to open.
        repairRequired = true;
      }
    }
    step = SettingsStep.journalScan;
    final result = await Isolate.run(
        () => _scanJournal(journalPath, enforceLiveLimit: false));
    step = SettingsStep.admission;
    debugPrint(
        'WebexLite settings scan complete: liveKeys=${result.frames.length} liveBytes=${result.liveBytes}');
    final reclaimed = result.physicalBytes - result.liveBytes;
    if (!repairRequired &&
        (reclaimed < minReclaimableBytes ||
            reclaimed * 3 < result.physicalBytes)) {
      try {
        await _validateSettings(directory);
        return;
      } on FormatException {
        // A small number of large stale frames or excess tombstones can need
        // repair even when the total byte savings fall short of the routine gate.
        repairRequired = true;
      }
    }
    if (requireExplicitRepair && repairRequired) {
      final plan = await Isolate.run(() => _planRepair(journalPath, result));
      if (plan.action != SettingsRepairAction.none) throw plan.issue;
      throw const SettingsIssue(
          SettingsStep.admission, SettingsReason.noRepairRequired);
    }
    if (result.liveBytes > _maxCompactBytes) {
      throw SettingsIssue(SettingsStep.admission, SettingsReason.liveLimit,
          bytes: result.liveBytes, limit: _maxCompactBytes);
    }
    final archiveBytes = await original.exists() ? 0 : result.physicalBytes;
    await reserveAndroidStorage(result.liveBytes + archiveBytes, () async {
      step = SettingsStep.stagedWrite;
      final stage = staging =
          await Directory(directory).createTemp('.settings-recovery-');
      final candidate = path.join(stage.path, 'settings.hive');
      final frames = result.frames;
      await Isolate.run(() => _writeCompacted(journalPath, candidate, frames));
      step = SettingsStep.stagedValidation;
      await _validateSettings(stage.path);
      step = SettingsStep.stagedHiveOpen;
      final staged = await Hive.openBox<dynamic>('settings',
          path: stage.path,
          crashRecovery: false,
          compactionStrategy: (_, __) => false);
      await staged.close();
      step = SettingsStep.archive;
      if (!await original.exists()) {
        // Publish the backup before replacing the primary, with no interval
        // where startup has to guess which orphan file was most recent.
        final copy = await source.copy(path.join(stage.path, 'original.hive'));
        await copy.rename(original.path);
      }
      if (hasCompanion) await _preserveCompanion(companion);
      step = SettingsStep.publish;
      await File(candidate).rename(source.path);
    });
  } on AndroidStorageLimit {
    if (repairRequired) {
      throw SettingsIssue(step, SettingsReason.storageIo);
    }
    await _validateSettings(directory);
  } on FileSystemException {
    if (repairRequired || !await source.exists() || await companion.exists()) {
      throw SettingsIssue(step, SettingsReason.storageIo);
    }
    // The optional stage can run out of space. Keep using the original only
    // after confirming it is present and still admissible.
    await _validateSettings(directory);
    debugPrint(
        'WebexLite deferred optional settings compaction after I/O failure');
  } on SettingsIssue {
    rethrow;
  } on FormatException {
    throw SettingsIssue(
        step,
        step == SettingsStep.stagedHiveOpen
            ? SettingsReason.hiveDecode
            : SettingsReason.valueEncoding);
  } on HiveError {
    throw SettingsIssue(step, SettingsReason.hiveDecode);
  } finally {
    if (staging != null) {
      try {
        await staging?.delete(recursive: true);
      } on FileSystemException {
        debugPrint('WebexLite could not remove the settings staging directory');
      }
    }
  }
}

Future<void> _preserveCompanion(File companion) async {
  var sequence = DateTime.now().microsecondsSinceEpoch;
  var archive = File('${companion.path}.interrupted-$sequence');
  while (await archive.exists()) {
    archive = File('${companion.path}.interrupted-${++sequence}');
  }
  await companion.rename(archive.path);
}

/// Read an open journal's physical and live frames under the writer gate.
Future<int> measureLiveHiveBytes(String path, bool encrypted) =>
    Isolate.run(() => _scanJournal(path,
            enforceLiveLimit: false,
            verifyChecksum: !encrypted,
            keyLimit: 100000,
            reportSettingsEntries: false)
        .liveBytes);

_JournalScan _scanJournal(String source,
    {bool enforceLiveLimit = true,
    int physicalLimit = _physicalScanLimit,
    bool verifyChecksum = true,
    int keyLimit = _maxKeys,
    bool reportSettingsEntries = true}) {
  final input = File(source).openSync();
  try {
    final size = input.lengthSync();
    if (size > physicalLimit) {
      throw SettingsIssue(SettingsStep.journalScan, SettingsReason.journalLimit,
          bytes: size, limit: physicalLimit);
    }
    final latest = <Object, _FrameLocation>{};
    var offset = 0;
    var frameCount = 0;
    Never invalid(SettingsReason reason) =>
        throw SettingsIssue(SettingsStep.journalScan, reason, offset: offset);
    while (offset < size) {
      if (++frameCount > _scanFrameLimit) invalid(SettingsReason.journalLimit);
      final header = input.readSync(4);
      if (header.length != 4) invalid(SettingsReason.truncatedFrame);
      final length = _uint32(header);
      if (length < 10) invalid(SettingsReason.malformedFrame);
      if (length > size - offset) invalid(SettingsReason.truncatedFrame);
      final kind = input.readByteSync();
      final Object key;
      final int keyBytes;
      var crc = getCrc32(header);
      if (kind == 0) {
        if (length < 13) invalid(SettingsReason.malformedFrame);
        final bytes = input.readSync(4);
        if (bytes.length != 4) invalid(SettingsReason.truncatedFrame);
        key = _uint32(bytes);
        keyBytes = 5;
        crc = getCrc32(bytes, getCrc32([kind], crc));
      } else if (kind == 1) {
        final count = input.readByteSync();
        if (count < 0 || count > length - 10) {
          invalid(SettingsReason.malformedFrame);
        }
        final bytes = input.readSync(count);
        if (bytes.length != count) invalid(SettingsReason.truncatedFrame);
        try {
          key = utf8.decode(bytes);
        } on FormatException {
          invalid(SettingsReason.malformedFrame);
        }
        keyBytes = 2 + count;
        crc = getCrc32(bytes, getCrc32([kind, count], crc));
      } else {
        invalid(SettingsReason.malformedFrame);
      }
      final payloadBytes = length - 8 - keyBytes;
      if (payloadBytes < 0) invalid(SettingsReason.malformedFrame);
      if (verifyChecksum) {
        var remaining = payloadBytes;
        while (remaining > 0) {
          final count = math.min(remaining, _scanChunkBytes);
          final bytes = input.readSync(count);
          if (bytes.length != count) invalid(SettingsReason.truncatedFrame);
          crc = getCrc32(bytes, crc);
          remaining -= count;
        }
      } else {
        // Hive already opened and checked the catalog with its existing key.
        // This additional pass only accounts for frame lengths.
        input.setPositionSync(offset + length - 4);
      }
      final checksum = input.readSync(4);
      if (checksum.length != 4) invalid(SettingsReason.truncatedFrame);
      if (verifyChecksum && _uint32(checksum) != crc) {
        invalid(SettingsReason.checksum);
      }
      if (payloadBytes == 0) {
        latest.remove(key);
      } else {
        latest[key] = (offset: offset, length: length);
        if (latest.length > keyLimit) invalid(SettingsReason.journalLimit);
      }
      offset += length;
    }

    for (final entry in latest.entries) {
      if (reportSettingsEntries && entry.value.length >= 1024 * 1024) {
        final key = entry.key;
        final group = key is String &&
                (key.startsWith('local-unread-v1:') ||
                    key.startsWith('local-unread-v2:'))
            ? 'local-unread'
            : 'other';
        debugPrint(
            'WebexLite large settings entry group=$group bytes=${entry.value.length}');
      }
    }
    final frames = latest.values.toList()
      ..sort((a, b) => a.offset.compareTo(b.offset));
    final outputBytes = frames.fold<int>(0, (total, f) => total + f.length);
    if (enforceLiveLimit && outputBytes > _maxCompactBytes) {
      throw SettingsIssue(SettingsStep.admission, SettingsReason.liveLimit,
          bytes: outputBytes, limit: _maxCompactBytes);
    }
    return (
      physicalBytes: size,
      liveBytes: outputBytes,
      frames: frames,
      rebuildable: latest[_rebuildableKey],
      pendingRestore: latest.containsKey('pending')
    );
  } finally {
    input.closeSync();
  }
}

void _writeCompacted(
    String source, String candidate, List<_FrameLocation> frames) {
  final input = File(source).openSync();
  try {
    final output = File(candidate).openSync(mode: FileMode.write);
    try {
      for (final frame in frames) {
        input.setPositionSync(frame.offset);
        var remaining = frame.length;
        while (remaining > 0) {
          final count = math.min(remaining, _scanChunkBytes);
          final bytes = input.readSync(count);
          if (bytes.length != count) _invalid();
          output.writeFromSync(bytes);
          remaining -= count;
        }
      }
      output.flushSync();
    } finally {
      output.closeSync();
    }
  } finally {
    input.closeSync();
  }
}

int _uint32(Uint8List bytes) {
  if (bytes.length != 4) _invalid();
  return ByteData.sublistView(bytes).getUint32(0, Endian.little);
}

Never _invalid() => throw const FormatException('Invalid settings frame.');

Future<void> _validateSettings(String directory) async {
  await validateHistoryFile(directory, 'settings',
      fileBytes: _maxCompactBytes,
      recordBytes: _recordLimit,
      maxValues: _valueLimit,
      checkChecksum: true);
}

enum SettingsRepairAction { trim, trimRetainedArchive, clearUpdateStatus, none }

class SettingsRepairPlan {
  const SettingsRepairPlan(this.action, this.issue, this._modified);

  final SettingsRepairAction action;
  final SettingsIssue issue;
  final DateTime _modified;
}

SettingsRepairPlan _planRepair(String journalPath, _JournalScan scan) {
  final file = File(journalPath);
  final modified = file.lastModifiedSync();
  final input = file.openSync();
  _FrameLocation? badUpdate;
  try {
    for (final frame in scan.frames) {
      SettingsIssue? failure;
      if (frame.length > _recordLimit) {
        failure = SettingsIssue(
            SettingsStep.admission, SettingsReason.recordLimit,
            offset: frame.offset, bytes: frame.length, limit: _recordLimit);
      } else {
        input.setPositionSync(frame.offset + 4);
        final body = input.readSync(frame.length - 4);
        if (body.length != frame.length - 4) {
          throw SettingsIssue(
              SettingsStep.journalScan, SettingsReason.truncatedFrame,
              offset: frame.offset);
        }
        try {
          validateStoredFrameValue(body, _valueLimit);
        } on FormatException {
          failure = SettingsIssue(
              SettingsStep.admission, SettingsReason.valueEncoding,
              offset: frame.offset, bytes: frame.length);
        }
      }
      if (failure != null) {
        if (scan.rebuildable != frame) throw failure;
        badUpdate = frame;
      }
    }
  } finally {
    input.closeSync();
  }
  final remaining = scan.liveBytes - (badUpdate?.length ?? 0);
  if (remaining > _maxCompactBytes) {
    throw SettingsIssue(SettingsStep.admission, SettingsReason.liveLimit,
        bytes: remaining, limit: _maxCompactBytes);
  }
  if (badUpdate != null) {
    return SettingsRepairPlan(
        SettingsRepairAction.clearUpdateStatus,
        SettingsIssue(SettingsStep.admission, SettingsReason.rebuildableEntry,
            offset: badUpdate.offset, bytes: badUpdate.length),
        modified);
  }
  if (remaining < scan.physicalBytes) {
    return SettingsRepairPlan(
        SettingsRepairAction.trim,
        SettingsIssue(SettingsStep.admission, SettingsReason.trimRequired,
            bytes: scan.physicalBytes, limit: _maxCompactBytes),
        modified);
  }
  return SettingsRepairPlan(
      SettingsRepairAction.none,
      const SettingsIssue(
          SettingsStep.admission, SettingsReason.noRepairRequired),
      modified);
}

/// Explicit maintenance acquires the same nonblocking profile lock as startup.
/// Neither inspection nor repair opens the primary or the restore-control box.
Future<SettingsRepairPlan> inspectSettingsRepair(String directory,
        {bool compactRollback = false}) =>
    _settingsRepair(directory, compactRollback: compactRollback);

Future<void> applySettingsRepair(String directory, SettingsRepairPlan plan,
        {bool compactRollback = false}) =>
    _settingsRepair(directory,
        confirmed: plan, compactRollback: compactRollback);

Future<SettingsRepairPlan> _settingsRepair(String root,
    {SettingsRepairPlan? confirmed, bool compactRollback = false}) async {
  if (!claimRecoveryRoot(root)) {
    throw const SettingsIssue(
        SettingsStep.writerLock, SettingsReason.writerBusy);
  }
  final lockPath = path.join(root, '.webexlite-storage-writer.lock');
  var step = SettingsStep.writerLock;
  RandomAccessFile? lock;
  Directory? staging;
  try {
    lock = await File(lockPath).open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.exclusive);
    } on FileSystemException catch (error) {
      final conflict = Platform.isWindows
          ? 33
          : Platform.isMacOS
              ? 35
              : 11;
      if (error.osError?.errorCode == conflict) {
        throw const SettingsIssue(
            SettingsStep.writerLock, SettingsReason.writerBusy);
      }
      rethrow;
    }
    final directory = await resolveRecoveryProfile(root);
    step = SettingsStep.restoreFence;
    final fence = path.join(directory, 'restore_control.hive');
    try {
      if (await File('${fence}c').exists() ||
          (await File(fence).exists() &&
              (await Isolate.run(() =>
                      _scanJournal(fence, physicalLimit: 4 * 1024 * 1024)))
                  .pendingRestore)) {
        throw const SettingsIssue(
            SettingsStep.restoreFence, SettingsReason.pendingRestore);
      }
    } on FormatException {
      throw const SettingsIssue(
          SettingsStep.restoreFence, SettingsReason.pendingRestore);
    }
    step = SettingsStep.authority;
    var journal = path.join(directory, 'settings.hive');
    if (await FileSystemEntity.type(journal, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const SettingsIssue(
          SettingsStep.authority, SettingsReason.noPrimary);
    }
    if (await FileSystemEntity.type('${journal}c', followLinks: false) !=
            FileSystemEntityType.notFound ||
        Hive.isBoxOpen('settings')) {
      throw const SettingsIssue(
          SettingsStep.authority, SettingsReason.ambiguousCompanion);
    }
    step = SettingsStep.journalScan;
    Future<_JournalScan> scanAt(String file) =>
        Isolate.run(() => _scanJournal(file, enforceLiveLimit: false));
    var scan = await scanAt(journal);
    Future<SettingsRepairPlan> planAt(String file, _JournalScan result) =>
        Isolate.run(() => _planRepair(file, result));
    var plan = await planAt(journal, scan);
    if (compactRollback && plan.action == SettingsRepairAction.none) {
      final archive = '$journal.pre-recovery';
      if (await FileSystemEntity.type(archive, followLinks: false) ==
          FileSystemEntityType.file) {
        final archived = await scanAt(archive);
        final archivePlan = await planAt(archive, archived);
        if (archivePlan.action == SettingsRepairAction.trim) {
          journal = archive;
          scan = archived;
          plan = SettingsRepairPlan(
              SettingsRepairAction.trimRetainedArchive,
              SettingsIssue(
                  SettingsStep.admission, SettingsReason.archiveTrimRequired,
                  bytes: archived.physicalBytes, limit: _maxCompactBytes),
              archivePlan._modified);
        }
      }
    }
    if (confirmed == null &&
        plan.action != SettingsRepairAction.clearUpdateStatus) {
      return plan;
    }
    if (confirmed != null &&
        (plan.action == SettingsRepairAction.none ||
            confirmed.action != plan.action ||
            confirmed._modified != plan._modified ||
            confirmed.issue.encode() != plan.issue.encode())) {
      throw const SettingsIssue(
          SettingsStep.authority, SettingsReason.changedSinceInspection);
    }

    step = SettingsStep.stagedWrite;
    final stage =
        staging = await Directory(directory).createTemp('.settings-repair-');
    final candidate = path.join(stage.path, 'settings.hive');
    final frames = plan.action == SettingsRepairAction.clearUpdateStatus
        ? scan.frames.where((frame) => frame != scan.rebuildable).toList()
        : scan.frames;
    await Isolate.run(() => _writeCompacted(journal, candidate, frames));
    step = SettingsStep.stagedValidation;
    await _validateSettings(stage.path);
    step = SettingsStep.stagedHiveOpen;
    final staged = await Hive.openBox<dynamic>('settings',
        path: stage.path,
        crashRecovery: false,
        compactionStrategy: (_, __) => false);
    await staged.close();
    // An isolated bad frame isn't enough to offer clearance if the rest of
    // the journal fails Hive decoding. Inspection stops before publication.
    if (confirmed == null) return plan;
    if (plan.action == SettingsRepairAction.trimRetainedArchive) {
      step = SettingsStep.publish;
      await File(candidate).rename(journal);
      return plan;
    }

    step = SettingsStep.archive;
    // A hard link is unavailable in Dart's portable file API. Copy the
    // verified primary before replacing it; insufficient space leaves it intact.
    final firstArchive = '$journal.pre-recovery';
    final previous =
        await FileSystemEntity.type(firstArchive, followLinks: false);
    if (previous != FileSystemEntityType.notFound &&
        previous != FileSystemEntityType.file) {
      throw SettingsIssue(step, SettingsReason.storageIo);
    }
    // The first archive uses the existing authority marker, so a missing
    // primary is still recognized on a later normal launch.
    final archive = File(previous == FileSystemEntityType.notFound
        ? firstArchive
        : '$journal.before-repair-${path.basename(stage.path)}');
    if (await FileSystemEntity.type(archive.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw SettingsIssue(step, SettingsReason.storageIo);
    }
    // With user consent, a lossless trim can retain a validated logical
    // rollback instead of making another copy of gigabytes of stale frames.
    // Clear-entry repairs still keep the exact original, including that entry.
    final saveCompact = compactRollback &&
        plan.action == SettingsRepairAction.trim &&
        scan.liveBytes * 2 < scan.physicalBytes;
    final rollbackFolder =
        await Directory(path.join(stage.path, 'rollback')).create();
    final backup = await File(saveCompact ? candidate : journal)
        .copy(path.join(rollbackFolder.path, 'settings.hive'));
    final expectedBytes = saveCompact ? scan.liveBytes : scan.physicalBytes;
    if (await backup.length() != expectedBytes) {
      throw SettingsIssue(step, SettingsReason.storageIo);
    }
    if (saveCompact) await _validateSettings(rollbackFolder.path);
    final backupFile = await backup.open(mode: FileMode.append);
    try {
      await backupFile.flush();
    } finally {
      await backupFile.close();
    }
    await backup.rename(archive.path);
    step = SettingsStep.publish;
    // Same-filesystem rename leaves either the old primary or the verified
    // candidate in place. A separately verified rollback is already published.
    await File(candidate).rename(journal);
    return plan;
  } on SettingsIssue {
    rethrow;
  } on FileSystemException catch (error) {
    throw SettingsIssue(
        step,
        error.osError?.errorCode == 28
            ? SettingsReason.stagingSpace
            : SettingsReason.storageIo);
  } on FormatException {
    throw SettingsIssue(
        step,
        step == SettingsStep.stagedHiveOpen
            ? SettingsReason.hiveDecode
            : SettingsReason.valueEncoding);
  } on HiveError {
    throw SettingsIssue(step, SettingsReason.hiveDecode);
  } finally {
    try {
      await staging?.delete(recursive: true);
    } on FileSystemException {
      // The candidate may be left for manual review. It is never authoritative.
    } finally {
      try {
        await lock?.close();
      } finally {
        releaseRecoveryRoot(root);
      }
    }
  }
}
