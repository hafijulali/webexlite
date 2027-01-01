import '../../core/theme/material_compat.dart';

class AiPage extends StatelessWidget {
  const AiPage({super.key, required this.wide});

  final bool wide;

  static const _examples = [
    ('Catch-up', 'The team moved the design review to Friday.'),
    ('Question', 'What did we decide about the launch?'),
    ('Reply draft', 'Friday works. I’ll bring the revised draft.'),
    ('Action item', 'Maya will share the revised draft on Thursday.'),
  ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final text = theme.textTheme;
    final detailStyle = text.bodySmall?.copyWith(
      fontSize: 13,
      color: colors.onSurfaceVariant,
    );

    return ColoredBox(
      color: colors.surfaceContainerLow,
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(wide ? 32 : 16, 24, wide ? 32 : 16, 24),
        child: Align(
          alignment: AlignmentDirectional.topStart,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 541),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Semantics(
                  header: true,
                  child: Text('AI',
                      style: text.headlineSmall
                          ?.copyWith(fontWeight: FontWeight.w700)),
                ),
                const SizedBox(height: 16),
                Semantics(
                  header: true,
                  child: Text('Conversation examples',
                      style: text.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700)),
                ),
                Text('Maya Design Review · Sample chat', style: detailStyle),
                const SizedBox(height: 23),
                for (final (title, detail) in _examples)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 13),
                    child: Container(
                      constraints: const BoxConstraints(minHeight: 65),
                      decoration: BoxDecoration(
                        color: colors.surfaceContainer,
                        border: Border.all(color: colors.outlineVariant),
                        borderRadius: BorderRadius.circular(11),
                      ),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 11, vertical: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(title,
                              style: text.titleSmall
                                  ?.copyWith(fontWeight: FontWeight.w700)),
                          const SizedBox(height: 2),
                          Text(detail, style: detailStyle),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
