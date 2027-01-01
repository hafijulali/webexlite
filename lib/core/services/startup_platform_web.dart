import 'package:web/web.dart' as web;

import 'account_platform_web.dart';
import 'startup_platform_contract.dart';

StartupPlatformActions createStartupPlatformActions() =>
    BrowserStartupPlatformActions();

class BrowserStartupPlatformActions implements StartupPlatformActions {
  @override
  bool get supportsLocalReset => true;

  @override
  bool get canExit => true;

  @override
  String get reopenGuidance => 'Reload this browser tab to reopen WebexLite.';

  @override
  Future<void> exitOrRestart() async => web.window.location.reload();

  @override
  Future<void> resetLocalData() async {
    await resetBrowserStorage();
    await exitOrRestart();
  }
}
