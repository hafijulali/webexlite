import 'dart:async';
import 'dart:convert';

import 'package:cryptography/dart.dart';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart';
import 'package:webexlite/core/services/history_storage.dart';
import 'package:webexlite/core/services/history_snapshot_pages.dart';
import 'package:webexlite/core/services/message_history_pages.dart';
import 'package:webexlite/core/services/person_cache.dart';
import 'package:webexlite/core/services/room_inbox_cache.dart';

import '../search_session.dart';
import 'search_event.dart';
import 'search_state.dart';

class SearchBloc extends Bloc<SearchEvent, SearchState> {
  final WebexApis webexApis;
  final Box<dynamic>? _search = searchDatabase;
  final Box<dynamic>? _rooms = roomsDatabase;
  final _roomsStore = roomsDatabase == null ? roomsStore : null;
  final Box<dynamic>? _people = peopleDatabase;
  final _eagerMessages = messagesDatabase != null;
  final _deferredSearch = searchDatabase == null ? deferredSearchCache : null;
  final _deferredPeople = peopleDatabase == null ? deferredPeopleCache : null;
  final _messagesHistory = MessageHistoryPages(messagesHistory);
  final int _accountGeneration = currentAccountGeneration;
  bool get _active =>
      !isClosed &&
      _accountGeneration == currentAccountGeneration &&
      !databaseRestoreInProgress.value &&
      !databaseRestoreNeedsRecovery;
  int _generation = 0;
  int _limit = 10;
  Timer? _debounce;
  Completer<void>? _waiting;
  SearchSession? _session;
  _LocalSearch? _local;
  bool _paging = false;

  List<String> _recent = const [];

  static const _savedPrefix = 'search.v2:';
  static const _recentKey = '${_savedPrefix}recent';
  static const _legacyRecentKey = '${_savedPrefix}legacy-recent';
  static const _indexSuffix = '.index.v2';

  static bool _isSearchKey(String key) =>
      !key.startsWith(_savedPrefix) &&
      !key.endsWith('_cached_at') &&
      !key.endsWith('_schema');

  static String _queryStore(String query) =>
      _savedPrefix +
      base64UrlEncode(
          const DartSha256().hashSync(utf8.encode(query.toLowerCase())).bytes);

  List<String> _recentSearches() {
    try {
      return _search?.keys.whereType<String>().where(_isSearchKey).toList() ??
          _recent;
    } catch (_) {
      return [];
    }
  }

  Future<({List<String> legacy, List<String> recent})> _readRecent(
      HistoryCache store) async {
    final recent = await store.read(_recentKey);
    final legacy = await store.read(_legacyRecentKey);
    return (
      legacy: legacy is List
          ? legacy.whereType<String>().toList()
          : await store.keys(_isSearchKey),
      recent: recent is List
          ? recent.whereType<String>().toList()
          : const <String>[],
    );
  }

  Future<void> _loadRecentSearches(bool Function() current) async {
    final store = _deferredSearch;
    if (store == null || !current()) return;
    try {
      final recorded = await _readRecent(store);
      if (current()) {
        _recent = {...recorded.legacy, ...recorded.recent}.toList();
      }
    } catch (_) {/* Unavailable cache is not a search failure. */}
  }

