import '../../../core/theme/material_compat.dart';

import '../../../core/constants/constants.dart';
import '../../../init.dart';
import '../settings_choice_tile.dart';

final _itemsPerPageOptions = List.generate(90, (index) => index + 10);

Widget maxItemsLimit(BuildContext context) => SettingsChoiceTile(
      icon: Icons.list_outlined,
      title: 'Items per page',
      control: StatefulBuilder(
        builder: (context, setState) => SettingsDropdown<int>(
          value: _itemsPerPageOptions.contains(maxItems) ? maxItems : null,
          hint: maxItems.toString(),
          items: [
            for (final value in _itemsPerPageOptions)
              DropdownMenuItem(value: value, child: Text(value.toString())),
          ],
          onChanged: (value) {
            if (value == null) return;
            logger?.debug("max items limit changed to $value",
                source: 'ItemsLimit');
            setState(() => maxItems = value);
            settingsDatabase!.put(Constants().maxItemsSettingsKey, value);
          },
        ),
      ),
    );
