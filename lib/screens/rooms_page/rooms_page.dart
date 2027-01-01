import '../../core/services/focused_chats.dart';
import 'dart:async';
import 'package:dio/dio.dart';

import '../../core/theme/material_compat.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'package:webexapis/webexapis.dart';

import '../../init.dart';
import '../../custom/widgets/room_favorite_menu_item.dart';
import '../../core/services/local_unread.dart';
import '../../core/services/chat_notification_preferences.dart';
import '../../core/services/chat_sections.dart';
import '../../core/services/saved_messages.dart';
import '../../core/services/message_drafts.dart';
import '../../core/services/message_history_pages.dart';
import '../../core/services/webex_rest_transport.dart';
import '../messages_page/bloc/messages_bloc.dart';
import '../messages_page/messages_page.dart';
import 'bloc/rooms_bloc.dart';
import 'bloc/rooms_event.dart';
import 'bloc/rooms_state.dart';

typedef _Mentions = ({
  Map<String, Message> messages,
  List<InboxRoomRow> rooms,
  bool incomplete,
});

class RoomsPage extends StatefulWidget {
  const RoomsPage(
      {super.key,
      this.onRoomSelected,
      this.selectedRoomId,
      this.notificationPreferences,
      this.accountId,
      this.sectionId,
      this.focusedOnly = false,
      this.savedOnly = false,
      this.remindersOnly = false,
      this.draftsOnly = false,
      this.mentionsOnly = false,
      this.onRoomOpened,
      this.unreadOnly = false,
      this.favoritesOnly = false});

  final ValueChanged<Room>? onRoomSelected;
  final String? selectedRoomId;
  final bool favoritesOnly;
  final bool unreadOnly;
  final String? sectionId;
  final bool focusedOnly;
  final bool savedOnly;
  final bool remindersOnly;
  final bool draftsOnly;
  final bool mentionsOnly;
  final RoomSelectionCallback? onRoomOpened;
  final ChatNotificationPreferences? notificationPreferences;
  final String? accountId;

  @override
  State<RoomsPage> createState() => _RoomsPageState();
}

typedef RoomSelectionCallback = void Function(Room room,
    {Message? initialMessage, Set<String> savedMessageIds});

class _RoomsPageState extends State<RoomsPage> {
  StreamSubscription<RoomsState>? _states;
  bool _paginationScheduled = false;
  final _scrollController = ScrollController();
  late final RoomsBloc _bloc;
  WebexApis? _identityApi;
  String? _notificationAccountId;
  int _identityGeneration = 0;

