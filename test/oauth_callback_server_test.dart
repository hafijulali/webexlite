import 'dart:convert';
import 'dart:io';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/screens/login_page/login_controller.dart';

// Real loopback HTTP exercises redirect and token-request boundaries around the
// production controller. This gateway deliberately substitutes for Webex and
// browser storage; it does not establish browser CORS or live SSO compatibility.
class MockOAuthServer {
  MockOAuthServer._(this.server) {
    server.listen(_handle);
  }

  final HttpServer server;
  final HttpClient client = HttpClient();
  final Map<String, Map<String, String>> grants = {};
  int authorizationRejects = 0;
  int tokenRequests = 0;
  int canonicalRedirects = 0;
  Map<String, String>? lastTokenForm;

  Uri get origin => Uri.parse('http://127.0.0.1:${server.port}');
  Uri get registeredRedirect => origin.resolve('/webexlite/');

  static Future<MockOAuthServer> start() async =>
      MockOAuthServer._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  Future<void> _handle(HttpRequest request) async {
    try {
      final query = request.uri.queryParameters;
      if (request.uri.path == '/authorize') {
        if (query['redirect_uri'] != registeredRedirect.toString()) {
          authorizationRejects++;
          request.response.statusCode = HttpStatus.badRequest;
        } else {
          final code = 'synthetic-code-${grants.length}';
          grants[code] = Map.of(query);
          request.response.statusCode = HttpStatus.found;
          request.response.headers.set(
              HttpHeaders.locationHeader,
              registeredRedirect.replace(queryParameters: {
                'code': code,
                'state': query['state']!,
              }));
        }
      } else if (request.uri.path == '/webexlite') {
        canonicalRedirects++;
        request.response.statusCode = HttpStatus.found;
        request.response.headers.set(HttpHeaders.locationHeader,
            registeredRedirect.replace(query: request.uri.query));
      } else if (request.uri.path == '/webexlite/') {
        request.response.write('synthetic callback page');
      } else if (request.uri.path == '/token' && request.method == 'POST') {
        tokenRequests++;
        final form =
            Uri.splitQueryString(await utf8.decoder.bind(request).join());
        lastTokenForm = form;
        final grant = grants[form['code']];
        final digest =
            await Sha256().hash(utf8.encode(form['code_verifier'] ?? ''));
        final challenge = base64Url.encode(digest.bytes).replaceAll('=', '');
        if (grant == null ||
            form['grant_type'] != 'authorization_code' ||
            form['redirect_uri'] != grant['redirect_uri'] ||
            challenge != grant['code_challenge']) {
          request.response.statusCode = HttpStatus.badRequest;
        } else {
          grants.remove(form['code']);
          request.response.headers.contentType = ContentType.json;
          request.response
              .write(jsonEncode({'access_token': 'synthetic-token'}));
        }
      } else {
        request.response.statusCode = HttpStatus.notFound;
      }
    } finally {
      await request.response.close();
    }
  }

  Future<Uri> authorize(PendingLogin pending) async {
    var next = origin.resolve('/authorize').replace(queryParameters: {
      'redirect_uri': pending.redirectUri,
      'state': pending.state,
      'code_challenge': pending.challenge,
      'code_challenge_method': 'S256',
    });
    for (var redirects = 0; redirects < 4; redirects++) {
      final request = await client.getUrl(next);
      request.followRedirects = false;
      final response = await request.close();
      await response.drain<void>();
      if (response.statusCode == HttpStatus.found) {
        next =
            next.resolve(response.headers.value(HttpHeaders.locationHeader)!);
      } else if (response.statusCode == HttpStatus.ok) {
        return next;
      } else {
        throw HttpException('Mock authorization rejected registered redirect');
      }
    }
    throw StateError('Unexpected redirect loop');
  }

  Future<void> close() async {
    client.close(force: true);
    await server.close(force: true);
  }
}

class HttpLoginGateway implements LoginGateway {
  HttpLoginGateway(this.mock, this.redirectUri);

  final MockOAuthServer mock;
  @override
  final String redirectUri;
  PendingLogin? pending;
  Uri? callback;
  int saves = 0;
  @override
  bool get isBrowser => true;
  @override
  Future<PendingLogin?> readPending() async => pending;
  @override
  Future<void> storePending(PendingLogin value) async => pending = value;
  @override
  Future<void> clearPending() async => pending = null;
  @override
  Future<void> launch(PendingLogin value) async =>
      callback = await mock.authorize(value);

  @override
  Future<Token> exchange(String code, PendingLogin value) async {
    final request = await mock.client.postUrl(mock.origin.resolve('/token'));
    request.headers.contentType =
        ContentType('application', 'x-www-form-urlencoded', charset: 'utf-8');
    request.write(Uri(queryParameters: {
      'grant_type': 'authorization_code',
      'code': code,
      'redirect_uri': value.redirectUri,
      'code_verifier': value.verifier,
    }).query);
    final response = await request.close();
    final body = await utf8.decoder.bind(response).join();
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException('Mock token exchange rejected');
    }
    return Token(
        accessToken: (jsonDecode(body) as Map)['access_token'] as String,
        refreshToken: 'synthetic-refresh',
        expiresIn: DateTime.now().add(const Duration(hours: 1)));
  }

  @override
  Future<void> saveToken(Token value) async => saves++;
}

