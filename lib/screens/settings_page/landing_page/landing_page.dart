import '../../../core/theme/material_compat.dart';

import '../../../core/constants/constants.dart';
import '../../../init.dart';
import '../settings_choice_tile.dart';

Widget landingPage(BuildContext context) {
  const tabs = ['Messages', 'Calls', 'Meetings', 'Teams'];
  final settings = settingsDatabase;
  final key = Constants().landingPageSettingsKey;
  final saved = settings?.get(key);
  var selection = saved is int ? saved.clamp(0, tabs.length - 1) : 0;

  return SettingsChoiceTile(
    icon: Icons.screenshot_outlined,
    title: 'Start page',
    control: StatefulBuilder(
        builder: (context, setState) => SettingsDropdown<int>(
              value: selection,
              items: [
                for (var i = 0; i < tabs.length; i++)
                  DropdownMenuItem(value: i, child: Text(tabs[i])),
              ],
              onChanged: settings == null
                  ? null
                  : (value) {
                      if (value == null) return;
                      setState(() => selection = value);
                      settings.put(key, value);
                    },
            )),
  );
}
