import 'package:webexlite/core/services/app_logging.dart';
import 'dart:async';

import 'package:webexlite/core/services/automatic_database_recovery.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart';
import 'package:webexlite/core/services/cache_strategy.dart';
import 'package:webexlite/core/services/room_inbox_cache.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'rooms_event.dart';
import 'rooms_state.dart';

class RoomsBloc extends Bloc<RoomsEvent, RoomsState> {
  final WebexApis webexApis;
  final CacheStrategy cacheStrategy;
  final _settings = settingsDatabase;
  final Box<dynamic>? _rooms = roomsDatabase;
  final Box<dynamic>? _blocks = blockDatabase;
  final RoomInboxCache? _inbox;
  final Future<void> Function()? beforeInitialRefresh;
  final Future<void> Function()? beforeStartupRequest;
  final _initialPaint = Completer<void>();
  final _initialNetwork = Completer<void>();
  final _initialRows = <Future<Room?>>{};
  Future<List<dynamic>?>? _legacyRows;
  int? _fetchedAt;

  Future<void> get initialCachePainted => _initialPaint.future;
  Future<void> get initialNetworkReady => _initialNetwork.future;
  bool get _canRead => _active;

  Future<Room?> requestVisibleRow(InboxRoomRow row) {
    final pending = row.loadSummary();
    if (!_initialPaint.isCompleted) _initialRows.add(pending);
    return pending;
  }

  void _finishFirstPaint() {
    _initialRows.clear();
    if (!_initialPaint.isCompleted) _initialPaint.complete();
  }

  void _allowNetwork() {
    _finishFirstPaint();
    if (!_initialNetwork.isCompleted) _initialNetwork.complete();
  }

  Future<List<dynamic>?> _readLegacyRows() => _legacyRows ??= () async {
        final raw = await _inbox?.readLegacyRows();
        return _canRead && raw is List ? raw : null;
      }();

  List<InboxRoomRow> _cachedRows(List<dynamic> rawRows) {
    final rows = <InboxRoomRow>[];
    for (final raw in rawRows) {
      if (raw is! Map) continue;
      final id = raw['id'];
      if (id is! String) continue;
      final activity = raw['lastActivity'];
      rows.add(InboxRoomRow.cached(
          id, activity is String ? activity : null, raw, () => _canRead));
    }
    return rows;
  }

  Future<Room?> _legacyRoom(String id) async {
    try {
      final rawRows = await _readLegacyRows();
      if (!_canRead || rawRows == null) return null;
      for (final raw in rawRows) {
        if (raw is Map && raw['id'] == id) {
          return Room.fromJson(raw.cast<String, dynamic>());
        }
      }
    } catch (_) {/* Do not discard the rest of an offline cache. */}
    return null;
  }

  InboxRoomRow _storedRow(InboxRoomReference reference, RoomInboxCache cache) {
    Future<Room?> full() async {
      if (!_canRead) return null;
      try {
        final room = await cache.readFull(reference.id);
        if (room != null && _canRead) return room;
      } catch (_) {/* Fall back to the original account store. */}
      return _legacyRoom(reference.id);
    }

    Future<Room?> summary() async {
      if (!_canRead) return null;
      if (reference.indexed) {
        try {
          final room = await cache.readSummary(reference.id);
          if (room != null && _canRead) return room;
        } catch (_) {/* A missing projection still allows explicit access. */}
      }
      return full();
    }

    return InboxRoomRow.stored(reference, summary, full, () => _canRead);
  }

  final _visitedPageLinks = <String>{};
  Set<String>? _validatedRoomIds;
  final int _generation = currentAccountGeneration;
  bool _hasFreshRooms = false;
  bool get hasFreshRooms => _hasFreshRooms;
  Future<void>? _requests;
  Completer<void>? _refreshCompletion;
  bool _closing = false;
  bool get _active =>
      !_closing &&
      !isClosed &&
      !databaseRestoreInProgress.value &&
      !databaseRestoreNeedsRecovery &&
      databaseRecovery?.requested != true &&
      _generation == currentAccountGeneration;