void main() {
  // Plain async tests use real I/O, never the fake clock used by testWidgets.
  late MockOAuthServer mock;
  setUp(() async => mock = await MockOAuthServer.start());
  tearDown(() async => mock.close());

  test('configured production callback completes local mocked OAuth round trip',
      () async {
    final config =
        jsonDecode(File('assets/config.json').readAsStringSync()) as Map;
    final configured =
        Uri.parse(config['production']['redirect_uri'] as String);
    final gateway = HttpLoginGateway(
        mock, mock.origin.replace(path: configured.path).toString());
    final controller = LoginController(gateway: gateway);
    addTearDown(controller.dispose);

    await controller.begin();
    expect(controller.phase, LoginPhase.signingIn,
        reason: 'Configured redirect must match the registered canonical path');
    final pending = gateway.pending!;
    final callback = gateway.callback!;
    expect(callback.path, '/webexlite/');
    expect(callback.queryParameters['state'], pending.state);
    expect(callback.queryParameters['code'], isNotEmpty);
    await controller.handleCallback(callback);

    expect(controller.phase, LoginPhase.success);
    expect(gateway.saves, 1);
    expect(gateway.pending, isNull);
    expect(mock.authorizationRejects, 0);
    expect(mock.tokenRequests, 1);
    expect(mock.lastTokenForm!['redirect_uri'], pending.redirectUri);
    expect(mock.lastTokenForm!['code_verifier'], pending.verifier);
    expect(mock.canonicalRedirects, 0,
        reason: 'Canonical registration must avoid a callback path redirect');

    // A reconstructed controller cannot redeem the already-consumed callback.
    final reloaded = LoginController(gateway: gateway);
    addTearDown(reloaded.dispose);
    await reloaded.handleCallback(callback);
    expect(reloaded.phase, LoginPhase.error);
    expect(mock.tokenRequests, 1);
    expect(gateway.saves, 1);
  });

  test('mock provider rejects the previously configured slashless redirect',
      () async {
    final gateway =
        HttpLoginGateway(mock, mock.origin.resolve('/webexlite').toString());
    final controller = LoginController(gateway: gateway);
    addTearDown(controller.dispose);
    await controller.begin();
    expect(controller.phase, LoginPhase.error);
    expect(mock.authorizationRejects, 1);
    expect(mock.tokenRequests, 0);
    expect(gateway.saves, 0);
  });

  test('GitLab-style canonical redirect preserves callback query parameters',
      () async {
    final request = await mock.client
        .getUrl(mock.origin.resolve('/webexlite').replace(queryParameters: {
      'code': 'synthetic-code-with+encoding',
      'state': 'synthetic-state/with=encoding',
    }));
    request.followRedirects = false;
    final response = await request.close();
    await response.drain<void>();
    expect(response.statusCode, HttpStatus.found);
    final location =
        Uri.parse(response.headers.value(HttpHeaders.locationHeader)!);
    expect(location.path, '/webexlite/');
    expect(location.queryParameters, {
      'code': 'synthetic-code-with+encoding',
      'state': 'synthetic-state/with=encoding',
    });
    expect(mock.canonicalRedirects, 1);
  });

  test('wrong state never reaches the local token endpoint', () async {
    final gateway = HttpLoginGateway(mock, mock.registeredRedirect.toString());
    final controller = LoginController(gateway: gateway);
    addTearDown(controller.dispose);
    await controller.begin();
    await controller.handleCallback(gateway.callback!.replace(queryParameters: {
      ...gateway.callback!.queryParameters,
      'state': 'not-the-issued-state',
    }));
    expect(controller.phase, LoginPhase.error);
    expect(mock.tokenRequests, 0);
    expect(gateway.saves, 0);
  });

  test('mock token endpoint rejects incorrect PKCE and redirect URI', () async {
    final gateway = HttpLoginGateway(mock, mock.registeredRedirect.toString());
    final controller = LoginController(gateway: gateway);
    addTearDown(controller.dispose);
    await controller.begin();
    final pending = gateway.pending!;
    final code = gateway.callback!.queryParameters['code']!;
    for (final invalid in [
      {'code_verifier': 'wrong-verifier'},
      {'redirect_uri': mock.origin.resolve('/webexlite').toString()},
    ]) {
      final request = await mock.client.postUrl(mock.origin.resolve('/token'));
      request.headers.contentType =
          ContentType('application', 'x-www-form-urlencoded', charset: 'utf-8');
      request.write(Uri(queryParameters: {
        'grant_type': 'authorization_code',
        'code': code,
        'redirect_uri': pending.redirectUri,
        'code_verifier': pending.verifier,
        ...invalid,
      }).query);
      final response = await request.close();
      await response.drain<void>();
      expect(response.statusCode, HttpStatus.badRequest);
    }
    await controller.handleCallback(gateway.callback!);
    expect(controller.phase, LoginPhase.success);
    expect(mock.tokenRequests, 3);
  });
}
