import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

import '../accounts/account_model.dart';
import '../accounts/account_storage.dart';

/// The reserved entry transports envelope metadata through the existing logical
/// snapshot API. It is never written as a Hive box or included in ZIP box data.
class DatabaseBackupV2 {
  static const metadataBox = '__webexlite_backup_v2__';
  static const quarantineSettingsKey = 'legacy_quarantine_settings_v2';
  static const restoreIntentKey = 'accountRestoreIntent';
  // Historical V2 exports quarantined these two portable preferences.
  static const legacyQuarantinedUpdatePreferenceKeys = <String>{
    'app_update_automatic_checks',
    'app_update_automatic_downloads',
  };
  static const legacyNames = <String>{
    'settings',
    'currentuser',
    'block',
    'people',
    'search',
    'rooms',
    'messages',
    'meetings',
    'calls',
    'favorites',
    'webexlite',
  };
  static const devicePreferenceKeys = <String>{
    'AppTheme',
    'LandingPage',
    'Material3',
    'FontSize',
    'MaxItems',
    'MessageOverlay',
    'Subtitle',
    'CacheExpiryTime',
    ...legacyQuarantinedUpdatePreferenceKeys,
  };
  static const transientKeys = <String>{
    'Token',
    'oauth_pending_login',
    'code_verifier',
    '__account_journal__',
  };
  static Map<String, dynamic> manifestFor(Iterable<String> uids) => {
        'accounts': {for (final uid in uids) uid: AccountStorage.namesFor(uid)},
        'quarantine': legacyNames.toList(),
      };

  static bool isSnapshot(Map<String, Map<dynamic, dynamic>> boxes) =>
      boxes.containsKey(metadataBox);

  static Map<String, dynamic> manifestOf(
      Map<String, Map<dynamic, dynamic>> boxes) {
    final metadata = boxes[metadataBox];
    if (metadata == null ||
        !_keys(metadata, {'manifest'}) ||
        metadata['manifest'] is! Map) {
      _invalid();
    }
    return Map<String, dynamic>.from(metadata['manifest'] as Map);
  }

  static bool _keys(Map value, Set<String> keys) =>
      value.length == keys.length && value.keys.every(keys.contains);

