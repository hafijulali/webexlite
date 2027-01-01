import '../../core/theme/material_compat.dart';

class WorkspaceListRow extends StatelessWidget {
  const WorkspaceListRow({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle = '',
    this.highlighted = true,
    this.onTap,
    this.onLongPress,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool highlighted;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      onLongPress: onLongPress,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 16),
        child: Row(children: [
          Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              color: highlighted
                  ? scheme.primaryContainer
                  : scheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(14),
            ),
            alignment: Alignment.center,
            child: Icon(icon,
                color: highlighted
                    ? scheme.onPrimaryContainer
                    : scheme.onSurfaceVariant,
                size: 22),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Tooltip(
              message: subtitle.isEmpty ? title : '$title\n$subtitle',
              excludeFromSemantics: true,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium
                          ?.copyWith(fontWeight: FontWeight.w600)),
                  if (subtitle.isNotEmpty) ...[
                    const SizedBox(height: 5),
                    Text(subtitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: scheme.onSurfaceVariant)),
                  ],
                ],
              ),
            ),
          ),
          if (onTap != null)
            Icon(Icons.chevron_right, color: scheme.onSurfaceVariant),
        ]),
      ),
    );
  }
}

class WorkspaceListHeader extends StatelessWidget {
  const WorkspaceListHeader({
    super.key,
    required this.title,
    required this.onRefresh,
    required this.refreshLabel,
    this.actions = const [],
  });

  final String title;
  final VoidCallback? onRefresh;
  final String refreshLabel;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 18, 8, 12),
        child: Row(children: [
          Expanded(
            child: Semantics(
                header: true,
                child: Text(title,
                    style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w700, letterSpacing: -.6))),
          ),
          IconButton(
            tooltip: refreshLabel,
            onPressed: onRefresh,
            icon: const Icon(Icons.refresh_rounded, size: 20),
          ),
          ...actions,
        ]),
      );
}