  SearchBloc({required this.webexApis}) : super(SearchInitial()) {
    on<PerformSearch>((event, emit) async {
      if (!_active) return;
      final generation = ++_generation;
      _cancelDebounce();
      _session = null;
      _paging = false;
      _cancelLocal();
      final query = event.query.trim();
      bool current() => _active && generation == _generation;
      if (query.isEmpty) {
        if (_deferredSearch != null) await _loadRecentSearches(current);
        if (!current() || emit.isDone) return;
        emit(SearchLoaded(recentSearches: _recentSearches()));
        return;
      }
      _limit = 10;
      final session = SearchSession(webexApis, query,
          isCurrent: current,
          rooms: _rooms,
          people: _people,
          searches: _search);
      _session = session;
      void publish() {
        if (current() && !emit.isDone) {
          _publish(session, emit, refreshing: true);
        }
      }

      if (_eagerMessages) {
        await session.loadCachedMessages(
            _messagesHistory.searchValues(limit: null, eagerLegacy: true),
            () {});
        if (!current() || emit.isDone) return;
      }
      publish();
      final waiting = Completer<void>();
      _waiting = waiting;
      _debounce = Timer(const Duration(milliseconds: 300), () {
        if (!waiting.isCompleted) waiting.complete();
      });
      await waiting.future;
      if (!current()) return;
      final rooms = _roomsStore;
      final people = _deferredPeople;
      final searches = _deferredSearch;
      _local = _LocalSearch(
          rooms: rooms == null ? null : _storedRooms(rooms, current),
          people: people?.values(limit: null, include: PersonCache.isRowKey),
          searches:
              searches == null ? null : _savedResults(searches, query, current),
          messages: _eagerMessages
              ? null
              : _messagesHistory.searchValues(limit: null));
      await _local!.read(session, publish);
      if (!current() || emit.isDone) return;
      if (event.beforeRequest case final frame?) await frame();
      if (!current() || emit.isDone) return;
      await Future.wait([
        if (searches != null) _loadRecentSearches(current),
        session.refresh(publish),
      ]);
      if (!current() || emit.isDone) return;
      _publish(session, emit);
      await _cache(session, current);
    });
    on<LoadMoreSearchResults>((event, emit) async {
      final session = _session;
      final previous = state;
      if (!_active ||
          session == null ||
          previous is! SearchLoaded ||
          !previous.hasMore ||
          previous.isRefreshing ||
          previous.isLoadingMore ||
          _paging) {
        return;
      }
      final generation = _generation;
      bool current() => _active && generation == _generation && !emit.isDone;
      _limit = previous.results.length + 10;
      // Buffered matches are revealed before another bounded network batch.
      if (session.results.length >= _limit ||
          (!session.hasMore && _local?.hasMore != true)) {
        _publish(session, emit);
        return;
      }
      _paging = true;
      _publish(session, emit, loadingMore: true);
      try {
        await _local?.read(session, () {
          if (current()) _publish(session, emit, loadingMore: true);
        });
        if (current() && session.results.length < _limit && session.hasMore) {
          await session.refresh(() {
            if (current()) _publish(session, emit, loadingMore: true);
          });
        }
        if (current()) {
          _paging = false;
          _publish(session, emit);
          await _cache(session, current);
        }
      } finally {
        if (generation == _generation) _paging = false;
      }
    });
    on<LoadRecentSearches>((event, emit) async {
      final generation = _generation;
      bool current() =>
          _active && generation == _generation && state is SearchInitial;
      if (!current()) return;
      if (_deferredSearch != null) await _loadRecentSearches(current);
      if (current() && !emit.isDone) {
        emit(SearchLoaded(recentSearches: _recentSearches()));
      }
    });
    on<ClearRecentSearches>((event, emit) async {
      if (!_active) return;
      final generation = ++_generation;
      _session = null;
      _paging = false;
      _cancelLocal();
      _cancelDebounce();
      try {
        final store = _deferredSearch;
        if (store == null) {
          await _search?.clear();
        } else {
          await store.clear();
        }
      } catch (_) {/* Unavailable cache is not a search failure. */}
      if (_active && generation == _generation && !emit.isDone) {
        _recent = const [];
        emit(const SearchLoaded());
      }
    });
  }

  Stream<dynamic> _savedResults(
      HistoryCache store, String query, bool Function() current) async* {
    final exact = _queryStore(query);
    Stream<dynamic> pages(String name) async* {
      try {
        final cache = HistorySnapshotPages(store, name);
        final index = await cache.readIndex();
        if (index == null) return;
        for (var i = 0; i < index.keys.length && current(); i++) {
          final rows = await cache.readPage(index, i);
          if (rows != null && current()) yield rows;
        }
      } catch (_) {/* A damaged saved query does not hide other sources. */}
    }

    bool isIndex(String key) =>
        key.startsWith(_savedPrefix) && key.endsWith(_indexSuffix);
    String nameFor(String key) =>
        key.substring(0, key.length - _indexSuffix.length);

    final native = (await store.keys(isIndex, includeLegacy: false)).toSet();
    final exactKey = '$exact$_indexSuffix';
    if (native.contains(exactKey) && current()) yield* pages(exact);
    for (final key in native) {
      if (!current()) return;
      if (key != exactKey) yield* pages(nameFor(key));
    }
    if (!current()) return;
    try {
      final all = await store.keys(isIndex);
      if (!native.contains(exactKey) && all.contains(exactKey) && current()) {
        yield* pages(exact);
      }
      for (final key in all) {
        if (!current()) return;
        if (!native.contains(key) && key != exactKey) {
          yield* pages(nameFor(key));
        }
      }
      if (current()) yield* store.values(limit: null, include: _isSearchKey);
    } catch (_) {
      // An unavailable legacy journal must not hide indexed result pages.
    }
  }

