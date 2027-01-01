import '../../core/theme/material_compat.dart';
import 'package:packer/widgets/context_menu.dart' show ContextMenuItem;
import 'anchored_context_menu.dart';

class MessageContextMenu {
  static void show(
    BuildContext context, {
    required TapDownDetails details,
    required VoidCallback onEdit,
    required VoidCallback onDelete,
    required VoidCallback onCopy,
    VoidCallback? onReply,
    VoidCallback? onForward,
  }) {
    final items = <ContextMenuItem>[
      if (onReply != null)
        ContextMenuItem(
          icon: Icons.reply_outlined,
          label: 'Reply',
          onTap: onReply,
        ),
      if (onForward != null)
        ContextMenuItem(
          icon: Icons.forward_outlined,
          label: 'Forward',
          onTap: onForward,
        ),
      ContextMenuItem(
        icon: Icons.edit_outlined,
        label: 'Edit',
        onTap: onEdit,
      ),
      ContextMenuItem(
        icon: Icons.copy_outlined,
        label: 'Copy',
        onTap: onCopy,
      ),
      ContextMenuItem(
        icon: Icons.delete_outline,
        label: 'Delete',
        onTap: onDelete,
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
