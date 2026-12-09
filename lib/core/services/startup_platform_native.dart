import 'dart:ui' show AppExitResponse, AppExitType;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'startup_platform_contract.dart';

StartupPlatformActions createStartupPlatformActions() =>
    NativeStartupPlatformActions(defaultTargetPlatform);

class NativeStartupPlatformActions implements StartupPlatformActions {
  NativeStartupPlatformActions(this.platform);

  final TargetPlatform platform;
  static const _channel = MethodChannel('webexlite/startup');

  @override
  bool get supportsLocalReset => platform == TargetPlatform.android;

  @override
  bool get canExit => const {
        TargetPlatform.android,
        TargetPlatform.macOS,
        TargetPlatform.linux,
        TargetPlatform.windows,
      }.contains(platform);

  @override
  String get reopenGuidance => switch (platform) {
        TargetPlatform.android =>
          'WebexLite will close. Reopen it from your app launcher.',
        TargetPlatform.iOS =>
          'Close WebexLite using the app switcher, then reopen it.',
        _ => 'Close WebexLite, then reopen it from your applications menu.',
      };

  @override
  Future<void> exitOrRestart() async {
    if (!canExit) {
      throw UnsupportedError(reopenGuidance);
    }
    if (platform == TargetPlatform.android) {
      final accepted = await _channel.invokeMethod<bool>('exit');
      if (accepted != true) {
        throw StateError('Android did not accept the exit request.');
      }
      return;
    }
    final response =
        await ServicesBinding.instance.exitApplication(AppExitType.required);
    if (response != AppExitResponse.exit) {
      throw StateError('The operating system did not accept the exit request.');
    }
  }

  @override
  Future<void> resetLocalData() async {
    if (!supportsLocalReset) {
      throw UnsupportedError('Local reset is only available on Android.');
    }
    final accepted = await _channel.invokeMethod<bool>('resetLocalData');
    if (accepted != true) {
      throw StateError('Android did not accept the data reset request.');
    }
  }
}
