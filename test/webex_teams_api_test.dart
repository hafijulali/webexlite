import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:packer/logging/logging.dart' show FileLogger;
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';

class _FixtureAdapter implements HttpClientAdapter {
  _FixtureAdapter(this.respond);

  final FutureOr<ResponseBody> Function(RequestOptions) respond;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? body,
      Future<void>? cancelFuture) async {
    requests.add(options);
    return respond(options);
  }

  @override
  void close({bool force = false}) {}
}

Token _credential(String value) => Token(
      accessToken: value,
      refreshToken: '',
      expiresIn: DateTime.now().add(const Duration(hours: 1)),
    );

Future<WebexApis> _fixtureApi(Dio dio, String token) async {
  final api = createWebexRestApi(token: _credential(token), dio: dio);
  addTearDown(api.signOut);
  await (api.logger as FileLogger).ready;
  return api;
}

ResponseBody _response(List<Map<String, String>> items,
        {List<String>? links}) =>
    ResponseBody.fromString(jsonEncode({'items': items}), 200, headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
      if (links != null) 'link': links,
    });

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('webex-teams-fixture-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => directory.path);
  });
  tearDownAll(() => directory.delete(recursive: true));

  test('lists teams across pages with the owned transport and current bearer',
      () async {
    const continuation = 'https://webexapis.com/v1/teams?max=100&after=a%2Bb';
    final adapter = _FixtureAdapter((request) {
      if (request.uri.queryParameters['after'] == 'a+b') {
        return _response([
          {'id': 'second', 'name': 'Operations'}
        ]);
      }
      return _response([
        {'id': 'first', 'name': 'Engineering', 'description': 'Builds tools'}
      ], links: [
        '<https://webexapis.com/v1/teams?max=100>; rel="first"',
        '<$continuation>; rel="next"',
      ]);
    });
    final dio = createWebexRestDio(adapter: adapter);
    final api = await _fixtureApi(dio, 'fixture-first');
    dio.interceptors.add(InterceptorsWrapper(onResponse: (response, handler) {
      api.setToken(_credential('fixture-refreshed'));
      handler.next(response);
    }));

    final teams = await (api as WebexTeamsReader).listTeams();

    expect(teams.map((team) => team.name), ['Engineering', 'Operations']);
    expect(teams.first.description, 'Builds tools');
    expect(adapter.requests.map((request) => request.uri.toString()),
        ['https://webexapis.com/v1/teams?max=100', continuation]);
    expect(adapter.requests.map((request) => request.method), ['GET', 'GET']);
    expect(adapter.requests.map((request) => request.headers['Authorization']),
        ['Bearer fixture-first', 'Bearer fixture-refreshed']);
    expect(
        adapter.requests.every((request) => !request.followRedirects), isTrue);
  });

  test('follows next relation after quoted attributes and other relations',
      () async {
    const continuation = 'https://webexapis.com/v1/teams?after=a,b;c';
    final adapter = _FixtureAdapter((request) {
      if (request.uri.queryParameters.containsKey('after')) {
        return _response([
          {'id': 'after', 'name': 'Second page'}
        ]);
      }
      return _response([], links: [
        '<https://webexapis.com/v1/teams?max=100>; rel="first", '
            '<$continuation>; title="Next, with a \\"quoted\\" semicolon;"; '
            'rel="alternate next"; type="application/json"',
      ]);
    });
    final api = await _fixtureApi(
        createWebexRestDio(adapter: adapter), 'fixture-token');

    final teams = await (api as WebexTeamsReader).listTeams();

    expect(teams.map((team) => team.name), ['Second page']);
    expect(adapter.requests.last.uri.toString(), continuation);
  });

  test('ignores an anchored next link and respects the first rel parameter',
      () async {
    const continuation = 'https://webexapis.com/v1/teams?after=actual';
    final adapter = _FixtureAdapter((request) {
      final cursor = request.uri.queryParameters['after'];
      if (cursor != null) {
        return _response([
          {'id': cursor, 'name': cursor}
        ]);
      }
      return _response([], links: [
        '<https://webexapis.com/v1/teams?after=anchored>; rel="next"; '
            'AnChOr="/v1/people/me", '
            '<https://webexapis.com/v1/teams?after=duplicate>; rel="prev"; '
            'rel="next", <$continuation>; rel="next"',
      ]);
    });
    final api = await _fixtureApi(
        createWebexRestDio(adapter: adapter), 'fixture-token');

    final teams = await (api as WebexTeamsReader).listTeams();

    expect(teams.map((team) => team.name), ['actual']);
    expect(adapter.requests.last.uri.toString(), continuation);
  });

  for (final continuation in [
    'https://other.invalid/v1/teams?after=next',
    'https://webexapis.com.other.invalid/v1/teams?after=next',
    'http://webexapis.com/v1/teams?after=next',
    'https://webexapis.com:8443/v1/teams?after=next',
    'https://webexapis.com/v1/rooms?after=next',
    'https://webexapis.com/v1/rooms/../teams?after=next',
    'https://user@webexapis.com/v1/teams?after=next',
    'https://@webexapis.com/v1/teams?after=next',
    'https://webexapis.com/v1/teams?after=next#fragment',
    'https://webexapis.com/v1/teams?max=100',
  ]) {
    test('rejects invalid Teams continuation before dispatch: $continuation',
        () async {
      final adapter = _FixtureAdapter(
          (_) => _response([], links: ['<$continuation>; rel="next"']));
      final api = await _fixtureApi(
          createWebexRestDio(adapter: adapter), 'fixture-token');

      await expectLater((api as WebexTeamsReader).listTeams(),
          throwsA(isA<FormatException>()));
      expect(adapter.requests, hasLength(1));
    });
  }

  test('rejects a repeated cursor after an empty page', () async {
    const continuation = 'https://webexapis.com/v1/teams?after=repeat';
    final adapter = _FixtureAdapter(
        (_) => _response([], links: ['<$continuation>; rel="next"']));
    final api = await _fixtureApi(
        createWebexRestDio(adapter: adapter), 'fixture-token');

    await expectLater(
        (api as WebexTeamsReader).listTeams(), throwsA(isA<FormatException>()));
    expect(adapter.requests, hasLength(2));
  });
}
