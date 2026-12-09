import 'dart:collection';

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
  final _restMessageIds = <String>{};
  final _remoteMatches = <String>{};
  bool loading = false;
  Iterable<SearchResult> get results => _results.values;
  bool get incomplete => _errors.isNotEmpty;
  bool get hasMore =>
      !_roomPage.done || !_peoplePage.done || _messagePages.isNotEmpty;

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
    } catch (_) {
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
    Future<void> consume(
        Stream<dynamic> values, void Function(dynamic) addValue) async {
      try {
        await for (final value in values) {
          if (!isCurrent()) return;
          addValue(value);
        }
      } catch (_) {
        // A retained cache can be unavailable while remote search still works.
      }
      if (isCurrent()) publish();
    }

    await Future.wait([
      if (rooms != null)
        consume(rooms, (value) {
          for (final row in _rows(value)) {
            if (!isCurrent()) return;
            _rememberRoom(row);
            _add('room', row, keepExisting: true);
          }
        }),
      if (people != null)
        consume(people, (value) {
          for (final row in _rows(value)) {
            _add('person', row, keepExisting: true);
          }
        }),
      if (searches != null)
        consume(searches, (value) {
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
      'room' => [row['title']],
      'person' => [
          row['displayName'],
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
    if (type == 'message') {
      final room = _rooms[row['roomId']];
      data['roomType'] ??= room?.type ?? 'group';
      data['roomTitle'] ??= room?.title ?? 'Conversation';
    }
    // Updating a hit never reorders the already visible prefix.
    _results[key] = SearchResult(type: type, data: data);
  }

  /// At most one rooms page, one people page, and two room-message pages.
  Future<void> refresh(void Function() changed) async {
    if (loading || !isCurrent()) return;
    loading = true;
    changed();
    final pages = <_Page>[];
    for (var i = 0; i < 2 && _messagePages.isNotEmpty; i++) {
      pages.add(_messagePages.removeFirst());
    }
    final rooms = _fetch(_roomPage, 'room', changed).then((_) async {
      // With no local rooms, discover at most two message pages after the
      // first room page. People still refresh independently in parallel.
      if (pages.isNotEmpty || !isCurrent()) return;
      final discovered = <_Page>[];
      for (var i = 0; i < 2 && _messagePages.isNotEmpty; i++) {
        discovered.add(_messagePages.removeFirst());
      }
      await Future.wait(
          discovered.map((page) => _fetch(page, 'message', changed)));
    });
    await Future.wait([
      rooms,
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
    try {
      final endpoint = Uri.parse(
          '${api.apiClient.options.baseUrl.replaceFirst(RegExp(r'/+$'), '')}${page.path}');
      final next = page.next == null ? null : endpoint.resolve(page.next!);
      if (next != null &&
          (next.origin != endpoint.origin ||
              next.path != endpoint.path ||
              next.userInfo.isNotEmpty ||
              next.hasFragment ||
              (page.roomId != null &&
                  next.queryParameters['roomId'] != page.roomId))) {
        throw const FormatException('Invalid search continuation');
      }
      final params = next?.queryParameters ??
          {
            'max': '50',
            if (type == 'room') 'sortBy': 'id',
            if (type == 'person')
              (query.contains('@') ? 'email' : 'displayName'): query,
            if (page.roomId != null) 'roomId': page.roomId!,
          };
      final response = await api.apiClient.get(page.path, queryParams: params);
      if (!isCurrent()) return;
      final raw = response.data;
      if (raw is! Map || raw['items'] is! List) {
        throw const FormatException('Invalid search page');
      }
      for (final row in _rows(raw['items'])) {
        if (type == 'room') _rememberRoom(row);
        _add(type, row, refreshed: true);
      }
      final link = response.headers.value('link');
      final continuation = link == null
          ? null
          : RegExp(r'<([^>]+)>;\s*rel="next"').firstMatch(link)?.group(1);
      if (page.next != null) page.visited.add(page.next!);
      page.next = continuation;
      page.done = continuation == null || page.visited.contains(continuation);
      _errors.remove(errorKey);
    } catch (_) {
      if (!isCurrent()) return;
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
  String? next;
  bool done = false;
  final visited = <String>{};
}
