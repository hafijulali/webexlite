import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:packer/network/apiclient.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/realtime/mercury_client.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/webex_service_session.dart';

Token token(String accessToken) => Token(
    accessToken: accessToken,
    refreshToken: '',
    expiresIn: DateTime.now().add(const Duration(hours: 1)));

class FakeWebexApis extends Fake implements WebexApis {
  @override
  Token? token;
  int connections = 0;
  int signOuts = 0;
  int listeners = 0;
  int cancellations = 0;
  late final events = StreamController<Map<String, dynamic>>.broadcast(
    onListen: () {
      listeners++;
    },
    onCancel: () {
      cancellations++;
    },
  );

  @override
  void setToken(Token value) {
    token = value;
  }

  @override
  Stream<Map<String, dynamic>> get mercuryMessages => events.stream;
  @override
  Future<void> connectMercury() async {
    connections++;
  }

  @override
  Future<void> signOut() async {
    signOuts++;
    token = null;
  }
}

class ControlledMercury extends Fake implements MercuryClient {
  int connects = 0;
  int disconnects = 0;
  bool failConnect = false;
  bool failDisconnect = false;
  bool failEventCancel = false;
  Completer<void>? disconnectGate;
  Completer<void>? connectGate;
  final events = StreamController<Map<String, dynamic>>.broadcast();
  @override
  Stream<Map<String, dynamic>> get messages =>
      failEventCancel ? CancelFailureStream(events.stream) : events.stream;
  @override
  Future<void> connect(String token) async {
    connects++;
    await connectGate?.future;
    if (failConnect) throw StateError('fixture connection failure');
  }

  @override
  Future<void> disconnect() async {
    disconnects++;
    await disconnectGate?.future;
    if (failDisconnect) throw StateError('fixture disconnect failure');
  }
}

class CancelFailureStream extends Stream<Map<String, dynamic>> {
  CancelFailureStream(this.source);
  final Stream<Map<String, dynamic>> source;
  @override
  StreamSubscription<Map<String, dynamic>> listen(
          void Function(Map<String, dynamic>)? onData,
          {Function? onError,
          void Function()? onDone,
          bool? cancelOnError}) =>
      CancelFailureSubscription(source.listen(onData,
          onError: onError, onDone: onDone, cancelOnError: cancelOnError));
}

