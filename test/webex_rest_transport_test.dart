import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:http2/http2.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/realtime/mercury_client.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';
import 'package:webexlite/core/services/webex_rest_transport_native.dart';

class _TlsFixture {
  final Directory directory;
  final SecurityContext server;
  final SecurityContext trusted;
  _TlsFixture(this.directory, this.server, this.trusted);
  SecurityContext http1Context() => SecurityContext()
    ..useCertificateChain('${directory.path}/cert.pem')
    ..usePrivateKey('${directory.path}/key.pem')
    ..setAlpnProtocols(['http/1.1'], true);

  static Future<_TlsFixture> create() async {
    final directory = await Directory.systemTemp.createTemp('webex-rest-tls-');
    final cert = '${directory.path}/cert.pem';
    final key = '${directory.path}/key.pem';
    final config = File('${directory.path}/openssl.cnf');
    await config
        .writeAsString('[req]\ndistinguished_name=dn\nx509_extensions=ext\n'
            'prompt=no\n[dn]\nCN=localhost\n[ext]\n'
            'subjectAltName=DNS:localhost,IP:127.0.0.1\n'
            'basicConstraints=critical,CA:TRUE\n'
            'keyUsage=critical,digitalSignature,keyEncipherment,keyCertSign\n'
            'extendedKeyUsage=serverAuth\n');
    final result = await Process.run('openssl', [
      'req',
      '-x509',
      '-sha256',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-days',
      '1',
      '-keyout',
      key,
      '-out',
      cert,
      '-config',
      config.path
    ]);
    if (result.exitCode != 0) {
      await directory.delete(recursive: true);
      throw StateError('Local TLS fixture certificate generation failed');
    }
    return _TlsFixture(
        directory,
        SecurityContext()
          ..useCertificateChain(cert)
          ..usePrivateKey(key)
          ..setAlpnProtocols(['h2'], true),
        SecurityContext(withTrustedRoots: false)..setTrustedCertificates(cert));
  }
}

class _H2Server {
  final SecureServerSocket server;
  final sockets = <SecureSocket>[];
  final headers = <Map<String, String>>[];
  final protocols = <String?>[];
  final reached = Completer<void>();
  final release = Completer<void>();
  final int expected;
  final bool disconnect;
  final String? redirect;
  _H2Server._(this.server, this.expected, this.disconnect, this.redirect) {
    server.listen((socket) {
      sockets.add(socket);
      protocols.add(socket.selectedProtocol);
      if (socket.selectedProtocol != 'h2') {
        socket.destroy();
        return;
      }
      final connection = ServerTransportConnection.viaSocket(socket);
      connection.incomingStreams.listen((stream) async {
        final request = <String, String>{};
        await for (final message in stream.incomingMessages) {
          if (message is HeadersStreamMessage) {
            for (final header in message.headers) {
              request[utf8.decode(header.name)] = utf8.decode(header.value);
            }
          }
        }
        headers.add(request);
        if (headers.length >= expected && !reached.isCompleted) {
          reached.complete();
        }
        if (disconnect) {
          socket.destroy();
          return;
        }
        await release.future;
        stream.outgoingMessages.add(HeadersStreamMessage([
          Header.ascii(':status', redirect == null ? '200' : '302'),
          Header.ascii('content-type', 'application/json'),
          if (redirect != null) Header.ascii('location', redirect!),
        ]));
        stream.outgoingMessages.add(
            DataStreamMessage(utf8.encode('{"ok":true}'), endStream: true));
      }, onError: (Object _) {});
    }, onError: (Object _) {});
  }
  static Future<_H2Server> start(SecurityContext context,
          {int expected = 1,
          bool disconnect = false,
          String? redirect}) async =>
      _H2Server._(
          await SecureServerSocket.bind(
              InternetAddress.loopbackIPv4, 0, context,
              supportedProtocols: ['h2']),
          expected,
          disconnect,
          redirect);
  String get url => 'https://localhost:${server.port}/fixture';
  Future<void> close() async {
    if (!release.isCompleted) release.complete();
    for (final socket in sockets) {
      socket.destroy();
    }
    await server.close();
  }
}