  static void validate(Map<String, Map<dynamic, dynamic>> boxes, Map manifest,
      {bool allowLegacyDrafts = false,
      bool allowLegacyUpdatePreferences = false}) {
    if (!_keys(manifest, {'accounts', 'quarantine'}) ||
        manifest['accounts'] is! Map ||
        manifest['quarantine'] is! List ||
        !boxes.containsKey('accounts') ||
        !boxes.containsKey('settings')) {
      _invalid();
    }
    final catalog = boxes['accounts']!;
    final declared = manifest['accounts'] as Map;
    if (declared.length != catalog.length ||
        !catalog.keys.every(declared.containsKey)) {
      _invalid();
    }
    final expected = <String>{'settings', 'accounts'};
    final identities = <(String, String)>{};
    for (final entry in catalog.entries) {
      if (entry.key is! String || entry.value is! Map) _invalid();
      final uid = entry.key as String;
      if (uid.length != 36) _invalid();
      validateAccountUid(uid);
      final row = entry.value as Map;
      if (!_keys(row, {
        'schemaVersion',
        'uid',
        'webexEnvironment',
        'userId',
        'userEmail',
        'displayName',
        'token',
        'credentialRevision',
        if (row.containsKey('notificationEpoch')) 'notificationEpoch',
        if (row.containsKey('requiresAppLoginSecret')) 'requiresAppLoginSecret',
        'authState'
      })) {
        _invalid();
      }
      final record = AccountRecord.fromMap(row);
      if (record.uid != uid ||
          !identities.add((record.webexEnvironment, record.userId))) {
        _invalid();
      }
      final token = row['token'];
      if (token != null &&
          (token is! Map ||
              !_keys(token, {'accessToken', 'refreshToken', 'expiresIn'}))) {
        _invalid();
      }
      final names = declared[uid];
      final oldNames = AccountStorage.logicalNames.difference({'drafts'});
      if (names is! Map ||
          (!_keys(names, AccountStorage.logicalNames) &&
              !(allowLegacyDrafts && _keys(names, oldNames)))) {
        _invalid();
      }
      for (final logical in names.keys.cast<String>()) {
        final name = AccountStorage.namespace(uid, logical);
        if (names[logical] != name || !expected.add(name)) _invalid();
      }
    }
    final quarantine = manifest['quarantine'] as List;
    if (quarantine.length != legacyNames.length ||
        quarantine.toSet().length != quarantine.length ||
        !quarantine.every(legacyNames.contains)) {
      _invalid();
    }
    for (final logical in quarantine) {
      expected.add('quarantine_$logical');
    }
    if (boxes.length != expected.length || !boxes.keys.every(expected.contains)) {
      _invalid();
    }
    final settings = boxes['settings']!;
    if (settings.keys.any((key) =>
        key != 'accountState' &&
        key != restoreIntentKey &&
        !devicePreferenceKeys.contains(key))) {
      _invalid();
    }
    final rawState = settings['accountState'];
    if (rawState is! Map ||
        !_keys(rawState, {
          'schemaVersion',
          'activeUid',
          'selectionRevision',
          'catalogRevision'
        })) {
      _invalid();
    }
    final state = AccountState.fromMap(rawState);
    final intent = settings[restoreIntentKey];
    if (intent != null &&
        (intent is! Map ||
            !_keys(intent, {'schemaVersion', 'preferredUid'}) ||
            intent['schemaVersion'] != 1 ||
            (intent['preferredUid'] != null &&
                !catalog.containsKey(intent['preferredUid'])))) {
      _invalid();
    }
    if (state.activeUid != null) {
      final selected = catalog[state.activeUid];
      if (selected is! Map ||
          AccountRecord.fromMap(selected).authState !=
              AccountAuthState.signedIn) {
        _invalid();
      }
    }
    final quarantinedSettings = boxes['quarantine_settings']!;
    if (quarantinedSettings.keys.any((key) =>
        transientKeys.contains(key) ||
        key == 'accountState' ||
        key == quarantineSettingsKey ||
        key == restoreIntentKey ||
        (devicePreferenceKeys.contains(key) &&
            !(allowLegacyUpdatePreferences &&
                legacyQuarantinedUpdatePreferenceKeys.contains(key) &&
                quarantinedSettings[key] is bool &&
                !settings.containsKey(key))))) {
      _invalid();
    }
  }
}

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

  /// Repackages an existing logical backup for JSON inspection, without reading
  /// live databases or changing the single-file backup/import format.
  Uint8List encodeJsonFilesFromBackup(Uint8List bytes) {
    if (maxArchiveBytes <= 0 ||
        maxJsonBytes <= 0 ||
        maxDepth < 0 ||
        bytes.length > maxArchiveBytes) {
      _invalid();
    }
    try {
      final directory = ZipDirectory()..read(InputMemoryStream(bytes));
      if (directory.fileHeaders.length != 1 ||
          directory.totalCentralDirectoryEntries != 1) {
        _invalid();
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
          header.uncompressedSize < 0 ||
          header.uncompressedSize > maxJsonBytes ||
          file.uncompressedSize != header.uncompressedSize ||
          header.compressedSize > bytes.length ||
          file.compressedSize != header.compressedSize ||
          !const [0, 8].contains(header.compressionMethod)) {
        _invalid();
      }
      final archive = ZipDecoder().decodeBytes(bytes, verify: true);
      if (archive.length != 1 ||
          !archive.single.isFile ||
          archive.single.isSymbolicLink) {
        _invalid();
      }
      final output = _BackupJsonOutput(header.uncompressedSize);
      if (header.compressionMethod == 8) {
        Inflate(file.getRawContent(), output: output);
      } else {
        output.writeBytes(file.getRawContent());
      }
      final content = output.getBytes();
      if (content.length != header.uncompressedSize ||
          getCrc32(content) != header.crc32) {
        _invalid();
      }
      final envelope = jsonDecode(utf8.decode(content));
      if (envelope is! Map<String, dynamic> ||
          envelope['format'] != 'webexlite-database' ||
          envelope['version'] is! int ||
          !const [1, 2].contains(envelope['version']) ||
          envelope['createdAt'] is! String ||
          !(envelope['createdAt'] as String).endsWith('Z') ||
          DateTime.tryParse(envelope['createdAt'] as String) == null ||
          envelope['boxes'] is! Map ||
          (envelope['version'] == 2 && envelope['manifest'] is! Map)) {
        _invalid();
      }
      final fields = {
        'format',
        'version',
        'createdAt',
        'boxes',
        if (envelope['version'] == 2) 'manifest'
      };
      if (envelope.length != fields.length ||
          !envelope.keys.every(fields.contains)) {
        _invalid();
      }
      final boxes = envelope['boxes'] as Map;
      final names = <String>{};
      for (final box in boxes.entries) {
        final name = box.key;
        if (name is! String ||
            !_boxName.hasMatch(name) ||
            _boxName.firstMatch(name)!.end != name.length ||
            !names.add(name.toLowerCase()) ||
            box.value is! List) {
          _invalid();
        }
        for (final entry in box.value as List) {
          if (entry is! List || entry.length != 2) _invalid();
          _validateTaggedJson(entry[0], 0);
          _validateTaggedJson(entry[1], 0);
        }
      }
      final metadata = Map<String, dynamic>.from(envelope)..remove('boxes');
      final result = Archive();
      var remaining = maxJsonBytes;
      void add(String path, Map<String, dynamic> data) {
        final sink = _BoundedBytesSink(remaining);
        final encoder = JsonUtf8Encoder('  ').startChunkedConversion(sink);
        encoder.add(data);
        encoder.close();
        final json = sink.takeBytes();
        remaining -= json.length;
        result.addFile(ArchiveFile(path, json.length, json));
      }

      add('manifest.json', {
        ...metadata,
        'databases': {
          for (final name in boxes.keys) name: 'databases/$name.json',
        }
      });
      for (final box in boxes.entries) {
        add('databases/${box.key}.json', {
          ...metadata,
          'boxes': {box.key: box.value}
        });
      }
      final zip = ZipEncoder().encode(result);
      if (zip.length > maxArchiveBytes) _invalid();
      return Uint8List.fromList(zip);
    } catch (_) {
      _invalid();
    }
  }

  void _validateTaggedJson(dynamic value, int depth) {
    if (depth > maxDepth || value is! List || value.isEmpty) _invalid();
    final tag = value[0];
    if (tag == 'null') {
      if (value.length != 1) _invalid();
      return;
    }
    if (tag == 'date') {
      if (value.length != 3 || value[1] is! String || value[2] is! bool) {
        _invalid();
      }
      return;
    }
    if (value.length != 2) _invalid();
    if (tag == 'bool') {
      if (value[1] is! bool) _invalid();
    } else if (const ['int', 'double', 'string', 'bytes'].contains(tag)) {
      if (value[1] is! String) _invalid();
    } else if (const [
      'list',
      'int32list',
      'int64list',
      'float32list',
      'float64list'
    ].contains(tag)) {
      if (value[1] is! List) _invalid();
      for (final child in value[1] as List) {
        _validateTaggedJson(child, depth + 1);
      }
    } else if (tag == 'map') {
      if (value[1] is! List) _invalid();
      for (final entry in value[1] as List) {
        if (entry is! List || entry.length != 2) _invalid();
        _validateTaggedJson(entry[0], depth + 1);
        _validateTaggedJson(entry[1], depth + 1);
      }
    } else {
      _invalid();
    }
  }

  Uint8List encode(Map<String, Map<dynamic, dynamic>> boxes) {
    if (maxArchiveBytes <= 0 || maxJsonBytes <= 0 || maxDepth < 0) {
      _invalid();
    }
    final v2 = DatabaseBackupV2.isSnapshot(boxes);
    final manifest = v2 ? DatabaseBackupV2.manifestOf(boxes) : null;
    final payload = {...boxes}..remove(DatabaseBackupV2.metadataBox);
    if (manifest != null) DatabaseBackupV2.validate(payload, manifest);
    final encodedBoxes = <String, dynamic>{};
    final names = <String>{};
    for (final box in payload.entries) {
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
      'version': v2 ? 2 : 1,
      'createdAt': DateTime.now().toUtc().toIso8601String(),
      'boxes': encodedBoxes,
      if (manifest != null) 'manifest': manifest,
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

class _BackupJsonOutput extends OutputMemoryStream {
  _BackupJsonOutput(this.limit);
  final int limit;
  void _check(int count) {
    if (count < 0 || count > limit - length) _invalid();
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

Never _invalid() => throw const FormatException(
    'Database backup contains unsupported data or exceeds a safety limit.');
