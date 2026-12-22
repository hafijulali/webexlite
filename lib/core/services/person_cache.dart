import 'dart:convert';

import 'package:hive_ce/hive.dart';
import 'package:cryptography/dart.dart';
import 'package:webexapis/webexapis.dart';

import '../../init.dart' as app;
import 'app_logging.dart';
import 'cache_strategy.dart';
import 'history_storage.dart';

class PersonCacheEntry {
  const PersonCacheEntry(this.data, this.isFresh);
  final Map<String, dynamic> data;
  final bool isFresh;
}

/// Account-owned person rows stay raw maps so existing local search can use them.
/// Freshness metadata deliberately has no person ID and cannot become a hit.
class PersonCache {
  PersonCache(this.api,
      {this.cacheStrategy = CacheStrategy.long, DateTime Function()? now})
      : now = now ?? DateTime.now,
        _generation = app.currentAccountGeneration,
        _people = app.peopleDatabase,
        _deferred = app.peopleDatabase == null ? app.deferredPeopleCache : null,
        _users = app.currentUserDatabase,
        _activeApi = app.activeWebexApi.value;

  static const _timesKey = '_personCacheTimes.v1';
  static const _timePrefix = '_personCachedAt.v2:';
  static const _displayPrefix = '_personDisplay.v1:';

  static String displayKey(String email) =>
      _displayPrefix +
      base64UrlEncode(
          const DartSha256().hashSync(utf8.encode(_email(email))).bytes);

  static bool isRowKey(String key) =>
      key != _timesKey &&
      !key.startsWith(_timePrefix) &&
      !key.startsWith(_displayPrefix);
  static final _requests = Expando<Map<String, Future<Map<String, dynamic>>>>();
  final WebexApis api;
  final CacheStrategy cacheStrategy;
  final DateTime Function() now;
  final _settings = app.settingsDatabase;
  final int _generation;
  final Box<dynamic>? _people;
  final HistoryCache? _deferred;
  bool get hasDeferredStore => _deferred != null;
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
      for (final key in keys) {
        final row = _validated(box.get(key),
            email: email, personId: personId, self: self);
        if (row == null) continue;
        if (cacheStrategy == CacheStrategy.long) return _entry(row, null);
        final times = box.get(_timesKey);
        return _entry(row, times is Map ? times[key] : null);
      }
    } catch (_) {/* Missing or malformed storage is a cache miss. */}
    return null;
  }

  PersonCacheEntry _entry(Map<String, dynamic> row, Object? fetchedAt) =>
      PersonCacheEntry(row,
          cacheStrategy.isFresh(fetchedAt, now: now(), settings: _settings));

  static String _timeKey(String key) => '$_timePrefix$key';

  Future<PersonCacheEntry?> readDisplayName(String email) async {
    final store = _deferred;
    if (!_active || store == null) return null;
    final address = _email(email);
    try {
      final value = await store.read(displayKey(address));
      if (!_active) return null;
      if (value is Map &&
          value['email'] == address &&
          value['id'] is String &&
          (value['displayName'] == null || value['displayName'] is String)) {
        return _entry({
          'id': value['id'],
          'displayName': value['displayName'],
        }, value['fetchedAt']);
      }
    } catch (_) {/* Older cached people still provide an offline label. */}
    return readDeferred(email: address);
  }

  Future<PersonCacheEntry?> readDeferred(
      {String? email, String? personId}) async {
    final store = _deferred;
    if (!_active || store == null) return null;
    try {
      for (final key in [
        if (personId != null) personId,
        if (email != null) _email(email)
      ]) {
        final raw = await store.read(key);
        if (!_active) return null;
        final row =
            _validated(raw, email: email, personId: personId, self: false);
        if (row == null) continue;
        if (cacheStrategy == CacheStrategy.long) return _entry(row, null);
        // Old stores used a single freshness map. Keep those rows readable
        // while writing new timestamps as individual keys.
        var fetchedAt = await store.read(_timeKey(key));
        if (fetchedAt == null && _active) {
          final times = await store.read(_timesKey);
          if (times is Map) fetchedAt = times[key];
        }
        return _active ? _entry(row, fetchedAt) : null;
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
    final deferred = self ? null : _deferred;
    var refresh = force;
    if (!force) {
      final cached = deferred == null
          ? read(email: email, personId: personId, self: self)
          : await readDeferred(email: email, personId: personId);
      if (!current()) throw StateError('Person unavailable');
      if (cached?.isFresh == true) {
        logAppDebug(AppDebugEvent.personCache, AppDebugOutcome.hit);
        return cached!.data;
      }
      refresh = cached != null;
    }
    final box = self ? _users : _people;
    final requests = _requests[api] ??= {};
    final key = jsonEncode([
      _generation,
      identityHashCode(box ?? deferred),
      self ? 'me' : personId ?? _email(email!),
    ]);
    final response = await requests.putIfAbsent(key, () async {
      logAppDebug(AppDebugEvent.personCache,
          refresh ? AppDebugOutcome.refresh : AppDebugOutcome.fetch);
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
      final keys =
          self ? ['me'] : <String>{person['id'] as String, ..._emails(person)};
      if (deferred != null && current()) {
        final fetchedAt = now().millisecondsSinceEpoch;
        await deferred.putAll({
          for (final key in keys) key: person,
          for (final key in keys) _timeKey(key): fetchedAt,
          for (final address in _emails(person))
            displayKey(address): {
              'id': person['id'],
              'email': address,
              'displayName': person['displayName'],
              'fetchedAt': fetchedAt,
            },
        }, isCurrent: current);
      } else if (box != null && box.isOpen && current()) {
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