  ChatNotificationPreferences get _notificationPreferences =>
      widget.notificationPreferences ?? chatNotificationPreferences;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _resolveNotificationAccount(context.watch<WebexApis?>());
  }

  @override
  void didUpdateWidget(RoomsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.accountId != widget.accountId) {
      _resolveNotificationAccount(context.read<WebexApis?>());
    }
  }

  void _resolveNotificationAccount(WebexApis? api) {
    final generation = ++_identityGeneration;
    _identityApi = api;
    final active = accountCoordinator?.currentContext;
    _notificationAccountId = widget.accountId ??
        (active != null && identical(active.api, api)
            ? active.account.userId
            : null);
    if (_notificationAccountId != null || api == null) return;
    unawaited(() async {
      await _bloc.initialNetworkReady;
      if (!mounted ||
          generation != _identityGeneration ||
          !identical(context.read<WebexApis?>(), api)) {
        return;
      }
      final id = await messageNotifications.identify(api);
      if (!mounted ||
          generation != _identityGeneration ||
          !identical(_identityApi, api) ||
          !identical(context.read<WebexApis?>(), api)) {
        return;
      }
      setState(() => _notificationAccountId = id);
    }());
  }

  bool _isCurrentNotificationAccount(String id) =>
      mounted &&
      id == _notificationAccountId &&
      identical(_identityApi, context.read<WebexApis?>());

  @override
  void initState() {
    super.initState();
    _bloc = context.read<RoomsBloc>();
    _scrollController.addListener(_loadMoreIfNeeded);
    _states = _bloc.stream.listen((state) {
      _schedulePagination();
    });
  }

  void _loadMoreIfNeeded() {
    if (!mounted ||
        widget.favoritesOnly ||
        widget.sectionId != null ||
        _bloc.isClosed ||
        !_scrollController.hasClients ||
        !_scrollController.position.hasContentDimensions ||
        _scrollController.position.extentAfter > 240) {
      return;
    }
    if (widget.mentionsOnly) {
      if (!_mentionIncomplete) unawaited(_loadMentionPage());
      return;
    }
    final state = _bloc.state;
    if (state is RoomsLoaded &&
        state.hasMore &&
        !state.isRefreshing &&
        !state.isLoadingMore &&
        state.paginationError == null) {
      _bloc.add(const LoadMoreRooms());
    }
  }

  void _schedulePagination() {
    if (_paginationScheduled) return;
    _paginationScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _paginationScheduled = false;
      if (!widget.mentionsOnly) _loadMoreIfNeeded();
    });
  }

  @override
  void dispose() {
    _identityGeneration++;
    _states?.cancel();
    _mentionCancel?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  CancelToken? _mentionCancel;
  int? _mentionGeneration;
  final _mentionMessages = <String, Message>{};
  final _mentionRooms = <String, InboxRoomRow>{};
  final _visitedMentionPages = <Uri>{};
  Uri? _nextMentionPage;
  bool _mentionHasMore = true;
  bool _mentionLoading = false;
  bool _mentionIncomplete = false;

  void _resetMentions() {
    _mentionCancel?.cancel();
    _mentionCancel = CancelToken();
    _mentionGeneration = currentAccountGeneration;
    _mentionMessages.clear();
    _mentionRooms.clear();
    _visitedMentionPages.clear();
    _nextMentionPage = null;
    _mentionHasMore = true;
    _mentionLoading = false;
    _mentionIncomplete = false;
  }

  bool _currentMentions(CancelToken cancel) =>
      mounted &&
      widget.mentionsOnly &&
      identical(cancel, _mentionCancel) &&
      !cancel.isCancelled &&
      _mentionGeneration == currentAccountGeneration;

  void _addMention(Message message) {
    final previous = _mentionMessages[message.roomId];
    if (previous == null ||
        (message.created?.millisecondsSinceEpoch ?? 0) >
            (previous.created?.millisecondsSinceEpoch ?? 0)) {
      _mentionMessages[message.roomId] = message;
    }
  }

  Future<void> _readCachedMentions(CancelToken cancel) async {
    final owner = accountCoordinator?.currentContext?.account.userId;
    if (owner == null) return;
    try {
      await for (final page in MessageHistoryPages(messagesHistory)
          .searchValues(limit: 120, eagerLegacy: messagesDatabase != null)) {
        if (!_currentMentions(cancel)) return;
        var changed = false;
        for (final row in page) {
          if (row is! Map ||
              row['mentionedPeople'] is! List ||
              !(row['mentionedPeople'] as List).contains(owner)) {
            continue;
          }
          try {
            _addMention(Message.fromJson(Map<String, dynamic>.from(row)));
            changed = true;
          } catch (_) {
            // Ignore malformed cached messages.
          }
        }
        if (changed) setState(() {});
      }
    } catch (_) {
      // Remote paging remains available if local history cannot be read.
    }
  }

  Future<void> _loadMentionPage() async {
    final cancel = _mentionCancel;
    if (cancel == null ||
        !_currentMentions(cancel) ||
        _mentionLoading ||
        !_mentionHasMore) {
      return;
    }
    setState(() {
      _mentionLoading = true;
      _mentionIncomplete = false;
    });
    try {
      final result = await _readMentionPage(cancel);
      if (!_currentMentions(cancel)) return;
      setState(() {
        for (final message in result.messages.values) {
          _addMention(message);
        }
        for (final room in result.rooms) {
          _mentionRooms[room.id] = room;
        }
        _mentionIncomplete = result.incomplete;
      });
    } catch (_) {
      if (_currentMentions(cancel)) setState(() => _mentionIncomplete = true);
    } finally {
      if (_currentMentions(cancel)) setState(() => _mentionLoading = false);
    }
  }

  Future<_Mentions> _readMentionPage(CancelToken cancel) async {
    final api = context.read<WebexApis?>();
    if (api is! WebexSearchReader || api is! WebexMentionReader) {
      throw StateError('Webex mentions are unavailable for this session.');
    }
    final roomsReader = api as WebexSearchReader;
    final mentionsReader = api as WebexMentionReader;
    final seen = <String>{};
    final matches = <String, Message>{};
    final rooms = <InboxRoomRow>[];
    var incomplete = false;
    {
      final page = await roomsReader.searchPage('rooms', '',
          next: _nextMentionPage, cancelToken: cancel);
      final candidates = page.rows
          .where((row) =>
              row['id'] is String &&
              !isRoomBlocked(row['id'] as String) &&
              seen.add(row['id'] as String))
          .toList();
      for (var offset = 0; offset < candidates.length; offset += 6) {
        if (cancel.isCancelled) {
          return (messages: matches, rooms: rooms, incomplete: true);
        }
        await Future.wait(candidates.skip(offset).take(6).map((row) async {
          final id = row['id'] as String;
          try {
            final mention = await mentionsReader.latestMention(id, cancel);
            if (mention == null || cancel.isCancelled) return;
            final room = Room.fromJson(row);
            matches[id] = Message.fromJson({
              ...mention,
              'roomType': mention['roomType'] ?? room.type,
            });
            rooms.add(InboxRoomRow.live(room));
          } catch (_) {
            incomplete = true;
          }
        }));
      }
      if (_currentMentions(cancel) && !incomplete) {
        final next = page.next;
        if (next != null && !_visitedMentionPages.add(next)) {
          incomplete = true;
          _mentionHasMore = false;
        } else {
          _nextMentionPage = next;
          _mentionHasMore = next != null;
        }
      }
    }
    rooms.sort((a, b) => (matches[b.id]?.created?.millisecondsSinceEpoch ?? 0)
        .compareTo(matches[a.id]?.created?.millisecondsSinceEpoch ?? 0));
    return (messages: matches, rooms: rooms, incomplete: incomplete);
  }

  void _refreshMentions() {
    unawaited(_loadMentionPage());
  }

  @override
  Widget build(BuildContext context) {
    _schedulePagination();
    if (!widget.mentionsOnly) {
      _mentionCancel?.cancel();
      _mentionCancel = null;
    } else if (_mentionCancel == null ||
        _mentionGeneration != currentAccountGeneration) {
      _resetMentions();
      final cancel = _mentionCancel!;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_currentMentions(cancel)) return;
        unawaited(_readCachedMentions(cancel));
        unawaited(_loadMentionPage());
      });
    }
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (_) {
        _schedulePagination();
        return false;
      },
      child: RefreshIndicator(
        onRefresh: widget.mentionsOnly
            ? () async {
                setState(_resetMentions);
                final cancel = _mentionCancel!;
                await Future.wait(
                    [_readCachedMentions(cancel), _loadMentionPage()]);
              }
            : _bloc.refresh,
        child: _RoomsList(
          onRoomSelected: widget.onRoomSelected,
          onRoomOpened: widget.onRoomOpened,
          selectedRoomId: widget.selectedRoomId,
          favoritesOnly: widget.favoritesOnly,
          unreadOnly: widget.unreadOnly,
          sectionId: widget.sectionId,
          focusedOnly: widget.focusedOnly,
          savedOnly: widget.savedOnly,
          remindersOnly: widget.remindersOnly,
          draftsOnly: widget.draftsOnly,
          mentions: widget.mentionsOnly ? Map.of(_mentionMessages) : null,
          remoteMentionRooms: _mentionRooms.values.toList(),
          mentionLoading: _mentionLoading,
          mentionHasMore: _mentionHasMore,
          mentionIncomplete: _mentionIncomplete,
          retryMentions: _refreshMentions,
          scrollController: _scrollController,
          notificationPreferences: _notificationPreferences,
          notificationAccountId: _notificationAccountId,
          isCurrentNotificationAccount: _isCurrentNotificationAccount,
        ),
      ),
    );
  }
}

