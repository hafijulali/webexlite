import 'package:flutter/material.dart';

import '../../../core/constants/constants.dart';
import '../../../init.dart';
import '../settings_choice_tile.dart';

Widget landingPage(BuildContext context) {
  const tabs = ['Messages', 'Calls', 'Meetings', 'Teams'];
  final settings = settingsDatabase;
  final key = Constants().landingPageSettingsKey;
  final saved = settings?.get(key);
  final index = saved is int ? saved.clamp(0, tabs.length - 1) : 0;

  return SettingsChoiceTile(
    icon: Icons.screenshot_outlined,
    title: 'Start page',
    control: DropdownMenu<int>(
      initialSelection: index,
      dropdownMenuEntries: [
        for (var i = 0; i < tabs.length; i++)
          DropdownMenuEntry(value: i, label: tabs[i]),
      ],
      enabled: settings != null,
      onSelected: (value) {
        if (value != null) settings?.put(key, value);
      },
    ),
  );
}