class _RecordingAdapter implements HttpClientAdapter {
  int closes = 0;
  final headers = <Map<String, dynamic>>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    headers.add(Map.of(options.headers));
    return ResponseBody.fromString('{"id":"test"}', 200, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType]
    });
  }

  @override
  void close({bool force = false}) => closes++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late _TlsFixture tls;
  setUpAll(() async {
    tls = await _TlsFixture.create();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => tls.directory.path);
  });
  tearDownAll(() async {
    await tls.directory.delete(recursive: true);
  });

  test('negotiates h2 and multiplexes concurrent requests on one TLS socket',
      () async {
    final server = await _H2Server.start(tls.server, expected: 2);
    final dio = createWebexRestDio(
        adapter: createWebexRestAdapter(securityContext: tls.trusted));
    addTearDown(() async {
      dio.close(force: true);
      await server.close();
    });
    final watch = Stopwatch()..start();
    final responses = Future.wait(
        [dio.get<dynamic>(server.url), dio.get<dynamic>(server.url)]);
    await server.reached.future.timeout(const Duration(seconds: 3));
    expect(server.sockets, hasLength(1));
    expect(server.protocols, ['h2']);
    server.release.complete();
    for (final response in await responses) {
      expect(response.extra[HttpClientAdapter.extraKeyHttpVersion], '2.0');
      expect(response.data, {'ok': true});
    }
    // Diagnostic fixture timing only, not a production speedup assertion.
    // ignore: avoid_print
    print(
        'h2 fixture: 2 overlapping streams, 1 TLS socket, ${watch.elapsedMilliseconds}ms');
  });

  test('REST API retains SDK bearer wiring and closes its owned client',
      () async {
    final adapter = _RecordingAdapter();
    final dio = createWebexRestDio(adapter: adapter);
    expect(dio.options.baseUrl, 'https://webexapis.com/v1');
    expect(dio.options.connectTimeout, const Duration(seconds: 15));
    expect(dio.options.sendTimeout, const Duration(seconds: 30));
    expect(dio.options.receiveTimeout, const Duration(seconds: 30));
    final api = createWebexRestApi(
      token: Token(
          accessToken: 'fixture-token',
          refreshToken: '',
          expiresIn: DateTime.now().add(const Duration(hours: 1))),
      dio: dio,
    );
    await api.getMe();
    expect(
        adapter.headers.single.entries
            .singleWhere((entry) =>
                entry.key.toLowerCase() == HttpHeaders.authorizationHeader)
            .value,
        'Bearer fixture-token');
    await api.signOut();
    expect(adapter.closes, 1);
    await expectLater(
        dio.get<dynamic>('/people/me'), throwsA(isA<DioException>()));
  });

  test('HTTP1 ALPN fallback sends POST body once and closes fallback pool',
      () async {
    final server = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4, 0, tls.http1Context());
    final received = <String>[];
    server.listen((request) async {
      received.add(await utf8.decoder.bind(request).join());
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"ok":true}');
      await request.response.close();
    });
    final fallback = _TrackingIoAdapter(tls.trusted);
    final adapter = createWebexRestAdapter(
        securityContext: tls.trusted, fallbackAdapter: fallback);
    final dio = createWebexRestDio(adapter: adapter);
    addTearDown(() async {
      dio.close(force: true);
      await server.close(force: true);
    });
    final response = await dio.post<dynamic>(
        'https://localhost:${server.port}/fixture',
        data: 'one body',
        options: Options(contentType: 'text/plain'));
    expect(response.data, {'ok': true});
    expect(received, ['one body']);
    expect(fallback.requests, 1);
    dio.close(force: true);
    adapter.close(force: true);
    expect(fallback.closes, 1);
  });

  test('default HTTP1 baseline uses two sockets for overlapping requests',
      () async {
    final server = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4, 0, tls.http1Context());
    final ports = <int>{};
    final reached = Completer<void>();
    final release = Completer<void>();
    server.listen((request) async {
      ports.add(request.connectionInfo!.remotePort);
      if (ports.length == 2 && !reached.isCompleted) reached.complete();
      await release.future;
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"ok":true}');
      await request.response.close();
    });
    final dio = createWebexRestDio(
        adapter: IOHttpClientAdapter(
            createHttpClient: () => HttpClient(context: tls.trusted)));
    addTearDown(() async {
      if (!release.isCompleted) release.complete();
      dio.close(force: true);
      await server.close(force: true);
    });
    final watch = Stopwatch()..start();
    final responses = Future.wait(List.generate(2,
        (_) => dio.get<dynamic>('https://localhost:${server.port}/fixture')));
    await reached.future.timeout(const Duration(seconds: 3));
    release.complete();
    await responses;
    expect(ports, hasLength(2));
    // ignore: avoid_print
    print(
        'HTTP1 baseline: 2 overlapping requests, 2 TLS sockets, ${watch.elapsedMilliseconds}ms');
  });

  test('REST client closes even if Mercury disconnect fails', () async {
    final adapter = _RecordingAdapter();
    final api = createWebexRestApi(
      token: Token(
          accessToken: 'fixture-token',
          refreshToken: '',
          expiresIn: DateTime.now().add(const Duration(hours: 1))),
      dio: createWebexRestDio(adapter: adapter),
      mercuryClientFactory: (_) => _FailingMercury(),
    );
    await expectLater(api.signOut(), throwsStateError);
    expect(adapter.closes, 1);
    expect(api.token, isNull);
  });

  test('untrusted TLS certificate is rejected without HTTP1 retry', () async {
    final server = await _H2Server.start(tls.server);
    final fallback = _RecordingAdapter();
    final dio = createWebexRestDio(
        adapter: createWebexRestAdapter(fallbackAdapter: fallback));
    addTearDown(() async {
      dio.close(force: true);
      await server.close();
    });
    await expectLater(
        dio.get<dynamic>(server.url), throwsA(isA<DioException>()));
    expect(server.headers, isEmpty);
    expect(fallback.headers, isEmpty);
  });

  test('POST transport failure after dispatch never replays on HTTP1',
      () async {
    final server = await _H2Server.start(tls.server, disconnect: true);
    final fallback = _RecordingAdapter();
    final dio = createWebexRestDio(
        adapter: createWebexRestAdapter(
            securityContext: tls.trusted, fallbackAdapter: fallback));
    addTearDown(() async {
      dio.close(force: true);
      await server.close();
    });
    await expectLater(dio.post<dynamic>(server.url, data: {'send': 'once'}),
        throwsA(isA<DioException>()));
    expect(server.headers, hasLength(1));
    expect(server.headers.single[':method'], 'POST');
    expect(fallback.headers, isEmpty);
  });

  for (final http2 in [true, false]) {
    test(
        '${http2 ? "HTTP2" : "HTTP1 fallback"} strips cross-origin credentials and respects redirect controls',
        () async {
      final destination = await HttpServer.bindSecure(
          InternetAddress.loopbackIPv4, 0, tls.http1Context());
      final received = <Map<String, String>>[];
      destination.listen((request) async {
        received.add({
          for (final name in ['authorization', 'cookie'])
            if (request.headers.value(name) != null)
              name: request.headers.value(name)!
        });
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"ok":true}');
        await request.response.close();
      });
      final target = 'https://localhost:${destination.port}/destination';
      final h2 =
          http2 ? await _H2Server.start(tls.server, redirect: target) : null;
      final h1 = http2
          ? null
          : await HttpServer.bindSecure(
              InternetAddress.loopbackIPv4, 0, tls.http1Context());
      h2?.release.complete();
      h1?.listen((request) async {
        request.response.statusCode = 302;
        request.response.headers.set('location', target);
        await request.response.close();
      });
      final url = h2?.url ?? 'https://localhost:${h1!.port}/fixture';
      final dio = createWebexRestDio(
          adapter: createWebexRestAdapter(securityContext: tls.trusted));
      addTearDown(() async {
        dio.close(force: true);
        await h2?.close();
        await h1?.close(force: true);
        await destination.close(force: true);
      });
      final secretHeaders = {
        'Authorization': 'Bearer fixture-token',
        'Cookie': 'fixture=session'
      };
      await dio.get<dynamic>(url, options: Options(headers: secretHeaders));
      expect(received, [{}]);
      final noRedirect = await dio.get<dynamic>(url,
          options: Options(
              headers: secretHeaders,
              followRedirects: false,
              validateStatus: (status) => status == 302));
      expect(noRedirect.statusCode, 302);
      expect(received, hasLength(1));
      await expectLater(
          dio.get<dynamic>(url,
              options: Options(headers: secretHeaders, maxRedirects: 0)),
          throwsA(isA<DioException>()));
      expect(received, hasLength(1));
    });
  }

  test('public unauthenticated Webex endpoint negotiates h2', () async {
    final dio = createWebexRestDio();
    addTearDown(() => dio.close(force: true));
    final watch = Stopwatch()..start();
    final response = await dio.get<dynamic>(
        'https://webexapis.com/v1/people/me',
        options: Options(validateStatus: (_) => true));
    final protocol = response.extra[HttpClientAdapter.extraKeyHttpVersion];
    // Deliberately print no response headers/body or authentication material.
    // ignore: avoid_print
    print(
        'Public unauthenticated Webex: HTTP/$protocol status=${response.statusCode} ${watch.elapsedMilliseconds}ms');
    expect(response.statusCode, 401);
    expect(protocol, '2.0');
  }, skip: !const bool.fromEnvironment('WEBEX_PUBLIC_PROTOCOL_PROBE'));
}

class _FailingMercury extends Fake implements MercuryClient {
  @override
  Future<void> disconnect() async =>
      throw StateError('fixture disconnect failure');
}

class _TrackingIoAdapter implements HttpClientAdapter {
  final IOHttpClientAdapter _io;
  int requests = 0;
  int closes = 0;
  _TrackingIoAdapter(SecurityContext context)
      : _io = IOHttpClientAdapter(
            createHttpClient: () => HttpClient(context: context));
  @override
  Future<ResponseBody> fetch(
      RequestOptions options, Stream<Uint8List>? stream, Future<void>? cancel) {
    requests++;
    return _io.fetch(options, stream, cancel);
  }

  @override
  void close({bool force = false}) {
    closes++;
    _io.close(force: force);
  }
}
