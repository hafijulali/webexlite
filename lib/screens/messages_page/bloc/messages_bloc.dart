import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hive_ce/hive.dart';

import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/init.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'messages_event.dart';
import 'messages_state.dart';

class MessagesBloc extends Bloc<MessagesEvent, MessagesState> {
  final int maxItems = 50;
  final WebexApis webexApis;
  final Box<dynamic>? _messages = messagesDatabase;
  final Box<dynamic>? _settings = settingsDatabase;
  final int _accountGeneration = currentAccountGeneration;
  bool get _active =>
      !isClosed && _accountGeneration == currentAccountGeneration;
  int _loadGeneration = 0;
  final Set<String> _pendingDeletes = {};
  // A successful DELETE is authoritative even when a refresh already in
  // flight returns a pre-deletion snapshot. IDs are scoped to their room.
  final Map<String, Set<String>> _confirmedDeletes = {};
  final Map<String, String> _failedDeletes = {};
  final Map<String, Message> _deleteTargets = {};
  String? _activeRoomId;

  bool _wasDeleted(Message message) =>
      _confirmedDeletes[message.roomId]?.contains(message.id) ?? false;

  List<Message> _withoutDeleted(Iterable<Message> messages) =>
      messages.where((message) => !_wasDeleted(message)).toList();

  MessagesLoaded _withMutations(MessagesLoaded loaded, String roomId) {
    final failedId = _failedDeletes[roomId];
    final hasFailure = failedId != null &&
        (loaded.messages.any((message) => message.id == failedId) ||
            _deleteTargets[failedId]?.roomId == roomId);
    return loaded.copyWith(
      deletedMessageIds: Set.unmodifiable(_confirmedDeletes[roomId] ?? {}),
      deletingMessageIds: Set.unmodifiable(loaded.messages
          .where((message) => _pendingDeletes.contains(message.id))
          .map((message) => message.id)),
      deleteError:
          hasFailure ? 'Message could not be deleted. Try again.' : null,
      failedDeleteMessageId: hasFailure ? failedId : null,
      clearDeleteError: !hasFailure,
    );
  }

