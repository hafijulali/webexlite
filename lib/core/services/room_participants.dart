import 'package:webexapis/webexapis.dart';
import 'package:hive_ce/hive.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'database_capacity.dart';
import '../../init.dart' as app;

class RoomParticipant {
  final String personId;
  final String name;
  final String email;
  const RoomParticipant(
      {required this.personId, required this.name, required this.email});
}

/// A complete room roster, never a directory search or partial page cache.
class RoomParticipants {
  static const ttl = Duration(hours: 8);
  static const _cacheKey = 'roomParticipants.v1';
  static final _inFlight = <({
    WebexApis api,
    Object? box,
    int generation,
    String room
  }),
      Future<List<RoomParticipant>>>{};
  final WebexApis api;
  final DateTime Function() now;
  DateTime? fetchedAt;
  RoomParticipants(this.api, {DateTime Function()? now})
      : now = now ?? DateTime.now;

  /// The roster is a complete, server-rebuildable cache. Preserve the
  /// preexisting oldest-fetched ordering when physical admission is tight.
  @visibleForTesting
  static Future<void> persistRosterCache(Box<dynamic> box,
      Map<String, dynamic> entries, bool Function() isCurrent) async {
    if (!isCurrent()) return;
    try {
      await box.put(_cacheKey, entries);
    } on DatabaseCapacityFailure catch (failure) {
      if (!isCurrent() ||
          (failure.reason !=
                  DatabaseCapacityReason.protectedDataWouldExceedLimit &&
              failure.reason !=
                  DatabaseCapacityReason.activeAppendWouldExceedLimit) ||
          entries.values
              .any((entry) => entry is! Map || entry['fetchedAt'] is! int)) {
        rethrow;
      }
      final budget =
          failure.limit - databaseAppendReserve(failure.limit) - failure.active;
      final oldest = entries.keys.toList()
        ..sort((a, b) {
          final age = (entries[a]['fetchedAt'] as int)
              .compareTo(entries[b]['fetchedAt'] as int);
          return age == 0 ? a.compareTo(b) : age;
        });
      final retained = Map<String, dynamic>.of(entries);
      for (final key in oldest) {
        retained.remove(key);
        try {
          projectedHiveAppend({_cacheKey: retained}, budget);
        } on HiveAppendLimit {
          continue;
        }
        if (isCurrent()) await box.put(_cacheKey, retained);
        return;
      }
      rethrow;
    }
  }

  static RoomParticipant? cachedPeer(
      Box<dynamic>? box, String roomId, String? selfId) {
    if (box == null || selfId == null || selfId.isEmpty || !box.isOpen) {
      return null;
    }
    try {
      final stored = box.get(_cacheKey);
      final people =
          _decode(stored is Map ? stored[roomId] : null, DateTime.now())
              ?.people;
      if (people == null ||
          people.length != 2 ||
          !people.any((person) => person.personId == selfId)) {
        return null;
      }
      return people.singleWhere((person) => person.personId != selfId);
    } catch (_) {
      return null;
    }
  }

  static ({DateTime at, List<RoomParticipant> people})? _decode(
      dynamic value, DateTime now) {
    if (value is! Map ||
        value['fetchedAt'] is! int ||
        value['people'] is! List) {
      return null;
    }
    final milliseconds = value['fetchedAt'] as int;
    final DateTime at;
    try {
      at = DateTime.fromMillisecondsSinceEpoch(milliseconds, isUtc: true);
    } on RangeError {
      return null;
    }
    final age = now.millisecondsSinceEpoch - milliseconds;
    if (age < 0) return null;
    final people = <RoomParticipant>[];
    final ids = <String>{};
    for (final item in value['people'] as List) {
      if (item is! Map ||
          item['personId'] is! String ||
          item['name'] is! String ||
          item['email'] is! String) {
        return null;
      }
      final id = item['personId'] as String;
      final name = item['name'] as String;
      if (id.isEmpty ||
          !ids.add(id) ||
          id.length > 512 ||
          RegExp(r'[\s<>|]').hasMatch(id) ||
          name.trim().isEmpty ||
          RegExp(r'[\r\n\t]').hasMatch(name)) {
        return null;
      }
      people
          .add(RoomParticipant(personId: id, name: name, email: item['email']));
    }
    return (at: at, people: people);
  }

