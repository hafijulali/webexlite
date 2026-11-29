import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

/// Encodes a captured Hive snapshot, without reading live files or doing I/O.
///
/// This is an ordinary, unencrypted ZIP. It can contain account credentials.
/// Each value has an explicit type tag so JSON does not erase Hive value types.
class DatabaseBackupExporter {
  const DatabaseBackupExporter({
    this.maxArchiveBytes = 64 * 1024 * 1024,
    this.maxJsonBytes = 256 * 1024 * 1024,
    this.maxDepth = 100,
  });

  final int maxArchiveBytes;
  final int maxJsonBytes;

  /// Maximum nesting below a top-level Hive key or value (which has depth 0).
  final int maxDepth;

  static final _boxName = RegExp(r'^[a-z0-9_]+$', caseSensitive: false);

  Uint8List encode(Map<String, Map<dynamic, dynamic>> boxes) {
    if (maxArchiveBytes <= 0 || maxJsonBytes <= 0 || maxDepth < 0) {
      _invalid();
    }
    final encodedBoxes = <String, dynamic>{};
    final names = <String>{};
    for (final box in boxes.entries) {
      final match = _boxName.firstMatch(box.key);
      if (match == null ||
          match.end != box.key.length ||
          !names.add(box.key.toLowerCase())) {
        _invalid();
      }
      final entries = <dynamic>[];
      for (final entry in box.value.entries) {
        final key = entry.key;
        if (key is String) {
          if (key.length > 255 || utf8.encode(key).length > 255) _invalid();
        } else if (key is! int || key < 0 || key > 0xffffffff) {
          _invalid();
        }
        entries.add([_encodeValue(key, 0), _encodeValue(entry.value, 0)]);
      }
      encodedBoxes[box.key] = entries;
    }

    // Stream JSON into bounded UTF-8 chunks instead of allocating an unbounded
    // JSON string before checking its byte length.
    final output = _BoundedBytesSink(maxJsonBytes);
    final json = JsonUtf8Encoder().startChunkedConversion(output);
    json.add({
      'format': 'webexlite-database',
      'version': 1,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'boxes': encodedBoxes,
    });
    json.close();
    final bytes = output.takeBytes();
    final archive = Archive()
      ..addFile(ArchiveFile('database.json', bytes.length, bytes));
    final zip = ZipEncoder().encode(archive);
    if (zip.length > maxArchiveBytes) _invalid();
    return Uint8List.fromList(zip);
  }

  List<dynamic> _encodeValue(dynamic value, int depth) {
    if (depth > maxDepth) _invalid();
    if (value == null) return ['null'];
    if (value is bool) return ['bool', value];
    if (value is int) return ['int', value.toString()];
    if (value is double) return ['double', value.toString()];
    if (value is String) return ['string', value];
    if (value is Uint8List) return ['bytes', base64Encode(value)];
    if (value is DateTime) {
      return ['date', value.microsecondsSinceEpoch.toString(), value.isUtc];
    }
    if (value is Int32List) {
      return ['int32list', _encodeList(value, depth)];
    }
    if (value is Int64List) {
      return ['int64list', _encodeList(value, depth)];
    }
    if (value is Float32List) {
      return ['float32list', _encodeList(value, depth)];
    }
    if (value is Float64List) {
      return ['float64list', _encodeList(value, depth)];
    }
    // Other typed data is not part of the portable Hive format. Do not silently
    // turn, for example, a Uint16List into a differently typed ordinary list.
    if (value is TypedData) _invalid();
    if (value is List) return ['list', _encodeList(value, depth)];
    if (value is Map) {
      return [
        'map',
        [
          for (final entry in value.entries)
            [
              _encodeValue(entry.key, depth + 1),
              _encodeValue(entry.value, depth + 1)
            ],
        ],
      ];
    }
    _invalid();
  }

  List<dynamic> _encodeList(List<dynamic> values, int depth) => [
        for (final value in values) _encodeValue(value, depth + 1),
      ];
}

class _BoundedBytesSink implements Sink<List<int>> {
  _BoundedBytesSink(this.limit);

  final int limit;
  final _bytes = BytesBuilder(copy: false);

  @override
  void add(List<int> data) {
    if (data.length > limit - _bytes.length) _invalid();
    _bytes.add(data);
  }

  @override
  void close() {}

  Uint8List takeBytes() => _bytes.takeBytes();
}

Never _invalid() => throw const FormatException(
    'Database backup contains unsupported data or exceeds a safety limit.');
