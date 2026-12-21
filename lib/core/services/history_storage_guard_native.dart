import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as path;

import 'history_storage_limits.dart';

// These are the limits of a single admitted history box, independent of the
// Dart heap. Check the Hive CE frame lengths before its lazy index scan can
// allocate a frame buffer, and nested counts before it decodes any value.
const _maxValues = 65536;

Future<HistoryFileUsage> validateHistoryFile(String directory, String name) =>
    Isolate.run(() => _validateHistoryFile(directory, name));

HistoryFileUsage _validateHistoryFile(String directory, String name) {
  final base = path.join(directory, name.toLowerCase());
  final file = File('$base.hive');
  final companion = File('$base.hivec');
  final hasMain = file.existsSync();
  final hasCompanion = companion.existsSync();
  if (hasMain && hasCompanion) {
    // Opening would let Hive delete the companion before validating either.
    throw const FormatException('History has an unfinished compaction.');
  }
  if (!hasMain && !hasCompanion) return (bytes: 0, frames: 0);
  final source = (hasMain ? file : companion).openSync();
  try {
    final size = source.lengthSync();
    if (size > historyFileBytes) {
      throw const FormatException('History store exceeds the read budget.');
    }
    var offset = 0;
    var frames = 0;
    while (offset < size) {
      final header = source.readSync(4);
      if (header.length != 4) {
        throw const FormatException('Truncated history frame.');
      }
      final length = ByteData.sublistView(header).getUint32(0, Endian.little);
      if (length < 9 ||
          length > historyRecordBytes ||
          length > size - offset ||
          ++frames > historyFrameLimit) {
        throw const FormatException('History frame exceeds the read budget.');
      }
      final payload = source.readSync(length - 4);
      if (payload.length != length - 4) {
        throw const FormatException('Truncated history frame.');
      }
      _HistoryFrame(payload).check();
      offset += length;
    }
    return (bytes: size, frames: frames);
  } finally {
    source.closeSync();
  }
}

// The app's existing history stores contain Hive built-in values. Validation
// only walks bytes and lengths. Hive still validates the CRC and reads the data.
class _HistoryFrame {
  _HistoryFrame(this.bytes);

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

  void check() {
    switch (byte()) {
      case 0:
        skip(4);
      case 1:
        skip(byte());
      default:
        _invalid();
    }
    // Tombstones hold only a key. Ignore the final frame checksum here.
    if (remaining != 0) _value(0);
    if (remaining != 0) _invalid();
  }

  void _value(int depth) {
    if (depth > 32 || ++values > _maxValues) _invalid();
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
        if (items > _maxValues - values || items > remaining ~/ 4) _invalid();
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
    if (items > _maxValues - values) _invalid();
    values += items;
    skip(items * width);
  }

  void _children(int items, int depth) {
    if (items > remaining || items > _maxValues - values) _invalid();
    for (var i = 0; i < items; i++) {
      _value(depth + 1);
    }
  }
}
