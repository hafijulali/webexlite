import '../../../core/theme/material_compat.dart';
import 'package:packer/widgets/app_bar.dart';
import 'package:packer/widgets/card_list_view.dart';

import '../../../core/services/room_inbox_cache.dart';
import '../../../init.dart';

class BlockedListPage extends StatefulWidget {
  const BlockedListPage({super.key});

  @override
  State<BlockedListPage> createState() => _BlockedListPageState();
}

class _BlockedListPageState extends State<BlockedListPage> {
  final _blocks = blockDatabase;
  final _generation = currentAccountGeneration;
  Map<String, String> _roomTitles = {};

  bool get _ownsAccount =>
      mounted &&
      _generation == currentAccountGeneration &&
      identical(_blocks, blockDatabase) &&
      !databaseRestoreInProgress.value &&
      !databaseRestoreNeedsRecovery;

  @override
  void initState() {
    super.initState();
    _loadCachedRooms();
  }

  Future<void> _loadCachedRooms() async {
    final store = roomsStore;
    final ids = _blocks?.keys.whereType<String>().toSet();
    if (store == null || ids == null || ids.isEmpty) return;
    final titles = <String, String>{};
    try {
      for (final id in ids) {
        if (!_ownsAccount) return;
        final row = await store.read(RoomInboxCache.fullRoomKey(id));
        if (row is Map && row['id'] == id && row['title'] is String) {
          titles[id] = row['title'] as String;
        }
      }
      if (_ownsAccount && titles.length < ids.length) {
        final legacy = await store.read(RoomInboxCache.legacyRoomsKey);
        if (legacy is List) {
          for (final row in legacy.whereType<Map>()) {
            final id = row['id'];
            final title = row['title'];
            if (id is String && title is String && ids.contains(id)) {
              titles.putIfAbsent(id, () => title);
            }
          }
        }
      }
    } catch (_) {/* Blocked IDs remain visible without cached titles. */}
    if (_ownsAccount) setState(() => _roomTitles = titles);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: PackerAppBar(
        leading: const BackButton(),
        actions: const [],
        center: const Text('Blocked List'),
      ),
      body: _BlockedListBody(
        blockedIds: _ownsAccount
            ? _blocks?.keys.whereType<String>().toList() ?? []
            : [],
        onUnblock: (id) {
          if (!_ownsAccount) return;
          _blocks?.delete(id);
          setState(() {});
        },
        getRoomTitle: (id) => _roomTitles[id],
      ),
    );
  }
}

class _BlockedListBody extends StatelessWidget {
  final List<String> blockedIds;
  final ValueChanged<String> onUnblock;
  final String? Function(String roomId) getRoomTitle;

  const _BlockedListBody({
    required this.blockedIds,
    required this.onUnblock,
    required this.getRoomTitle,
  });

  @override
  Widget build(BuildContext context) {
    if (blockedIds.isEmpty) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.block,
              size: 64,
              color: Colors.grey,
            ),
            SizedBox(height: 16),
            Text(
              'No blocked items',
              style: TextStyle(
                fontSize: 18,
                color: Colors.grey,
              ),
            ),
          ],
        ),
      );
    }

    return PackerCardList<String>(
      items: blockedIds,
      cardPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      itemBuilder: (roomId) {
        final roomTitle = getRoomTitle(roomId);
        return Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: Colors.red.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Icon(
                Icons.block,
                color: Colors.red,
                size: 20,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    roomTitle ?? roomId,
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (roomTitle != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      roomId,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: Theme.of(context)
                                .colorScheme
                                .onSurface
                                .withValues(alpha: 0.6),
                          ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ],
              ),
            ),
            IconButton(
              icon: const Icon(Icons.delete_outline),
              onPressed: () => onUnblock(roomId),
            ),
          ],
        );
      },
    );
  }
}
