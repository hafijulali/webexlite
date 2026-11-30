import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/message_notifications.dart';

import 'support/notification_test_fakes.dart' as fixture;

class _IdentityApi extends fixture.NotificationApi {
  Future<Map<String, dynamic>> Function()? identityResponse;
  @override
  Future<Map<String, dynamic>> getMe() {
    identityRequests++;
    return identityResponse?.call() ?? Future.value({'id': fixture.meId});
  }
}

void main() {
  late _IdentityApi api;
  late MessageNotifications notifications;
  setUp(() {
    api = _IdentityApi();
    notifications =
        MessageNotifications(platform: fixture.FakeNotificationPlatform())
          ..bind(api);
  });
  tearDown(() {
    notifications.endSession();
    notifications.dispose();
  });

  test('identify returns verified canonical person ID for the bound API',
      () async {
    expect(await notifications.identify(api), fixture.meId);
    expect(api.identityRequests, 1);
  });

  test('identify never calls an unbound or nonmatching API', () async {
    final other = _IdentityApi();
    expect(await notifications.identify(other), isNull);
    expect(other.identityRequests, 0);
    notifications.endSession();
    expect(await notifications.identify(api), isNull);
    expect(api.identityRequests, 0);
  });

  test('identity lookup and incoming delivery share one verified REST future',
      () async {
    expect(await notifications.identify(api), fixture.meId);
    await notifications.handleEvent(fixture.event());
    expect(await notifications.identify(api), fixture.meId);
    expect(api.identityRequests, 1);
  });

  test('pending identity cannot publish after logout or account switch',
      () async {
    final pending = Completer<Map<String, dynamic>>();
    api.identityResponse = () => pending.future;
    final identity = notifications.identify(api);
    notifications.endSession();
    final other = _IdentityApi();
    notifications.bind(other);
    pending.complete({'id': fixture.meId});
    expect(await identity, isNull);
    expect(await notifications.identify(other), fixture.meId);
  });

  test('identity failure is retryable without publishing unverified values',
      () async {
    api.identityResponse = () => Future.error(StateError('request failed'));
    expect(await notifications.identify(api), isNull);
    api.identityResponse = null;
    expect(await notifications.identify(api), fixture.meId);
    expect(api.identityRequests, 2);
  });

  for (final invalid in [null, fixture.roomId, fixture.roomUuid, 'invalid']) {
    test('identify rejects unverified PEOPLE identity $invalid', () async {
      api.identityResponse = () async => {'id': invalid};
      expect(await notifications.identify(api), isNull);
    });
  }
}