  Stream<dynamic> _storedRooms(
      HistoryCache store, bool Function() current) async* {
    yield* store.values(
        limit: null,
        include: (key) => key.startsWith(RoomInboxCache.fullRoomPrefix));
    if (current()) yield await store.read(RoomInboxCache.legacyRoomsKey);
  }

  void _publish(SearchSession session, Emitter<SearchState> emit,
      {bool refreshing = false, bool loadingMore = false}) {
    emit(SearchLoaded(
        query: session.query,
        results: session.results.take(_limit).toList(),
        recentSearches: _recentSearches(),
        incomplete: session.incomplete,
        isRefreshing: refreshing,
        isLoadingMore: loadingMore,
        hasMore: loadingMore ||
            session.results.length > _limit ||
            session.hasMore ||
            _local?.hasMore == true));
  }

  Future<void> _cache(SearchSession session, bool Function() current) async {
    if (!current() || session.incomplete) return;
    try {
      final cache = _deferredSearch ??
          (_search == null
              ? null
              : HistoryCache(() async => _search, isCurrent: current));
      if (cache == null) return;
      if (_deferredSearch != null) {
        final query = session.query.toLowerCase();
        // A partial scan cannot replace a retained offline query snapshot.
        if (_local?.hasMore != true) {
          await HistorySnapshotPages(cache, _queryStore(query)).write(
            session.results.take(100).map((result) => result.toJson()),
            {'query': query},
            isCurrent: current,
          );
        }
        if (!current()) return;
        // Titles are small ordered metadata. The result payloads stay paged.
        final recorded = await _readRecent(cache);
        final recent = {query, ...recorded.recent}.take(50).toList();
        await cache.putAll({
          _recentKey: recent,
          _legacyRecentKey: recorded.legacy,
        }, isCurrent: current);
        if (current()) _recent = {...recorded.legacy, ...recent}.toList();
        return;
      }
      await cache.putRows(
          session.query.toLowerCase(),
          session.results.take(100),
          (result) => result.toJson(),
          {
            '${session.query.toLowerCase()}_schema': 3,
            '${session.query.toLowerCase()}_cached_at':
                DateTime.now().millisecondsSinceEpoch,
          },
          isCurrent: current);
    } catch (_) {/* Persistence must not hide usable results. */}
  }

  void _cancelDebounce() {
    _debounce?.cancel();
    final waiting = _waiting;
    if (waiting != null && !waiting.isCompleted) waiting.complete();
    _waiting = null;
  }

  void _cancelLocal() {
    final scan = _local;
    _local = null;
    if (scan != null) unawaited(scan.close());
  }

  @override
  Future<void> close() {
    ++_generation;
    _cancelLocal();
    _cancelDebounce();
    return super.close();
  }
}

class _LocalSearch {
  _LocalSearch(
      {Stream<dynamic>? rooms,
      Stream<dynamic>? people,
      Stream<dynamic>? searches,
      Stream<dynamic>? messages})
      : rooms = rooms == null ? null : StreamIterator(rooms),
        people = people == null ? null : StreamIterator(people),
        searches = searches == null ? null : StreamIterator(searches),
        messages = messages == null ? null : StreamIterator(messages);

  StreamIterator<dynamic>? rooms;
  StreamIterator<dynamic>? people;
  StreamIterator<dynamic>? searches;
  StreamIterator<dynamic>? messages;
  bool _closed = false;
  bool get hasMore =>
      !_closed && [rooms, people, searches, messages].any((v) => v != null);

  Future<void> read(SearchSession session, void Function() publish) async {
    await session.loadCachedMatches(
        rooms: _batch(rooms, () => rooms = null),
        people: _batch(people, () => people = null),
        searches: _batch(searches, () => searches = null),
        publish: publish);
    if (session.isCurrent()) {
      await session.loadCachedMessages(
          _batch(messages, () => messages = null), publish);
    }
  }

  Stream<dynamic> _batch(
      StreamIterator<dynamic>? source, void Function() exhausted) async* {
    if (source == null || _closed) return;
    try {
      for (var i = 0; i < 12 && !_closed; i++) {
        if (!await source.moveNext()) {
          exhausted();
          return;
        }
        if (!_closed) yield source.current;
      }
    } catch (_) {
      exhausted();
    }
  }

  Future<void> close() async {
    _closed = true;
    await Future.wait([
      for (final source in [rooms, people, searches, messages])
        if (source != null) source.cancel(),
    ]);
  }
}