  MessagesBloc({required this.webexApis}) : super(MessagesInitial()) {
    on<LoadMessages>((event, emit) async {
      if (!_active) return;
      _activeRoomId = event.roomId;
      final generation = ++_loadGeneration;
      final cacheExpiryTime = _settings?.get(
            Constants().cacheExpiryTimeSettingsKey,
            defaultValue: 60,
          ) as int? ??
          60;

      if (!event.forceRefresh) {
        logger?.debug(
            'Attempting to load messages from cache for room ${event.roomId}...',
            source: 'MessagesBloc');
        try {
          final cachedItems = _messages?.get(event.roomId);
          final cachedAt = _messages?.get('${event.roomId}_cached_at') as int?;

          if (cachedItems != null && cachedAt != null) {
            final now = DateTime.now().millisecondsSinceEpoch;
            final isCacheValid =
                (now - cachedAt) < (cacheExpiryTime * 60 * 1000);

            if (isCacheValid) {
              logger?.debug(
                  'Returning cached messages for room ${event.roomId}',
                  source: 'MessagesBloc');
              final messages = (cachedItems as List)
                  .map((item) {
                    try {
                      return Message.fromJson(Map<String, dynamic>.from(item));
                    } catch (e, st) {
                      logger?.error(
                        'Error parsing cached message',
                        source: 'MessagesBloc',
                        stackTrace: st,
                        extra: {'json_data': item, 'room_id': event.roomId},
                        tags: {'parsing_context': 'cached_message'},
                      );
                      return null;
                    }
                  })
                  .whereType<Message>()
                  .where((message) => !_wasDeleted(message))
                  .toList();
              emit(_withMutations(
                  MessagesLoaded(
                    messages: messages,
                    hasMore:
                        _messages?.get('${event.roomId}_has_more') as bool? ??
                            messages.length >= maxItems,
                  ),
                  event.roomId));
              return;
            } else {
              logger?.debug('Messages cache expired for room ${event.roomId}',
                  source: 'MessagesBloc');
            }
          }
        } catch (e, st) {
          logger?.error('Failed to load messages from cache',
              source: 'MessagesBloc',
              stackTrace: st,
              extra: {'room_id': event.roomId});
        }
      }

      emit(MessagesLoading());

      try {
        final response =
            await webexApis.getMessages(max: maxItems, roomId: event.roomId);
        // Mercury bursts can overlap REST requests. Only the newest request
        // may publish state or cache data, even if an older response arrives last.
        if (!_active || generation != _loadGeneration || emit.isDone) return;
        if (response['items'] != null) {
          final messages = (response['items'] as List)
              .map((item) {
                try {
                  return Message.fromJson(item as Map<String, dynamic>);
                } catch (e, st) {
                  logger?.error(
                    'Error parsing API message',
                    source: 'MessagesBloc',
                    stackTrace: st,
                    extra: {'json_data': item},
                    tags: {'parsing_context': 'api_message'},
                  );
                  return null;
                }
              })
              .whereType<Message>()
              .where((message) => !_wasDeleted(message))
              .toList();

          await _messages?.put(
              event.roomId,
              (response['items'] as List)
                  .where((item) =>
                      item is! Map ||
                      !(_confirmedDeletes[event.roomId]?.contains(item['id']) ??
                          false))
                  .toList());
          if (!_active || generation != _loadGeneration || emit.isDone) return;
          await _messages?.put('${event.roomId}_cached_at',
              DateTime.now().millisecondsSinceEpoch);
          if (!_active || generation != _loadGeneration || emit.isDone) return;
          await _messages?.put('${event.roomId}_has_more',
              (response['items'] as List).length >= maxItems);
          if (!_active || generation != _loadGeneration || emit.isDone) return;
          emit(_withMutations(
              MessagesLoaded(
                messages: _withoutDeleted(messages),
                hasMore: (response['items'] as List).length >= maxItems,
              ),
              event.roomId));
        } else {
          emit(MessagesError(
              response['message'] as String? ?? 'Failed to load messages.'));
        }
      } catch (e, st) {
        if (!_active || generation != _loadGeneration || emit.isDone) return;
        logger?.error('Error during API call',
            source: 'MessagesBloc',
            stackTrace: st,
            extra: {'room_id': event.roomId});
        emit(MessagesError(e.toString()));
      }
    });

    on<LoadMoreMessages>((event, emit) async {
      if (!_active) return;
      if (state is! MessagesLoaded) return;
      final currentState = state as MessagesLoaded;

      if (!currentState.hasMore || currentState.isLoadingMore) return;
      final generation = ++_loadGeneration;

      emit(currentState.copyWith(
          isLoadingMore: true, clearPaginationError: true));

      try {
        final lastMessage = currentState.messages.isNotEmpty
            ? currentState.messages.last
            : null;
        if (lastMessage?.created == null) {
          emit(currentState.copyWith(hasMore: false, isLoadingMore: false));
          return;
        }

        final response = await webexApis.getMessages(
          max: maxItems,
          roomId: lastMessage?.roomId ?? '',
          before: lastMessage?.created?.toIso8601String(),
        );
        if (!_active || generation != _loadGeneration || emit.isDone) return;

        if (response['items'] != null) {
          final newMessages = (response['items'] as List)
              .map((item) {
                try {
                  return Message.fromJson(item as Map<String, dynamic>);
                } catch (e, st) {
                  logger?.error(
                    'Error parsing API message (load more)',
                    source: 'MessagesBloc',
                    stackTrace: st,
                    extra: {'json_data': item},
                    tags: {'parsing_context': 'api_message'},
                  );
                  return null;
                }
              })
              .whereType<Message>()
              .where((message) => !_wasDeleted(message))
              .toList();

          // Skip duplicates
          final filteredNewMessages = <Message>[];
          final seen =
              currentState.messages.map((message) => message.id).toSet();
          for (final message in newMessages) {
            if (seen.add(message.id)) filteredNewMessages.add(message);
          }

          final allMessages = _withoutDeleted(
              [...currentState.messages, ...filteredNewMessages]);
          final hasMore = (response['items'] as List).length >= maxItems &&
              filteredNewMessages.isNotEmpty;
          await _messages?.putAll({
            lastMessage!.roomId:
                allMessages.map((message) => message.toJson()).toList(),
            '${lastMessage.roomId}_has_more': hasMore,
          });
          if (!_active || generation != _loadGeneration || emit.isDone) return;
          final latest = state as MessagesLoaded;
          emit(latest.copyWith(
            messages: allMessages,
            hasMore: hasMore,
            isLoadingMore: false,
            clearPaginationError: true,
          ));
        } else {
          throw StateError('Missing message page items');
        }
      } catch (e, st) {
        if (!_active || generation != _loadGeneration || emit.isDone) return;
        logger?.error('Error loading more messages',
            source: 'MessagesBloc',
            stackTrace: st,
            extra: {'error': e.toString()});
        final latest =
            state is MessagesLoaded ? state as MessagesLoaded : currentState;
        emit(latest.copyWith(
            messages: _withoutDeleted(latest.messages),
            isLoadingMore: false,
            paginationError: 'Could not load older messages.'));
      }
    });

    on<DeleteMessage>((event, emit) async {
      if (!_active) return;
      if (state is! MessagesLoaded ||
          _pendingDeletes.contains(event.messageId)) {
        return;
      }
      final currentState = state as MessagesLoaded;
      final target = currentState.messages
              .where((message) => message.id == event.messageId)
              .firstOrNull ??
          event.message ??
          _deleteTargets[event.messageId];
      if (target == null ||
          target.id != event.messageId ||
          target.roomId != _activeRoomId) {
        return;
      }
      _deleteTargets[event.messageId] = target;
      _failedDeletes.remove(target.roomId);
      _pendingDeletes.add(event.messageId);
      emit(currentState.copyWith(
        deletingMessageIds: Set.unmodifiable(
            {...currentState.deletingMessageIds, event.messageId}),
        clearDeleteError: true,
      ));
      try {
        await webexApis.deleteMessage(event.messageId);
        if (!_active || emit.isDone) return;
        (_confirmedDeletes[target.roomId] ??= {}).add(event.messageId);
        // Invalidate only this room. If an overlapping refresh writes later,
        // it filters confirmed deletions before publishing or caching them.
        try {
          final cache = _messages;
          await cache?.delete(target.roomId);
          if (!_active || emit.isDone) return;
          await cache?.delete('${target.roomId}_cached_at');
        } catch (_) {
          // Cache persistence cannot turn a confirmed server deletion into a
          // failed operation; this bloc still filters the authoritative ID.
        }
        if (!_active ||
            emit.isDone ||
            state is! MessagesLoaded ||
            _activeRoomId != target.roomId) {
          return;
        }
        final latest = state as MessagesLoaded;
        emit(latest.copyWith(
          messages: _withoutDeleted(latest.messages),
          deletedMessageIds:
              Set.unmodifiable(_confirmedDeletes[target.roomId] ?? {}),
          deletingMessageIds: Set.unmodifiable(
              {...latest.deletingMessageIds}..remove(event.messageId)),
        ));
      } catch (_) {
        if (!_active || emit.isDone || _activeRoomId != target.roomId) {
          return;
        }
        _pendingDeletes.remove(event.messageId);
        _failedDeletes[target.roomId] = event.messageId;
        if (state is! MessagesLoaded) return;
        final latest = state as MessagesLoaded;
        emit(latest.copyWith(
          deletingMessageIds: Set.unmodifiable(
              {...latest.deletingMessageIds}..remove(event.messageId)),
          deleteError: 'Message could not be deleted. Try again.',
          failedDeleteMessageId: event.messageId,
        ));
      } finally {
        _pendingDeletes.remove(event.messageId);
      }
    });

    on<SearchMessages>((event, emit) async {
      if (!_active) return;
      _activeRoomId = event.roomId;
      final generation = ++_loadGeneration;

      emit(MessagesSearching(event.query));

      try {
        final response = await webexApis.getMessages(
          max: 50,
          roomId: event.roomId,
        );
        if (!_active || generation != _loadGeneration || emit.isDone) return;

        if (response['items'] != null) {
          final allMessages = (response['items'] as List)
              .map((item) {
                try {
                  return Message.fromJson(item as Map<String, dynamic>);
                } catch (e, st) {
                  logger?.error(
                    'Error parsing message during search',
                    source: 'MessagesBloc',
                    stackTrace: st,
                  );
                  return null;
                }
              })
              .whereType<Message>()
              .where((message) => !_wasDeleted(message))
              .toList();

          final filteredMessages = allMessages
              .where((msg) =>
                  msg.text != null &&
                  msg.text!.toLowerCase().contains(event.query.toLowerCase()))
              .toList();

          emit(_withMutations(
              MessagesLoaded(
                messages: filteredMessages,
                hasMore: false,
                isLoadingMore: false,
              ),
              event.roomId));
        }
      } catch (e, st) {
        if (!_active || generation != _loadGeneration || emit.isDone) return;
        logger?.error('Error searching messages',
            source: 'MessagesBloc', stackTrace: st);
        emit(MessagesError(e.toString()));
      }
    });
  }

  @override
  Future<void> close() {
    ++_loadGeneration;
    return super.close();
  }
}