  Future<List<RoomParticipant>> load(String roomId,
      {required bool Function() isCurrent,
      bool refresh = false,
      void Function(List<RoomParticipant>)? onCached}) async {
    final box = app.accountPreferencesDatabase;
    final generation = app.currentAccountGeneration;
    final publishedApi = app.activeWebexApi.value;
    bool current() =>
        generation == app.currentAccountGeneration &&
        identical(publishedApi, app.activeWebexApi.value) &&
        (publishedApi == null || identical(publishedApi, api)) &&
        identical(box, app.accountPreferencesDatabase) &&
        !app.databaseRestoreInProgress.value &&
        !app.databaseRestoreNeedsRecovery;
    if (roomId.isEmpty || !current() || !isCurrent()) {
      throw StateError('Participants unavailable');
    }
    dynamic stored;
    try {
      if (box != null && box.isOpen) stored = box.get(_cacheKey);
    } catch (_) {/* A missing cache must not disable mentions. */}
    final cached = _decode(stored is Map ? stored[roomId] : null, now());
    if (cached != null) {
      if (!current()) throw StateError('Participants unavailable');
      fetchedAt = cached.at;
      onCached?.call(cached.people);
      if (!refresh && now().difference(cached.at) < ttl) return cached.people;
    }
    final key = (api: api, box: box, generation: generation, room: roomId);
    final existing = _inFlight[key];
    if (existing != null) {
      final result = await existing;
      if (!current() || !isCurrent()) {
        throw StateError('Participants unavailable');
      }
      fetchedAt = now().toUtc();
      return result;
    }
    final pending = _fetch(roomId, box, current);
    _inFlight[key] = pending;
    try {
      final result = await pending;
      if (!current() || !isCurrent()) {
        throw StateError('Participants unavailable');
      }
      return result;
    } finally {
      if (identical(_inFlight[key], pending)) _inFlight.remove(key);
    }
  }

  Future<List<RoomParticipant>> _fetch(
      String roomId, dynamic box, bool Function() current) async {
    final endpoint = Uri.parse(
        '${api.apiClient.options.baseUrl.replaceFirst(RegExp(r'/+$'), '')}/memberships');
    var query = <String, dynamic>{'roomId': roomId, 'max': 100};
    final visited = <String>{};
    final people = <String, RoomParticipant>{};
    for (var page = 0; page < 100; page++) {
      if (!current()) throw StateError('Participants unavailable');
      final response = await api.apiClient
          .get('/memberships', queryParams: query)
          .timeout(const Duration(seconds: 8));
      if (!current()) throw StateError('Participants unavailable');
      final status = response.statusCode ?? 0;
      final body = response.data;
      if (status < 200 ||
          status >= 300 ||
          body is! Map ||
          body['items'] is! List) {
        throw StateError('Participants unavailable');
      }
      for (final item in body['items'] as List) {
        if (item is! Map || item['roomId'] != roomId) continue;
        final id = item['personId'];
        final name = item['personDisplayName'];
        final email = item['personEmail'];
        if (id is! String ||
            id.isEmpty ||
            id.length > 512 ||
            RegExp(r'[\s<>|]').hasMatch(id)) {
          continue;
        }
        final address = email is String ? email.trim() : '';
        final label =
            name is String && name.trim().isNotEmpty ? name.trim() : address;
        if (label.isEmpty) continue;
        people.putIfAbsent(
            id,
            () => RoomParticipant(
                personId: id,
                name: label.replaceAll(RegExp(r'[\r\n\t]'), ' '),
                email: address));
      }
      final header = response.headers.value('link');
      final link = header == null
          ? null
          : RegExp(r'<([^>]+)>;\s*rel="next"', caseSensitive: false)
              .firstMatch(header)
              ?.group(1);
      if (link == null) {
        final result = people.values.toList()
          ..sort((a, b) {
            final byName = a.name.toLowerCase().compareTo(b.name.toLowerCase());
            return byName == 0 ? a.email.compareTo(b.email) : byName;
          });
        fetchedAt = now().toUtc();
        // Hive exposes put immediately in memory. Do not await between the
        // ownership check and put, or switch to a newly published account box.
        try {
          if (box != null && box.isOpen && current()) {
            final latest = box.get(_cacheKey);
            final entries = <String, dynamic>{};
            if (latest is Map) {
              for (final entry in latest.entries) {
                final record = _decode(entry.value, now());
                if (entry.key is String && record != null) {
                  entries[entry.key as String] = entry.value;
                }
              }
            }
            entries.remove(roomId);
            entries[roomId] = {
              'fetchedAt': fetchedAt!.millisecondsSinceEpoch,
              'people': [
                for (final person in result)
                  {
                    'personId': person.personId,
                    'name': person.name,
                    'email': person.email,
                  }
              ],
            };
            final keys = entries.keys.toList()
              ..sort((a, b) => (entries[a]['fetchedAt'] as int)
                  .compareTo(entries[b]['fetchedAt'] as int));
            for (final key
                in keys.take(entries.length > 100 ? entries.length - 100 : 0)) {
              entries.remove(key);
            }
            if (current()) await persistRosterCache(box, entries, current);
          }
        } catch (_) {/* Storage failure is only a cache miss next time. */}
        if (!current()) throw StateError('Participants unavailable');
        return result;
      }
      final next = endpoint.resolve(link);
      if (next.origin != endpoint.origin ||
          next.path != endpoint.path ||
          next.userInfo.isNotEmpty ||
          next.hasFragment ||
          next.queryParametersAll['roomId']?.length != 1 ||
          next.queryParameters['roomId'] != roomId ||
          next.queryParametersAll.values.any((values) => values.length != 1) ||
          !visited.add(next.toString())) {
        throw StateError('Participants unavailable');
      }
      query = next.queryParameters;
    }
    // An explicit error is safer than silently claiming a partial roster is all.
    throw StateError('Participants unavailable');
  }
}
