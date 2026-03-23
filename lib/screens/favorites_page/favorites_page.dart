import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:packer/widgets/card_list_view.dart';
import 'package:packer/widgets/context_menu.dart';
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

    return PackerCardList<Room>(
      items: _favoriteRooms,
      onTap: (room) {
        _navigateToRoom(room);
      },
      onLongPressWithDetails: (room, details) {
        final isFavorite = favoritesDatabase?.containsKey(room.id) ?? false;
        showContextMenu(
          context,
          items: [
            ContextMenuItem(
              icon: Icons.star_border,
              label: 'Remove from Favorites',
              iconColor: Colors.amber,
              labelColor: Colors.red,
              onTap: () {
                favoritesDatabase?.delete(room.id);
                logger?.debug("Removed from favorites: ${room.id}",
                    source: 'FavoritesPage');
                _loadFavorites();
              },
            ),
            ContextMenuItem(
              icon: Icons.block,
              label: 'Block',
              iconColor: Colors.red,
              labelColor: Colors.red,
              onTap: () {
                blockDatabase?.put(room.id, "");
                logger?.debug("Blocked room: ${room.id}",
                    source: 'FavoritesPage');
                favoritesDatabase?.delete(room.id);
                _loadFavorites();
              },
            ),
          ],
          details: details,
        );
      },
      itemBuilder: (room) {
        final isDirect = room.type == 'direct';
        final roomData = room.toJson();
        final status = roomData['status'] as String?;

        return Row(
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
                    color: Theme.of(context).colorScheme.primary,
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
                        color: status == 'active' ? Colors.green : Colors.grey,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: Theme.of(context).colorScheme.surface,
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
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    isDirect ? 'Direct Message' : 'Space',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: Theme.of(context)
                              .colorScheme
                              .onSurface
                              .withValues(alpha: 0.7),
                        ),
                  ),
                ],
              ),
            ),
            const Icon(
              Icons.star,
              color: Colors.amber,
              size: 20,
            ),
          ],
        );
      },
    );
  }
}
