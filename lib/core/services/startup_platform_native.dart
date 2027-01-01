import 'dart:ui' show AppExitResponse, AppExitType;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'account_platform_native.dart';
import 'startup_platform_contract.dart';

StartupPlatformActions createStartupPlatformActions() =>
    NativeStartupPlatformActions(defaultTargetPlatform);

class NativeStartupPlatformActions implements StartupPlatformActions {
  NativeStartupPlatformActions(
    this.platform, {
    this.resetStorage = resetNativeStorage,
  });

  final TargetPlatform platform;
  final Future<void> Function() resetStorage;
  static const _channel = MethodChannel('webexlite/startup');

  @override
  bool get supportsLocalReset => true;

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
    if (platform != TargetPlatform.android) {
      await resetStorage();
      if (canExit) await exitOrRestart();
      return;
    }
    final accepted = await _channel.invokeMethod<bool>('resetLocalData');
    if (accepted != true) {
      throw StateError('Android did not accept the data reset request.');
    }
  }
}
