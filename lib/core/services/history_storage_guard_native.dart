import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart' show getCrc32;
import 'package:path/path.dart' as path;

import 'history_storage_limits.dart';

Future<void> quarantineHistoryProjection(String directory, String name) async {
  if (!RegExp(r'^(acct_[a-f0-9]{32}_)?rooms_inbox$').hasMatch(name)) {
    throw ArgumentError('Expected a downloaded rooms projection.');
  }
  final files = [
    for (final suffix in ['hive', 'hivec'])
      File(path.join(directory, '$name.$suffix')),
  ];
  var sequence = DateTime.now().microsecondsSinceEpoch;
  for (final file in files) {
    final type = await FileSystemEntity.type(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) continue;
    if (type != FileSystemEntityType.file) {
      throw const FormatException('Invalid downloaded rooms projection.');
    }
    var destination = '${file.path}.cache-recovery-$sequence';
    while (await FileSystemEntity.type(destination, followLinks: false) !=
        FileSystemEntityType.notFound) {
      destination = '${file.path}.cache-recovery-${++sequence}';
    }
    await file.rename(destination);
  }
}

// These are the limits of a single admitted history box, independent of the
// Dart heap. Check the Hive CE frame lengths before its lazy index scan can
// allocate a frame buffer, and nested counts before it decodes any value.

Future<HistoryFileUsage> validateHistoryFile(
  String directory,
  String name, {
  int fileBytes = legacyHistoryReadBytes,
  int recordBytes = historyRecordBytes,
  int maxValues = 65536,
  int maxFrames = historyFrameLimit,
  bool checkChecksum = false,
  bool measureLiveBytes = false,
}) =>
    Isolate.run(() => _validateHistoryFile(directory, name, fileBytes,
        recordBytes, maxValues, maxFrames, checkChecksum, measureLiveBytes));

HistoryFileUsage _validateHistoryFile(
    String directory,
    String name,
    int fileBytes,
    int recordBytes,
    int maxValues,
    int maxFrames,
    bool checkChecksum,
    bool measureLiveBytes) {
  final base = path.join(directory, name.toLowerCase());
  final file = File('$base.hive');
  final companion = File('$base.hivec');
  final hasMain = file.existsSync();
  final hasCompanion = companion.existsSync();
  if (hasMain && hasCompanion) {
    // Opening would let Hive delete the companion before validating either.
    throw const FormatException('History has an unfinished compaction.');
  }
  if (!hasMain && !hasCompanion) {
    return (bytes: 0, frames: 0, liveBytes: measureLiveBytes ? 0 : null);
  }
  final source = (hasMain ? file : companion).openSync();
  try {
    final size = source.lengthSync();
    if (size > fileBytes) {
      throw const FormatException('History store exceeds the read budget.');
    }
    var offset = 0;
    var frames = 0;
    final live = measureLiveBytes ? <Object, int>{} : null;
    while (offset < size) {
      final header = source.readSync(4);
      if (header.length != 4) {
        throw const FormatException('Truncated history frame.');
      }
      final length = ByteData.sublistView(header).getUint32(0, Endian.little);
      if (length < 9 ||
          length > recordBytes ||
          length > size - offset ||
          ++frames > maxFrames) {
        throw const FormatException('History frame exceeds the read budget.');
      }
      final payload = source.readSync(length - 4);
      if (payload.length != length - 4) {
        throw const FormatException('Truncated history frame.');
      }
      if (checkChecksum) {
        final checksumOffset = payload.length - 4;
        final stored = ByteData.sublistView(payload)
            .getUint32(checksumOffset, Endian.little);
        final computed = getCrc32(
            Uint8List.sublistView(payload, 0, checksumOffset),
            getCrc32(header));
        if (stored != computed) {
          throw const FormatException('Invalid history frame checksum.');
        }
      }
      final frame = _HistoryFrame(payload, maxValues);
      final key = frame.readKey(retain: measureLiveBytes);
      if (live != null && key != null) {
        if (frame.remaining == 0) {
          live.remove(key);
        } else {
          live[key] = length;
        }
      }
      frame.checkValue();
      offset += length;
    }
    return (
      bytes: size,
      frames: frames,
      liveBytes: live?.values.fold<int>(0, (sum, bytes) => sum + bytes),
    );
  } finally {
    source.closeSync();
  }
}

/// Validates one bounded frame after its length and CRC have been checked.
void validateStoredFrameValue(Uint8List frame, int maxValues) {
  final value = _HistoryFrame(frame, maxValues);
  value.readKey(retain: false);
  value.checkValue();
}

// The app's existing history stores contain Hive built-in values. Validation
// only walks bytes and lengths. Hive still validates the CRC and reads the data.
class _HistoryFrame {
  _HistoryFrame(this.bytes, this.maxValues);

  final int maxValues;

  final Uint8List bytes;
  int offset = 0;
  int values = 0;
  int get remaining => bytes.length - 4 - offset;

  Never _invalid() => throw const FormatException('Invalid history value.');

  void skip(int count) {
    if (count > remaining || count < 0) _invalid();
    offset += count;
  }

  int byte() {
    final at = offset;
    skip(1);
    return bytes[at];
  }

  int count() {
    final at = offset;
    skip(4);
    return ByteData.sublistView(bytes, at, at + 4).getUint32(0, Endian.little);
  }

  Object? readKey({required bool retain}) {
    switch (byte()) {
      case 0:
        if (retain) return count();
        skip(4);
        return null;
      case 1:
        final length = byte();
        final start = offset;
        skip(length);
        return retain
            ? utf8.decode(Uint8List.sublistView(bytes, start, offset))
            : null;
      default:
        _invalid();
    }
  }

  void checkValue() {
    // Tombstones hold only a key. Ignore the final frame checksum here.
    if (remaining != 0) _value(0);
    if (remaining != 0) _invalid();
  }

  void _value(int depth) {
    if (depth > 32 || ++values > maxValues) {
      throw const FormatException(
          'Stored value exceeds the complexity budget.');
    }
    switch (byte()) {
      case 0: // null
        return;
      case 1: // int
      case 2: // double
      case 16: // DateTime (legacy)
      case 20: // Duration
        skip(8);
      case 3: // bool
        skip(1);
      case 4: // String
      case 5: // Uint8List
        skip(count());
      case 6: // List<int>
      case 7: // List<double>
      case 13: // Set<int>
      case 14: // Set<double>
        _typedItems(8);
      case 8: // List<bool>
        _typedItems(1);
      case 9: // List<String>
      case 15: // Set<String>
        final items = count();
        if (items > maxValues - values || items > remaining ~/ 4) _invalid();
        values += items;
        for (var i = 0; i < items; i++) {
          skip(count());
        }
      case 10: // List
      case 19: // Set
        _children(count(), depth);
      case 11: // Map (key/value pairs)
        _children(count() * 2, depth);
      case 17: // BigInt
        skip(byte());
      case 18: // DateTime with isUtc
        skip(9);
      default:
        _invalid();
    }
  }

  void _typedItems(int width) {
    final items = count();
    if (items > maxValues - values) _invalid();
    values += items;
    skip(items * width);
  }

  void _children(int items, int depth) {
    if (items > remaining) _invalid();
    if (items > maxValues - values) {
      throw const FormatException(
          'Stored value exceeds the complexity budget.');
    }
    for (var i = 0; i < items; i++) {
      _value(depth + 1);
    }
  }
}
