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
import 'package:webexlite/core/services/room_participants.dart';

import '../search_session.dart';
import '../search_filters.dart';
import 'search_event.dart';
import 'search_state.dart';

class SearchBloc extends Bloc<SearchEvent, SearchState> {
  final WebexApis webexApis;
  final Box<dynamic>? _search = searchDatabase;
  StreamSubscription<BoxEvent>? _blocks;
  final _roomsStore = roomsStore;
  final _inbox = roomsInboxCache;
  final _preferences = accountPreferencesDatabase;
  final _self = accountCoordinator?.currentContext?.account.userId;
  final _api = activeWebexApi.value;
  final Box<dynamic>? _people = peopleDatabase;
  final _eagerMessages = messagesDatabase != null;
  final _deferredSearch = searchDatabase == null ? deferredSearchCache : null;
  final _deferredPeople = peopleDatabase == null ? deferredPeopleCache : null;
  final _messagesHistory = MessageHistoryPages(messagesHistory);
  final int _accountGeneration = currentAccountGeneration;
  bool get _active =>
      !isClosed &&
      _accountGeneration == currentAccountGeneration &&
      identical(_api, activeWebexApi.value) &&
      !databaseRestoreInProgress.value &&
      !databaseRestoreNeedsRecovery;
  int _generation = 0;
  int _limit = 10;
  SearchSession? _session;
  _LocalSearch? _local;
  bool _paging = false;
  bool _prioritizeExactRoom = false;
  SearchFilters _filters = const SearchFilters();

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
    on<UpdateSearchFilters>((event, emit) {
      if (!_active) return;
      _filters = event.filters;
      if (state is! SearchLoaded) {
        emit(SearchLoaded(filters: _filters));
        return;
      }
      final session = _session;
      if (session != null) {
        final current = state as SearchLoaded;
        _publish(session, emit,
            refreshing: current.isRefreshing,
            loadingMore: current.isLoadingMore);
      } else {
        final current = state as SearchLoaded;
        emit(SearchLoaded(
          query: current.query,
          recentSearches: current.recentSearches,
          incomplete: current.incomplete,
          isRefreshing: current.isRefreshing,
          isLoadingMore: current.isLoadingMore,
          hasMore: current.hasMore,
          hasLocalOverflow: current.hasLocalOverflow,
          hasWebexResults: current.hasWebexResults,
          filters: _filters,
          unfilteredResults: current.unfilteredResults,
          results: _filters.apply(current.unfilteredResults),
        ));
      }
    });
    on<_BlockedRoomsChanged>((event, emit) {
      final session = _session;
      final current = state;
      if (_active && session != null && current is SearchLoaded) {
        _publish(session, emit,
            refreshing: current.isRefreshing,
            loadingMore: current.isLoadingMore);
      }
    });
    final blockStore = blockDatabase;
    if (blockStore != null && blockStore.isOpen) {
      _blocks = blockStore.watch().listen((_) {
        if (_active) add(const _BlockedRoomsChanged());
      });
    }
    databaseRestoreInProgress.addListener(_invalidateForRestore);
    on<PerformSearch>((event, emit) async {
      if (!_active) return;
      final generation = ++_generation;
      _session?.cancel();
      _session = null;
      _paging = false;
      _cancelLocal();
      final query = event.query.trim();
      _prioritizeExactRoom = event.findExactRoom;
      bool current() => _active && generation == _generation;
      if (query.isEmpty) {
        if (_deferredSearch != null) await _loadRecentSearches(current);
        if (!current() || emit.isDone) return;
        emit(
            SearchLoaded(recentSearches: _recentSearches(), filters: _filters));
        return;
      }
      _limit = 10;
      final session = SearchSession(webexApis, query, isCurrent: current);
      _session = session;
      final timer = Stopwatch()..start();
      session.logDebug('phase=localStart generation=$generation');
      void publish() {
        if (current() && !emit.isDone) {
          _publish(session, emit, refreshing: true);
        }
      }

      publish();
      if (event.beforeRequest case final frame?) await frame();
      if (!current() || emit.isDone) return;
      final rooms = _roomsStore;
      final people = _deferredPeople ??
          (_people == null
              ? null
              : HistoryCache(() async => _people, isCurrent: current));
      final searches = _deferredSearch;
      final scan = _LocalSearch(
          rooms: rooms == null ? null : _storedRooms(rooms, current),
          people: people?.values(limit: 1024, include: PersonCache.isRowKey),
          searches: searches == null
              ? (_search == null
                  ? null
                  : HistoryCache(() async => _search, isCurrent: current)
                      .values(limit: 64, include: _isSearchKey))
              : _savedResults(searches, query, current).take(64),
          messages: _messagesHistory.searchValues(
              limit: 120, eagerLegacy: _eagerMessages));
      _local = scan;
      // Finish the bounded room scan first so People aliases and message
      // metadata resolve against canonical room IDs.
      await scan.readRooms(session, publish);
      while (scan.hasMore && current() && !emit.isDone) {
        await scan.read(session, publish);
        if (scan.hasMore && current()) {
          await Future<void>.delayed(Duration.zero);
        }
      }
      if (!current() || emit.isDone) return;
      if (searches != null) await _loadRecentSearches(current);
      if (!current() || emit.isDone) return;
      _publish(session, emit,
          refreshing: event.findExactRoom && session.hasMore);
      final loaded = state as SearchLoaded;
      final roomMatches = session.results.where((row) => row.type == 'room');
      final exactRoomMatch = roomMatches.any(session.isExactRoom);
      session.logDebug('phase=localComplete generation=$generation '
          'roomMatches=${roomMatches.length} exactRoomMatch=$exactRoomMatch '
          'totalMatches=${session.results.length} visible=${loaded.results.length} '
          'webexAvailable=${session.hasMore} elapsedMs=${timer.elapsedMilliseconds}');
      if (event.findExactRoom && session.hasMore) {
        await session.findExactRoom(
            (result) => !isRoomBlocked(result.data['id'] as String), publish);
        if (!current() || emit.isDone) return;
        _publish(session, emit);
      }
      await _cache(session, current);
    });
    on<RevealMoreLocalSearchResults>((event, emit) {
      final session = _session;
      if (!_active || session == null || session.results.length <= _limit) {
        return;
      }
      _limit += 10;
      _publish(session, emit,
          refreshing:
              state is SearchLoaded && (state as SearchLoaded).isRefreshing,
          loadingMore: _paging);
    });
    on<LoadMoreSearchResults>((event, emit) async {
      final session = _session;
      final previous = state;
      if (!_active ||
          session == null ||
          previous is! SearchLoaded ||
          previous.isRefreshing ||
          _paging ||
          !session.hasMore) {
        return;
      }
      final generation = _generation;
      bool current() => _active && generation == _generation && !emit.isDone;
      _paging = true;
      session.logDebug('phase=webexStart generation=$generation');
      _limit = previous.results.length + 10;
      _publish(session, emit, loadingMore: true);
      try {
        await session.refresh(() {
          if (current()) _publish(session, emit, loadingMore: true);
        });
      } finally {
        if (current()) {
          _paging = false;
          _publish(session, emit);
          session.logDebug('phase=webexComplete generation=$generation '
              'totalMatches=${session.results.length} incomplete=${session.incomplete} '
              'hasMore=${session.hasMore}');
          await _cache(session, current);
        }
      }
    });
    on<LoadRecentSearches>((event, emit) async {
      final generation = _generation;
      bool current() =>
          _active && generation == _generation && state is SearchInitial;
      if (!current()) return;
      if (_deferredSearch != null) await _loadRecentSearches(current);
      if (current() && !emit.isDone) {
        emit(
            SearchLoaded(recentSearches: _recentSearches(), filters: _filters));
      }
    });
    on<ClearRecentSearches>((event, emit) async {
      if (!_active) return;
      final generation = ++_generation;
      _session?.cancel();
      _session = null;
      _paging = false;
      _cancelLocal();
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
    final cache = RoomInboxCache(_inbox ?? store, store);
    final seen = <String>{};
    Map<String, dynamic>? rowFor(dynamic raw) {
      if (raw is! Map ||
          raw['id'] is! String ||
          raw['title'] is! String ||
          !seen.add(raw['id'] as String)) {
        return null;
      }
      final row = Map<String, dynamic>.from(raw);
      if (row['type'] == 'direct') {
        final peer =
            RoomParticipants.cachedPeer(_preferences, row['id'], _self);
        if (peer != null) {
          row.addAll({
            'peerId': peer.personId,
            'peerName': peer.name,
            'peerEmail': peer.email
          });
        }
      }
      return row;
    }

    RoomInboxIndex? index;
    try {
      index = await cache.readIndex();
    } catch (_) {/* Use the cold index if the projection is unavailable. */}
    if (index == null && current()) {
      try {
        index = await cache.readColdIndex();
      } catch (_) {/* Fall back to individual rows and the legacy snapshot. */}
    }
    var read = 0;
    for (final entry in index?.order ?? const <InboxRoomReference>[]) {
      if (!current()) return;
      try {
        final room = entry.indexed
            ? await cache.readSummary(entry.id)
            : await cache.readFull(entry.id);
        if ((current() ? rowFor(room?.toJson()) : null) case final row?) {
          yield row;
        }
      } catch (_) {/* A damaged row must not hide subsequent rooms. */}
      if (++read % 12 == 0) await Future<void>.delayed(Duration.zero);
    }
    try {
      await for (final raw in store.values(
          limit: 4096,
          include: (key) => key.startsWith(RoomInboxCache.fullRoomPrefix))) {
        if (!current()) return;
        if (rowFor(raw) case final row?) yield row;
        if (++read % 12 == 0) await Future<void>.delayed(Duration.zero);
      }
    } catch (_) {/* Fall back to the older list if available. */}
    if (!current()) return;
    final legacy = await store.read(RoomInboxCache.legacyRoomsKey);
    if (legacy is List) {
      for (final raw in legacy.take(4096)) {
        if (!current()) return;
        if (rowFor(raw) case final row?) yield row;
        if (++read % 12 == 0) await Future<void>.delayed(Duration.zero);
      }
    }
  }

  void _publish(SearchSession session, Emitter<SearchState> emit,
      {bool refreshing = false, bool loadingMore = false}) {
    final unfilteredResults = session.results.where((result) {
      final roomId = switch (result.type) {
        'room' => result.data['id'],
        'message' => result.data['roomId'],
        _ => null,
      };
      return roomId is! String || !isRoomBlocked(roomId);
    }).toList();
    final filteredResults = _filters.apply(unfilteredResults);
    final orderedResults = _prioritizeExactRoom
        ? [
            ...filteredResults.where(session.isExactRoom),
            ...filteredResults.where((result) => !session.isExactRoom(result)),
          ]
        : filteredResults;
    emit(SearchLoaded(
        query: session.query,
        results: orderedResults.take(_limit).toList(),
        recentSearches: _recentSearches(),
        incomplete: session.incomplete,
        isRefreshing: refreshing,
        isLoadingMore: loadingMore,
        hasMore: session.hasMore,
        hasLocalOverflow: filteredResults.length > _limit,
        hasWebexResults: session.hasWebexResults,
        filters: _filters,
        unfilteredResults: unfilteredResults));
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

  void _invalidateForRestore() {
    if (!databaseRestoreInProgress.value) return;
    ++_generation;
    _session?.cancel();
    _session = null;
    _paging = false;
    _cancelLocal();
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
    _session?.cancel();
    databaseRestoreInProgress.removeListener(_invalidateForRestore);
    unawaited(_blocks?.cancel());
    return super.close();
  }
}

class _BlockedRoomsChanged extends SearchEvent {
  const _BlockedRoomsChanged();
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

  Future<void> readRooms(SearchSession session, void Function() publish) async {
    while (rooms != null && session.isCurrent()) {
      await session.loadCachedMatches(
          rooms: _batch(rooms, () => rooms = null), publish: publish);
      if (rooms != null) await Future<void>.delayed(Duration.zero);
    }
  }

  Future<void> read(SearchSession session, void Function() publish) async {
    await session.loadCachedMatches(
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
