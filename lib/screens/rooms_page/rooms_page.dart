import 'dart:async';

import '../../core/theme/material_compat.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';

import '../../init.dart';
import '../../custom/widgets/room_favorite_menu_item.dart';
import '../../core/services/local_unread.dart';
import '../../core/services/chat_notification_preferences.dart';
import '../../core/services/chat_sections.dart';
import '../messages_page/bloc/messages_bloc.dart';
import '../messages_page/messages_page.dart';
import 'bloc/rooms_bloc.dart';
import 'bloc/rooms_event.dart';
import 'bloc/rooms_state.dart';

class RoomsPage extends StatefulWidget {
  const RoomsPage(
      {super.key,
      this.onRoomSelected,
      this.selectedRoomId,
      this.notificationPreferences,
      this.accountId,
      this.sectionId,
      this.unreadOnly = false,
      this.favoritesOnly = false});

  final ValueChanged<Room>? onRoomSelected;
  final String? selectedRoomId;
  final bool favoritesOnly;
  final bool unreadOnly;
  final String? sectionId;
  final ChatNotificationPreferences? notificationPreferences;
  final String? accountId;

  @override
  State<RoomsPage> createState() => _RoomsPageState();
}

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
        _scrollController.position.extentAfter > 240) {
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
      _loadMoreIfNeeded();
    });
  }

  @override
  void dispose() {
    _identityGeneration++;
    _states?.cancel();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _schedulePagination();
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (_) {
        _schedulePagination();
        return false;
      },
      child: RefreshIndicator(
        onRefresh: _bloc.refresh,
        child: _RoomsList(
          onRoomSelected: widget.onRoomSelected,
          selectedRoomId: widget.selectedRoomId,
          favoritesOnly: widget.favoritesOnly,
          unreadOnly: widget.unreadOnly,
          sectionId: widget.sectionId,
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
      this.selectedRoomId,
      required this.favoritesOnly,
      required this.unreadOnly,
      required this.sectionId,
      required this.notificationPreferences,
      required this.notificationAccountId,
      required this.isCurrentNotificationAccount,
      required this.scrollController});
  final ChatNotificationPreferences notificationPreferences;
  final String? notificationAccountId;
  final bool Function(String) isCurrentNotificationAccount;
  final ScrollController scrollController;
  final ValueChanged<Room>? onRoomSelected;
  final String? selectedRoomId;
  final bool favoritesOnly;
  final bool unreadOnly;
  final String? sectionId;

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
                    roomType: room.type),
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
  Widget build(BuildContext context) => BlocBuilder<RoomsBloc, RoomsState>(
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
              bool currentSection() =>
                  sectionStore.isCurrent && !databaseRestoreNeedsRecovery;
              final source = sectionId != null
                  ? _savedRows(selected?.roomValues ?? const [], currentSection)
                  : favoritesOnly
                      ? _favoriteRows()
                      : [
                          ...state.roomRows,
                          if (unreadOnly) ...[
                            ..._favoriteRows(),
                            ..._savedRows(
                                sections
                                    .expand((section) => section.roomValues),
                                currentSection),
                          ],
                        ];
              final hasMore =
                  sectionId == null && !favoritesOnly && state.hasMore;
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
              final rooms = candidates.values.toList(growable: false);
              if (rooms.isEmpty && !hasMore) {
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
                                : 'No spaces yet',
                    sectionId != null
                        ? 'Right-click or long-press a chat in All to add it to a section.'
                        : unreadOnly
                            ? 'Chats with new incoming messages will appear here.'
                            : favoritesOnly
                                ? 'Right-click or long-press a space to add it to favorites.'
                                : 'Your Webex conversations will appear here.');
              }
              return ListView.builder(
                key: const PageStorageKey('rooms-scroll'),
                scrollCacheExtent: const ScrollCacheExtent.pixels(0),
                controller: scrollController,
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
                itemCount: rooms.length + (hasMore ? 1 : 0),
                itemBuilder: (context, index) {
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
                          onTap: () => _withFullRoom(context, row, room,
                              (full) => _openRoom(context, full)),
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
