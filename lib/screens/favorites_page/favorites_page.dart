import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';

import '../../core/constants/constants.dart';
import '../../core/services/chat_sections.dart';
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
  List<dynamic> _favoriteIds = const [];
  Room? Function(dynamic)? _readFavorite;
  int? _favoritesGeneration;
  WebexApis? _identityApi;
  String? _notificationAccountId;
  int _identityGeneration = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final api = context.watch<WebexApis?>();
    final request = ++_identityGeneration;
    final generation = currentAccountGeneration;
    if (_favoritesGeneration != generation) _loadFavorites();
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

  void _loadFavorites() {
    final favorites = favoritesDatabase;
    final blocked = blockDatabase;
    final generation = currentAccountGeneration;
    final decoded = <dynamic, Room?>{};
    setState(() {
      _favoritesGeneration = generation;
      _favoriteIds = favorites?.keys
              .where((id) => !(blocked?.containsKey(id) ?? false))
              .toList(growable: false) ??
          const [];
      _readFavorite = (id) {
        if (generation != currentAccountGeneration ||
            !identical(favorites, favoritesDatabase) ||
            databaseRestoreInProgress.value ||
            databaseRestoreNeedsRecovery) {
          return null;
        }
        return decoded.putIfAbsent(id, () {
          final raw = favorites?.get(id);
          if (raw is! Map) return null;
          try {
            return Room.fromJson(raw.cast<String, dynamic>());
          } catch (_) {
            return null;
          }
        });
      };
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
              room: room,
              roomTitle: room.title,
              roomId: room.id,
              roomType: room.type,
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _chooseSection(
      Room room, ChatSections sections, WebexApis? api, int generation) async {
    if (!_isCurrentAccount(api, generation) || !sections.isCurrent) return;
    var saving = false;
    await showDialog<void>(
        context: context,
        builder: (dialogContext) => SimpleDialog(
              title: const Text('Add to section'),
              children: [
                for (final section in sections.sections)
                  SimpleDialogOption(
                      child: Text(section.name),
                      onPressed: () async {
                        if (saving ||
                            !sections.isCurrent ||
                            !_isCurrentAccount(api, generation)) return;
                        saving = true;
                        try {
                          await sections.setRoom(section.id, room,
                              included: true);
                          if (_isCurrentAccount(api, generation) &&
                              sections.isCurrent &&
                              dialogContext.mounted &&
                              ModalRoute.of(dialogContext)?.isCurrent == true) {
                            Navigator.pop(dialogContext);
                          }
                        } catch (_) {
                          saving = false;
                          if (_isCurrentAccount(api, generation)) {
                            ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                    content: Text('Could not save section.')));
                          }
                        }
                      }),
              ],
            ));
  }

  void _contextMenu(Room room, Offset globalPosition) {
    final api = _identityApi;
    final generation = currentAccountGeneration;
    final accountId = _notificationAccountId;
    final sections = ChatSections.capture();
    final alertsEnabled = accountId == null
        ? null
        : chatNotificationPreferences.effectiveEnabled(accountId, room.id);
    // A menu may outlive the account that opened it. Keep its boxes and identity
    // together, and reject actions once the selected account changes.
    final favorites = favoritesDatabase;
    final blocked = blockDatabase;
    bool currentFavoriteContext() =>
        _isCurrentAccount(api, generation) &&
        !databaseRestoreInProgress.value &&
        !databaseRestoreNeedsRecovery;
    void favoriteSaveError() {
      if (currentFavoriteContext()) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('Could not save favorite. Please try again.')));
      }
    }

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
          if (sections.sections.isNotEmpty)
            PopupMenuItem<void>(
                child: const Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(Icons.folder_outlined, size: 20),
                  SizedBox(width: 12),
                  Flexible(child: Text('Add to section')),
                ]),
                onTap: () {
                  // Open the dialog after the popup route has been removed.
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (_isCurrentAccount(api, generation) &&
                        sections.isCurrent) {
                      unawaited(
                          _chooseSection(room, sections, api, generation));
                    }
                  });
                }),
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
                if (!currentFavoriteContext()) return;
                try {
                  if (api == null ||
                      favorites == null ||
                      !favorites.isOpen ||
                      !identical(favorites, favoritesDatabase)) {
                    throw StateError('Favorite storage is unavailable');
                  }
                  await favorites.delete(room.id);
                  await favorites.flush();
                  if (currentFavoriteContext() &&
                      identical(favorites, favoritesDatabase)) _loadFavorites();
                } catch (_) {
                  favoriteSaveError();
                }
              }),
          PopupMenuItem<void>(
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.block,
                    size: 20, color: Theme.of(context).colorScheme.error),
                const SizedBox(width: 12),
                const Flexible(child: Text('Block')),
              ]),
              onTap: () async {
                if (!currentFavoriteContext()) return;
                var blockPersisted = false;
                try {
                  if (api == null ||
                      blocked == null ||
                      !blocked.isOpen ||
                      !identical(blocked, blockDatabase) ||
                      favorites == null ||
                      !favorites.isOpen ||
                      !identical(favorites, favoritesDatabase)) {
                    throw StateError('Favorite storage is unavailable');
                  }
                  await blocked.put(room.id, '');
                  await blocked.flush();
                  blockPersisted = true;
                  if (!currentFavoriteContext() ||
                      !identical(blocked, blockDatabase) ||
                      !identical(favorites, favoritesDatabase)) return;
                  await favorites.delete(room.id);
                  await favorites.flush();
                  if (currentFavoriteContext() &&
                      identical(favorites, favoritesDatabase)) _loadFavorites();
                } catch (_) {
                  if (blockPersisted) {
                    if (currentFavoriteContext() &&
                        identical(blocked, blockDatabase) &&
                        identical(favorites, favoritesDatabase)) {
                      _loadFavorites();
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                          content: Text(
                              'Chat blocked. Could not remove it from Favorites.')));
                    }
                  } else {
                    favoriteSaveError();
                  }
                }
              }),
        ]);
  }

  @override
  Widget build(BuildContext context) {
    Constants().currentPageRoute = Constants().favoritesPageRoute;
    final generation = currentAccountGeneration;
    final favorites = favoritesDatabase;
    final blocked = blockDatabase;

    return Scaffold(
      appBar: custom.appBar(
        context,
        hintText: 'Favorites',
        onRefresh: _loadFavorites,
      ),
      body: RefreshIndicator(
        onRefresh: () async {
          if (!mounted ||
              generation != currentAccountGeneration ||
              !identical(favorites, favoritesDatabase) ||
              !identical(blocked, blockDatabase) ||
              databaseRestoreInProgress.value ||
              databaseRestoreNeedsRecovery) {
            return;
          }
          _loadFavorites();
        },
        child: _buildBody(),
      ),
    );
  }

  Widget _buildBody() {
    if (_favoriteIds.isEmpty) {
      final empty = Center(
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
      return CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverFillRemaining(hasScrollBody: false, child: empty),
        ],
      );
    }

    return ListView.builder(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.symmetric(vertical: 8),
      cacheExtent: 0,
      itemCount: _favoriteIds.length,
      itemBuilder: (context, index) {
        final room = _readFavorite?.call(_favoriteIds[index]);
        if (room == null) return const SizedBox.shrink();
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
