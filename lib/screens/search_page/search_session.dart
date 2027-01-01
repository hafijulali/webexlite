import 'dart:async';
import 'dart:collection';

import 'package:dio/dio.dart';
import 'package:webexlite/core/services/app_logging.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';
import 'package:webexlite/init.dart' show logger;

import 'package:hive_ce/hive.dart';
import 'package:webexapis/routes/search/model.dart';
import 'package:webexapis/webexapis.dart';

/// Each query owns both its raw source cursors and all matching overflow.
class SearchSession {
  SearchSession(this.api, this.query,
      {required this.isCurrent,
      Box<dynamic>? rooms,
      Box<dynamic>? people,
      Box<dynamic>? messages,
      Box<dynamic>? searches}) {
    for (final row in _rows(_read(rooms, 'rooms'))) {
      _rememberRoom(row);
      _add('room', row);
    }
    for (final value in _values(people)) {
      for (final row in _rows(value)) {
        _add('person', row);
      }
    }
    for (final value in _values(messages)) {
      for (final row in _rows(value)) {
        _add('message', row);
      }
    }
    // Re-filter saved searches instead of relying on an exact query cache hit.
    for (final value in _values(searches)) {
      if (value is! List) continue;
      _addSavedSearch(value);
    }
  }
  final WebexApis api;
  final String query;
  final bool Function() isCurrent;
  final _results = <String, SearchResult>{};
  final _rooms = <String, ({String? type, String? title})>{};
  final _messagePages = Queue<_Page>();
  final _roomPage = _Page('/rooms');
  final _peoplePage = _Page('/people');
  final _errors = <String>{};
  final _loggedFailures = <String>{};

  void logDebug(String diagnostic) {
    if (!appDebugLoggingEnabled) return;
    unawaited(logger
        ?.debug('Search $diagnostic', source: 'search')
        .catchError((Object _) {}));
  }

  void _logFailure(String step, String source, Object error) {
    final transport = error is DioException
        ? ' transport=${error.type.name} status=${error.response?.statusCode ?? 'none'}'
        : '';
    final diagnostic =
        'Search failed step=$step source=$source errorType=${error.runtimeType}$transport';
    if (_loggedFailures.add(diagnostic)) {
      unawaited(
          logger?.warn(diagnostic, source: 'search').catchError((Object _) {}));
    }
  }

  final _cancel = CancelToken();
  void cancel() => _cancel.cancel();
  WebexSearchReader? get _reader =>
      api is WebexSearchReader ? api as WebexSearchReader : null;
  final _restMessageIds = <String>{};
  final _remoteMatches = <String>{};
  final _directPeers = <String>{};
  bool loading = false;
  Iterable<SearchResult> get results => _results.values;
  bool get hasWebexResults => _results.keys.any(_remoteMatches.contains);
  bool get incomplete => _errors.isNotEmpty;
  bool get hasMore =>
      _reader != null &&
      (!_roomPage.done || !_peoplePage.done || _messagePages.isNotEmpty);

  Future<void> loadCachedMessages(
      Stream<dynamic> values, void Function() publish) async {
    try {
      await for (final value in values) {
        if (!isCurrent()) return;
        for (final row in _rows(value)) {
          if (_results.length >= 100) break;
          _add('message', row);
        }
        if (_results.length >= 100) break;
      }
    } catch (error) {
      if (isCurrent()) _logFailure('cacheRead', 'messages', error);
      // Unavailable local history must not prevent a normal Webex search.
    }
    if (isCurrent()) publish();
  }

  Future<void> loadCachedMatches({
    Stream<dynamic>? rooms,
    Stream<dynamic>? people,
    Stream<dynamic>? searches,
    required void Function() publish,
  }) async {
    Future<void> consume(String source, Stream<dynamic> values,
        void Function(dynamic) addValue) async {
      try {
        await for (final value in values) {
          if (!isCurrent()) return;
          addValue(value);
        }
      } catch (error) {
        if (isCurrent()) _logFailure('cacheRead', source, error);
        // A retained cache can be unavailable while remote search still works.
      }
      if (isCurrent()) publish();
    }

    await Future.wait([
      if (rooms != null)
        consume('rooms', rooms, (value) {
          for (final row in _rows(value)) {
            if (!isCurrent()) return;
            _rememberRoom(row);
            _add('room', row, keepExisting: true);
          }
        }),
      if (people != null)
        consume('people', people, (value) {
          for (final row in _rows(value)) {
            _add('person', row, keepExisting: true);
          }
        }),
      if (searches != null)
        consume('searches', searches, (value) {
          if (value is List) _addSavedSearch(value, keepExisting: true);
        }),
    ]);
  }

