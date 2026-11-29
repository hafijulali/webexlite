import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';

import '../../init.dart';
import '../../core/services/local_unread.dart';
import '../messages_page/bloc/messages_bloc.dart';
import '../messages_page/messages_page.dart';
import 'bloc/rooms_bloc.dart';
import 'bloc/rooms_event.dart';
import 'bloc/rooms_state.dart';

Iterable<Room> _savedFavorites() sync* {
  for (final value in favoritesDatabase?.values ?? const <dynamic>[]) {
    if (value is! Map) continue;
    try {
      yield Room.fromJson(Map<String, dynamic>.from(value));
    } catch (_) {/* Ignore an unreadable saved entry, not the whole list. */}
  }
}

class RoomsPage extends StatefulWidget {
  const RoomsPage(
      {super.key,
      this.onRoomSelected,
      this.selectedRoomId,
      this.favoritesOnly = false});

  final ValueChanged<Room>? onRoomSelected;
  final String? selectedRoomId;
  final bool favoritesOnly;

  @override
  State<RoomsPage> createState() => _RoomsPageState();
}

class _RoomsPageState extends State<RoomsPage> {
  StreamSubscription<RoomsState>? _states;
  bool _paginationScheduled = false;
  final _scrollController = ScrollController();
  late final RoomsBloc _bloc;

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
      child: _RoomsList(
        onRoomSelected: widget.onRoomSelected,
        selectedRoomId: widget.selectedRoomId,
        favoritesOnly: widget.favoritesOnly,
        scrollController: _scrollController,
      ),
    );
  }
}

class _RoomsList extends StatelessWidget {
  const _RoomsList(
      {this.onRoomSelected,
      this.selectedRoomId,
      required this.favoritesOnly,
      required this.scrollController});
  final ScrollController scrollController;
  final ValueChanged<Room>? onRoomSelected;
  final String? selectedRoomId;
  final bool favoritesOnly;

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
                    roomId: room.id,
                    roomTitle: room.title,
                    roomType: room.type),
              ),
            ),
          ),
        ));
  }

  void _contextMenu(
      BuildContext context, Room room, LongPressStartDetails details) {
    final favorite = favoritesDatabase?.containsKey(room.id) ?? false;
    final bloc = context.read<RoomsBloc>();
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final position = overlay.globalToLocal(details.globalPosition);
    showMenu<void>(
        context: context,
        position: RelativeRect.fromRect(
            position & Size.zero, Offset.zero & overlay.size),
        items: [
          PopupMenuItem<void>(
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(favorite ? Icons.star : Icons.star_border),
                const SizedBox(width: 12),
                Flexible(
                    child: Text(favorite
                        ? 'Remove from Favorites'
                        : 'Add to Favorites')),
              ]),
              onTap: () {
                if (favorite) {
                  favoritesDatabase?.delete(room.id);
                } else {
                  favoritesDatabase?.put(room.id, room.toJson());
                }
              }),
          PopupMenuItem<void>(
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.block, color: Theme.of(context).colorScheme.error),
                const SizedBox(width: 12),
                const Text('Block'),
              ]),
              onTap: () => bloc.add(BlockRoom(room.id))),
        ]);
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
          return ListenableBuilder(
            listenable: Listenable.merge([
              if (unread != null) unread,
              if (settingsDatabase != null) settingsDatabase!.listenable(),
              if (favoritesDatabase != null) favoritesDatabase!.listenable(),
              if (blockDatabase != null) blockDatabase!.listenable(),
            ]),
            builder: (context, _) {
              final source = favoritesOnly ? _savedFavorites() : state.rooms;
              final seen = <String>{};
              final hasMore = !favoritesOnly && state.hasMore;
              final rooms = source
                  .where((room) =>
                      seen.add(room.id) &&
                      !(blockDatabase?.containsKey(room.id) ?? false))
                  .toList();
              if (rooms.isEmpty && !hasMore) {
                return _empty(
                    context,
                    favoritesOnly ? Icons.star_border : Icons.forum_outlined,
                    favoritesOnly ? 'No favorites yet' : 'No spaces yet',
                    favoritesOnly
                        ? 'Right-click or long-press a space to add it to favorites.'
                        : 'Your Webex conversations will appear here.');
              }
              return ListView.builder(
                key: const PageStorageKey('rooms-scroll'),
                controller: scrollController,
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
                  final room = rooms[index];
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
                        onTap: () => _openRoom(context, room),
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onLongPressStart: (details) =>
                              _contextMenu(context, room, details),
                          onSecondaryTapDown: (details) => _contextMenu(
                              context,
                              room,
                              LongPressStartDetails(
                                  globalPosition: details.globalPosition,
                                  localPosition: details.localPosition)),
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
                                  if (unread?.hasUnread(room.id) ?? false)
                                    Padding(
                                      padding: const EdgeInsets.only(left: 10),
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
                                ])),
                          ),
                        ),
                      ),
                    ),
                  );
                },
              );
            },
          );
        },
      );

  Widget _empty(
          BuildContext context, IconData icon, String title, String message,
          {Widget? action}) =>
      Center(
          child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon,
              size: 32, color: Theme.of(context).colorScheme.onSurfaceVariant),
          const SizedBox(height: 14),
          Text(title,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleMedium),
          const SizedBox(height: 8),
          Text(message,
              textAlign: TextAlign.center,
              style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant)),
          if (action != null) ...[const SizedBox(height: 12), action],
        ]),
      ));
}
