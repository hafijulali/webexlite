import 'dart:async';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:packer/widgets/scaffold_key.dart';
import 'package:webexlite/init.dart' as app;

/// Keep sanitized action failures visible after their old Navigator is disposed.
void showAccountActionFailure(String message) {
  unawaited(_showWhenReady(message));
}

Future<void> _showWhenReady(String message) async {
  while (true) {
    if (app.databaseRestoreInProgress.value) {
      final released = Completer<void>();
      void changed() {
        if (!app.databaseRestoreInProgress.value && !released.isCompleted) {
          app.databaseRestoreInProgress.removeListener(changed);
          released.complete();
        }
      }

      app.databaseRestoreInProgress.addListener(changed);
      await released.future;
    }
    await WidgetsBinding.instance.endOfFrame;
    if (app.databaseRestoreInProgress.value) {
      continue;
    }
    rootScaffoldMessengerKey.currentState
        ?.showSnackBar(SnackBar(content: Text(message)));
    return;
  }
}
