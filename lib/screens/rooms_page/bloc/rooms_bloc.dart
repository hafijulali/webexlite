import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/init.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'rooms_event.dart';
import 'rooms_state.dart';

class RoomsBloc extends Bloc<RoomsEvent, RoomsState> {
  final WebexApis webexApis;

  RoomsBloc({required this.webexApis}) : super(RoomsInitial()) {
    on<LoadRooms>((event, emit) async {
      final cacheExpiryTime = settingsDatabase?.get(
            Constants().cacheExpiryTimeSettingsKey,
            defaultValue: 60,
          ) as int? ??
          60;

      if (!event.forceRefresh) {
        logger?.debug('Attempting to load rooms from cache...',
            source: 'RoomsBloc');
        try {
          final cachedRoomsJson = roomsDatabase?.get('rooms');
          final cachedAt = roomsDatabase?.get('rooms_cached_at') as int?;

          if (cachedRoomsJson != null && cachedAt != null) {
            final now = DateTime.now().millisecondsSinceEpoch;
            final isCacheValid =
                (now - cachedAt) < (cacheExpiryTime * 60 * 1000);

            if (isCacheValid) {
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
                hasMore: rooms.length >= maxItems,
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

      emit(RoomsLoading());

      try {
        logger?.debug('LoadRooms: requesting maxItems=$maxItems',
            source: 'RoomsBloc');
        final response = await webexApis.getRooms(max: maxItems);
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

          await roomsDatabase?.put('rooms', response['items']);
          await roomsDatabase?.put(
              'rooms_cached_at', DateTime.now().millisecondsSinceEpoch);
          emit(RoomsLoaded(
            rooms: rooms,
            hasMore: nextLink != null,
            nextLink: nextLink,
          ));
        } else {
          emit(RoomsError(response['message'] ?? 'Failed to load rooms'));
        }
      } catch (e, st) {
        logger?.error('Error during API call',
            source: 'RoomsBloc',
            stackTrace: st,
            extra: {'error': e.toString()});
        emit(RoomsError(e.toString()));
      }
    });

    on<LoadMoreRooms>((event, emit) async {
      if (state is! RoomsLoaded) return;
      final currentState = state as RoomsLoaded;

      if (!currentState.hasMore || currentState.isLoadingMore) return;
      if (currentState.nextLink == null) {
        emit(currentState.copyWith(hasMore: false));
        return;
      }

      emit(currentState.copyWith(isLoadingMore: true));

      try {
        logger?.debug('LoadMoreRooms: nextLink=${currentState.nextLink}',
            source: 'RoomsBloc');

        final response =
            await webexApis.getRoomsFromLink(currentState.nextLink!);

        if (response['items'] != null) {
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
          final filteredNewRooms = <Room>[];
          for (final room in newRooms) {
            if (currentState.rooms.any((r) => r.id == room.id)) {
              continue;
            }
            filteredNewRooms.add(room);
          }

          logger?.debug(
              'LoadMoreRooms: filteredNewRooms=${filteredNewRooms.length}',
              source: 'RoomsBloc');

          // Stop loading if no new rooms (prevents infinite loop)
          if (filteredNewRooms.isEmpty) {
            logger?.debug('LoadMoreRooms: No new rooms, stopping pagination',
                source: 'RoomsBloc');
            emit(currentState.copyWith(
              hasMore: false,
              isLoadingMore: false,
              nextLink: null,
            ));
            return;
          }

          final nextLink = response['nextLink'] as String?;
          final allRooms = [...currentState.rooms, ...filteredNewRooms];
          emit(RoomsLoaded(
            rooms: allRooms,
            hasMore: nextLink != null,
            isLoadingMore: false,
            nextLink: nextLink,
          ));
        }
      } catch (e, st) {
        logger?.error('Error loading more rooms',
            source: 'RoomsBloc',
            stackTrace: st,
            extra: {'error': e.toString()});
        emit(currentState.copyWith(isLoadingMore: false));
      }
    });

    on<BlockRoom>((event, emit) async {
      await blockDatabase?.put(event.roomId, "");
      add(const LoadRooms(forceRefresh: true));
    });
  }
}
