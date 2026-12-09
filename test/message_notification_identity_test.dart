import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/message_notifications.dart';

import 'support/notification_test_fakes.dart' as fixture;

class _IdentityApi extends fixture.NotificationApi {
  Future<Map<String, dynamic>> Function()? identityResponse;
  Future<Map<String, dynamic>> Function(String)? roomResponse;
  @override
  Future<Map<String, dynamic>> getMe() {
    identityRequests++;
    return identityResponse?.call() ?? Future.value({'id': fixture.meId});
  }

  @override
  Future<Map<String, dynamic>> getRoom(String id) =>
      roomResponse?.call(id) ?? super.getRoom(id);
}

class _BurstApi extends fixture.NotificationApi {
  final releaseRooms = Completer<void>();
  final eightRoomsEntered = Completer<void>();
  final requestedRooms = <String>[];
  var activeRooms = 0;
  var maximumActiveRooms = 0;

  @override
  Future<Map<String, dynamic>> getRoom(String id) async {
    requestedRooms.add(id);
    activeRooms++;
    if (activeRooms > maximumActiveRooms) maximumActiveRooms = activeRooms;
    if (requestedRooms.length == 8) eightRoomsEntered.complete();
    try {
      await releaseRooms.future;
      return {'id': id, 'title': 'Verified synthetic room', 'type': 'group'};
    } finally {
      activeRooms--;
    }
  }
}

