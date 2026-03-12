import 'package:flutter/material.dart';
import 'package:packer/widgets/app_bar.dart';
import 'package:packer/widgets/list_view.dart';
import 'package:webexapis/routes/rooms/model.dart';

import '../../../init.dart';

class BlockedListPage extends StatefulWidget {
  const BlockedListPage({super.key});

  @override
  State<BlockedListPage> createState() => _BlockedListPageState();
}

class _BlockedListPageState extends State<BlockedListPage> {
  List<Room>? _cachedRooms;

  @override
  void initState() {
    super.initState();
    _loadCachedRooms();
  }

  Future<void> _loadCachedRooms() async {
    final cachedRoomsJson = roomsDatabase?.get('rooms');
    if (cachedRoomsJson != null) {
      final rooms = (cachedRoomsJson as List)
          .map((item) => Room.fromJson(item as Map<String, dynamic>))
          .toList();
      if (mounted) {
        setState(() {
          _cachedRooms = rooms;
        });
      }
    }
  }

  String? _getRoomTitle(String roomId) {
    if (_cachedRooms == null) return null;
    final room = _cachedRooms!.where((r) => r.id == roomId).firstOrNull;
    return room?.title;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: PackerAppBar(
        actions: const [],
        center: const Text('Blocked List'),
      ),
      body: _BlockedListBody(
        onUnblock: () => setState(() {}),
        getRoomTitle: _getRoomTitle,
      ),
    );
  }
}

class _BlockedListBody extends StatelessWidget {
  final VoidCallback onUnblock;
  final String? Function(String roomId) getRoomTitle;

  const _BlockedListBody({
    required this.onUnblock,
    required this.getRoomTitle,
  });

  @override
  Widget build(BuildContext context) {
    final blockedIds = blockDatabase?.keys.toList() ?? [];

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

    return PackerList(
      items: blockedIds,
      itemBuilder: (roomId) {
        final roomTitle = getRoomTitle(roomId);
        return ListTile(
          leading: const Icon(Icons.block, color: Colors.red),
          title: Text(roomTitle ?? roomId),
          subtitle: roomTitle != null ? Text(roomId) : null,
          trailing: IconButton(
            icon: const Icon(Icons.delete_outline),
            onPressed: () {
              blockDatabase?.delete(roomId);
              onUnblock();
            },
          ),
        );
      },
    );
  }
}
