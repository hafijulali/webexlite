import 'dart:async';

import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/init.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'rooms_event.dart';
import 'rooms_state.dart';

class RoomsBloc extends Bloc<RoomsEvent, RoomsState> {
  final WebexApis webexApis;
  final Box<dynamic>? _rooms = roomsDatabase;
  final Box<dynamic>? _settings = settingsDatabase;
  final Box<dynamic>? _blocks = blockDatabase;
  final _visitedPageLinks = <String>{};
  final int _generation = currentAccountGeneration;
  bool _hasFreshRooms = false;
  bool get hasFreshRooms => _hasFreshRooms;
  Future<void>? _requests;
  bool get _active => !isClosed && _generation == currentAccountGeneration;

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
          final cacheExpiryTime = _settings?.get(
                Constants().cacheExpiryTimeSettingsKey,
                defaultValue: 60,
              ) as int? ??
              60;

          if (!event.forceRefresh) {
            logger?.debug('Attempting to load rooms from cache...',
                source: 'RoomsBloc');
            try {
              final cachedRoomsJson = _rooms?.get('rooms');
              final cachedAt = _rooms?.get('rooms_cached_at') as int?;

              if (cachedRoomsJson != null && cachedAt != null) {
                final now = DateTime.now().millisecondsSinceEpoch;
                final isCacheValid =
                    (now - cachedAt) < (cacheExpiryTime * 60 * 1000);

                // Older caches lack the cursor: refresh those once rather than
                // guessing that the cached row count implies another page.
                if (isCacheValid && _rooms!.containsKey('rooms_next_link')) {
                  logger?.debug('Returning cached rooms (cache valid)',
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
                  ));
                  return;
                } else {
                  logger?.debug('Rooms cache expired', source: 'RoomsBloc');
                }
              }
            } catch (e, st) {
              logger?.error('Failed to load rooms from cache',
                  source: 'RoomsBloc', stackTrace: st);
            }
          }

          final previous = state is RoomsLoaded ? state as RoomsLoaded : null;
          final background = event.background && previous != null;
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
              logger?.debug(
                  'LoadRooms: items=${rooms.length}, nextLink=${nextLink != null}',
                  source: 'RoomsBloc');

              await _cacheRooms(rooms, nextLink);
              if (!_active || emit.isDone) return;
              _hasFreshRooms = true;
              emit(RoomsLoaded(
                rooms: rooms,
                hasMore: nextLink != null,
                nextLink: nextLink,
              ));
            } else {
              emit(background
                  ? previous.copyWith(isRefreshing: false)
                  : RoomsError(response['message'] ?? 'Failed to load rooms'));
            }
          } catch (e, st) {
            logger?.error('Error during API call',
                source: 'RoomsBloc',
                stackTrace: st,
                extra: {'error': e.toString()});
            if (_active && !emit.isDone) {
              emit(background
                  ? previous.copyWith(isRefreshing: false)
                  : RoomsError(e.toString()));
            }
          }
        }));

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
            if (!_active || emit.isDone || !identical(state, loadingState))
              return;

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

              // Skip duplicates
              final seen = currentState.rooms.map((room) => room.id).toSet();
              final filteredNewRooms = <Room>[];
              for (final room in newRooms) {
                if (seen.add(room.id)) filteredNewRooms.add(room);
              }

              logger?.debug(
                  'LoadMoreRooms: filteredNewRooms=${filteredNewRooms.length}',
                  source: 'RoomsBloc');

              _visitedPageLinks.add(currentState.nextLink!);
              final returnedLink = response['nextLink'] as String?;
              // Even a duplicate-only page may lead to new rooms. Follow its
              // advancing cursor, but never repeatedly fetch the same cursor.
              final nextLink = _visitedPageLinks.contains(returnedLink)
                  ? null
                  : returnedLink;
              final allRooms = [...currentState.rooms, ...filteredNewRooms];
              await _cacheRooms(allRooms, nextLink);
              if (!_active || emit.isDone || !identical(state, loadingState))
                return;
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
    await _rooms?.putAll({
      'rooms': rooms.map((room) => room.toJson()).toList(),
      'rooms_next_link': nextLink,
      'rooms_cached_at': DateTime.now().millisecondsSinceEpoch,
    });
  }
}