class _RoomsList extends StatelessWidget {
  const _RoomsList(
      {this.onRoomSelected,
      this.onRoomOpened,
      this.selectedRoomId,
      required this.favoritesOnly,
      required this.unreadOnly,
      required this.sectionId,
      required this.focusedOnly,
      required this.savedOnly,
      required this.remindersOnly,
      required this.draftsOnly,
      required this.mentions,
      required this.remoteMentionRooms,
      required this.mentionLoading,
      required this.mentionHasMore,
      required this.mentionIncomplete,
      required this.retryMentions,
      required this.notificationPreferences,
      required this.notificationAccountId,
      required this.isCurrentNotificationAccount,
      required this.scrollController});
  final ChatNotificationPreferences notificationPreferences;
  final String? notificationAccountId;
  final bool Function(String) isCurrentNotificationAccount;
  final ScrollController scrollController;
  final ValueChanged<Room>? onRoomSelected;
  final RoomSelectionCallback? onRoomOpened;
  final String? selectedRoomId;
  final bool favoritesOnly;
  final bool unreadOnly;
  final String? sectionId;
  final bool focusedOnly;
  final bool savedOnly;
  final bool remindersOnly;
  final bool draftsOnly;
  final Map<String, Message>? mentions;
  final List<InboxRoomRow> remoteMentionRooms;
  final bool mentionLoading;
  final bool mentionHasMore;
  final bool mentionIncomplete;
  final VoidCallback retryMentions;

