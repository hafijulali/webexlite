import '../../core/theme/material_compat.dart';

bool _stackSettingsControl(BuildContext context, BoxConstraints constraints) =>
    constraints.maxWidth < 330 ||
    MediaQuery.textScalerOf(context).scale(16) > 20;

class SettingsChoiceTile extends StatelessWidget {
  const SettingsChoiceTile({
    super.key,
    required this.icon,
    required this.title,
    required this.control,
    this.description,
  });

  final IconData icon;
  final String title;
  final String? description;
  final Widget control;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, constraints) {
          final stacked = _stackSettingsControl(context, constraints);
          final details = description == null ? null : Text(description!);
          final selector = ConstrainedBox(
            constraints: BoxConstraints(
              minWidth: kMinInteractiveDimension,
              maxWidth:
                  stacked ? 240 : (constraints.maxWidth < 420 ? 164 : 176),
            ),
            child: IntrinsicWidth(child: control),
          );
          return ListTile(
            titleAlignment: ListTileTitleAlignment.center,
            leading: Icon(icon),
            title: Text(title),
            subtitle: stacked
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (details != null) details,
                      Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: selector,
                      ),
                    ],
                  )
                : details,
            trailing: stacked ? null : selector,
          );
        },
      );
}

class SettingsDropdown<T> extends StatelessWidget {
  const SettingsDropdown({
    super.key,
    required this.value,
    required this.items,
    required this.onChanged,
    this.hint,
  });

  final T? value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?>? onChanged;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    final largeText = MediaQuery.textScalerOf(context).scale(16) > 20;
    final placeholder = hint == null || value != null
        ? null
        : Align(
            alignment: AlignmentDirectional.centerEnd,
            child: Text(
              hint!,
              textAlign: TextAlign.end,
              maxLines: largeText ? null : 2,
              overflow: largeText ? null : TextOverflow.ellipsis,
            ),
          );
    return DropdownButtonHideUnderline(
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: kMinInteractiveDimension),
        child: DropdownButton<T>(
          isExpanded: true,
          alignment: AlignmentDirectional.centerEnd,
          itemHeight: null,
          value: value,
          hint: placeholder,
          items: items,
          selectedItemBuilder: (context) => [
            for (final item in items)
              if (item.value == value)
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: Padding(
                    padding: const EdgeInsetsDirectional.only(end: 4),
                    child: item.child,
                  ),
                )
              else
                const SizedBox.shrink(),
          ],
          onChanged: onChanged,
        ),
      ),
    );
  }
}

class SettingsSwitchTile extends StatelessWidget {
  const SettingsSwitchTile({
    super.key,
    required this.icon,
    required this.title,
    required this.description,
    required this.value,
    required this.onChanged,
  });

  final IconData icon;
  final String title;
  final String description;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, constraints) {
          if (!_stackSettingsControl(context, constraints)) {
            return SwitchListTile(
              secondary: Icon(icon),
              title: Text(title),
              subtitle: Text(description),
              value: value,
              onChanged: onChanged,
            );
          }
          return MergeSemantics(
            child: ListTile(
              leading: Icon(icon),
              title: Text(title),
              enabled: onChanged != null,
              onTap: onChanged == null ? null : () => onChanged!(!value),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(description),
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: Switch(value: value, onChanged: onChanged),
                  ),
                ],
              ),
            ),
          );
        },
      );
}