  void _addSavedSearch(dynamic value, {bool keepExisting = false}) {
    for (final row in _rows(value)) {
      final type = row['type'];
      final data = row['data'];
      if (type is! String || data is! Map) continue;
      for (final item in _rows(data)) {
        if (type == 'room') _rememberRoom(item);
        _add(type, item, keepExisting: keepExisting);
      }
    }
  }

  static dynamic _read(Box<dynamic>? box, dynamic key) {
    try {
      return box?.get(key);
    } catch (_) {
      return null;
    }
  }

  static List<dynamic> _values(Box<dynamic>? box) {
    try {
      return box?.values.toList() ?? [];
    } catch (_) {
      return [];
    }
  }

  static Iterable<Map<String, dynamic>> _rows(dynamic value) sync* {
    final rows = value is List ? value : [value];
    for (final row in rows) {
      if (row is Map) {
        try {
          yield row.cast<String, dynamic>();
        } catch (_) {/* Bad cache row. */}
      }
    }
  }

  void _rememberRoom(Map<String, dynamic> row) {
    final id = row['id'];
    if (id is! String || id.isEmpty || _rooms.containsKey(id)) return;
    final type = row['type'];
    final title = row['title'];
    _rooms[id] = (
      type: type is String ? type : null,
      title: title is String ? title : null,
    );
    _messagePages.add(_Page('/messages', roomId: id));
  }

  void _add(String type, Map<String, dynamic> row,
      {bool refreshed = false, bool keepExisting = false}) {
    final id = row['id'];
    if (id is! String || id.isEmpty) return;
    final key = '$type:$id';
    if (type == 'person' && _directPeers.contains(id)) return;
    if (keepExisting &&
        (_results.containsKey(key) || _remoteMatches.contains(key))) {
      return;
    }
    if (refreshed) _remoteMatches.add(key);
    if (type == 'message' &&
        (row['roomId'] is! String || (row['roomId'] as String).isEmpty)) {
      return;
    }
    for (final field in [
      'title',
      'type',
      if (type == 'person') 'displayName',
      if (type == 'message') ...[
        'roomType',
        'roomTitle',
        'text',
        'markdown',
        'html',
      ],
    ]) {
      if (row[field] != null && row[field] is! String) return;
    }
    if (type == 'message') {
      if (refreshed) {
        _restMessageIds.add(id);
      } else if (_restMessageIds.contains(id)) {
        return;
      }
    }
    final fields = switch (type) {
      'room' => [row['title'], row['peerName'], row['peerEmail']],
      'person' => [
          row['displayName'],
          row['email'],
          if (row['emails'] is List) ...row['emails'] as List
        ],
      'message' => [row['text'], row['markdown'], row['html']],
      _ => <dynamic>[],
    };
    if (!fields.any(
        (v) => v is String && v.toLowerCase().contains(query.toLowerCase()))) {
      if (refreshed) _results.remove(key);
      return;
    }
    final data = Map<String, dynamic>.from(row);
    if ((type == 'room' ? row['peerId'] : null) case final String peer) {
      _directPeers.add(peer);
      _results.remove('person:$peer');
    }
    if (type == 'message') {
      final room = _rooms[row['roomId']];
      data['roomType'] ??= room?.type ?? 'group';
      data['roomTitle'] ??= room?.title ?? 'Conversation';
    }
    // Updating a hit never reorders the already visible prefix.
    _results[key] = SearchResult(type: type, data: data);
  }

  bool isExactRoom(SearchResult result) {
    final title = result.data['title'];
    return result.type == 'room' &&
        title is String &&
        title.trim().toLowerCase() == query.toLowerCase();
  }