class CancelFailureSubscription extends Fake
    implements StreamSubscription<Map<String, dynamic>> {
  CancelFailureSubscription(this.source);
  final StreamSubscription<Map<String, dynamic>> source;
  @override
  Future<void> cancel() async {
    await source.cancel();
    throw StateError('fixture event cancellation failure');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => Directory.systemTemp.path);
  test('prepare mounts locally and connect releases background work', () async {
    final api = FakeWebexApis();
    final session = WebexServiceSession(createApi: (token) {
      api.token = token;
      return api;
    });
    expect(await session.prepare(token('restored')), same(api));
    expect(session.current, same(api));
    expect(api.connections, 0);
    expect(api.listeners, 1);
    session.connect();
    expect(api.connections, 1);
    await session.update(null);
    expect(api.signOuts, 1);
    session.connect();
    expect(api.connections, 1);
    await api.events.close();
  });

  test('refresh reuses one API, connection and event subscription', () async {
    final created = <FakeWebexApis>[];
    var eventCount = 0;
    final session = WebexServiceSession(createApi: (token) {
      final api = FakeWebexApis()..token = token;
      created.add(api);
      return api;
    }, onEvent: (_) {
      eventCount++;
    });
    final initial = await session.update(token('first'));
    final refreshed = await session.update(token('refreshed'));
    expect(identical(initial, refreshed), isTrue);
    expect(created.length, 1);
    expect(created.single.token!.accessToken, 'refreshed');
    // These count connect requests; real transport idempotence is tested with
    // local WebSockets in webex_recovery_test.dart.
    expect(created.single.connections, 2);
    expect(created.single.listeners, 1);
    created.single.events.add({'data': {}});
    await Future<void>.delayed(Duration.zero);
    expect(eventCount, 1);
    await session.update(null);
    await created.single.events.close();
  });

  test('token removal cancels listener and signs out once before reuse',
      () async {
    final created = <FakeWebexApis>[];
    var eventCount = 0;
    final session = WebexServiceSession(createApi: (token) {
      final api = FakeWebexApis()..token = token;
      created.add(api);
      return api;
    }, onEvent: (_) {
      eventCount++;
    });
    await session.update(token('first'));
    expect(await session.update(null), isNull);
    expect(created.first.signOuts, 1);
    expect(created.first.cancellations, 1);
    created.first.events.add({'data': {}});
    await Future<void>.delayed(Duration.zero);
    expect(eventCount, 0);
    await session.update(null);
    expect(created.first.signOuts, 1);
    await session.update(token('next-login'));
    expect(created.length, 2);
    expect(created.last.connections, 1);
    await session.update(null);
    for (final api in created) {
      await api.events.close();
    }
  });

  test('concurrent token changes preserve one active session', () async {
    final created = <FakeWebexApis>[];
    final session = WebexServiceSession(createApi: (token) {
      final api = FakeWebexApis()..token = token;
      created.add(api);
      return api;
    });
    await Future.wait(
        [session.update(token('first')), session.update(token('second'))]);
    expect(created.length, 1);
    expect(created.single.token!.accessToken, 'second');
    await Future.wait([session.update(null), session.update(token('third'))]);
    expect(created.first.signOuts, 1);
    expect(created.length, 2);
    await session.update(null);
    for (final api in created) {
      await api.events.close();
    }
  });

  test('real API reuse sends refreshed bearer token over local REST transport',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final authorization = <String?>[];
    server.listen((request) async {
      expect(request.uri.path, '/messages');
      authorization.add(request.headers.value('authorization'));
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'items': []}));
      await request.response.close();
    });
    final mercury = ControlledMercury();
    var instances = 0;
    final session = WebexServiceSession(createApi: (token) {
      instances++;
      return WebexApis(
          token: token,
          customApiClient: DioApiClient(
              baseUrl: 'http://127.0.0.1:${server.port}',
              token: token.accessToken,
              tokenType: 'Bearer'),
          mercuryClientFactory: (_) => mercury);
    });
    try {
      final first = (await session.update(token('first')))!;
      await first.getMessages(roomId: 'fixture-room');
      final refreshed = (await session.update(token('refreshed')))!;
      await refreshed.getMessages(roomId: 'fixture-room');
      expect(identical(first, refreshed), isTrue);
      expect(instances, 1);
      expect(mercury.connects, 2);
      expect(authorization, ['Bearer first', 'Bearer refreshed']);
      await session.update(null);
      expect(mercury.disconnects, 1);
      expect(first.token, isNull);
      expect(first.apiClient.token, isNull);
      expect(first.apiClient.options.headers.containsKey('Authorization'),
          isFalse);
    } finally {
      await session.update(null);
      await mercury.events.close();
      await server.close(force: true);
    }
  });

  test('logout waits for real API disconnect before queued login can start',
      () async {
    final firstMercury = ControlledMercury()
      ..disconnectGate = Completer<void>();
    final secondMercury = ControlledMercury();
    var instances = 0;
    final session = WebexServiceSession(
        createApi: (token) => WebexApis(
            token: token,
            mercuryClientFactory: (_) =>
                instances++ == 0 ? firstMercury : secondMercury));
    final firstApi = (await session.update(token('first')))!;
    final logout = session.update(null);
    var loggedIn = false;
    final login = session.update(token('next')).then((api) {
      loggedIn = true;
      return api;
    });
    await Future<void>.delayed(Duration.zero);
    expect(firstMercury.disconnects, 1);
    expect(loggedIn, isFalse);
    expect(firstApi.token, isNotNull);
    expect(secondMercury.connects, 0);
    firstMercury.disconnectGate!.complete();
    await logout;
    await login;
    expect(firstApi.token, isNull);
    expect(secondMercury.connects, 1);
    await session.update(null);
    await firstMercury.events.close();
    await secondMercury.events.close();
  });

  test('real API REST remains usable when Mercury connect fails', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    var restRequests = 0;
    server.listen((request) async {
      restRequests++;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'items': []}));
      await request.response.close();
    });
    final mercury = ControlledMercury()..failConnect = true;
    final failures = <Object?>[];
    final session = WebexServiceSession(
        createApi: (token) => WebexApis(
            token: token,
            customApiClient: DioApiClient(
                baseUrl: 'http://127.0.0.1:${server.port}',
                token: token.accessToken,
                tokenType: 'Bearer'),
            mercuryClientFactory: (_) => mercury),
        onConnectionError: ([Object? error]) {
          failures.add(error);
        });
    final api = (await session.update(token('first')))!;
    await Future<void>.delayed(Duration.zero);
    expect(api.token!.accessToken, 'first');
    expect(identical(session.current, api), isTrue);
    expect(failures, [isA<StateError>()],
        reason: 'Connection failures must retain a diagnosable cause.');
    expect(mercury.connects, 1, reason: 'same-token failures must not loop');
    expect(await api.getMessages(roomId: 'fixture'), {'items': []});
    expect(restRequests, 1);
    await session.update(null);
    expect(mercury.disconnects, 1);
    await mercury.events.close();
    await server.close(force: true);
  });

  test('disconnect failure still revokes auth and does not poison queued login',
      () async {
    final broken = ControlledMercury()..failDisconnect = true;
    final next = ControlledMercury();
    var instances = 0;
    var eventCount = 0;
    final session = WebexServiceSession(
        createApi: (token) => WebexApis(
            token: token,
            customApiClient:
                DioApiClient(token: token.accessToken, tokenType: 'Bearer'),
            mercuryClientFactory: (_) => instances++ == 0 ? broken : next),
        onEvent: (_) {
          eventCount++;
        });
    final previous = (await session.update(token('first')))!;
    await expectLater(session.update(null), throwsStateError);
    expect(session.current, isNull);
    expect(previous.token, isNull);
    expect(previous.apiClient.token, isNull);
    expect(previous.apiClient.options.headers.containsKey('Authorization'),
        isFalse);
    broken.events.add({'data': {}});
    await Future<void>.delayed(Duration.zero);
    expect(eventCount, 0);
    final loggedIn = (await session.update(token('next')))!;
    expect(loggedIn.token!.accessToken, 'next');
    expect(next.connects, 1);
    await session.update(null);
    await broken.events.close();
    await next.events.close();
  });

  test('event cancellation failure still signs out real API', () async {
    final mercury = ControlledMercury()..failEventCancel = true;
    final session = WebexServiceSession(
        createApi: (value) =>
            WebexApis(token: value, mercuryClientFactory: (_) => mercury));
    final api = (await session.update(token('first')))!;
    await expectLater(session.update(null), throwsStateError);
    expect(mercury.disconnects, 1);
    expect(api.token, isNull);
    expect(session.current, isNull);
    await mercury.events.close();
  });

  test('logout during pending old-token failure prevents recovery retry',
      () async {
    final gate = Completer<void>();
    final mercury = ControlledMercury()..connectGate = gate;
    var failures = 0;
    final session = WebexServiceSession(
        createApi: (value) =>
            WebexApis(token: value, mercuryClientFactory: (_) => mercury),
        onConnectionError: (_) {
          failures++;
        });
    final api = (await session.update(token('old')))!;
    api.setToken(token('new'));
    await session.update(token('new'));
    await session.update(null);
    gate.completeError(StateError('fixture old authorization rejected'));
    await Future<void>.delayed(Duration.zero);
    expect(mercury.connects, 1);
    expect(mercury.disconnects, 1);
    expect(failures, 0);
    expect(api.token, isNull);
    await mercury.events.close();
  });
}
