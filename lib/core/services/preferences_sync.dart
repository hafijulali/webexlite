import 'dart:convert';

enum PreferenceStore { favorites, sections, settings }

/// Empty IDs disable the corresponding store. Refuse ambiguous destinations.
Map<PreferenceStore, String> parsePreferenceStores(Object? config) {
  final stores = <PreferenceStore, String>{};
  final seen = <PreferenceStore>{};
  if (config == null) return stores;
  if (config is! List) throw const FormatException('Invalid stores list.');
  for (final item in config) {
    if (item is! Map || item.length != 1) {
      throw const FormatException('Invalid store entry.');
    }
    final entry = item.entries.single;
    final store = PreferenceStore.values
        .where((candidate) => candidate.name == entry.key)
        .firstOrNull;
    final id = entry.value;
    if (store == null ||
        !seen.add(store) ||
        id is! String ||
        id.trim() != id ||
        id.length > 1024) {
      throw const FormatException('Invalid store configuration.');
    }
    if (id.isEmpty) continue;
    if (stores.containsValue(id)) {
      throw const FormatException('Store destinations must be distinct.');
    }
    stores[store] = id;
  }
  return Map.unmodifiable(stores);
}

/// Immutable changes can be replayed in any order, including after reinstall.
/// Null is a deletion and must be retained in a merged snapshot.
class PreferenceChange {
  const PreferenceChange(this.key, this.value, this.revision, this.device);

  factory PreferenceChange.decode(String text) {
    if (text.length > 8192) throw const FormatException('Record too large.');
    final data = jsonDecode(text);
    if (data
        case {
          'schema': 1,
          'key': final String key,
          'value': final Object? value,
          'revision': final int revision,
          'device': final String device,
        }
        when data.length == 5 &&
            key.isNotEmpty &&
            key.length <= 256 &&
            device.isNotEmpty &&
            device.length <= 128 &&
            revision >= 0 &&
            revision <= 9007199254740991) {
      return PreferenceChange(key, value, revision, device);
    }
    throw const FormatException('Invalid preference record.');
  }

  final String key;
  final Object? value;
  final int revision;
  final String device;

  String encode() => jsonEncode({
        'schema': 1,
        'key': key,
        'value': value,
        'revision': revision,
        'device': device,
      });
}

Map<String, PreferenceChange> mergePreferenceChanges(
    Iterable<PreferenceChange> changes) {
  final result = <String, PreferenceChange>{};
  for (final change in changes) {
    final previous = result[change.key];
    if (previous == null) {
      result[change.key] = change;
      continue;
    }
    final revision = change.revision.compareTo(previous.revision);
    final device = change.device.compareTo(previous.device);
    if (revision > 0 || (revision == 0 && device > 0)) {
      result[change.key] = change;
    } else if (revision == 0 &&
        device == 0 &&
        change.encode() != previous.encode()) {
      throw const FormatException('Conflicting preference record.');
    }
  }
  return result;
}

/// A transport-neutral message reader and writer for an already validated,
/// owner-only Webex space. Callers can skip sync entirely when its ID is blank.
abstract interface class PreferenceSyncTransport {
  Future<List<PreferenceSyncMessage>> read(String roomId);

  Future<void> append(String roomId, String text);
}

class PreferenceSyncMessage {
  const PreferenceSyncMessage({
    required this.id,
    required this.authorId,
    required this.text,
  });

  final String id;
  final String authorId;
  final String text;
}

class PreferenceSyncResult {
  const PreferenceSyncResult(this.changes, this.uploaded);

  final Map<String, PreferenceChange> changes;
  final int uploaded;
}

class PreferenceSyncEngine {
  const PreferenceSyncEngine(this.transport);

  final PreferenceSyncTransport transport;

  Future<PreferenceSyncResult> synchronize({
    required String roomId,
    required String ownerId,
    required String deviceId,
    required Iterable<PreferenceChange> local,
  }) async {
    if (roomId.trim().isEmpty || ownerId.trim().isEmpty) {
      return const PreferenceSyncResult({}, 0);
    }
    if (deviceId.trim().isEmpty) {
      throw const FormatException('Missing preference sync device ID.');
    }

    final remoteMessages = await transport.read(roomId);
    final remote = <PreferenceChange>[];
    for (final message in remoteMessages) {
      if (message.authorId != ownerId ||
          !message.text.startsWith(_recordPrefix)) {
        continue;
      }
      try {
        remote.add(PreferenceChange.decode(
            message.text.substring(_recordPrefix.length)));
      } on FormatException {
        // Ignore unrelated or damaged message records.
      }
    }

    final merged = mergePreferenceChanges([...remote, ...local]);
    final localRecords = {
      for (final change in local)
        '${change.key}\u0000${change.revision}\u0000${change.device}\u0000${change.encode()}'
    };
    var uploaded = 0;
    for (final change in merged.values) {
      final recordKey =
          '${change.key}\u0000${change.revision}\u0000${change.device}\u0000${change.encode()}';
      if (!localRecords.contains(recordKey)) continue;
      final exists = remote.any((previous) =>
          previous.key == change.key &&
          previous.revision == change.revision &&
          previous.device == change.device &&
          previous.encode() == change.encode());
      if (exists) continue;
      await transport.append(roomId, '$_recordPrefix${change.encode()}');
      uploaded++;
    }
    return PreferenceSyncResult(merged, uploaded);
  }
}

const _recordPrefix = 'webexlite-preference-v1:';
