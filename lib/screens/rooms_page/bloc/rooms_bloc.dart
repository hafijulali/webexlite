import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'rooms_event.dart';
import 'rooms_state.dart';

class RoomsBloc extends Bloc<RoomsEvent, RoomsState> {
  final WebexApis webexApis;
  final Box<dynamic>? _rooms = roomsDatabase;
  final Box<dynamic>? _blocks = blockDatabase;
  final _visitedPageLinks = <String>{};
  Set<String>? _validatedRoomIds;
  final int _generation = currentAccountGeneration;
  bool _hasFreshRooms = false;
  bool get hasFreshRooms => _hasFreshRooms;
  Future<void>? _requests;
  Completer<void>? _refreshCompletion;
  bool _closing = false;
  bool get _active =>
      !_closing && !isClosed && _generation == currentAccountGeneration;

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

  RoomsBloc({required this.webexApis}) : super(RoomsInitial()) {
    on<LoadRooms>((event, emit) => _serialize(() async {
          if (emit.isDone) return;
          _visitedPageLinks.clear();
          _validatedRoomIds = null;
          if (state is! RoomsLoaded) {
            logger?.debug('Attempting to load rooms from cache...',
                source: 'RoomsBloc');
            try {
              final cachedRoomsJson = _rooms?.get('rooms');
              if (cachedRoomsJson != null) {
                // A missing legacy cursor is unknown, not proof of more rows.
                {
                  logger?.debug('Showing cached rooms while refreshing',
                      source: 'RoomsBloc');
                  final rooms = (cachedRoomsJson as List)
                      .map((item) {
                        try {
                          return Room.fromJson(Map<String, dynamic>.from(item));
                        } catch (e, st) {
                          logger?.error(
                            'Error parsing cached room',
                            source: 'RoomsBloc',
                            stackTrace: st,
                            extra: {'json_data': item},
                            tags: {'parsing_context': 'cached_room'},
                          );
                          return null;
                        }
                      })
                      .whereType<Room>()
                      .toList();
                  emit(RoomsLoaded(
                    rooms: rooms,
                    hasMore: _rooms!.get('rooms_next_link') != null,
                    nextLink: _rooms!.get('rooms_next_link') as String?,
                    isRefreshing: true,
                  ));
                }
              }
            } catch (e, st) {
              logger?.error('Failed to load rooms from cache',
                  source: 'RoomsBloc', stackTrace: st);
            }
          }

          final previous = state is RoomsLoaded ? state as RoomsLoaded : null;
          final background = previous != null;
          emit(background
              ? previous.copyWith(isRefreshing: true)
              : RoomsLoading());

          try {
            logger?.debug('LoadRooms: requesting maxItems=$maxItems',
                source: 'RoomsBloc');
            final response = await webexApis.getRooms(max: maxItems);
            if (!_active || emit.isDone) return;
            if (response['items'] != null) {
              final rooms = (response['items'] as List)
                  .map((item) {
                    try {
                      return Room.fromJson(item as Map<String, dynamic>);
                    } catch (e, st) {
                      logger?.error(
                        'Error parsing API room',
                        source: 'RoomsBloc',
                        stackTrace: st,
                        extra: {'json_data': item},
                        tags: {'parsing_context': 'api_room'},
                      );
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
              final mergedRooms = <String, Room>{
                for (final room in rooms) room.id: room,
              };
              if ((nextLink != null || !completePage) && previous != null) {
                for (final room in previous.rooms) {
                  mergedRooms.putIfAbsent(room.id, () => room);
                }
              }
              final visibleRooms = mergedRooms.values.toList();
              logger?.debug(
                  'LoadRooms: items=${rooms.length}, nextLink=${nextLink != null}',
                  source: 'RoomsBloc');

              await _cacheRooms(visibleRooms, nextLink);
              if (!_active || emit.isDone) return;
              _hasFreshRooms = true;
              emit(RoomsLoaded(
                rooms: visibleRooms,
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
          } catch (e, st) {
            logger?.error('Error during API call',
                source: 'RoomsBloc',
                stackTrace: st,
                extra: {'error': e.toString()});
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
            logger?.debug('LoadMoreRooms: nextLink=${currentState.nextLink}',
                source: 'RoomsBloc');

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
                    } catch (e, st) {
                      logger?.error(
                        'Error parsing API room (load more)',
                        source: 'RoomsBloc',
                        stackTrace: st,
                        extra: {'json_data': item},
                        tags: {'parsing_context': 'api_room'},
                      );
                      return null;
                    }
                  })
                  .whereType<Room>()
                  .toList();

              logger?.debug('LoadMoreRooms: newRooms=${newRooms.length}',
                  source: 'RoomsBloc');

              // Retain row positions, but accept fresh metadata for rooms that
              // are already visible from cache or an earlier page.
              final mergedRooms = <String, Room>{
                for (final room in currentState.rooms) room.id: room,
              };
              for (final room in newRooms) {
                mergedRooms[room.id] = room;
              }
              if (newRooms.length != (response['items'] as List).length) {
                // A partially decoded response cannot prove a room was removed.
                _validatedRoomIds = null;
              }
              _validatedRoomIds?.addAll(newRooms.map((room) => room.id));

              _visitedPageLinks.add(currentState.nextLink!);
              final returnedLink = response['nextLink'] as String?;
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
              await _cacheRooms(allRooms, nextLink);
              if (!_active || emit.isDone || !identical(state, loadingState)) {
                return;
              }
              emit(RoomsLoaded(
                rooms: allRooms,
                hasMore: nextLink != null,
                isLoadingMore: false,
                nextLink: nextLink,
              ));
            } else {
              throw StateError('Missing room page items');
            }
          } catch (e, st) {
            logger?.error('Error loading more rooms',
                source: 'RoomsBloc',
                stackTrace: st,
                extra: {'error': e.toString()});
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

  Future<void> _cacheRooms(List<Room> rooms, String? nextLink) async {
    if (!_active) return;
    try {
      await _rooms?.putAll({
        'rooms': rooms.map((room) => room.toJson()).toList(),
        'rooms_next_link': nextLink,
        'rooms_cached_at': DateTime.now().millisecondsSinceEpoch,
      });
    } catch (_) {/* A cache failure must not discard fetched rows. */}
  }
}