Map<String, dynamic> _burstEvent(int index) {
  final uuid = '99999999-9999-4999-8999-${index.toString().padLeft(12, '0')}';
  return {
    'data': {
      'eventType': 'conversation.activity',
      'activity': {
        'verb': 'post',
        'id': uuid,
        'target': {
          'id': uuid,
          'globalId': base64.encode(utf8.encode('ciscospark://us/ROOM/$uuid')),
        }
      }
    }
  };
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

  test('canonical saved identity delivers without a new online identity lookup',
      () async {
    final platform = fixture.FakeNotificationPlatform();
    final coordinator = MessageNotifications(platform: platform);
    addTearDown(() {
      coordinator.endSession();
      coordinator.dispose();
    });
    api.identityResponse =
        () => Future.error(StateError('identity unavailable'));
    coordinator.bind(api,
        accountUid: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
        notificationEpoch: 2,
        ownPersonId: fixture.meId);
    await coordinator.handleEvent(fixture.event());
    expect(platform.shown, hasLength(1));
    expect(await coordinator.identify(api), fixture.meId);
    expect(api.identityRequests, 0);
    expect(api.messageRequests, 1,
        reason:
            'Trusted identity never substitutes for message REST validation');
  });

  test('a failed room lookup cannot erase canonical saved identity', () async {
    final platform = fixture.FakeNotificationPlatform();
    final coordinator = MessageNotifications(platform: platform);
    addTearDown(() {
      coordinator.endSession();
      coordinator.dispose();
    });
    api.identityResponse =
        () => Future.error(StateError('identity unavailable'));
    api.roomResponse = (_) => Future.error(StateError('room unavailable'));
    coordinator.bind(api,
        accountUid: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
        notificationEpoch: 2,
        ownPersonId: fixture.meId);
    await coordinator.handleEvent(fixture.event());
    expect(platform.shown, isEmpty);
    api.roomResponse = null;
    await coordinator.handleEvent(fixture.event());
    expect(platform.shown, hasLength(1));
    expect(await coordinator.identify(api), fixture.meId);
    expect(api.identityRequests, 0);
  });

  for (final authority in [
    (uid: null, epoch: null, person: fixture.meId),
    (uid: 'not-an-internal-uid', epoch: 2, person: fixture.meId),
    (
      uid: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
      epoch: -1,
      person: fixture.meId
    ),
    (
      uid: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
      epoch: null,
      person: fixture.meId
    ),
    (
      uid: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
      epoch: 2,
      person: fixture.roomId
    ),
    (
      uid: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
      epoch: 2,
      person: fixture.roomUuid
    ),
  ]) {
    test(
        'saved identity without full valid authority still verifies online $authority',
        () async {
      final platform = fixture.FakeNotificationPlatform();
      final coordinator = MessageNotifications(platform: platform);
      addTearDown(() {
        coordinator.endSession();
        coordinator.dispose();
      });
      api.identityResponse =
          () => Future.error(StateError('identity unavailable'));
      coordinator.bind(api,
          accountUid: authority.uid,
          notificationEpoch: authority.epoch,
          ownPersonId: authority.person);
      await coordinator.handleEvent(fixture.event());
      expect(platform.shown, isEmpty);
      expect(api.identityRequests, 1);
      expect(api.messageRequests, 0);
    });
  }

  test(
      'ninth unique incoming event waits for a verification slot and coalesces',
      () async {
    final burst = _BurstApi();
    final platform = fixture.FakeNotificationPlatform();
    final coordinator = MessageNotifications(platform: platform)..bind(burst);
    addTearDown(() {
      if (!burst.releaseRooms.isCompleted) burst.releaseRooms.complete();
      coordinator.endSession();
      coordinator.dispose();
    });
    final deliveries = [
      for (var index = 1; index <= 8; index++)
        coordinator.handleEvent(_burstEvent(index)),
    ];
    await burst.eightRoomsEntered.future.timeout(const Duration(seconds: 2));
    deliveries.add(coordinator.handleEvent(_burstEvent(9)));
    deliveries.add(coordinator.handleEvent(_burstEvent(9)));
    await Future<void>.delayed(Duration.zero);
    expect(burst.requestedRooms, hasLength(8));
    burst.releaseRooms.complete();
    await Future.wait(deliveries).timeout(const Duration(seconds: 2));
    expect(burst.maximumActiveRooms, 8);
    expect(burst.requestedRooms, hasLength(9));
    expect(platform.shown, hasLength(9));
  });

  test(
      'verification backlog is bounded and overflow starts REST reconciliation',
      () async {
    final burst = _BurstApi();
    final platform = fixture.FakeNotificationPlatform();
    final diagnostics = <String>[];
    final coordinator =
        MessageNotifications(platform: platform, onDiagnostic: diagnostics.add)
          ..bind(burst);
    addTearDown(() {
      if (!burst.releaseRooms.isCompleted) burst.releaseRooms.complete();
      coordinator.endSession();
      coordinator.dispose();
    });
    final deliveries = [
      for (var index = 1; index <= 8; index++)
        coordinator.handleEvent(_burstEvent(index)),
    ];
    await burst.eightRoomsEntered.future.timeout(const Duration(seconds: 2));
    for (var index = 9; index <= 136; index++) {
      deliveries.add(coordinator.handleEvent(_burstEvent(index)));
    }
    await coordinator.handleEvent(_burstEvent(137));
    await Future<void>.delayed(Duration.zero);
    expect(burst.roomLists, 1);
    expect(
        diagnostics,
        contains(
            'Incoming message verification queue full; reconciling recent rooms'));
    expect(burst.requestedRooms, hasLength(8));
    burst.releaseRooms.complete();
    await Future.wait(deliveries).timeout(const Duration(seconds: 3));
    expect(burst.maximumActiveRooms, 8);
    expect(burst.requestedRooms, hasLength(136));
    expect(platform.shown, hasLength(136));
  });

  for (final switchAccount in [false, true]) {
    test(
        'queued verification is discarded on ${switchAccount ? 'switch' : 'logout'}',
        () async {
      final burst = _BurstApi();
      final platform = fixture.FakeNotificationPlatform();
      final coordinator = MessageNotifications(platform: platform)..bind(burst);
      addTearDown(() {
        if (!burst.releaseRooms.isCompleted) burst.releaseRooms.complete();
        coordinator.endSession();
        coordinator.dispose();
      });
      final deliveries = [
        for (var index = 1; index <= 8; index++)
          coordinator.handleEvent(_burstEvent(index)),
      ];
      await burst.eightRoomsEntered.future.timeout(const Duration(seconds: 2));
      final queued = coordinator.handleEvent(_burstEvent(9));
      if (switchAccount) {
        coordinator.bind(fixture.NotificationApi());
      } else {
        coordinator.endSession();
      }
      // A discarded caller must finish even while old REST requests remain held.
      await queued.timeout(const Duration(seconds: 2));
      burst.releaseRooms.complete();
      await Future.wait(deliveries).timeout(const Duration(seconds: 2));
      expect(burst.requestedRooms, hasLength(8));
      expect(platform.shown, isEmpty);
      if (switchAccount) {
        await coordinator.handleEvent(fixture.event());
        expect(platform.shown, hasLength(1));
      }
    });
  }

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
