import '../../core/theme/material_compat.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';

import '../../init.dart';

PopupMenuItem<T> roomFavoriteMenuItem<T>(
  BuildContext context,
  Room room, {
  required String displayTitle,
  bool Function()? isCurrent,
  bool Function()? canConfirm,
  double Function()? confirmationBottomInset,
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
      final adding = !favorite();
      try {
        if (api == null || favorites == null || !favorites.isOpen) {
          throw StateError('Favorite storage is unavailable');
        }
        if (adding) {
          await favorites.put(room.id, room.toJson());
        } else {
          await favorites.delete(room.id);
        }
        await favorites.flush();
      } catch (_) {
        if (context.mounted && current()) {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
              content: Text('Could not save favorite. Please try again.')));
        }
        return;
      }
      if (adding &&
          context.mounted &&
          current() &&
          favorite() &&
          (canConfirm?.call() ?? true) &&
          ModalRoute.of(context)?.isCurrent != false) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text('Added $displayTitle to favorites'),
          behavior: SnackBarBehavior.floating,
          margin: EdgeInsets.fromLTRB(
              20, 20, 20, 20 + (confirmationBottomInset?.call() ?? 0)),
          showCloseIcon: true,
        ));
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
