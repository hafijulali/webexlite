import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';

import '../../core/constants/constants.dart';
import '../../init.dart';
import '../messages_page/bloc/messages_bloc.dart';
import '../messages_page/messages_page.dart';
import 'package:webexlite/custom/widgets/app_bar.dart' as custom;

class FavoritesPage extends StatefulWidget {
  const FavoritesPage({super.key});

  @override
  State<FavoritesPage> createState() => _FavoritesPageState();
}

class _FavoritesPageState extends State<FavoritesPage> {
  List<Room> _favoriteRooms = [];
  bool _isLoading = true;
  WebexApis? _identityApi;
  String? _notificationAccountId;
  int _identityGeneration = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final api = context.watch<WebexApis?>();
    final request = ++_identityGeneration;
    final generation = currentAccountGeneration;
    _identityApi = api;
    final active = accountCoordinator?.currentContext;
    _notificationAccountId = active != null && identical(active.api, api)
        ? active.account.userId
        : null;
    if (_notificationAccountId != null || api == null) return;
    unawaited(messageNotifications.identify(api).then((id) {
      if (request != _identityGeneration ||
          !_isCurrentAccount(api, generation)) {
        return;
      }
      setState(() => _notificationAccountId = id);
    }));
  }

  bool _isCurrentAccount(WebexApis? api, int generation) =>
      mounted &&
      generation == currentAccountGeneration &&
      identical(api, _identityApi) &&
      identical(api, context.read<WebexApis?>());

  @override
  void dispose() {
    _identityGeneration++;
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _loadFavorites();
  }

  void _loadFavorites() {
    final favoriteIds = favoritesDatabase?.keys.toList() ?? [];
    final rooms = <Room>[];

    for (final id in favoriteIds) {
      final roomData = favoritesDatabase?.get(id);
      if (roomData != null) {
        try {
          rooms.add(Room.fromJson(Map<String, dynamic>.from(roomData)));
        } catch (e) {
          logger?.error('Error parsing favorite room: $id',
              source: 'FavoritesPage');
        }
      }
    }

    setState(() {
      _favoriteRooms = rooms;
      _isLoading = false;
    });
  }

  void _navigateToRoom(Room room) {
    final webexApis = context.read<WebexApis>();
    Constants().currentPageRoute =
        "${Constants().messagesPageRoute} ${room.title}";
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (context) => RepositoryProvider.value(
          value: webexApis,
          child: BlocProvider(
            create: (context) => MessagesBloc(webexApis: webexApis),
            child: MessagesPage(
              roomTitle: room.title,
              roomId: room.id,
              roomType: room.type,
            ),
          ),
        ),
      ),
    );
  }

  void _contextMenu(Room room, Offset globalPosition) {
    final api = _identityApi;
    final generation = currentAccountGeneration;
    final accountId = _notificationAccountId;
    final alertsEnabled = accountId == null
        ? null
        : chatNotificationPreferences.effectiveEnabled(accountId, room.id);
    // A menu may outlive the account that opened it. Keep its boxes and identity
    // together, and reject actions once the selected account changes.
    final favorites = favoritesDatabase;
    final blocked = blockDatabase;
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox;
    final position = overlay.globalToLocal(globalPosition);
    void saveError() {
      if (_isCurrentAccount(api, generation)) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Could not save notification preferences.')));
      }
    }

    showMenu<void>(
        context: context,
        position: RelativeRect.fromRect(
            position & Size.zero, Offset.zero & overlay.size),
        items: [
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
                          : 'Enable Notifications')),
                ]),
                onTap: () async {
                  if (!_isCurrentAccount(api, generation) ||
                      accountId != _notificationAccountId) {
                    return;
                  }
                  try {
                    await chatNotificationPreferences.setRoomEnabled(
                        accountId, room.id, !alertsEnabled);
                  } catch (_) {
                    saveError();
                  }
                }),
          PopupMenuItem<void>(
              child: const Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.star_border, size: 20),
                SizedBox(width: 12),
                Flexible(child: Text('Remove from Favorites')),
              ]),
              onTap: () async {
                if (!_isCurrentAccount(api, generation)) return;
                await favorites?.delete(room.id);
                if (_isCurrentAccount(api, generation)) _loadFavorites();
              }),
          PopupMenuItem<void>(
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.block,
                    size: 20, color: Theme.of(context).colorScheme.error),
                const SizedBox(width: 12),
                const Flexible(child: Text('Block')),
              ]),
              onTap: () async {
                if (!_isCurrentAccount(api, generation)) return;
                await blocked?.put(room.id, '');
                if (!_isCurrentAccount(api, generation)) return;
                await favorites?.delete(room.id);
                if (_isCurrentAccount(api, generation)) _loadFavorites();
              }),
        ]);
  }

  @override
  Widget build(BuildContext context) {
    Constants().currentPageRoute = Constants().favoritesPageRoute;

    return Scaffold(
      appBar: custom.appBar(
        context,
        hintText: 'Favorites',
        onRefresh: _loadFavorites,
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_isLoading) {
      return const Center(
        child: SizedBox(
          width: 30,
          height: 30,
          child: CircularProgressIndicator(),
        ),
      );
    }

    if (_favoriteRooms.isEmpty) {
      return Center(
        child: Card(
          margin: const EdgeInsets.all(32),
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Theme.of(context)
                        .colorScheme
                        .primary
                        .withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(
                    Icons.star_border,
                    color: Theme.of(context).colorScheme.primary,
                    size: 32,
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'No Favorites',
                  style: Theme.of(context).textTheme.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                ),
                const SizedBox(height: 8),
                Text(
                  'Long press on a room and tap\n"Add to Favorites" to see it here.',
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Theme.of(context)
                            .colorScheme
                            .onSurface
                            .withValues(alpha: 0.7),
                      ),
                  textAlign: TextAlign.center,
                ),
              ],
            ),
          ),
        ),
      );
    }

    return ListView.builder(
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: _favoriteRooms.length,
      itemBuilder: (context, index) {
        final room = _favoriteRooms[index];
        final isDirect = room.type == 'direct';
        final roomData = room.toJson();
        final status = roomData['status'] as String?;

        return Card(
            margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
            elevation: 2,
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: InkWell(
                onTap: () => _navigateToRoom(room),
                borderRadius: BorderRadius.circular(12),
                child: GestureDetector(
                    key: ValueKey('favorite-room-${room.id}'),
                    behavior: HitTestBehavior.opaque,
                    onLongPressStart: (details) =>
                        _contextMenu(room, details.globalPosition),
                    onSecondaryTapDown: (details) =>
                        _contextMenu(room, details.globalPosition),
                    child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Row(
                          children: [
                            Stack(
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(10),
                                  decoration: BoxDecoration(
                                    color: Theme.of(context)
                                        .colorScheme
                                        .primary
                                        .withValues(alpha: 0.1),
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Icon(
                                    isDirect ? Icons.person : Icons.group,
                                    color:
                                        Theme.of(context).colorScheme.primary,
                                    size: 24,
                                  ),
                                ),
                                if (isDirect && status != null)
                                  Positioned(
                                    right: 0,
                                    bottom: 0,
                                    child: Container(
                                      width: 12,
                                      height: 12,
                                      decoration: BoxDecoration(
                                        color: status == 'active'
                                            ? Colors.green
                                            : Colors.grey,
                                        shape: BoxShape.circle,
                                        border: Border.all(
                                          color: Theme.of(context)
                                              .colorScheme
                                              .surface,
                                          width: 2,
                                        ),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(width: 16),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    room.title,
                                    style: Theme.of(context)
                                        .textTheme
                                        .titleMedium
                                        ?.copyWith(
                                          fontWeight: FontWeight.w600,
                                        ),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    isDirect ? 'Direct Message' : 'Space',
                                    style: Theme.of(context)
                                        .textTheme
                                        .bodySmall
                                        ?.copyWith(
                                          color: Theme.of(context)
                                              .colorScheme
                                              .onSurface
                                              .withValues(alpha: 0.7),
                                        ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        )))));
      },
    );
  }
}
