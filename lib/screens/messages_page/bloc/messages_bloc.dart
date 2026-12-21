import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'messages_event.dart';
import 'messages_state.dart';
import '../widgets/message_body.dart';

class MessagesBloc extends Bloc<MessagesEvent, MessagesState> {
  final int maxItems = 50;
  final WebexApis webexApis;
  final _messages = messagesHistory;
  final int _accountGeneration = currentAccountGeneration;
  bool get _active =>
      !isClosed && _accountGeneration == currentAccountGeneration;
  int _loadGeneration = 0;
  _HistoryLoad? _historyLoad;
  final Set<String> _pendingDeletes = {};
  // A successful DELETE is authoritative even when a refresh already in
  // flight returns a pre-deletion snapshot. IDs are scoped to their room.
  final Map<String, Set<String>> _confirmedDeletes = {};
  final Map<String, String> _failedDeletes = {};
  final Map<String, Message> _deleteTargets = {};
  String? _activeRoomId;
  _RoomSearch? _searchSession;
  // Visible history may contain an old cached segment across an uncached gap.
  // Page from the last raw API boundary, never from that visible tail.
  final _historyCursors = <String, String?>{};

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
      if (event is _TrailingMessages &&
          event.expectedGeneration != _loadGeneration) {
        return;
      }
      final running = _historyLoad;
      if (event.forceRefresh &&
          running != null &&
          running.roomId == event.roomId &&
          running.generation == _loadGeneration &&
          _activeRoomId == event.roomId &&
          _searchSession == null) {
        // A signal received during REST may describe a newer server version.
        // Keep one trailing reconciliation instead of dropping it or fanning out.
        running.dirty = true;
        return;
      }
      final sameRoom = _activeRoomId == event.roomId;
      _activeRoomId = event.roomId;
      final generation = ++_loadGeneration;
      final load = _HistoryLoad(event.roomId, generation);
      _historyLoad = load;
      _searchSession = null;
      try {
        MessagesLoaded? previous = sameRoom &&
                state is MessagesLoaded &&
                state is! MessagesSearchLoaded &&
                (state as MessagesLoaded)
                    .messages
                    .every((m) => m.roomId == event.roomId)
            ? state as MessagesLoaded
            : null;

        if (previous == null) {
          logger?.debug(
              'Attempting to load messages from cache for room ${event.roomId}...',
              source: 'MessagesBloc');
          try {
            final cachedItems = await _messages?.read(event.roomId);
            if (!_active || generation != _loadGeneration || emit.isDone) {
              return;
            }
            if (cachedItems != null) {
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
                  .where((message) =>
                      message.roomId == event.roomId && !_wasDeleted(message))
                  .toList();
              final hasMore =
                  await _messages?.read('${event.roomId}_has_more') as bool?;
              final before = await _messages
                  ?.read('${event.roomId}_history_before') as String?;
              if (!_active || generation != _loadGeneration || emit.isDone) {
                return;
              }
              previous = _withMutations(
                  MessagesLoaded(
                    messages: messages,
                    hasMore: hasMore ?? messages.length >= maxItems,
                  ),
                  event.roomId);
              _historyCursors[event.roomId] =
                  before ?? messages.lastOrNull?.created?.toIso8601String();
            }
          } catch (e, st) {
            logger?.error('Failed to load messages from cache',
                source: 'MessagesBloc',
                stackTrace: st,
                extra: {'room_id': event.roomId});
          }
        }

        if (!_active || generation != _loadGeneration || emit.isDone) return;
        emit(previous?.copyWith(isRefreshing: true) ?? MessagesLoading());

        try {
          final response =
              await webexApis.getMessages(max: maxItems, roomId: event.roomId);
          // Mercury bursts can overlap REST requests. Only the newest request
          // may publish state or cache data, even if an older response arrives last.
          if (!_active || generation != _loadGeneration || emit.isDone) return;
          if (response['items'] != null) {
            var messages = (response['items'] as List)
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
                .where((message) =>
                    message.roomId == event.roomId && !_wasDeleted(message))
                .toList();
            // A newest-page snapshot says nothing about older cached history.
            // Only reconcile the covered interval; never infer older deletions.
            final boundary = messages
                .map((m) => m.created)
                .whereType<DateTime>()
                .fold<DateTime?>(
                    null,
                    (oldest, date) => oldest == null || date.isBefore(oldest)
                        ? date
                        : oldest);
            final ids = messages.map((m) => m.id).toSet();
            final overlaps =
                previous?.messages.any((m) => ids.contains(m.id)) ?? false;
            final older = previous?.messages
                    .where((m) =>
                        !ids.contains(m.id) &&
                        boundary != null &&
                        m.created != null &&
                        m.created!.isBefore(boundary) &&
                        !_wasDeleted(m))
                    .toList() ??
                <Message>[];
            messages = [...messages, ...older];
            final joined = older.isNotEmpty && overlaps;
            final cursor = joined
                ? _historyCursors[event.roomId] ??
                    previous!.messages.lastOrNull?.created?.toIso8601String()
                : boundary?.toIso8601String();
            final hasMore = joined
                ? previous!.hasMore
                : (response['items'] as List).length >= maxItems;
            try {
              await _messages?.putRows(
                  event.roomId, messages, (message) => message.toJson(), {
                '${event.roomId}_cached_at':
                    DateTime.now().millisecondsSinceEpoch,
                '${event.roomId}_has_more': hasMore,
                '${event.roomId}_history_before': cursor,
              });
            } catch (_) {/* Network rows remain usable without persistence. */}
            if (!_active || generation != _loadGeneration || emit.isDone) {
              return;
            }
            _historyCursors[event.roomId] = cursor;
            emit(_withMutations(
                MessagesLoaded(
                  messages: _withoutDeleted(messages),
                  hasMore: hasMore,
                ),
                event.roomId));
          } else {
            emit(previous == null
                ? MessagesError('Failed to load messages.')
                : _withMutations(
                    previous.copyWith(
                        messages: _withoutDeleted(previous.messages),
                        isRefreshing: false,
                        refreshError: 'Could not refresh messages.'),
                    event.roomId));
          }
        } catch (e, st) {
          if (!_active || generation != _loadGeneration || emit.isDone) return;
          logger?.error('Error during API call',
              source: 'MessagesBloc',
              stackTrace: st,
              extra: {'room_id': event.roomId});
          emit(previous == null
              ? MessagesError('Could not load messages.')
              : _withMutations(
                  previous.copyWith(
                      messages: _withoutDeleted(previous.messages),
                      isRefreshing: false,
                      refreshError: 'Could not refresh messages.'),
                  event.roomId));
        }
      } finally {
        if (identical(_historyLoad, load)) _historyLoad = null;
        if (load.dirty &&
            _active &&
            generation == _loadGeneration &&
            _activeRoomId == event.roomId &&
            _searchSession == null) {
          add(_TrailingMessages(event.roomId, generation));
        }
      }
    });

    on<LoadMoreMessages>((event, emit) async {
      if (!_active) return;
      if (state is! MessagesLoaded) return;
      if (state is MessagesSearchLoaded) return;
      final currentState = state as MessagesLoaded;

      if (!currentState.hasMore ||
          currentState.isLoadingMore ||
          currentState.isRefreshing) {
        return;
      }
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

        final before = _historyCursors[lastMessage!.roomId] ??
            lastMessage.created!.toIso8601String();
        final response = await webexApis.getMessages(
          max: maxItems,
          roomId: lastMessage.roomId,
          before: before,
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
              .where((message) =>
                  message.roomId == lastMessage.roomId && !_wasDeleted(message))
              .toList();

          // Page data is authoritative for IDs also present in an old cache.
          final byId = {
            for (final message in currentState.messages) message.id: message
          };
          for (final message in newMessages) {
            byId[message.id] = message;
          }

          final allMessages = _withoutDeleted(byId.values);
          allMessages.sort((a, b) =>
              (b.created ?? DateTime(0)).compareTo(a.created ?? DateTime(0)));
          final rawDates = (response['items'] as List)
              .whereType<Map>()
              .map((m) => DateTime.tryParse(m['created']?.toString() ?? ''))
              .whereType<DateTime>();
          final oldest = rawDates.fold<DateTime?>(
              null,
              (oldest, date) =>
                  oldest == null || date.isBefore(oldest) ? date : oldest);
          final hasMore = (response['items'] as List).length >= maxItems &&
              oldest != null &&
              oldest.isBefore(DateTime.parse(before));
          try {
            await _messages?.putRows(lastMessage.roomId, allMessages,
                (message) => message.toJson(), {
              '${lastMessage.roomId}_has_more': hasMore,
              '${lastMessage.roomId}_history_before': oldest?.toIso8601String(),
            });
          } catch (_) {
            /* Fetched history remains usable without persistence. */
          }
          if (!_active || generation != _loadGeneration || emit.isDone) return;
          _historyCursors[lastMessage.roomId] = oldest?.toIso8601String();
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
      final search = _RoomSearch(event.roomId, event.query.trim());
      _searchSession = search;
      try {
        final cached = await _messages?.read(event.roomId);
        if (!_active || generation != _loadGeneration || emit.isDone) return;
        if (cached is List) {
          for (final item in cached) {
            try {
              _addSearchMessage(search,
                  Message.fromJson(Map<String, dynamic>.from(item as Map)));
            } catch (_) {}
          }
        }
      } catch (_) {/* Damaged local data must not prevent remote search. */}
      if (!_active || generation != _loadGeneration || emit.isDone) return;
      emit(_searchState(search, searching: true));
      await _scanSearch(search, generation, emit);
    });
    on<LoadMoreSearchMessages>((event, emit) async {
      final search = _searchSession;
      if (!_active ||
          search == null ||
          search.busy ||
          state is! MessagesSearchLoaded) {
        return;
      }
      if (!(state as MessagesSearchLoaded).hasMore) return;
      search.limit = (state as MessagesSearchLoaded).messages.length + 10;
      final generation = _loadGeneration;
      emit(_searchState(search, loadingMore: true));
      if (_searchMatches(search).length >= search.limit ||
          !search.remoteHasMore) {
        emit(_searchState(search));
      } else {
        await _scanSearch(search, generation, emit);
      }
    });
  }

  void _addSearchMessage(_RoomSearch search, Message message) {
    if (message.roomId != search.roomId) return;
    // An authoritative edit can make a previously cached match stop matching.
    search.matches.remove(message.id);
    if (!_wasDeleted(message) &&
        MessageBody.plainText(
                text: message.text,
                markdown: message.markdown,
                html: message.html)
            .toLowerCase()
            .contains(search.query.toLowerCase())) {
      search.matches[message.id] = message;
    }
  }

  List<Message> _searchMatches(_RoomSearch search) {
    final messages = _withoutDeleted(search.matches.values);
    messages.sort((a, b) =>
        (b.created ?? DateTime(0)).compareTo(a.created ?? DateTime(0)));
    return messages;
  }

  MessagesSearchLoaded _searchState(_RoomSearch search,
      {bool searching = false, bool loadingMore = false, String? error}) {
    final matches = _searchMatches(search);
    return _withMutations(
        MessagesSearchLoaded(
          query: search.query,
          messages: matches.take(search.limit).toList(),
          isSearching: searching,
          isLoadingMore: loadingMore,
          hasMore: matches.length > search.limit || search.remoteHasMore,
          paginationError: error,
        ),
        search.roomId) as MessagesSearchLoaded;
  }

  Future<void> _scanSearch(
      _RoomSearch search, int generation, Emitter<MessagesState> emit) async {
    bool current() =>
        _active &&
        generation == _loadGeneration &&
        identical(search, _searchSession) &&
        !emit.isDone;
    search.busy = true;
    try {
      // A sparse query must not initiate an unbounded crawl. Each scroll may
      // scan three raw pages even if none contains a matching message.
      for (var page = 0; page < 3 && search.remoteHasMore; page++) {
        final response = await webexApis.getMessages(
            max: maxItems, roomId: search.roomId, before: search.before);
        if (!current()) return;
        final items = response['items'];
        if (items is! List) {
          throw const FormatException('Missing message items');
        }
        DateTime? oldest;
        final pageMessages = <Message>[];
        for (final item in items) {
          final message =
              Message.fromJson(Map<String, dynamic>.from(item as Map));
          if (message.roomId != search.roomId || message.created == null) {
            throw const FormatException('Invalid message page');
          }
          final date = message.created!;
          if (oldest == null || date.isBefore(oldest)) oldest = date;
          pageMessages.add(message);
        }
        if (oldest != null) {
          final boundary = oldest;
          final upper =
              search.before == null ? null : DateTime.parse(search.before!);
          final pageIds = pageMessages.map((m) => m.id).toSet();
          search.matches.removeWhere((id, message) {
            final created = message.created;
            // Boundary ties may span pages: absence there is not deletion.
            return !pageIds.contains(id) &&
                created != null &&
                created.isAfter(boundary) &&
                (upper == null || created.isBefore(upper));
          });
        }
        for (final message in pageMessages) {
          _addSearchMessage(search, message);
        }
        final next = oldest?.toIso8601String();
        search.remoteHasMore = items.length >= maxItems &&
            next != null &&
            (search.before == null ||
                oldest!.isBefore(DateTime.parse(search.before!)));
        search.before = next;
        if (_searchMatches(search).length >= search.limit) break;
      }
      if (current()) emit(_searchState(search));
    } catch (_) {
      if (current()) {
        emit(_searchState(search,
            error: 'Could not search older messages. Try again.'));
      }
    } finally {
      search.busy = false;
    }
  }

  @override
  Future<void> close() {
    ++_loadGeneration;
    return super.close();
  }
}

class _RoomSearch {
  _RoomSearch(this.roomId, this.query);
  final String roomId;
  final String query;
  final matches = <String, Message>{};
  String? before;
  int limit = 10;
  bool remoteHasMore = true;
  bool busy = false;
}

class _HistoryLoad {
  _HistoryLoad(this.roomId, this.generation);
  final String roomId;
  final int generation;
  bool dirty = false;
}

// Recheck ownership when dequeued: navigation may already be queued when the
// completed request schedules this follow-up.
class _TrailingMessages extends LoadMessages {
  const _TrailingMessages(super.roomId, this.expectedGeneration)
      : super(forceRefresh: true);
  final int expectedGeneration;
}
