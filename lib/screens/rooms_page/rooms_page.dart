import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:packer/widgets/card_list_view.dart';
import 'package:packer/widgets/context_menu.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';

import '../../core/constants/constants.dart';

import '../../init.dart';
import '../messages_page/bloc/messages_bloc.dart';
import '../messages_page/messages_page.dart';
import 'bloc/rooms_bloc.dart';
import 'bloc/rooms_event.dart';
import 'bloc/rooms_state.dart';

class RoomsPage extends StatefulWidget {
  const RoomsPage({super.key});

  @override
  State<RoomsPage> createState() => _RoomsPageState();
}

class _RoomsPageState extends State<RoomsPage> {
  @override
  void initState() {
    super.initState();
    context.read<RoomsBloc>().add(const LoadRooms());
  }

  @override
  Widget build(BuildContext context) {
    currentPath = Constants().roomsPageRoute;

    return BlocBuilder<RoomsBloc, RoomsState>(
      builder: (context, state) {
        if (state is RoomsLoading || state is RoomsInitial) {
          return const Center(
            child: SizedBox(
              width: 30,
              height: 30,
              child: CircularProgressIndicator(),
            ),
          );
        } else if (state is RoomsError) {
          return Center(
            child: Card(
              margin: const EdgeInsets.all(32),
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: Colors.red.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Icon(
                        Icons.error_outline,
                        color: Colors.red,
                        size: 32,
                      ),
                    ),
                    const SizedBox(height: 16),
                    Text(
                      'Error Loading Rooms',
                      style: Theme.of(context).textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      state.error,
                      style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                            color: Theme.of(context)
                                .colorScheme
                                .onSurface
                                .withValues(alpha: 0.7),
                          ),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 16),
                    ElevatedButton.icon(
                      onPressed: () {
                        context.read<RoomsBloc>().add(
                              const LoadRooms(forceRefresh: true),
                            );
                      },
                      icon: const Icon(Icons.refresh),
                      label: const Text('Retry'),
                    ),
                  ],
                ),
              ),
            ),
          );
        } else if (state is RoomsLoaded) {
          final items = state.rooms;

          if (items.isEmpty) {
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
                          Icons.inbox,
                          color: Theme.of(context).colorScheme.primary,
                          size: 32,
                        ),
                      ),
                      const SizedBox(height: 16),
                      Text(
                        'No Rooms',
                        style:
                            Theme.of(context).textTheme.titleMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'No rooms found. Start a conversation to see it here.',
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

          return ValueListenableBuilder(
            valueListenable: settingsDatabase!.listenable(),
            builder: (context, _, __) {
              final filteredItems = items.where((room) {
                if (blockDatabase != null &&
                    blockDatabase!.containsKey(room.id)) {
                  return false;
                }
                return true;
              }).toList();

              return PackerCardList<Room>(
                items: filteredItems,
                hasMore: state.hasMore,
                isLoadingMore: state.isLoadingMore,
                onLoadMore: () {
                  context.read<RoomsBloc>().add(const LoadMoreRooms());
                },
                onTap: (room) {
                  final webexApis = context.read<WebexApis>();
                  Constants().currentPageRoute =
                      "${Constants().messagesPageRoute} ${room.title}";
                  Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (context) => RepositoryProvider.value(
                        value: webexApis,
                        child: BlocProvider(
                          create: (context) =>
                              MessagesBloc(webexApis: webexApis),
                          child: MessagesPage(
                            roomTitle: room.title,
                            roomId: room.id,
                            roomType: room.type,
                          ),
                        ),
                      ),
                    ),
                  );
                },
                onLongPressWithDetails: (room, details) {
                  final bloc = context.read<RoomsBloc>();
                  final isFavorite =
                      favoritesDatabase?.containsKey(room.id) ?? false;
                  showContextMenu(
                    context,
                    items: [
                      ContextMenuItem(
                        icon: isFavorite ? Icons.star : Icons.star_border,
                        label: isFavorite
                            ? 'Remove from Favorites'
                            : 'Add to Favorites',
                        iconColor: Colors.amber,
                        labelColor: isFavorite ? Colors.red : null,
                        onTap: () {
                          if (isFavorite) {
                            favoritesDatabase?.delete(room.id);
                            logger?.debug("Removed from favorites: ${room.id}",
                                source: 'RoomsPage');
                          } else {
                            favoritesDatabase?.put(room.id, room.toJson());
                            logger?.debug("Added to favorites: ${room.id}",
                                source: 'RoomsPage');
                          }
                        },
                      ),
                      ContextMenuItem(
                        icon: Icons.block,
                        label: 'Block',
                        iconColor: Colors.red,
                        labelColor: Colors.red,
                        onTap: () {
                          bloc.add(BlockRoom(room.id));
                          logger?.debug("Blocked", source: 'RoomsPage');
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
                                  color: status == 'active'
                                      ? Colors.green
                                      : Colors.grey,
                                  shape: BoxShape.circle,
                                  border: Border.all(
                                    color:
                                        Theme.of(context).colorScheme.surface,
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
                                        .withValues(alpha: 0.6),
                                  ),
                            ),
                          ],
                        ),
                      ),
                      Icon(
                        Icons.chevron_right,
                        color: Theme.of(context)
                            .colorScheme
                            .onSurface
                            .withValues(alpha: 0.4),
                      ),
                    ],
                  );
                },
              );
            },
          );
        }
        return Container();
      },
    );
  }
}