  Future<void> refresh() {
    if (!_active) return Future<void>.value();
    final pending = _refreshCompletion;
    if (pending != null) return pending.future;
    final completion = _refreshCompletion = Completer<void>();
    add(LoadRooms(forceRefresh: true, completion: completion));
    return completion.future;
  }

  void _finishRefresh(Completer<void>? completion) {
    if (completion == null) return;
    if (identical(_refreshCompletion, completion)) _refreshCompletion = null;
    if (!completion.isCompleted) completion.complete();
  }

  @override
  Future<void> close() {
    _closing = true;
    _allowNetwork();
    _finishRefresh(_refreshCompletion);
    return super.close();
  }

  Future<void> _serialize(Future<void> Function() request) {
    Future<void> run() async {
      if (_active) await request();
    }

    final next = _requests?.then((_) => run()) ?? run();
    _requests = next.catchError((Object _) {});
    return next;
  }

  RoomsBloc({
    required this.webexApis,
    this.cacheStrategy = CacheStrategy.short,
    this.beforeInitialRefresh,
    this.beforeStartupRequest,
    RoomInboxCache? inboxCache,
  })  : _inbox = inboxCache ?? _scopedInbox(),
        super(RoomsInitial()) {
    if (beforeInitialRefresh == null) _allowNetwork();
    on<LoadRooms>((event, emit) => _serialize(() async {
          if (emit.isDone) return;
          if (state is! RoomsLoaded) {
            if (_inbox == null) {
              // An injected eager box is synchronous; preserve existing
              // refresh callers' ordering without delaying its request.
              unawaited(_loadCachedInbox(emit));
            } else {
              await _loadCachedInbox(emit);
            }
          }
          if (!_active || emit.isDone) return;

          final previous = state is RoomsLoaded ? state as RoomsLoaded : null;
          if (previous != null) {
            logAppDebug(AppDebugEvent.inboxCache, AppDebugOutcome.hit);
          }
          final useFreshCache = previous != null &&
              !event.forceRefresh &&
              cacheStrategy.isFresh(_fetchedAt,
                  now: DateTime.now(), settings: _settings);
          final background = previous != null;
          if (!useFreshCache) {
            _visitedPageLinks.clear();
            _validatedRoomIds = null;
            emit(background
                ? previous.copyWith(isRefreshing: true)
                : beforeStartupRequest != null && !_initialNetwork.isCompleted
                    ? RoomsLoaded.fromRows(
                        rows: const [], hasMore: false, isRefreshing: true)
                    : RoomsLoading());
          }

          try {
            if (!_initialNetwork.isCompleted) {
              await beforeInitialRefresh!();
              if (!_canRead || emit.isDone) return;
              // The first frame registers only its visible summary reads.
              if (_initialRows.isNotEmpty) {
                await Future.wait(_initialRows.toList(growable: false));
                if (!_canRead || emit.isDone) return;
                await beforeInitialRefresh!();
              }
              _finishFirstPaint();
              await beforeStartupRequest?.call();
              if (!_canRead || emit.isDone) return;
              _allowNetwork();
            }
            if (!_canRead || emit.isDone) return;
            if (useFreshCache) {
              if (previous.isRefreshing) {
                emit(previous.copyWith(isRefreshing: false));
              }
              return;
            }
            logAppDebug(
                AppDebugEvent.inboxCache,
                background || event.forceRefresh
                    ? AppDebugOutcome.refresh
                    : AppDebugOutcome.fetch);
            final response = await webexApis.getRooms(max: maxItems);
            if (!_active || emit.isDone) return;
            if (response['items'] != null) {
              final rooms = (response['items'] as List)
                  .map((item) {
                    try {
                      return Room.fromJson(item as Map<String, dynamic>);
                    } catch (_) {
                      logger?.error('Error parsing API room',
                          source: 'RoomsBloc');
                      return null;
                    }
                  })
                  .whereType<Room>()
                  .toList();

              final nextLink = response['nextLink'] as String?;
              final completePage =
                  rooms.length == (response['items'] as List).length;
              _validatedRoomIds =
                  completePage ? rooms.map((room) => room.id).toSet() : null;
              // A first page is not the complete room list. Keep cached later
              // pages visible until this traversal reaches the actual end.
              final mergedRooms = <String, InboxRoomRow>{
                for (final room in rooms) room.id: InboxRoomRow.live(room),
              };
              if ((nextLink != null || !completePage) && previous != null) {
                for (final room in previous.roomRows) {
                  mergedRooms.putIfAbsent(room.id, () => room);
                }
              }
              final visibleRooms = mergedRooms.values.toList();

              _fetchedAt =
                  completePage ? DateTime.now().millisecondsSinceEpoch : null;
              await _cacheRooms(visibleRooms, rooms, nextLink);
              if (!_active || emit.isDone) return;
              _hasFreshRooms = true;
              emit(RoomsLoaded.fromRows(
                rows: visibleRooms,
                hasMore: nextLink != null,
                nextLink: nextLink,
              ));
            } else {
              emit(background
                  ? previous.copyWith(
                      isRefreshing: false,
                      refreshError: 'Could not refresh spaces.')
                  : RoomsError(response['message'] ?? 'Failed to load rooms'));
            }
          } catch (e) {
            logger?.error('Error during API call', source: 'RoomsBloc');
            if (_active && !emit.isDone) {
              emit(background
                  ? previous.copyWith(
                      isRefreshing: false,
                      refreshError: 'Could not refresh spaces.')
                  : RoomsError(e.toString()));
            }
          }
        }).whenComplete(() => _finishRefresh(event.completion)));

    on<LoadMoreRooms>((event, emit) => _serialize(() async {
          if (emit.isDone) return;
          if (state is! RoomsLoaded) return;
          final currentState = state as RoomsLoaded;

          if (!currentState.hasMore || currentState.isLoadingMore) return;
          if (currentState.nextLink == null) {
            emit(currentState.copyWith(hasMore: false));
            return;
          }

          final loadingState = currentState.copyWith(isLoadingMore: true);
          emit(loadingState);

          try {
            final response =
                await webexApis.getRoomsFromLink(currentState.nextLink!);

            // A refresh may replace this page while its request is in flight.
            if (!_active || emit.isDone || !identical(state, loadingState)) {
              return;
            }

            if (response['items'] is List) {
              final newRooms = (response['items'] as List)
                  .map((item) {
                    try {
                      return Room.fromJson(item as Map<String, dynamic>);
                    } catch (_) {
                      logger?.error('Error parsing API room (load more)',
                          source: 'RoomsBloc');
                      return null;
                    }
                  })
                  .whereType<Room>()
                  .toList();

              // Retain row positions, but accept fresh metadata for rooms that
              // are already visible from cache or an earlier page.
              final mergedRooms = <String, InboxRoomRow>{
                for (final room in currentState.roomRows) room.id: room,
              };
              for (final room in newRooms) {
                mergedRooms[room.id] = InboxRoomRow.live(room);
              }
              final returnedLink = response['nextLink'] as String?;
              if (newRooms.length != (response['items'] as List).length) {
                // A partially decoded response cannot prove a room was removed.
                _validatedRoomIds = null;
              }
              _validatedRoomIds?.addAll(newRooms.map((room) => room.id));

              _visitedPageLinks.add(currentState.nextLink!);
              // Even a duplicate-only page may lead to new rooms. Follow its
              // advancing cursor, but never repeatedly fetch the same cursor.
              final nextLink = _visitedPageLinks.contains(returnedLink)
                  ? null
                  : returnedLink;
              // Only a real terminal response establishes absence. A cursor
              // cycle stops pagination, but must not delete cached rooms.
              if (returnedLink == null && _validatedRoomIds != null) {
                mergedRooms
                    .removeWhere((id, _) => !_validatedRoomIds!.contains(id));
              }
              final allRooms = mergedRooms.values.toList();
              await _cacheRooms(allRooms, newRooms, nextLink);
              if (!_active || emit.isDone || !identical(state, loadingState)) {
                return;
              }
              emit(RoomsLoaded.fromRows(
                rows: allRooms,
                hasMore: nextLink != null,
                isLoadingMore: false,
                nextLink: nextLink,
              ));
            } else {
              throw StateError('Missing room page items');
            }
          } catch (_) {
            logger?.error('Error loading more rooms', source: 'RoomsBloc');
            if (_active && !emit.isDone && identical(state, loadingState)) {
              emit(currentState.copyWith(
                isLoadingMore: false,
                paginationError: 'Could not load more spaces.',
              ));
            }
          }
        }));

    on<BlockRoom>((event, emit) async {
      if (!_active) return;
      await _blocks?.put(event.roomId, "");
      if (!_active || emit.isDone) return;
      add(const LoadRooms(forceRefresh: true));
    });
  }