  Future<void> findExactRoom(
      bool Function(SearchResult) isVisible, void Function() changed) async {
    if (_reader == null) return;
    bool found() => _results.values
        .any((result) => isExactRoom(result) && isVisible(result));
    while (isCurrent() &&
        !_roomPage.done &&
        !_errors.contains('room:') &&
        !found()) {
      await _fetch(_roomPage, 'room', changed);
    }
    if (isCurrent()) {
      logDebug('phase=exactRoomComplete found=${found()} '
          'hasNext=${!_roomPage.done} incomplete=${_errors.contains('room:')}');
    }
  }

  /// At most one rooms page, one people page, and two room-message pages.
  Future<void> refresh(void Function() changed) async {
    if (loading || !isCurrent() || _reader == null) return;
    loading = true;
    changed();
    final retry = _errors.toSet();
    final pages = <_Page>[];
    if (retry.isEmpty) {
      for (var i = 0; i < 2 && _messagePages.isNotEmpty; i++) {
        pages.add(_messagePages.removeFirst());
      }
    } else {
      for (final page in _messagePages.toList()) {
        if (retry.contains('message:${page.roomId}')) {
          _messagePages.remove(page);
          pages.add(page);
        }
      }
    }
    final rooms = (retry.isEmpty || retry.contains('room:')
            ? _fetch(_roomPage, 'room', changed)
            : Future<void>.value())
        .then((_) async {
      // With no local rooms, discover at most two message pages after the
      // first room page. People still refresh independently in parallel.
      if (retry.isNotEmpty || pages.isNotEmpty || !isCurrent()) return;
      final discovered = <_Page>[];
      for (var i = 0; i < 2 && _messagePages.isNotEmpty; i++) {
        discovered.add(_messagePages.removeFirst());
      }
      await Future.wait(
          discovered.map((page) => _fetch(page, 'message', changed)));
    });
    await Future.wait([
      rooms,
      if (retry.isEmpty || retry.contains('person:'))
        _fetch(_peoplePage, 'person', changed),
      ...pages.map((page) => _fetch(page, 'message', changed)),
    ]);
    if (!isCurrent()) return;
    loading = false;
    changed();
  }

  Future<void> _fetch(_Page page, String type, void Function() changed) async {
    if (page.done || !isCurrent()) return;
    final errorKey = '$type:${page.roomId ?? ''}';
    final timer = Stopwatch()..start();
    final continuation = page.next != null;
    try {
      final response = await _reader!.searchPage(page.path.substring(1), query,
          roomId: page.roomId, next: page.next, cancelToken: _cancel);
      if (!isCurrent()) return;
      if (response.next != null &&
          (response.next == page.next ||
              page.visited.contains(response.next))) {
        throw const FormatException('Repeated search continuation');
      }
      final matchesBefore = _results.length;
      for (final row in response.rows) {
        if (type == 'room') _rememberRoom(row);
        if (page.roomId != null && row['roomId'] != page.roomId) continue;
        _add(type, row, refreshed: true, keepExisting: true);
      }
      if (page.next != null) page.visited.add(page.next!);
      page.next = response.next;
      page.done = response.next == null;
      _errors.remove(errorKey);
      logDebug('phase=webexPage source=$type continuation=$continuation '
          'rows=${response.rows.length} newResults=${_results.length - matchesBefore} '
          'hasNext=${!page.done} elapsedMs=${timer.elapsedMilliseconds}');
    } catch (error) {
      if (!isCurrent() ||
          (error is DioException && CancelToken.isCancel(error))) {
        return;
      }
      _logFailure(page.next == null ? 'firstPage' : 'nextPage',
          page.path.substring(1), error);
      _errors.add(errorKey);
      // Keep the raw cursor on failure for a user-requested retry.
    } finally {
      if (isCurrent()) {
        if (type == 'message' && !page.done) _messagePages.addLast(page);
        changed();
      }
    }
  }
}

class _Page {
  _Page(this.path, {this.roomId});
  final String path;
  final String? roomId;
  Uri? next;
  bool done = false;
  final visited = <Uri>{};
}
