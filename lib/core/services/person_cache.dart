import 'dart:convert';

import 'package:hive_ce/hive.dart';
import 'package:webexapis/webexapis.dart';

import '../../init.dart' as app;

class PersonCacheEntry {
  const PersonCacheEntry(this.data, this.isFresh);
  final Map<String, dynamic> data;
  final bool isFresh;
}

/// Account-owned person rows stay raw maps so existing local search can use them.
/// Freshness metadata deliberately has no person ID and cannot become a hit.
class PersonCache {
  PersonCache(this.api, {DateTime Function()? now})
      : now = now ?? DateTime.now,
        _generation = app.currentAccountGeneration,
        _people = app.peopleDatabase,
        _users = app.currentUserDatabase,
        _activeApi = app.activeWebexApi.value;

  static const ttl = Duration(hours: 8);
  static const _timesKey = '_personCacheTimes.v1';
  static final _requests = Expando<Map<String, Future<Map<String, dynamic>>>>();
  final WebexApis api;
  final DateTime Function() now;
  final int _generation;
  final Box<dynamic>? _people;
  final Box<dynamic>? _users;
  final WebexApis? _activeApi;

  bool get _active =>
      _generation == app.currentAccountGeneration &&
      identical(_people, app.peopleDatabase) &&
      identical(_users, app.currentUserDatabase) &&
      identical(_activeApi, app.activeWebexApi.value) &&
      (_activeApi == null || identical(_activeApi, api)) &&
      !app.databaseRestoreInProgress.value &&
      !app.databaseRestoreNeedsRecovery;

  static String _email(String value) => value.trim().toLowerCase();

  static Iterable<String> _emails(Map<String, dynamic> row) sync* {
    if (row['email'] is String) yield _email(row['email'] as String);
    final values = row['emails'];
    if (values is List) {
      yield* values.whereType<String>().map(_email);
    }
  }

  String? _selfId() {
    final coordinator = app.accountCoordinator;
    final context = coordinator?.currentContext;
    return context != null &&
            coordinator?.legacyMode == false &&
            coordinator?.activeUid == context.uid &&
            context.account.uid == context.uid &&
            identical(context.api, api)
        ? context.account.userId
        : null;
  }

  Map<String, dynamic>? _validated(dynamic value,
      {String? email, String? personId, required bool self}) {
    if (value is! Map) return null;
    Map<String, dynamic> row;
    try {
      row = Map<String, dynamic>.from(value);
    } catch (_) {
      return null;
    }
    final id = row['id'];
    if (id is! String || id.trim().isEmpty) return null;
    if (personId != null && id != personId) return null;
    if (email != null && !_emails(row).contains(_email(email))) return null;
    if (self && _selfId() != null && id != _selfId()) return null;
    for (final field in [
      'displayName',
      'title',
      'type',
      'nickName',
      'orgId',
      'created',
      'lastActivity'
    ]) {
      if (row[field] != null && row[field] is! String) return null;
    }
    if (row['emails'] != null && row['emails'] is! List) return null;
    return row;
  }

  PersonCacheEntry? read({String? email, String? personId, bool self = false}) {
    if (!_active || (!self && email == null && personId == null)) return null;
    final box = self ? _users : _people;
    final keys = self
        ? ['me']
        : [if (personId != null) personId, if (email != null) _email(email)];
    try {
      if (box == null || !box.isOpen) return null;
      final times = box.get(_timesKey);
      for (final key in keys) {
        final row = _validated(box.get(key),
            email: email, personId: personId, self: self);
        if (row == null) continue;
        final at = times is Map ? times[key] : null;
        final age = at is int ? now().millisecondsSinceEpoch - at : -1;
        return PersonCacheEntry(row, age >= 0 && age < ttl.inMilliseconds);
      }
    } catch (_) {/* Missing or malformed storage is a cache miss. */}
    return null;
  }

  Future<Map<String, dynamic>> load(
      {String? email,
      String? personId,
      bool self = false,
      bool force = false,
      bool Function()? isCurrent}) async {
    bool current() => _active && (isCurrent?.call() ?? true);
    if (!current() || (!self && email == null && personId == null)) {
      throw StateError('Person unavailable');
    }
    final cached = read(email: email, personId: personId, self: self);
    if (!force && cached?.isFresh == true) return cached!.data;
    final box = self ? _users : _people;
    final requests = _requests[api] ??= {};
    final key = jsonEncode([
      _generation,
      identityHashCode(box),
      self ? 'me' : personId ?? _email(email!),
    ]);
    final response = await requests.putIfAbsent(key, () async {
      try {
        if (self) return await api.getMe();
        if (personId != null) return await api.getPerson(personId);
        return await api.getPeople(email: _email(email!));
      } finally {
        requests.remove(key);
      }
    });
    if (!current()) throw StateError('Person unavailable');
    Map<String, dynamic>? person;
    if (self || personId != null) {
      person =
          _validated(response, email: email, personId: personId, self: self);
    } else if (response['items'] is List) {
      for (final item in response['items'] as List) {
        person = _validated(item, email: email, self: false);
        if (person != null) break;
      }
    }
    if (person == null) throw StateError('Person unavailable');
    try {
      if (box != null && box.isOpen && current()) {
        final keys = self
            ? ['me']
            : <String>{person['id'] as String, ..._emails(person)};
        for (final key in keys) {
          if (!current()) throw StateError('Person unavailable');
          await box.put(key, person);
        }
        if (current()) {
          final previous = box.get(_timesKey);
          final times = <String, dynamic>{
            if (previous is Map)
              for (final entry in previous.entries)
                if (entry.key is String && entry.value is int)
                  entry.key as String: entry.value,
            for (final key in keys) key: now().millisecondsSinceEpoch,
          };
          await box.put(_timesKey, times);
        }
      }
    } catch (_) {
      /* Successful network details remain usable without storage. */
    }
    if (!current()) throw StateError('Person unavailable');
    return person;
  }
}