  static RoomInboxCache? _scopedInbox() {
    final hot = roomsInboxCache;
    final cold = roomsStore;
    return hot == null || cold == null ? null : RoomInboxCache(hot, cold);
  }

  Future<void> _loadCachedInbox(Emitter<RoomsState> emit) async {
    final cache = _inbox;
    if (cache != null) {
      RoomInboxIndex? index;
      try {
        index = await cache.readIndex();
      } catch (_) {/* Fall back to legacy rows. */}
      if (!_canRead || emit.isDone) return;
      if (index != null) {
        _fetchedAt = index.fetchedAt;
        emit(RoomsLoaded.fromRows(
          rows: index.order.map((row) => _storedRow(row, cache)).toList(),
          hasMore: index.cursor != null,
          nextLink: index.cursor,
          isRefreshing: true,
        ));
        return;
      }
      // Old installations have a single Hive value for all cached rooms. Paint
      // the shell before paying that unavoidable compatibility read.
      if (beforeInitialRefresh != null) {
        emit(RoomsLoading());
        await beforeInitialRefresh!();
      }
      if (!_canRead || emit.isDone) return;
      try {
        final restored = await cache.readColdIndex();
        if (!_canRead || emit.isDone) return;
        if (restored != null) {
          _fetchedAt = restored.fetchedAt;
          emit(RoomsLoaded.fromRows(
            rows: restored.order.map((row) => _storedRow(row, cache)).toList(),
            hasMore: restored.cursor != null,
            nextLink: restored.cursor,
            isRefreshing: true,
          ));
          return;
        }
      } catch (_) {/* Read the unchanged legacy snapshot on demand. */}
    }
    if (!_canRead || emit.isDone) return;
    try {
      final raw =
          cache == null ? _rooms?.get('rooms') : await _readLegacyRows();
      if (!_canRead || emit.isDone || raw is! List) return;
      final rawCursor = cache == null
          ? _rooms?.get('rooms_next_link')
          : await cache.readLegacyCursor();
      final fetchedAt = cache == null
          ? _rooms?.get('rooms_cached_at')
          : await cache.readLegacyFetchedAt();
      if (!_canRead || emit.isDone) return;
      _fetchedAt = fetchedAt is int ? fetchedAt : null;
      final cursor = rawCursor is String ? rawCursor : null;
      emit(RoomsLoaded.fromRows(
        rows: _cachedRows(raw),
        hasMore: cursor != null,
        nextLink: cursor,
        isRefreshing: true,
      ));
    } catch (_) {/* Failed cache reads must not block REST. */}
  }

  Future<void> _cacheRooms(
      List<InboxRoomRow> rows, List<Room> fetched, String? nextLink) async {
    if (!_canRead) return;
    try {
      if (_inbox case final cache?) {
        await cache.persist(
            order: rows.map((row) => row.reference),
            rooms: fetched,
            cursor: nextLink,
            fetchedAt: _fetchedAt,
            isCurrent: () => _canRead);
        return;
      }
      await _rooms?.putAll({
        'rooms': rows.map((row) => row.cacheValue).nonNulls.toList(),
        'rooms_next_link': nextLink,
        'rooms_cached_at': _fetchedAt,
      });
    } catch (_) {/* A cache failure must not discard fetched rows. */}
  }
}
