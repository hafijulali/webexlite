import '../../core/theme/material_compat.dart';
import 'package:packer/widgets/context_menu.dart' show ContextMenuItem;
import 'anchored_context_menu.dart';

class RoomContextMenu {
  static void show(
    BuildContext context, {
    required TapDownDetails details,
    required VoidCallback onLeave,
    required VoidCallback onBlock,
    required VoidCallback onArchive,
    VoidCallback? onPin,
    VoidCallback? onMute,
  }) {
    final items = <ContextMenuItem>[
      ContextMenuItem(
        icon: Icons.archive_outlined,
        label: 'Archive',
        onTap: onArchive,
      ),
      if (onPin != null)
        ContextMenuItem(
          icon: Icons.push_pin_outlined,
          label: 'Pin',
          onTap: onPin,
        ),
      if (onMute != null)
        ContextMenuItem(
          icon: Icons.notifications_off_outlined,
          label: 'Mute',
          onTap: onMute,
        ),
      ContextMenuItem(
        icon: Icons.block_outlined,
        label: 'Block',
        onTap: onBlock,
        iconColor: Colors.red,
        labelColor: Colors.red,
      ),
      ContextMenuItem(
        icon: Icons.logout,
        label: 'Leave',
        onTap: onLeave,
        iconColor: Colors.red,
        labelColor: Colors.red,
      ),
    ];

    showAnchoredContextMenu(
      context,
      items: items,
      details: LongPressStartDetails(
        globalPosition: details.globalPosition,
        localPosition: details.localPosition,
      ),
    );
  }
}
