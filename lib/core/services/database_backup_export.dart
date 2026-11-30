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

  static void validate(Map<String, Map<dynamic, dynamic>> boxes, Map manifest) {
    if (!_keys(manifest, {'accounts', 'quarantine'}) ||
        manifest['accounts'] is! Map ||
        manifest['quarantine'] is! List ||
        !boxes.containsKey('accounts') ||
        !boxes.containsKey('settings')) _invalid();
    final catalog = boxes['accounts']!;
    final declared = manifest['accounts'] as Map;
    if (declared.length != catalog.length ||
        !catalog.keys.every(declared.containsKey)) _invalid();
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
        'authState'
      })) _invalid();
      final record = AccountRecord.fromMap(row);
      if (record.uid != uid ||
          !identities.add((record.webexEnvironment, record.userId))) _invalid();
      final token = row['token'];
      if (token != null &&
          (token is! Map ||
              !_keys(token, {'accessToken', 'refreshToken', 'expiresIn'})))
        _invalid();
      final names = declared[uid];
      if (names is! Map || !_keys(names, AccountStorage.logicalNames))
        _invalid();
      for (final logical in AccountStorage.logicalNames) {
        final name = AccountStorage.namespace(uid, logical);
        if (names[logical] != name || !expected.add(name)) _invalid();
      }
    }
    final quarantine = manifest['quarantine'] as List;
    if (quarantine.length != legacyNames.length ||
        quarantine.toSet().length != quarantine.length ||
        !quarantine.every(legacyNames.contains)) _invalid();
    for (final logical in quarantine) {
      expected.add('quarantine_$logical');
    }
    if (boxes.length != expected.length || !boxes.keys.every(expected.contains))
      _invalid();
    final settings = boxes['settings']!;
    if (settings.keys.any((key) =>
        key != 'accountState' &&
        key != restoreIntentKey &&
        !devicePreferenceKeys.contains(key))) _invalid();
    final rawState = settings['accountState'];
    if (rawState is! Map ||
        !_keys(rawState, {
          'schemaVersion',
          'activeUid',
          'selectionRevision',
          'catalogRevision'
        })) _invalid();
    final state = AccountState.fromMap(rawState);
    final intent = settings[restoreIntentKey];
    if (intent != null &&
        (intent is! Map ||
            !_keys(intent, {'schemaVersion', 'preferredUid'}) ||
            intent['schemaVersion'] != 1 ||
            (intent['preferredUid'] != null &&
                !catalog.containsKey(intent['preferredUid'])))) _invalid();
    if (state.activeUid != null) {
      final selected = catalog[state.activeUid];
      if (selected is! Map ||
          AccountRecord.fromMap(selected).authState !=
              AccountAuthState.signedIn) _invalid();
    }
    final quarantinedSettings = boxes['quarantine_settings']!;
    if (quarantinedSettings.keys.any((key) =>
        transientKeys.contains(key) ||
        key == 'accountState' ||
        key == quarantineSettingsKey ||
        key == restoreIntentKey ||
        devicePreferenceKeys.contains(key))) _invalid();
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

Never _invalid() => throw const FormatException(
    'Database backup contains unsupported data or exceeds a safety limit.');
