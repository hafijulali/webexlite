import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/legacy_database_policy.dart';
import 'package:webexlite/core/services/notification_platform.dart';
import 'package:webexlite/core/services/webex_service_session.dart';
import 'package:webexlite/init.dart' as app;

class _ImmediatelyFailingApi extends Fake implements WebexApis {
  @override
  Token? token;
  int connections = 0;
  int roomLists = 0;

  @override
  Stream<Map<String, dynamic>> get mercuryMessages => const Stream.empty();

  @override
  void setToken(Token value) => token = value;

  @override
  Future<void> connectMercury() {
    connections++;
    return Future<void>.error(StateError('fixture Mercury connection failure'));
  }

  @override
  Future<Map<String, dynamic>> getRooms({
    int max = 10,
    String sortBy = 'lastactivity',
    String? search,
    String? teamId,
    String? type,
  }) async {
    roomLists++;
    return {'items': <dynamic>[]};
  }

  @override
  Future<Map<String, dynamic>> getMe() async => {
        'id': base64.encode(utf8.encode(
            'ciscospark://us/PEOPLE/33333333-3333-4333-8333-333333333333')),
      };

  @override
  Future<void> signOut() async {
    token = null;
  }
}

void main() {
  setUp(() => useLegacyDatabases = true);
  tearDown(() => useLegacyDatabases = false);
  TestWidgetsFlutterBinding.ensureInitialized();

  test('immediate Mercury failure still starts fallback after token binding',
      () async {
    // Resolve the lazy global coordinator to the app's macOS adapter, then mock
    // only its native boundary. No credentials, storage, or network are used.
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    const channel = MethodChannel('webexlite/macos_notifications');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'initialize') return true;
      if (call.method == 'permission') return 'granted';
      return null;
    });

    final api = _ImmediatelyFailingApi();
    var failures = 0;
    bool? boundAtFailure;
    late final WebexServiceSession services;
    services = WebexServiceSession(
      createApi: (token) => api..token = token,
      onConnectionError: (_) {
        failures++;
        boundAtFailure = app.messageNotifications.isBoundTo(api);
        // Match init.dart's production failure callback, using the injected
        // service session rather than the private application singleton.
        final current = services.current;
        if (current != null) {
          app.messageNotifications.startRestFallback(current);
        }
      },
    );

    try {
      await app.messageNotifications.initialize();
      expect(await app.messageNotifications.platform.getPermission(),
          NotificationPermission.granted);
      final activated = await app.applyStoredToken(
        Token(
          accessToken: 'fixture-access-token',
          refreshToken: '',
          expiresIn: DateTime.now().add(const Duration(hours: 1)),
        ).toJson(),
        services: services,
      );
      // Drain ordinary microtasks, not a testWidgets FakeAsync queue. This
      // isolates startup ordering from the separate cross-zone fixture issue.
      await Future<void>.delayed(Duration.zero);

      expect(identical(activated, api), isTrue);
      expect(api.connections, 1);
      expect(failures, 1);
      expect(app.messageNotifications.isBoundTo(api), isTrue);
      expect(api.roomLists, 1,
          reason:
              'Immediate failure observed coordinator bound=$boundAtFailure; '
              'the failure must not be lost before applyStoredToken binds it.');
    } finally {
      // The public logout path cancels any fallback timer and clears only the
      // synthetic in-memory token installed by this isolated test.
      await app.applyStoredToken(null, services: services);
      messenger.setMockMethodCallHandler(channel, null);
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
