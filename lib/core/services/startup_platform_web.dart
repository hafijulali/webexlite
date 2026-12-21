import 'package:web/web.dart' as web;

import 'startup_platform_contract.dart';

StartupPlatformActions createStartupPlatformActions() =>
    BrowserStartupPlatformActions();

class BrowserStartupPlatformActions implements StartupPlatformActions {
  @override
  bool get supportsLocalReset => false;

  @override
  bool get canExit => true;

  @override
  String get reopenGuidance => 'Reload this browser tab to reopen WebexLite.';

  @override
  Future<void> exitOrRestart() async => web.window.location.reload();

  @override
  Future<void> resetLocalData() async {
    throw UnsupportedError('Local reset is only available on Android.');
  }
}
