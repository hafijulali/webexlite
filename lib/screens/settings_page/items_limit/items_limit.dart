import 'package:flutter/material.dart';

import '../../../core/constants/constants.dart';
import '../../../init.dart';
import '../settings_choice_tile.dart';

List<DropdownMenuEntry> _dropdownMenuEntries() {
  final List<dynamic> font = List.generate(90, (index) => index += 10);
  final List<DropdownMenuEntry> menuItems = List.empty(growable: true);
  for (final int element in font) {
    menuItems.add(
      DropdownMenuEntry(
        value: element,
        label: element.toString(),
      ),
    );
  }
  return menuItems;
}

Widget maxItemsLimit(BuildContext context) {
  return SettingsChoiceTile(
    icon: Icons.list_outlined,
    title: 'Items per page',
    control: DropdownMenu<dynamic>(
      hintText: maxItems.toString(),
      dropdownMenuEntries: _dropdownMenuEntries(),
      onSelected: (value) {
        logger?.debug("max items limit changed to $value",
            source: 'ItemsLimit');
        maxItems = value;
        settingsDatabase!.put(Constants().maxItemsSettingsKey, value);
      },
    ),
  );
}
