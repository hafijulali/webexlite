import 'dart:io';
import 'dart:ui' show AppExitResponse, AppExitType;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/startup_platform_native.dart';
import 'package:webexlite/core/services/account_platform_native.dart';

class _ExitTestBinding extends AutomatedTestWidgetsFlutterBinding {
  final exits = <(AppExitType, int)>[];

  @override
  Future<AppExitResponse> exitApplication(AppExitType exitType,
      [int exitCode = 0]) async {
    exits.add((exitType, exitCode));
    return AppExitResponse.exit;
  }
}

void main() {
  final binding = _ExitTestBinding();
  const channel = MethodChannel('webexlite/startup');
  final nativeCalls = <MethodCall>[];
  final systemCalls = <MethodCall>[];
  var resetAccepted = true;
  var exitAccepted = true;
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    nativeCalls.clear();
    systemCalls.clear();
    binding.exits.clear();
    resetAccepted = true;
    exitAccepted = true;
    messenger.setMockMethodCallHandler(channel, (call) async {
      nativeCalls.add(call);
      return call.method == 'resetLocalData' ? resetAccepted : exitAccepted;
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      systemCalls.add(call);
      return {'response': 'exit'};
    });
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });

  test('Android exposes explicit reset and honest manual-reopen guidance', () {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final actions = createStartupPlatformActions();
    expect(actions.supportsLocalReset, isTrue);
    expect(actions.canExit, isTrue);
    expect(actions.reopenGuidance.toLowerCase(), contains('reopen'));
    expect(nativeCalls, isEmpty,
        reason: 'Capabilities must not perform actions');
  });

  test('Android exit requests only the app-owned exit channel', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await createStartupPlatformActions().exitOrRestart();
    expect(nativeCalls.map((call) => call.method), ['exit']);
    expect(nativeCalls.single.arguments, isNull);
    expect(systemCalls, isEmpty);
  });

  test('Android reset is explicit and must be accepted by the OS bridge',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    final actions = createStartupPlatformActions();
    await actions.resetLocalData();
    expect(nativeCalls.map((call) => call.method), ['resetLocalData']);
    expect(nativeCalls.single.arguments, isNull);
    resetAccepted = false;
    await expectLater(actions.resetLocalData(), throwsStateError);
    expect(systemCalls, isEmpty);
  });

  test('a rejected Android exit is not reported as accepted', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    exitAccepted = false;
    await expectLater(
        createStartupPlatformActions().exitOrRestart(), throwsStateError);
  });

  test('native bridge errors remain visible to the recovery controller',
      () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    messenger.setMockMethodCallHandler(channel, (_) async {
      throw PlatformException(code: 'reset_rejected', message: 'Not accepted');
    });
    await expectLater(createStartupPlatformActions().resetLocalData(),
        throwsA(isA<PlatformException>()));
  });

  for (final platform in TargetPlatform.values
      .where((platform) => platform != TargetPlatform.android)) {
    test('$platform resets local storage before any supported exit', () async {
      var reset = false;
      final actions =
          NativeStartupPlatformActions(platform, resetStorage: () async {
        expect(binding.exits, isEmpty);
        reset = true;
      });
      expect(actions.supportsLocalReset, isTrue);
      await actions.resetLocalData();
      expect(reset, isTrue);
      expect(binding.exits,
          actions.canExit ? [(AppExitType.required, 0)] : isEmpty);
      expect(nativeCalls, isEmpty);
    });
  }

  test('macOS reset removes legacy and migrated data only', () async {
    final root = await Directory.systemTemp.createTemp('webexlite-reset-');
    addTearDown(() => root.delete(recursive: true));
    final database = File('${root.path}/settings.hive');
    final lock = File('${root.path}/.webexlite-storage-writer.lock');
    final unrelated = File('${root.path}/unrelated.hive');
    final migrated = Directory('${root.path}/WebexLite');
    await database.writeAsString('legacy');
    await lock.create();
    await unrelated.create();
    await migrated.create();
    await File('${migrated.path}/settings.hive').writeAsString('migrated');
    await deleteNativeDatabaseFiles(root, macRelease: true);
    expect(await database.exists(), isFalse);
    expect(await migrated.exists(), isFalse);
    expect(await lock.exists(), isTrue);
    expect(await unrelated.exists(), isTrue);
    await deleteNativeDatabaseFiles(root, macRelease: true);
  });
}
