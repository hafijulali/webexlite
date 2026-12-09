import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:path/path.dart' as path;
import 'package:hive_ce/hive_ce.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import 'history_storage_guard_native.dart' show validateHistoryFile;

// Migration can temporarily hold both the legacy unread snapshot and its
// room records. Keep the normal compaction trigger below that recovery cap.
const _compactAtBytes = 32 * 1024 * 1024;
const _minReclaimableBytes = 8 * 1024 * 1024;
const _maxCompactBytes = 64 * 1024 * 1024;
const _maxKeys = 32768;
const _scanChunkBytes = 64 * 1024;

typedef _FrameLocation = ({int offset, int length});
typedef _JournalScan = ({
  int physicalBytes,
  int liveBytes,
  List<_FrameLocation> frames,
});

/// Called after acquiring native storage ownership and before Hive opens settings.
Future<void> recoverSettingsJournal(String directory,
    {int compactAboveBytes = _compactAtBytes,
    int minReclaimableBytes = _minReclaimableBytes,
    bool allowRoutineCompaction = true}) async {
  final source = File(path.join(directory, 'settings.hive'));
  final original = File('${source.path}.pre-recovery');
  final companion = File('${source.path}c');
  final hasCompanion = await companion.exists();
  final hasSource = await source.exists();
  if (!hasSource && !hasCompanion && !await original.exists()) return;
  if (hasCompanion) {
    debugPrint('WebexLite interrupted settings compaction: '
        'main=$hasSource companionBytes=${await companion.length()}');
  }
  final journal = hasSource ? source : (hasCompanion ? companion : original);
  final journalPath = journal.path;
  final physicalBytes = await journal.length();
  var repairRequired =
      !hasSource || hasCompanion || physicalBytes > _maxCompactBytes;
  Directory? staging;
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
    final result = await Isolate.run(() => _scanJournal(journalPath));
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
    final stage =
        staging = await Directory(directory).createTemp('.settings-recovery-');
    final candidate = path.join(stage.path, 'settings.hive');
    final frames = result.frames;
    await Isolate.run(() => _writeCompacted(journalPath, candidate, frames));
    await _validateSettings(stage.path);
    final staged = await Hive.openBox<dynamic>('settings',
        path: stage.path,
        crashRecovery: false,
        compactionStrategy: (_, __) => false);
    await staged.close();
    if (hasCompanion && hasSource) {
      await _preserveCompanion(companion);
    }
    if (!hasSource) {
      // Keep the original backup or sole companion until the verified primary
      // is published, and retain it as recovery data afterward.
      await File(candidate).rename(source.path);
      if (hasCompanion) await _preserveCompanion(companion);
      return;
    }
    if (await original.exists()) {
      // The original recovery backup remains untouched. Both paths are on
      // the same volume, so rename replaces the current journal atomically.
      await File(candidate).rename(source.path);
      return;
    }
    await source.rename(original.path);
    try {
      await File(candidate).rename(source.path);
    } catch (_) {
      await original.rename(source.path);
      rethrow;
    }
  } on FileSystemException {
    if (repairRequired || !await source.exists() || await companion.exists()) {
      rethrow;
    }
    // The optional stage can run out of space. Keep using the original only
    // after confirming it is present and still admissible.
    await _validateSettings(directory);
    debugPrint(
        'WebexLite deferred optional settings compaction after I/O failure');
  } on FormatException catch (error) {
    final message = error.message;
    const safe = {
      'Invalid settings frame.',
      'Live settings exceed the read budget.',
      'Invalid history value.',
      'Stored value exceeds the complexity budget.',
      'History frame exceeds the read budget.',
    };
    debugPrint(
        'WebexLite settings recovery refused: ${safe.contains(message) ? message : "invalid stored encoding"}');
    rethrow;
  } finally {
    if (staging != null) {
      try {
        await staging.delete(recursive: true);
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

_JournalScan _scanJournal(String source) {
  final input = File(source).openSync();
  try {
    final size = input.lengthSync();
    final latest = <Object, _FrameLocation>{};
    var offset = 0;
    while (offset < size) {
      final header = input.readSync(4);
      final length = _uint32(header);
      if (length < 10 || length > size - offset) _invalid();
      final kind = input.readByteSync();
      final Object key;
      final int keyBytes;
      var crc = getCrc32(header);
      if (kind == 0) {
        final bytes = input.readSync(4);
        key = _uint32(bytes);
        keyBytes = 5;
        crc = getCrc32(bytes, getCrc32([kind], crc));
      } else if (kind == 1) {
        final count = input.readByteSync();
        if (count < 0 || count > length - 10) _invalid();
        final bytes = input.readSync(count);
        if (bytes.length != count) _invalid();
        key = utf8.decode(bytes);
        keyBytes = 2 + count;
        crc = getCrc32(bytes, getCrc32([kind, count], crc));
      } else {
        _invalid();
      }
      final payloadBytes = length - 8 - keyBytes;
      if (payloadBytes < 0) _invalid();
      var remaining = payloadBytes;
      while (remaining > 0) {
        final count = math.min(remaining, _scanChunkBytes);
        final bytes = input.readSync(count);
        if (bytes.length != count) _invalid();
        crc = getCrc32(bytes, crc);
        remaining -= count;
      }
      if (_uint32(input.readSync(4)) != crc) {
        debugPrint('WebexLite settings CRC mismatch at byte $offset of $size');
        _invalid();
      }
      if (payloadBytes == 0) {
        latest.remove(key);
      } else {
        latest[key] = (offset: offset, length: length);
        if (latest.length > _maxKeys) _invalid();
      }
      offset += length;
    }

    for (final entry in latest.entries) {
      if (entry.value.length >= 1024 * 1024) {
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
    if (outputBytes > _maxCompactBytes) {
      debugPrint(
          'WebexLite settings scan over budget: liveKeys=${latest.length} liveBytes=$outputBytes');
      throw const FormatException('Live settings exceed the read budget.');
    }
    return (physicalBytes: size, liveBytes: outputBytes, frames: frames);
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
      recordBytes: 40 * 1024 * 1024,
      maxValues: 2000000);
}
