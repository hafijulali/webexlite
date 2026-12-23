import 'package:webexlite/core/services/app_logging.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/message_history_pages.dart';
import 'package:webexlite/core/services/webex_rest_diagnostics.dart';
import 'package:webexlite/init.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'messages_event.dart';
import 'messages_state.dart';
import '../widgets/message_body.dart';

class MessagesBloc extends Bloc<MessagesEvent, MessagesState> {
  final int maxItems = MessageHistoryPages.pageSize;
  final WebexApis webexApis;
  final MessageHistoryPages _messages;
  final int _accountGeneration = currentAccountGeneration;
  bool get _active =>
      !isClosed &&
      _accountGeneration == currentAccountGeneration &&
      !databaseRestoreInProgress.value &&
      !databaseRestoreNeedsRecovery;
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
  // The REST frontier stays separate from the partially loaded cache chain.
  _HistoryPosition _position = _HistoryPosition.empty();
  Iterable<dynamic> _legacyTail = const [];
  int _deletionRevision = 0;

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

  MessagesBloc({required this.webexApis, MessageHistoryPages? history})
      : _messages = history ?? MessageHistoryPages(messagesHistory),
        super(MessagesInitial()) {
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
            ? (state as MessagesLoaded).copyWith(isLoadingMore: false)
            : null;

        bool current() =>
            _active && generation == _loadGeneration && !emit.isDone;

        if (previous == null) {
          _position = _HistoryPosition.empty();
          _legacyTail = const [];
          try {
            final head = await _messages
                .readPage(MessageHistoryPages.headKey(event.roomId));
            if (!current()) return;
            if (head != null) {
              _position = _HistoryPosition.fromPage(head);
              previous = _withMutations(
                  MessagesLoaded(
                    messages: _decodeCached(head.rows, event.roomId).toList(),
                    hasMore: _position.hasMore,
                  ),
                  event.roomId);
            } else {
              final legacy = await _messages.readLegacy(event.roomId);
              if (!current()) return;
              if (legacy != null) {
                final before = await _messages.readLegacyBefore(event.roomId);
                if (!current()) return;
                final hasMore = await _messages.readLegacyHasMore(event.roomId);
                if (!current()) return;
                _legacyTail = legacy.skip(maxItems);
                _position = _HistoryPosition(
                  next: MessageHistoryPages.newPageKey(),
                  before: before ??
                      _oldestDate(legacy.isEmpty ? const [] : [legacy.last])
                          ?.toIso8601String(),
                  remoteHasMore: hasMore ?? legacy.length >= maxItems,
                  readNext: false,
                );
                previous = _withMutations(
                    MessagesLoaded(
                      messages:
                          _decodeCached(legacy.take(maxItems), event.roomId)
                              .toList(),
                      hasMore: _position.hasMore || _legacyTail.isNotEmpty,
                    ),
                    event.roomId);
              }
            }
          } catch (error, stackTrace) {
            logger?.error('Failed to load messages from cache',
                source: 'MessagesBloc', stackTrace: stackTrace);
          }
        }

        if (!current()) return;
        if (previous != null) {
          logAppDebug(AppDebugEvent.messageCache, AppDebugOutcome.hit);
        }
        emit(previous?.copyWith(isRefreshing: true) ?? MessagesLoading());

        try {
          logAppDebug(
              AppDebugEvent.messageCache,
              previous == null
                  ? AppDebugOutcome.fetch
                  : AppDebugOutcome.refresh);
          final response = await _fetchMessages(event.roomId);
          // Mercury bursts can overlap REST requests. Only the newest request
          // may publish state or cache data, even if an older response arrives last.
          if (!_active || generation != _loadGeneration || emit.isDone) return;
          if (response['items'] != null) {
            var messages = (response['items'] as List)
                .map((item) {
                  try {
                    return _decodeMessage(item as Map<String, dynamic>);
                  } catch (_) {
                    logger?.error('Error parsing API message',
                        source: 'MessagesBloc');
                    return null;
                  }
                })
                .whereType<Message>()
                .where((message) =>
                    message.roomId == event.roomId && !_wasDeleted(message))
                .toList();
            // A newest-page snapshot says nothing about older cached history.
            // Only reconcile the covered interval; never infer older deletions.
            final items = response['items'] as List;
            final boundary = _oldestDate(items);
            final before = boundary?.toIso8601String();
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
            final continuation = _position;
            final joined =
                overlaps && (older.isNotEmpty || continuation.before == before);
            var position = _HistoryPosition(
              next: continuation.next,
              before: joined ? continuation.before ?? before : before,
              remoteHasMore: joined
                  ? continuation.remoteHasMore
                  : items.length >= maxItems && before != null,
              readNext: continuation.readNext,
            );
            final deleteRevision = _deletionRevision;
            try {
              // Only currently loaded rows are reconciled. Unread indexed
              // pages stay cold, even during a newest-page refresh.
              position = await _persistRefresh(
                event.roomId,
                messages,
                position,
                () => current() && _deletionRevision == deleteRevision,
              );
              if (current() && _deletionRevision == deleteRevision) {
                _legacyTail = const [];
              }
            } catch (_) {/* Network rows remain usable without persistence. */}
            if (!current()) return;
            if (_deletionRevision == deleteRevision) _position = position;
            emit(_withMutations(
                MessagesLoaded(
                  messages: _withoutDeleted(messages),
                  hasMore: _position.hasMore || _legacyTail.isNotEmpty,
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
        } catch (_) {
          if (!_active || generation != _loadGeneration || emit.isDone) return;
          logger?.error('Error during API call', source: 'MessagesBloc');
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
      final roomId = _activeRoomId;
      if (roomId == null) return;
      bool current() =>
          _active && generation == _loadGeneration && !emit.isDone;

      emit(currentState.copyWith(
          isLoadingMore: true, clearPaginationError: true));

      try {
        final position = _position;
        if (_legacyTail.isNotEmpty) {
          final messages =
              _decodeCached(_legacyTail.take(maxItems), roomId).toList();
          _legacyTail = _legacyTail.skip(maxItems);
          _publishOlder(emit, messages, authoritative: false);
          return;
        }
        MessageHistoryPage? cached;
        try {
          cached = await _messages.readPage(position.next);
        } catch (_) {/* Remote pagination remains available. */}
        if (!current()) return;
        if (cached != null) {
          _position = position.advance(cached);
          _publishOlder(emit, _decodeCached(cached.rows, roomId),
              authoritative: false);
          return;
        }

        final before = position.before;
        if (!position.remoteHasMore || before == null) {
          _position = _HistoryPosition.empty();
          _publishOlder(emit, const []);
          return;
        }

        final response = await _fetchMessages(roomId, before: before);
        if (!current()) return;
        final items = response['items'];
        if (items is! List) throw StateError('Missing message page items');
        final messages = _decodeCached(items, roomId).toList();
        final oldest = _oldestDate(items);
        final hasMore = items.length >= maxItems &&
            oldest != null &&
            oldest.isBefore(DateTime.parse(before));
        final page = MessageHistoryPage(
          rows: messages
              .take(maxItems)
              .map((message) => message.toJson())
              .toList(),
          next: MessageHistoryPages.newPageKey(),
          before: oldest?.toIso8601String(),
          requestedBefore: before,
          hasMore: hasMore,
          readNext: hasMore,
        );
        final deleteRevision = _deletionRevision;
        try {
          await _messages.writePage(position.next, page,
              () => current() && _deletionRevision == deleteRevision);
        } catch (_) {/* Fetched history remains usable without persistence. */}
        if (!current()) return;
        if (_deletionRevision == deleteRevision) {
          _position = _HistoryPosition.fromPage(page);
        }
        _publishOlder(emit, messages);
      } catch (_) {
        if (!_active || generation != _loadGeneration || emit.isDone) return;
        logger?.error('Error loading more messages', source: 'MessagesBloc');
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
          ++_deletionRevision;
          await _messages.invalidate(target.roomId);
        } catch (_) {
          // Cache persistence cannot turn a confirmed server deletion into a
          // failed operation; this bloc still filters the authoritative ID.
        }
        if (_activeRoomId == target.roomId) {
          _position = _HistoryPosition(
            next: MessageHistoryPages.newPageKey(),
            before: _position.before,
            remoteHasMore: _position.remoteHasMore,
            readNext: false,
          );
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
        final head =
            await _messages.readPage(MessageHistoryPages.headKey(event.roomId));
        if (!_active || generation != _loadGeneration || emit.isDone) return;
        final rows = head?.rows ?? await _messages.readLegacy(event.roomId);
        if (!_active || generation != _loadGeneration || emit.isDone) return;
        if (head != null && await _messages.hasNext(head)) {
          search.cachedNext = head.next;
        }
        if (!_active || generation != _loadGeneration || emit.isDone) return;
        if (rows != null) {
          for (final message in _decodeCached(rows, search.roomId)) {
            _addSearchMessage(search, message);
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
      final loaded = state as MessagesSearchLoaded;
      if (!loaded.hasMore || loaded.isLoadingMore) return;
      search.limit = (state as MessagesSearchLoaded).messages.length + 10;
      final generation = _loadGeneration;
      emit(_searchState(search, loadingMore: true));
      try {
        // A sparse local query needs a bounded scan for the same reason as a
        // sparse remote query. Keep the continuation for the next scroll.
        for (var page = 0;
            page < 3 &&
                search.cachedNext != null &&
                _searchMatches(search).length < search.limit;
            page++) {
          final key = search.cachedNext!;
          search.cachedNext = null;
          if (!search.visitedCache.add(key)) break;
          final cached = await _messages.readPage(key);
          if (!_active || generation != _loadGeneration || emit.isDone) return;
          if (cached == null) break;
          for (final message in _decodeCached(cached.rows, search.roomId)) {
            final before = search.before;
            if (search.seenRemoteIds.contains(message.id) ||
                (before != null &&
                    message.created?.isAfter(DateTime.parse(before)) == true)) {
              continue;
            }
            _addSearchMessage(search, message);
          }
          if (await _messages.hasNext(cached)) {
            search.cachedNext = cached.next;
          }
          if (!_active || generation != _loadGeneration || emit.isDone) return;
        }
      } catch (_) {/* Continue with the REST cursor if cache reads fail. */}
      if (!_active || generation != _loadGeneration || emit.isDone) return;
      if (_searchMatches(search).length >= search.limit ||
          !search.remoteHasMore) {
        emit(_searchState(search));
      } else {
        await _scanSearch(search, generation, emit);
      }
    });
  }

  Future<Map<String, dynamic>> _fetchMessages(String roomId,
          {String? before}) =>
      withForegroundMessageResponseDiagnostics(() =>
          webexApis.getMessages(max: maxItems, roomId: roomId, before: before));

  static DateTime? _oldestDate(Iterable items) {
    DateTime? oldest;
    for (final row in items.whereType<Map>()) {
      final date = DateTime.tryParse(row['created']?.toString() ?? '');
      if (date != null && (oldest == null || date.isBefore(oldest))) {
        oldest = date;
      }
    }
    return oldest;
  }

  static Message _decodeMessage(Map<String, dynamic> row) {
    try {
      return Message.fromJson(row);
    } on TypeError {
      final attachments = row['attachments'];
      if (attachments is! List) rethrow;

      // The pinned SDK requires text on every card element and a URL on
      // every action. Keep the message when a card cannot be represented.
      final supported = attachments.where((attachment) {
        if (attachment is! Map<String, dynamic> ||
            attachment['contentType'] !=
                'application/vnd.microsoft.card.adaptive') {
          return true;
        }
        try {
          Attachment.fromJson(attachment);
          return true;
        } on TypeError {
          return false;
        }
      }).toList();
      if (supported.length == attachments.length) rethrow;
      return Message.fromJson({...row, 'attachments': supported});
    }
  }

  Iterable<Message> _decodeCached(Iterable rows, String roomId) sync* {
    for (final row in rows) {
      try {
        final message = _decodeMessage(Map<String, dynamic>.from(row as Map));
        if (message.roomId == roomId && !_wasDeleted(message)) yield message;
      } catch (_) {/* Malformed rows do not prevent the rest of the page. */}
    }
  }

  void _publishOlder(
      Emitter<MessagesState> emit, Iterable<Message> pageMessages,
      {bool authoritative = true}) {
    final latest = state as MessagesLoaded;
    final rows = {
      for (final message in latest.messages) message.id: message,
    };
    for (final message in pageMessages) {
      if (authoritative) {
        rows[message.id] = message;
      } else {
        rows.putIfAbsent(message.id, () => message);
      }
    }
    final messages = _withoutDeleted(rows.values)
      ..sort((a, b) =>
          (b.created ?? DateTime(0)).compareTo(a.created ?? DateTime(0)));
    emit(latest.copyWith(
      messages: messages,
      hasMore: _position.hasMore || _legacyTail.isNotEmpty,
      isLoadingMore: false,
      clearPaginationError: true,
    ));
  }

  Future<_HistoryPosition> _persistRefresh(
    String roomId,
    List<Message> messages,
    _HistoryPosition position,
    bool Function() current,
  ) async {
    if (_messages.cache == null) return position;
    var next = position.next;
    var readNext = position.hasMore;

    // A legacy room is one Hive value. Copy only the raw, previously read
    // tail into pages, without hydrating its model objects or replacing the
    // original. Write successors first so an interrupted write leaves the
    // previous head (or legacy snapshot) readable.
    final legacyTail = _legacyTail;
    for (var end = legacyTail.length; end > 0;) {
      if (!current()) return position;
      final start = ((end - 1) ~/ maxItems) * maxItems;
      final key = MessageHistoryPages.newPageKey();
      await _messages.writePage(
        key,
        MessageHistoryPage(
          rows: legacyTail
              .skip(start)
              .take(end - start)
              .whereType<Map>()
              .where((row) {
            final id = row['id'];
            return row['roomId'] == roomId &&
                !(_confirmedDeletes[roomId]?.contains(id) ?? false);
          }).toList(),
          next: next,
          before: position.before,
          requestedBefore: position.before,
          hasMore: position.remoteHasMore,
          readNext: readNext,
        ),
        current,
      );
      next = key;
      readNext = true;
      end = start;
    }

    final remaining = _HistoryPosition(
      next: next,
      before: position.before,
      remoteHasMore: position.remoteHasMore,
      readNext: readNext,
    );
    for (var end = messages.length;;) {
      if (!current()) return position;
      final start = end == 0 ? 0 : ((end - 1) ~/ maxItems) * maxItems;
      final isHead = start == 0;
      if (isHead) {
        // A durable head must never reference continuations still in flight.
        await _messages.cache?.flush();
        if (!current()) return position;
      }
      final page = MessageHistoryPage(
        rows: _withoutDeleted(messages.getRange(start, end))
            .map((message) => message.toJson())
            .toList(),
        next: next,
        before: position.before,
        requestedBefore: position.before,
        hasMore: position.remoteHasMore,
        readNext: readNext,
      );
      if (isHead) {
        await _messages.writePage(
            MessageHistoryPages.headKey(roomId), page, current);
        await _messages.cache?.flush();
        return remaining;
      }
      next = await _messages.writePackedPage(roomId, page, current);
      readNext = true;
      end = start;
    }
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
          hasMore: matches.length > search.limit ||
              search.remoteHasMore ||
              search.cachedNext != null,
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
        final response =
            await _fetchMessages(search.roomId, before: search.before);
        if (!current()) return;
        final items = response['items'];
        if (items is! List) {
          throw const FormatException('Missing message items');
        }
        DateTime? oldest;
        final pageMessages = <Message>[];
        for (final item in items) {
          final message =
              _decodeMessage(Map<String, dynamic>.from(item as Map));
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
          search.seenRemoteIds.add(message.id);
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

class _HistoryPosition {
  const _HistoryPosition({
    required this.next,
    required this.before,
    required this.remoteHasMore,
    required this.readNext,
  });

  factory _HistoryPosition.empty() => _HistoryPosition(
        next: MessageHistoryPages.newPageKey(),
        before: null,
        remoteHasMore: false,
        readNext: false,
      );

  factory _HistoryPosition.fromPage(MessageHistoryPage page) =>
      _HistoryPosition(
        next: page.next,
        before: page.before,
        remoteHasMore: page.hasMore,
        readNext: page.readNext,
      );

  final String next;
  final String? before;
  final bool remoteHasMore;
  final bool readNext;
  bool get hasMore => remoteHasMore || readNext;

  _HistoryPosition advance(MessageHistoryPage page) =>
      before == page.requestedBefore
          ? _HistoryPosition.fromPage(page)
          : _HistoryPosition(
              next: page.next,
              before: before,
              remoteHasMore: remoteHasMore,
              readNext: page.readNext,
            );
}

class _RoomSearch {
  _RoomSearch(this.roomId, this.query);
  final String roomId;
  final String query;
  final matches = <String, Message>{};
  final visitedCache = <String>{};
  final seenRemoteIds = <String>{};
  String? cachedNext;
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
