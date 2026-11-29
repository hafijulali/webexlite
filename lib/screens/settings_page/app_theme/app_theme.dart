import 'package:flutter/material.dart';
import 'package:packer/packer.dart';

import '../../../core/constants/constants.dart';
import '../../../init.dart';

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

Widget _buildThemeTile(_ThemeOption option) {
  return Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        width: 14,
        height: 14,
        decoration: BoxDecoration(
          color: option.color,
          shape: BoxShape.circle,
          border: Border.all(color: Colors.grey.shade400),
        ),
      ),
      const SizedBox(width: 6),
      Flexible(
        child: Text(
          option.name,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    ],
  );
}

ListTile appTheme(BuildContext context) {
  final themeOptions = _getThemeOptions();

  return ListTile(
    leading: const Icon(Icons.font_download_outlined),
    title: const Text('App Theme'),
    subtitle: const Text('Follow your device or choose a color theme'),
    trailing: SizedBox(
      width: 160,
      child: ValueListenableBuilder<String>(
        valueListenable: appThemeNotifier,
        builder: (context, currentTheme, _) {
          return DropdownButton<dynamic>(
            value: themeOptions.any((option) => option.name == currentTheme)
                ? currentTheme
                : Constants().systemTheme,
            underline: const SizedBox(),
            isExpanded: true,
            items: themeOptions.map((option) {
              return DropdownMenuItem<dynamic>(
                value: option.name,
                child: _buildThemeTile(option),
              );
            }).toList(),
            onChanged: (value) {
              logger?.debug("app theme changed to $value", source: 'AppTheme');
              appThemeNotifier.value = value;
              settingsDatabase?.put(Constants().appThemeSettingsKey, value);
            },
          );
        },
      ),
    ),
  );
}
