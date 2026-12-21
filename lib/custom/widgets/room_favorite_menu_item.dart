import 'package:flutter/material.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';

import '../../init.dart';

PopupMenuItem<T> roomFavoriteMenuItem<T>(
  BuildContext context,
  Room room, {
  bool Function()? isCurrent,
  ValueChanged<PopupRoute<dynamic>>? onMenuRoute,
}) {
  final favorites = favoritesDatabase;
  final generation = currentAccountGeneration;
  final api = context.read<WebexApis?>();

  bool current() =>
      context.mounted &&
      generation == currentAccountGeneration &&
      identical(favorites, favoritesDatabase) &&
      identical(api, context.read<WebexApis?>()) &&
      !databaseRestoreInProgress.value &&
      !databaseRestoreNeedsRecovery &&
      (isCurrent?.call() ?? true);

  bool favorite() =>
      favorites?.isOpen == true && favorites!.containsKey(room.id);

  return PopupMenuItem<T>(
    onTap: () async {
      if (!current()) return;
      try {
        if (api == null || favorites == null || !favorites.isOpen) {
          throw StateError('Favorite storage is unavailable');
        }
        if (favorite()) {
          await favorites.delete(room.id);
        } else {
          await favorites.put(room.id, room.toJson());
        }
        await favorites.flush();
      } catch (_) {
        if (current()) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
              content: Text('Could not save favorite. Please try again.')));
        }
      }
    },
    child: StreamBuilder<BoxEvent>(
      stream: favorites?.isOpen == true ? favorites!.watch(key: room.id) : null,
      builder: (context, _) {
        final route = onMenuRoute == null ? null : ModalRoute.of(context);
        if (route is PopupRoute<dynamic>) onMenuRoute!(route);
        final saved = favorite();
        return Row(mainAxisSize: MainAxisSize.min, children: [
          Icon(saved ? Icons.star : Icons.star_border, size: 20),
          const SizedBox(width: 12),
          Flexible(
              child:
                  Text(saved ? 'Remove from Favorites' : 'Add to Favorites')),
        ]);
      },
    ),
  );
}
