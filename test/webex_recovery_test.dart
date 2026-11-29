import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/realtime/mercury_client.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/webex_service_session.dart';

Token token(String value) => Token(
    accessToken: value,
    refreshToken: '',
    expiresIn: DateTime.now().add(const Duration(hours: 1)));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => Directory.systemTemp.path);

  test(
      'real Mercury recovers auth rejection on new token without duplicating healthy sockets',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final sockets = <WebSocket>[];
    final socketTokens = <String>[];
    final failed = Completer<void>();
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      if (request.uri.path == '/socket') {
        final socket = await WebSocketTransformer.upgrade(request);
        sockets.add(socket);
        socket.listen((raw) {
          final frame = jsonDecode(raw as String) as Map;
          if (frame['type'] == 'authorization') {
            final value = (frame['data'] as Map)['token'] as String;
            socketTokens.add(value);
            if (value == 'Bearer rejected') {
              socket.close(4401);
            } else {
              socket.add(jsonEncode({
                'id': 'ready',
                'data': {'eventType': 'mercury.buffer_state'}
              }));
            }
          } else if (frame['type'] == 'ping' &&
              socket.readyState == WebSocket.open) {
            try {
              socket.add(jsonEncode({'id': frame['id'], 'type': 'pong'}));
            } on StateError {/* close race */}
          }
        });
        return;
      }
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode(request.uri.path == '/catalog'
          ? {
              'serviceLinks': {'wdm': '$base/wdm'},
            }
          : {
              'url': '$base/wdm/devices/fixture',
              'webSocketUrl': 'ws://127.0.0.1:${server.port}/socket'
            }));
      await request.response.close();
    });
    final session = WebexServiceSession(
        createApi: (value) => WebexApis(
            token: value,
            mercuryClientFactory: (api) => MercuryClientImpl(api,
                catalogUri: Uri.parse('$base/catalog'),
                allowInsecureLocalhost: true,
                connectTimeout: const Duration(seconds: 1),
                maxRetries: 0)),
        onConnectionError: (_) {
          if (!failed.isCompleted) failed.complete();
        });
    try {
      final initial = await session.update(token('rejected'));
      await failed.future.timeout(const Duration(seconds: 2));
      // REST's refresh interceptor/callback updates the API before Hive emits.
      initial!.setToken(token('accepted'));
      final recovered = await session.update(token('accepted'));
      await Future.doWhile(() async {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        return socketTokens.length < 2;
      }).timeout(const Duration(seconds: 1));
      await recovered!.connectMercury().timeout(const Duration(seconds: 2));
      expect(identical(initial, recovered), isTrue);
      expect(socketTokens, ['Bearer rejected', 'Bearer accepted']);
      expect(sockets.length, 2);
      await session.update(token('refreshed-while-healthy'));
      await recovered.connectMercury();
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(sockets.length, 2);
      expect(socketTokens, ['Bearer rejected', 'Bearer accepted']);
    } finally {
      await session.update(null);
      for (final socket in sockets) {
        await socket.close();
      }
      await server.close(force: true);
    }
  });
  test(
      'token refresh during pending rejected catalog restarts with new credentials',
      () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final firstRequest = Completer<void>();
    final releaseOld = Completer<void>();
    final authorized = Completer<void>();
    final sockets = <WebSocket>[];
    final httpTokens = <String?>[];
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      if (request.uri.path == '/socket') {
        final socket = await WebSocketTransformer.upgrade(request);
        sockets.add(socket);
        socket.listen((raw) {
          final frame = jsonDecode(raw as String) as Map;
          if (frame['type'] == 'authorization') {
            expect(frame['data'], {'token': 'Bearer accepted'});
            socket.add(jsonEncode({
              'id': 'ready',
              'data': {'eventType': 'mercury.buffer_state'}
            }));
            if (!authorized.isCompleted) authorized.complete();
          } else if (frame['type'] == 'ping') {
            try {
              socket.add(jsonEncode({'id': frame['id'], 'type': 'pong'}));
            } on StateError {/* close race */}
          }
        });
        return;
      }
      httpTokens.add(request.headers.value('authorization'));
      request.response.headers.contentType = ContentType.json;
      if (!firstRequest.isCompleted) {
        firstRequest.complete();
        await releaseOld.future;
        request.response.statusCode = 401;
        request.response.write('{}');
      } else {
        request.response.write(jsonEncode(request.uri.path == '/catalog'
            ? {
                'serviceLinks': {'wdm': '$base/wdm'},
              }
            : {
                'url': '$base/wdm/devices/fixture',
                'webSocketUrl': 'ws://127.0.0.1:${server.port}/socket'
              }));
      }
      await request.response.close();
    });
    var failures = 0;
    final session = WebexServiceSession(
        createApi: (value) => WebexApis(
            token: value,
            mercuryClientFactory: (api) => MercuryClientImpl(api,
                catalogUri: Uri.parse('$base/catalog'),
                allowInsecureLocalhost: true,
                connectTimeout: const Duration(seconds: 2),
                maxRetries: 0)),
        onConnectionError: (_) {
          failures++;
        });
    try {
      final api = (await session.update(token('rejected')))!;
      await firstRequest.future;
      api.setToken(token('accepted'));
      await session.update(token('accepted'));
      releaseOld.complete();
      await authorized.future.timeout(const Duration(seconds: 2));
      expect(httpTokens.first, 'Bearer rejected');
      expect(httpTokens.skip(1), everyElement('Bearer accepted'));
      expect(sockets.length, 1);
      expect(failures, 0);
    } finally {
      if (!releaseOld.isCompleted) releaseOld.complete();
      await session.update(null);
      for (final socket in sockets) {
        await socket.close();
      }
      await server.close(force: true);
    }
  });
}
