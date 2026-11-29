import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/message_notifications.dart';
import 'package:webexlite/core/services/notification_platform.dart';

class _Api implements WebexApis {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _Platform implements NotificationPlatform {
  bool failInitialize = false;
  bool failPermission = false;
  bool throwDelivery = false;
  @override
  bool get isForeground => true;
  @override
  Future<void> clear() async {}
  @override
  Future<void> initialize() async {
    if (failInitialize) throw StateError('SECRET initialize detail');
  }

  @override
  Future<NotificationPermission> getPermission() async {
    if (failPermission) throw StateError('SECRET permission detail');
    return NotificationPermission.granted;
  }

  @override
  Future<NotificationPermission> requestPermission() => getPermission();
  @override
  Future<NotificationDelivery> show(NotificationContent content) async {
    if (throwDelivery) throw StateError('SECRET body/token detail');
    return NotificationDelivery.failed;
  }
}

void main() {
  late _Platform platform;
  late MessageNotifications notifications;
  late List<String> diagnostics;

  setUp(() {
    platform = _Platform();
    diagnostics = [];
    notifications =
        MessageNotifications(platform: platform, onDiagnostic: diagnostics.add)
          ..bind(_Api());
  });
  tearDown(() {
    notifications.endSession();
    notifications.dispose();
  });

  test('initialization failure has a sanitized diagnostic', () async {
    platform.failInitialize = true;
    await notifications.initialize();
    expect(diagnostics, ['Notification initialization failed']);
  });

  test('native rejection has a sanitized diagnostic', () async {
    expect(await notifications.sendTest(), NotificationDelivery.failed);
    expect(diagnostics, ['Notification submission failed']);
  });

  test('native exceptions never leak message or token details', () async {
    platform.throwDelivery = true;
    expect(await notifications.sendTest(), NotificationDelivery.failed);
    expect(diagnostics, ['Notification submission failed']);
  });

  test('permission request failures are recorded without exception text',
      () async {
    platform.failPermission = true;
    expect(await notifications.enable(), NotificationPermission.unsupported);
    expect(diagnostics, ['Notification permission request failed']);
  });

  test('test notification permission check failures are recorded', () async {
    platform.failPermission = true;
    expect(await notifications.sendTest(), NotificationDelivery.failed);
    expect(diagnostics, ['Notification permission check failed']);
  });

  test('a diagnostic sink failure cannot break notification error containment',
      () async {
    final noisySink = MessageNotifications(
        platform: platform,
        onDiagnostic: (_) => throw StateError('logger unavailable'))
      ..bind(_Api());
    expect(await noisySink.sendTest(), NotificationDelivery.failed);
    noisySink.endSession();
    noisySink.dispose();
  });
}