  Future<void> _chooseSection(
      BuildContext context, Room room, ChatSections store) async {
    final api = context.read<WebexApis?>();
    final sections = store.sections;
    if (sections.isEmpty || !store.isCurrent) return;
    var saving = false;
    await showDialog<void>(
        context: context,
        builder: (dialogContext) => SimpleDialog(
              title: const Text('Add to section'),
              children: [
                for (final section in sections)
                  SimpleDialogOption(
                      onPressed: () async {
                        if (saving ||
                            !context.mounted ||
                            !store.isCurrent ||
                            !identical(api, context.read<WebexApis?>())) {
                          return;
                        }
                        saving = true;
                        final saved = await _saveSection(
                            context, store, section.id, room,
                            included: true);
                        if (!saved) saving = false;
                        if (saved &&
                            dialogContext.mounted &&
                            ModalRoute.of(dialogContext)?.isCurrent == true) {
                          Navigator.pop(dialogContext);
                        }
                      },
                      child: Text(section.name)),
              ],
            ));
  }

  Future<bool> _saveSection(
      BuildContext context, ChatSections store, String id, Room room,
      {required bool included}) async {
    if (!context.mounted || !store.isCurrent) return false;
    final api = context.read<WebexApis?>();
    try {
      await store.setRoom(id, room, included: included);
      return context.mounted &&
          store.isCurrent &&
          identical(api, context.read<WebexApis?>());
    } catch (_) {
      if (context.mounted &&
          store.isCurrent &&
          identical(api, context.read<WebexApis?>())) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('Could not save section.')));
      }
      return false;
    }
  }

  void _openRoom(BuildContext context, Room room) {
    _openRoomTarget(context, room);
  }

  void _openRoomTarget(BuildContext context, Room room,
      {Message? initialMessage, Set<String> savedMessageIds = const {}}) {
    if (onRoomOpened != null) {
      onRoomOpened!(room,
          initialMessage: initialMessage, savedMessageIds: savedMessageIds);
      return;
    }
    if (onRoomSelected != null) {
      onRoomSelected!(room);
      return;
    }
    final api = context.read<WebexApis?>()!;
    final unread = context.read<LocalUnread?>();
    Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => RepositoryProvider<WebexApis>.value(
            value: api,
            child: ChangeNotifierProvider<LocalUnread?>.value(
              value: unread,
              child: BlocProvider<MessagesBloc>(
                key: ValueKey(room.id),
                create: (_) => MessagesBloc(webexApis: api),
                child: MessagesPage(
                    key: ValueKey(room.id),
                    room: room,
                    roomId: room.id,
                    roomTitle: room.title,
                    roomType: room.type,
                    initialMessage: initialMessage,
                    savedMessageIds:
                        savedMessageIds.isEmpty ? null : savedMessageIds),
              ),
            ),
          ),
        ));
  }

  void _contextMenu(BuildContext context, Room room,
      LongPressStartDetails details, String displayTitle) {
    final sections = ChatSections.capture();
    final api = context.read<WebexApis?>();
    bool currentSectionContext() =>
        context.mounted &&
        sections.isCurrent &&
        identical(api, context.read<WebexApis?>());
    final accountId = notificationAccountId;
    final alertsEnabled = accountId == null
        ? null
        : notificationPreferences.effectiveEnabled(accountId, room.id);
    final bloc = context.read<RoomsBloc>();
    final generation = currentAccountGeneration;
    final blocks = blockDatabase;
    bool canBlock() =>
        context.mounted &&
        !bloc.isClosed &&
        generation == currentAccountGeneration &&
        identical(blocks, blockDatabase) &&
        blocks != null &&
        blocks.isOpen &&
        identical(api, context.read<WebexApis?>()) &&
        !databaseRestoreInProgress.value &&
        !databaseRestoreNeedsRecovery;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final position = overlay.globalToLocal(details.globalPosition);
    showMenu<void>(
        context: context,
        position: RelativeRect.fromRect(
            position & Size.zero, Offset.zero & overlay.size),
        items: [
          if (sections.sections.isNotEmpty)
            PopupMenuItem<void>(
              child: const Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.playlist_add, size: 20),
                SizedBox(width: 12),
                Flexible(child: Text('Add to section')),
              ]),
              onTap: () {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (currentSectionContext()) {
                    _chooseSection(context, room, sections);
                  }
                });
              },
            ),
          if (sectionId != null)
            PopupMenuItem<void>(
              child: const Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.playlist_remove, size: 20),
                SizedBox(width: 12),
                Flexible(child: Text('Remove from section')),
              ]),
              onTap: () {
                if (currentSectionContext()) {
                  _saveSection(context, sections, sectionId!, room,
                      included: false);
                }
              },
            ),
          if (accountId != null && alertsEnabled != null)
            PopupMenuItem<void>(
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(
                    alertsEnabled
                        ? Icons.notifications_off_outlined
                        : Icons.notifications_active_outlined,
                    size: 20),
                const SizedBox(width: 12),
                Flexible(
                  child: Text(alertsEnabled
                      ? 'Disable Notifications'
                      : 'Enable Notifications'),
                ),
              ]),
              onTap: () async {
                if (!context.mounted ||
                    !isCurrentNotificationAccount(accountId)) {
                  return;
                }
                try {
                  await notificationPreferences.setRoomEnabled(
                      accountId, room.id, !alertsEnabled);
                } catch (_) {
                  if (context.mounted &&
                      isCurrentNotificationAccount(accountId)) {
                    ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                        content:
                            Text('Could not save notification preferences.')));
                  }
                }
              },
            ),
          roomFavoriteMenuItem<void>(context, room, displayTitle: displayTitle),
          PopupMenuItem<void>(
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.block,
                    size: 20, color: Theme.of(context).colorScheme.error),
                const SizedBox(width: 12),
                const Flexible(child: Text('Block')),
              ]),
              onTap: () async {
                if (!canBlock()) return;
                final confirmed = await showDialog<bool>(
                  context: context,
                  builder: (dialogContext) {
                    final colors = Theme.of(dialogContext).colorScheme;
                    return AlertDialog(
                      title: Text(room.type == 'direct'
                          ? 'Block this chat?'
                          : 'Block this space?'),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(dialogContext, false),
                          child: const Text('Cancel'),
                        ),
                        FilledButton(
                          style: FilledButton.styleFrom(
                            backgroundColor: colors.error,
                            foregroundColor: colors.onError,
                          ),
                          onPressed: () => Navigator.pop(dialogContext, true),
                          child: const Text('Block'),
                        ),
                      ],
                    );
                  },
                );
                if (confirmed == true && canBlock()) {
                  bloc.add(BlockRoom(room.id));
                }
              }),
        ]);
  }

  Iterable<InboxRoomRow> _savedRows(
      Iterable<dynamic> values, bool Function() isCurrent) sync* {
    for (final raw in values) {
      if (raw is! Map) continue;
      final id = raw['id'];
      if (id is! String) continue;
      final activity = raw['lastActivity'];
      yield InboxRoomRow.cached(
          id, activity is String ? activity : null, raw, isCurrent);
    }
  }

  Iterable<InboxRoomRow> _favoriteRows() {
    final box = favoritesDatabase;
    if (box == null) return const [];
    final generation = currentAccountGeneration;
    return _savedRows(
        box.values,
        () =>
            generation == currentAccountGeneration &&
            identical(box, favoritesDatabase) &&
            !databaseRestoreInProgress.value &&
            !databaseRestoreNeedsRecovery);
  }

  @override
  Widget build(BuildContext context) {
    if (draftsOnly) {
      return StreamBuilder<void>(
        stream: messageDrafts.changes,
        builder: (context, _) =>
            _buildRooms(context, messageDrafts.roomIds, const {}),
      );
    }
    final matches = mentions;
    if (matches == null) return _buildRooms(context, null, const {});
    return _buildRooms(context, matches.keys.toSet(), matches,
        mentionRooms: remoteMentionRooms);
  }

  Widget _buildRooms(BuildContext context, Set<String>? activityIds,
          Map<String, Message> mentions,
          {List<InboxRoomRow>? mentionRooms}) =>
      BlocBuilder<RoomsBloc, RoomsState>(
        builder: (context, state) {
          if (state is RoomsInitial || state is RoomsLoading) {
            return const Center(
                child: SizedBox(
                    width: 28,
                    height: 28,
                    child: CircularProgressIndicator(strokeWidth: 2)));
          }
          if (state is RoomsError) {
            return _empty(context, Icons.cloud_off_outlined,
                'Could not load spaces', state.error,
                action: TextButton.icon(
                    onPressed: () => context
                        .read<RoomsBloc>()
                        .add(const LoadRooms(forceRefresh: true)),
                    icon: const Icon(Icons.refresh),
                    label: const Text('Try again')));
          }
          if (state is! RoomsLoaded) return const SizedBox.shrink();
          final unread = context.read<LocalUnread?>();
          final generation = currentAccountGeneration;
          return ListenableBuilder(
            listenable: Listenable.merge([
              if (unread != null) unread,
              if (settingsDatabase != null) settingsDatabase!.listenable(),
              if (favoritesDatabase != null) favoritesDatabase!.listenable(),
              if (blockDatabase != null) blockDatabase!.listenable(),
              if (accountPreferencesDatabase != null)
                accountPreferencesDatabase!.listenable(),
            ]),
            builder: (context, _) {
              final sectionStore = ChatSections.capture();
              final sections = sectionId != null || unreadOnly
                  ? sectionStore.sections
                  : const <ChatSection>[];
              final selected = sections
                  .where((section) => section.id == sectionId)
                  .firstOrNull;
              final saved = savedMessages;
              final savedRefs = <String, List<SavedMessageReference>>{};
              final reminderRefs = <String, List<FollowUpReminder>>{};
              if (savedOnly && saved != null) {
                for (final reference in saved.savedMessages) {
                  savedRefs
                      .putIfAbsent(reference.roomId, () => [])
                      .add(reference);
                }
              }
              if (remindersOnly && saved != null) {
                for (final reminder in saved.reminders
                    .where((item) => item.completedAt == null)) {
                  reminderRefs
                      .putIfAbsent(reminder.roomId, () => [])
                      .add(reminder);
                }
              }
              final specialRoomIds = activityIds ??
                  (savedOnly
                      ? savedRefs.keys
                      : remindersOnly
                          ? reminderRefs.keys
                          : const <String>{});
              bool currentSection() =>
                  sectionStore.isCurrent && !databaseRestoreNeedsRecovery;
              final source = mentionRooms != null
                  ? [
                      ...mentionRooms,
                      ...state.roomRows
                          .where((row) => mentions.containsKey(row.id))
                    ]
                  : (activityIds != null || savedOnly || remindersOnly
                      ? <InboxRoomRow>[
                          for (final id in specialRoomIds)
                            for (final row in state.roomRows)
                              if (row.id == id) row,
                        ]
                      : sectionId != null
                          ? _savedRows(
                              selected?.roomValues ?? const [], currentSection)
                          : favoritesOnly
                              ? _favoriteRows()
                              : [
                                  ...state.roomRows,
                                  if (unreadOnly) ...[
                                    ..._favoriteRows(),
                                    ..._savedRows(
                                        sections.expand(
                                            (section) => section.roomValues),
                                        currentSection),
                                  ],
                                ]);
              final hasMore = activityIds == null &&
                  !focusedOnly &&
                  !savedOnly &&
                  !remindersOnly &&
                  sectionId == null &&
                  !favoritesOnly &&
                  state.hasMore;
              final candidates = <String, List<InboxRoomRow>>{};
              for (final row in source) {
                final existing = candidates[row.id];
                if (existing != null) {
                  existing.add(row);
                } else if ((!unreadOnly ||
                        (unread?.hasUnread(row.id) ?? false)) &&
                    !(blockDatabase?.containsKey(row.id) ?? false)) {
                  candidates[row.id] = [row];
                }
              }
              final List<List<InboxRoomRow>> rooms;
              if (focusedOnly) {
                final scores = focusedChatScores();
                final ranked = candidates.keys
                    .where(scores.containsKey)
                    .toList()
                  ..sort((first, second) {
                    final order = scores[second]!.compareTo(scores[first]!);
                    if (order != 0) return order;
                    return (candidates[second]!.first.lastActivity ?? '')
                        .compareTo(candidates[first]!.first.lastActivity ?? '');
                  });
                rooms = [for (final id in ranked.take(10)) candidates[id]!];
              } else {
                rooms = candidates.values.toList(growable: false);
              }
              if (rooms.isEmpty &&
                  !hasMore &&
                  !(this.mentions != null &&
                      (mentionHasMore || mentionIncomplete))) {
                return _empty(
                    context,
                    unreadOnly
                        ? Icons.mark_chat_unread_outlined
                        : favoritesOnly
                            ? Icons.star_border
                            : Icons.forum_outlined,
                    sectionId != null
                        ? 'No chats in this section'
                        : unreadOnly
                            ? 'No unread chats'
                            : favoritesOnly
                                ? 'No favorites yet'
                                : focusedOnly
                                    ? 'No focused chats yet'
                                    : draftsOnly
                                        ? 'No drafts'
                                        : this.mentions != null
                                            ? 'No mentions'
                                            : 'No spaces yet',
                    sectionId != null
                        ? 'Right-click or long-press a chat in All to add it to a section.'
                        : unreadOnly
                            ? 'Chats with new incoming messages will appear here.'
                            : favoritesOnly
                                ? 'Right-click or long-press a space to add it to favorites.'
                                : focusedOnly
                                    ? 'Chats you use will appear here.'
                                    : draftsOnly
                                        ? 'Chats with unsent messages will appear here.'
                                        : this.mentions != null
                                            ? 'Chats where someone mentions you will appear here.'
                                            : 'Your Webex conversations will appear here.');
              }
              return ListView.builder(
                key: const PageStorageKey('rooms-scroll'),
                scrollCacheExtent: const ScrollCacheExtent.pixels(0),
                controller: scrollController,
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
                itemCount: rooms.length +
                    (hasMore ||
                            (this.mentions != null &&
                                (mentionHasMore || mentionIncomplete))
                        ? 1
                        : 0),
                itemBuilder: (context, index) {
                  if (index == rooms.length && this.mentions != null) {
                    return Padding(
                      padding: const EdgeInsets.all(12),
                      child: Center(
                          child: mentionLoading
                              ? const CircularProgressIndicator(strokeWidth: 2)
                              : TextButton(
                                  onPressed: retryMentions,
                                  child: Text(mentionIncomplete
                                      ? 'Could not load more mentions. Retry'
                                      : 'Load more mentions'))),
                    );
                  }
                  if (index == rooms.length) {
                    return Padding(
                        padding: const EdgeInsets.all(12),
                        child: state.paginationError != null
                            ? TextButton.icon(
                                onPressed: () => context
                                    .read<RoomsBloc>()
                                    .add(const LoadMoreRooms()),
                                icon: const Icon(Icons.refresh),
                                label: const Text('Retry loading spaces'))
                            : SizedBox(
                                height: 24,
                                child: state.isLoadingMore
                                    ? const Center(
                                        child: SizedBox.square(
                                          dimension: 24,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                            semanticsLabel:
                                                'Loading more spaces',
                                          ),
                                        ),
                                      )
                                    : null,
                              ));
                  }
                  return _buildCandidate(context, rooms[index], 0, (room, row) {
                    final references = savedRefs[room.id] ?? const [];
                    final hasUnread = unread?.hasUnread(room.id) ?? false;
                    final unreadWarning = unread?.persistenceWarning(room.id);
                    final scheme = Theme.of(context).colorScheme;
                    final selected = room.id == selectedRoomId;
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 2),
                      child: Material(
                        color: selected
                            ? scheme.primaryContainer
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(11),
                        child: InkWell(
                          key: ValueKey('room-${room.id}'),
                          borderRadius: BorderRadius.circular(11),
                          onTap: () =>
                              _withFullRoom(context, row, room, (full) {
                            final references = savedRefs[full.id] ?? const [];
                            if (savedOnly) {
                              _openRoomTarget(context, full, savedMessageIds: {
                                for (final reference in references)
                                  reference.messageId
                              });
                            } else if (mentions[full.id] case final mention?) {
                              _openRoomTarget(context, full,
                                  initialMessage: mention);
                            } else if (remindersOnly) {
                              final reminders =
                                  reminderRefs[full.id] ?? const [];
                              if (reminders.isEmpty) return;
                              final target = reminders.first;
                              _openRoomTarget(
                                context,
                                full,
                                initialMessage: Message(
                                  id: target.messageId,
                                  roomId: full.id,
                                  roomType: full.type,
                                ),
                              );
                            } else {
                              _openRoom(context, full);
                            }
                          }),
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onLongPressStart: (details) => _withFullRoom(
                                context,
                                row,
                                room,
                                (full) => _contextMenu(
                                    context, full, details, room.title)),
                            onSecondaryTapDown: (details) => _withFullRoom(
                                context,
                                row,
                                room,
                                (full) => _contextMenu(
                                    context,
                                    full,
                                    LongPressStartDetails(
                                        globalPosition: details.globalPosition,
                                        localPosition: details.localPosition),
                                    room.title)),
                            child: Semantics(
                              selected: selected,
                              button: true,
                              child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 12, vertical: 14),
                                  child: Row(children: [
                                    Container(
                                        width: 42,
                                        height: 42,
                                        decoration: BoxDecoration(
                                            color: scheme.primaryContainer,
                                            borderRadius:
                                                BorderRadius.circular(14)),
                                        alignment: Alignment.center,
                                        child: Icon(
                                            room.type == 'direct'
                                                ? Icons.person_outline
                                                : Icons.group_outlined,
                                            color: scheme.primary,
                                            size: 22)),
                                    const SizedBox(width: 12),
                                    Expanded(
                                        child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                          Text(room.title,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: Theme.of(context)
                                                  .textTheme
                                                  .bodyMedium
                                                  ?.copyWith(
                                                      fontWeight:
                                                          FontWeight.w600)),
                                          const SizedBox(height: 5),
                                          Text(
                                              room.description
                                                          ?.trim()
                                                          .isNotEmpty ==
                                                      true
                                                  ? room.description!
                                                  : (room.type == 'direct'
                                                      ? 'Direct message'
                                                      : 'Space'),
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: Theme.of(context)
                                                  .textTheme
                                                  .bodySmall
                                                  ?.copyWith(
                                                      color: scheme
                                                          .onSurfaceVariant)),
                                        ])),
                                    if (unreadWarning != null)
                                      Padding(
                                        padding: const EdgeInsets.only(left: 8),
                                        child: Tooltip(
                                          message: unreadWarning,
                                          child: Icon(
                                              Icons.warning_amber_rounded,
                                              size: 18,
                                              color: scheme.error),
                                        ),
                                      ),
                                    if (hasUnread)
                                      Padding(
                                        padding:
                                            const EdgeInsets.only(left: 10),
                                        child: Semantics(
                                          container: true,
                                          label: 'Unread messages',
                                          child: Container(
                                            key: ValueKey('unread-${room.id}'),
                                            width: 8,
                                            height: 8,
                                            decoration: BoxDecoration(
                                              shape: BoxShape.circle,
                                              color: scheme.primary,
                                            ),
                                          ),
                                        ),
                                      ),
                                    if (unread != null &&
                                        unreadOnly &&
                                        hasUnread)
                                      Semantics(
                                        container: true,
                                        child: IconButton(
                                          tooltip: 'Mark as read',
                                          icon: const Icon(
                                              Icons.mark_chat_read_outlined),
                                          onPressed: () {
                                            if (!context.mounted ||
                                                generation !=
                                                    currentAccountGeneration ||
                                                !identical(
                                                    unread,
                                                    context.read<
                                                        LocalUnread?>())) {
                                              return;
                                            }
                                            unread.markRoomRead(room.id);
                                          },
                                        ),
                                      ),
                                    if (savedOnly && references.isNotEmpty)
                                      Padding(
                                        padding: const EdgeInsets.only(left: 8),
                                        child: Text(
                                          '${references.length}',
                                          style: Theme.of(context)
                                              .textTheme
                                              .labelMedium,
                                        ),
                                      ),
                                    if (remindersOnly)
                                      Padding(
                                        padding: const EdgeInsets.only(left: 8),
                                        child: Text(
                                          '${reminderRefs[room.id]?.length ?? 0}',
                                          style: Theme.of(context)
                                              .textTheme
                                              .labelMedium,
                                        ),
                                      ),
                                  ])),
                            ),
                          ),
                        ),
                      ),
                    );
                  });
                },
              );
            },
          );
        },
      );

  Widget _buildCandidate(BuildContext context, List<InboxRoomRow> candidates,
      int index, Widget Function(Room room, InboxRoomRow row) build) {
    if (index >= candidates.length) return const SizedBox.shrink();
    final row = candidates[index];
    if (!row.needsSummary) {
      final room = row.room;
      return room == null
          ? _buildCandidate(context, candidates, index + 1, build)
          : build(room, row);
    }
    return FutureBuilder<Room?>(
      future: context.read<RoomsBloc>().requestVisibleRow(row),
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const SizedBox(height: 74);
        }
        final room = snapshot.data;
        return room == null
            ? _buildCandidate(context, candidates, index + 1, build)
            : build(room, row);
      },
    );
  }

  Future<void> _withFullRoom(BuildContext context, InboxRoomRow row,
      Room visible, void Function(Room room) action) async {
    final generation = currentAccountGeneration;
    final full = row.needsSummary ? await row.openRoom() : visible;
    if (full == null ||
        isRoomBlocked(full.id) ||
        !context.mounted ||
        generation != currentAccountGeneration ||
        databaseRestoreInProgress.value ||
        databaseRestoreNeedsRecovery) {
      return;
    }
    action(full);
  }

  Widget _empty(
          BuildContext context, IconData icon, String title, String message,
          {Widget? action}) =>
      CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverFillRemaining(
            hasScrollBody: false,
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Center(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Icon(icon,
                      size: 32,
                      color: Theme.of(context).colorScheme.onSurfaceVariant),
                  const SizedBox(height: 14),
                  Text(title,
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  Text(message,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          color:
                              Theme.of(context).colorScheme.onSurfaceVariant)),
                  if (action != null) ...[const SizedBox(height: 12), action],
                ]),
              ),
            ),
          ),
        ],
      );
}
