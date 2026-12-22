import 'package:flutter/foundation.dart';
import 'package:packer/utils/package_utils.dart';

import 'legacy_database_policy.dart';
import '../../init.dart' as app;
import 'app_update_controller.dart';
import 'app_update_platform.dart';
import 'message_drafts.dart';

/// Device-wide update state is independent of every Webex account and token.
/// Debug sessions require a manual check and never auto-download executables.
final appUpdates = AppUpdateController(
  platform: createAppUpdatePlatform(),
  currentVersion: getAppVersion,
  automaticAllowed: kReleaseMode,
  readSetting: (key) {
    final box = app.settingsDatabase;
    return box?.isOpen == true ? box!.get(key) : null;
  },
  saveSetting: (key, value) async {
    final box = app.settingsDatabase;
    if (app.databaseRestoreInProgress.value || box == null || !box.isOpen) {
      throw StateError('Update preferences storage is unavailable');
    }
    await box.put(key, value);
    await box.flush();
    if (app.databaseRestoreInProgress.value ||
        !identical(box, app.settingsDatabase)) {
      throw StateError('Update preferences storage changed');
    }
  },
  beforeHandoff: prepareForAppUpdateHandoff,
);

Future<void> prepareForAppUpdateHandoff() async {
  if (app.databaseRestoreInProgress.value ||
      app.accountCoordinator?.busy == true) {
    throw StateError('Wait for local data recovery to finish');
  }
  final generation = app.currentAccountGeneration;
  final context = app.accountCoordinator?.currentContext;
  await messageDrafts.drain;
  final boxes = {
    if (app.settingsDatabase != null) app.settingsDatabase!,
    if (app.accountsDatabase != null) app.accountsDatabase!,
    if (context != null) ...context.storage.boxes.values,
    if (context == null && useLegacyDatabases)
      ...app.legacyDatabaseBoxes.values,
  };
  for (final box in boxes) {
    if (!box.isOpen) throw StateError('Local storage is not ready');
    await box.flush();
  }
  if (app.databaseRestoreInProgress.value ||
      generation != app.currentAccountGeneration ||
      app.accountCoordinator?.busy == true) {
    throw StateError('Account or local storage changed; try again');
  }
}
