import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/init.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'messages_event.dart';
import 'messages_state.dart';

class MessagesBloc extends Bloc<MessagesEvent, MessagesState> {
  final int maxItems = 50;
  final WebexApis webexApis;

  MessagesBloc({required this.webexApis}) : super(MessagesInitial()) {
    on<LoadMessages>((event, emit) async {
      final cacheExpiryTime = settingsDatabase?.get(
            Constants().cacheExpiryTimeSettingsKey,
            defaultValue: 60,
          ) as int? ??
          60;

      if (!event.forceRefresh) {
        logger?.debug(
            'Attempting to load messages from cache for room ${event.roomId}...',
            source: 'MessagesBloc');
        try {
          final cachedItems = messagesDatabase?.get(event.roomId);
          final cachedAt =
              messagesDatabase?.get('${event.roomId}_cached_at') as int?;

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
                  .toList();
              emit(MessagesLoaded(
                messages: messages,
                hasMore: false,
              ));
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
              .toList();

          await messagesDatabase?.put(event.roomId, response['items']);
          await messagesDatabase?.put('${event.roomId}_cached_at',
              DateTime.now().millisecondsSinceEpoch);
          emit(MessagesLoaded(
            messages: messages,
            hasMore: messages.length >= maxItems,
          ));
        } else {
          emit(MessagesError(
              response['message'] as String? ?? 'Failed to load messages.'));
        }
      } catch (e, st) {
        logger?.error('Error during API call',
            source: 'MessagesBloc',
            stackTrace: st,
            extra: {'room_id': event.roomId});
        emit(MessagesError(e.toString()));
      }
    });

    on<LoadMoreMessages>((event, emit) async {
      if (state is! MessagesLoaded) return;
      final currentState = state as MessagesLoaded;

      if (!currentState.hasMore || currentState.isLoadingMore) return;

      emit(currentState.copyWith(isLoadingMore: true));

      try {
        final lastMessage = currentState.messages.isNotEmpty
            ? currentState.messages.last
            : null;

        final response = await webexApis.getMessages(
          max: maxItems,
          roomId: lastMessage?.roomId ?? '',
          before: lastMessage?.created?.toIso8601String(),
        );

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
              .toList();

          // Skip duplicates
          final filteredNewMessages = <Message>[];
          for (final message in newMessages) {
            if (currentState.messages.any((m) => m.id == message.id)) {
              continue;
            }
            filteredNewMessages.add(message);
          }

          final allMessages = [
            ...currentState.messages,
            ...filteredNewMessages
          ];
          emit(MessagesLoaded(
            messages: allMessages,
            hasMore: filteredNewMessages.length >= maxItems,
            isLoadingMore: false,
          ));
        }
      } catch (e, st) {
        logger?.error('Error loading more messages',
            source: 'MessagesBloc',
            stackTrace: st,
            extra: {'error': e.toString()});
        emit(currentState.copyWith(isLoadingMore: false));
      }
    });

    on<DeleteMessage>((event, emit) async {
      if (state is MessagesLoaded) {
        final currentState = state as MessagesLoaded;
        final updatedMessages = currentState.messages
            .where((msg) => msg.id != event.messageId)
            .toList();
        emit(currentState.copyWith(messages: updatedMessages));

        try {
          await webexApis.deleteMessage(event.messageId);
          logger?.debug('Message deleted: ${event.messageId}',
              source: 'MessagesBloc');
        } catch (e, st) {
          logger?.error('Failed to delete message from API',
              source: 'MessagesBloc',
              stackTrace: st,
              extra: {'message_id': event.messageId});
        }
      }
    });

    on<SearchMessages>((event, emit) async {
      if (state is! MessagesLoaded) return;

      emit(MessagesSearching(event.query));

      try {
        final response = await webexApis.getMessages(
          max: 50,
          roomId: event.roomId,
        );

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
              .toList();

          final filteredMessages = allMessages
              .where((msg) =>
                  msg.text != null &&
                  msg.text!.toLowerCase().contains(event.query.toLowerCase()))
              .toList();

          emit(MessagesLoaded(
            messages: filteredMessages,
            hasMore: false,
            isLoadingMore: false,
          ));
        }
      } catch (e, st) {
        logger?.error('Error searching messages',
            source: 'MessagesBloc', stackTrace: st);
        emit(MessagesError(e.toString()));
      }
    });
  }
}
