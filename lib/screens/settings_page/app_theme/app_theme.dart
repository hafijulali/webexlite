import '../../../core/theme/material_compat.dart';
import 'package:packer/packer.dart';

import '../../../core/constants/constants.dart';
import '../../../init.dart';
import '../settings_choice_tile.dart';

class _ThemeOption {
  final String name;
  final Color color;
  final IconData? icon;

  _ThemeOption(this.name, this.color, {this.icon});
}

List<_ThemeOption> _getThemeOptions() {
  return [
    _ThemeOption(Constants().systemTheme, Colors.grey,
        icon: Icons.brightness_auto),
    _ThemeOption(Constants().lightTheme, Colors.amber, icon: Icons.light_mode),
    _ThemeOption(Constants().darkTheme, Colors.indigo, icon: Icons.dark_mode),
    ...PackerThemes.presetData
        .map((preset) => _ThemeOption(
              preset.name,
              preset.color,
            ))
        .where((option) =>
            option.name != Constants().lightTheme &&
            option.name != Constants().darkTheme),
  ];
}

Widget _buildThemeTile(BuildContext context, _ThemeOption option) {
  final largeText = MediaQuery.textScalerOf(context).scale(16) > 20;
  return Text.rich(
    TextSpan(children: [
      WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: Padding(
          padding: const EdgeInsetsDirectional.only(end: 6),
          child: Container(
            width: 14,
            height: 14,
            decoration: BoxDecoration(
              color: option.color,
              shape: BoxShape.circle,
              border: Border.all(color: Colors.grey.shade400),
            ),
          ),
        ),
      ),
      TextSpan(text: option.name),
    ]),
    textAlign: TextAlign.end,
    maxLines: largeText ? null : 2,
    overflow: largeText ? null : TextOverflow.ellipsis,
  );
}

Widget appTheme(BuildContext context) {
  final themeOptions = _getThemeOptions();

  return SettingsChoiceTile(
    icon: Icons.palette_outlined,
    title: 'App theme',
    description: 'Follow your device or choose a color theme',
    control: ValueListenableBuilder<String>(
      valueListenable: appThemeNotifier,
      builder: (context, currentTheme, _) {
        return SettingsDropdown<String>(
          value: themeOptions.any((option) => option.name == currentTheme)
              ? currentTheme
              : Constants().systemTheme,
          items: themeOptions.map((option) {
            return DropdownMenuItem<String>(
              value: option.name,
              child: _buildThemeTile(context, option),
            );
          }).toList(),
          onChanged: (value) {
            if (value == null) return;
            logger?.debug("app theme changed to $value", source: 'AppTheme');
            appThemeNotifier.value = value;
            settingsDatabase?.put(Constants().appThemeSettingsKey, value);
          },
        );
      },
    ),
  );
}
