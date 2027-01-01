import 'dart:math' as math;

import '../../core/theme/material_compat.dart';
import 'package:packer/widgets/context_menu.dart' show ContextMenuItem;

/// Place the menu at the global pointer position in the selected Navigator's
/// overlay, clamping only where the available viewport cannot fit the menu.
Future<void> showAnchoredContextMenu(
  BuildContext context, {
  required List<ContextMenuItem> items,
  required LongPressStartDetails details,
  double itemHeight = 48,
  double menuWidth = 200,
  BorderRadius? borderRadius,
}) async {
  if (items.isEmpty) return;
  final navigator = Navigator.of(context);
  final overlay = navigator.overlay?.context.findRenderObject();
  if (overlay is! RenderBox || !overlay.hasSize) return;
  final anchor = overlay.globalToLocal(details.globalPosition);
  final theme = InheritedTheme.capture(from: context, to: navigator.context);
  final direction = Directionality.of(context);
  final textScaler = MediaQuery.textScalerOf(context);
  await navigator.push<void>(PageRouteBuilder<void>(
    opaque: false,
    barrierDismissible: true,
    barrierColor: Colors.transparent,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    pageBuilder: (menuContext, _, __) => theme.wrap(Directionality(
        textDirection: direction,
        child: MediaQuery(
            data: MediaQuery.of(menuContext).copyWith(textScaler: textScaler),
            child: Builder(builder: (context) {
              final media = MediaQuery.of(context);
              final padding = EdgeInsets.fromLTRB(
                  math.max(8, media.padding.left),
                  math.max(8, media.padding.top),
                  math.max(8, media.padding.right),
                  math.max(8, media.padding.bottom + media.viewInsets.bottom));
              return CustomSingleChildLayout(
                delegate: _MenuPosition(anchor, padding, menuWidth),
                child: Material(
                  elevation: 8,
                  borderRadius: borderRadius ?? BorderRadius.circular(12),
                  clipBehavior: Clip.antiAlias,
                  child: SingleChildScrollView(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      for (var index = 0; index < items.length; index++) ...[
                        if (index != 0)
                          const Divider(height: 1, indent: 16, endIndent: 16),
                        InkWell(
                          onTap: () {
                            navigator.pop();
                            items[index].onTap();
                          },
                          child: ConstrainedBox(
                            constraints: BoxConstraints(minHeight: itemHeight),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 16, vertical: 8),
                              child: Row(children: [
                                Icon(items[index].icon,
                                    size: 20, color: items[index].iconColor),
                                const SizedBox(width: 12),
                                Expanded(
                                    child: Text(items[index].label,
                                        style: TextStyle(
                                            fontSize: 14,
                                            color: items[index].labelColor))),
                              ]),
                            ),
                          ),
                        ),
                      ],
                    ]),
                  ),
                ),
              );
            })))),
    transitionsBuilder: (_, animation, __, child) =>
        FadeTransition(opacity: animation, child: child),
  ));
}

class _MenuPosition extends SingleChildLayoutDelegate {
  const _MenuPosition(this.anchor, this.padding, this.width);
  final Offset anchor;
  final EdgeInsets padding;
  final double width;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final availableWidth =
        math.max(0.0, constraints.maxWidth - padding.horizontal);
    return BoxConstraints(
        minWidth: math.min(width, availableWidth),
        maxWidth: math.min(width, availableWidth),
        maxHeight: math.max(0.0, constraints.maxHeight - padding.vertical));
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) => Offset(
      anchor.dx.clamp(math.min(padding.left, size.width - childSize.width),
          math.max(padding.left, size.width - padding.right - childSize.width)),
      anchor.dy.clamp(
          math.min(padding.top, size.height - childSize.height),
          math.max(
              padding.top, size.height - padding.bottom - childSize.height)));

  @override
  bool shouldRelayout(covariant _MenuPosition oldDelegate) =>
      anchor != oldDelegate.anchor ||
      padding != oldDelegate.padding ||
      width != oldDelegate.width;
}
