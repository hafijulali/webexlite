import '../../core/theme/material_compat.dart';

import '../../core/constants/constants.dart';
import '../../init.dart';
import 'settings_choice_tile.dart';

class ThreadExpansionSettings extends StatefulWidget {
  const ThreadExpansionSettings({super.key});

  @override
  State<ThreadExpansionSettings> createState() =>
      _ThreadExpansionSettingsState();
}

class _ThreadExpansionSettingsState extends State<ThreadExpansionSettings> {
  bool _saving = false;

  @override
  Widget build(BuildContext context) {
    final box = accountPreferencesDatabase ?? settingsDatabase;
    final key = Constants().expandMessageThreadsSettingsKey;
    Widget tile() => SettingsSwitchTile(
          title: 'Expand message threads',
          description: 'Automatically show replies in conversations.',
          icon: Icons.forum_outlined,
          value: box != null && box.isOpen && box.get(key) == true,
          onChanged: _saving ||
                  box == null ||
                  !box.isOpen ||
                  databaseRestoreInProgress.value
              ? null
              : (enabled) async {
                  final generation = currentAccountGeneration;
                  setState(() => _saving = true);
                  try {
                    if (generation != currentAccountGeneration ||
                        !identical(box,
                            accountPreferencesDatabase ?? settingsDatabase) ||
                        databaseRestoreInProgress.value) {
                      return;
                    }
                    await box.put(key, enabled);
                    await box.flush();
                  } catch (_) {
                    if (mounted &&
                        generation == currentAccountGeneration &&
                        identical(box,
                            accountPreferencesDatabase ?? settingsDatabase)) {
                      ScaffoldMessenger.of(this.context).showSnackBar(
                          const SnackBar(
                              content: Text(
                                  'Could not save thread expansion setting. Try again.')));
                    }
                  } finally {
                    if (mounted) setState(() => _saving = false);
                  }
                },
        );
    if (box == null || !box.isOpen) return tile();
    return StreamBuilder(
        stream: box.watch(key: key), builder: (context, snapshot) => tile());
  }
}
