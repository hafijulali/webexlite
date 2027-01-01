import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/accounts/account_coordinator.dart';
import 'package:webexlite/core/accounts/account_model.dart';
import 'package:webexlite/core/accounts/account_storage.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';
import 'package:webexlite/core/theme/app_theme.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/profile_page/profile_page.dart';

class _Coordinator extends Fake implements AccountCoordinator {
  @override
  AccountContext? currentContext;
}

class _Boxes extends Fake implements AccountBoxes {}

class _RoomCache extends Fake implements Box<dynamic> {
  _RoomCache(this.data);

  final Map<String, dynamic> data;

  @override
  bool get isOpen => true;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) => data[key] ?? defaultValue;

  @override
  Future<void> put(dynamic key, dynamic value) async => data[key] = value;
}

class _Adapter implements HttpClientAdapter {
  _Adapter(this.type);

  final String type;
  final requests = <RequestOptions>[];
  bool? announcement = true;
  String? presence = 'meeting';
  int roomCode = 200;
  int personCode = 200;
  String detailsPerson = 'peer';
  bool paginate = false;
  List<String> members = ['self', 'peer'];
  Completer<void>? holdMemberships;
  Completer<void>? holdPerson;

  @override
  Future<ResponseBody> fetch(RequestOptions request,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(request);
    final Map<String, Object?> data;
    final headers = {
      Headers.contentTypeHeader: [Headers.jsonContentType]
    };
    var code = 200;
    switch (request.uri.path) {
      case '/v1/rooms/demo':
        code = roomCode;
        if (code != 200) {
          return ResponseBody.fromString(
              '{"message":"Fixture room metadata unavailable"}', code,
              headers: headers);
        }
        data = {
          'id': 'demo',
          'type': type,
          'title': type == 'direct' ? 'Avery Morgan' : 'Design Studio',
          'created': '2026-12-20T10:42:00Z',
          'isLocked': true,
          if (announcement != null) 'isAnnouncementOnly': announcement,
        };
      case '/v1/memberships':
        final hold = holdMemberships;
        if (hold != null) await hold.future;
        expect(request.uri.queryParameters['roomId'], 'demo');
        final firstPage = !request.uri.queryParameters.containsKey('cursor');
        final page = !paginate
            ? members
            : firstPage
                ? members.take(1)
                : members.skip(1);
        if (paginate && firstPage) {
          headers['link'] = [
            '<https://webexapis.com/v1/memberships?roomId=demo&cursor=next>; rel="next"'
          ];
        }
        data = {
          'items': [
            for (final person in page) {'roomId': 'demo', 'personId': person},
          ]
        };
      case '/v1/people/peer':
        final hold = holdPerson;
        expect(request.uri.queryParameters, isEmpty);
        code = personCode;
        data = {
          'id': detailsPerson,
          if (presence != null) 'status': presence,
          'phoneNumbers': [
            {'type': 'work', 'value': '+1 202 555 0101'},
          ],
        };
        if (hold != null) await hold.future;
      default:
        throw StateError('Unexpected fixture request: ${request.uri.path}');
    }
    return ResponseBody.fromString(jsonEncode(data), code, headers: headers);
  }

  @override
  void close({bool force = false}) {}
}

WebexApis _bind(_Adapter adapter) {
  const uid = '11111111-1111-4111-8111-111111111111';
  final token = Token(
      accessToken: 'synthetic-token',
      refreshToken: '',
      expiresIn: DateTime.now().add(const Duration(hours: 1)));
  final dio = createWebexRestDio(adapter: adapter, logDiagnostics: false);
  addTearDown(() => dio.close(force: true));
  final api = createWebexRestApi(token: token, dio: dio);
  app.accountCoordinator = _Coordinator()
    ..currentContext = AccountContext(
      uid: uid,
      epoch: 1,
      api: api,
      storage: _Boxes(),
      account: AccountRecord(
          uid: uid,
          userId: 'self',
          token: token,
          authState: AccountAuthState.signedIn),
    );
  app.activeWebexApi.value = api;
  return api;
}

Widget _page(WebexApis api, {double textScale = 1}) =>
    Provider<WebexApis>.value(
      value: api,
      child: MaterialApp(
        theme: AppTheme.light,
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(textScale)),
            child: child!),
        home: const ProfilePage(roomId: 'demo'),
      ),
    );

Future<void> _refresh(WidgetTester tester) async {
  await tester.tap(find.byTooltip('Refresh profile'));
  await tester.pumpAndSettle();
}

void main() {
  tearDown(() {
    app.roomsDatabase = null;
    app.accountCoordinator = null;
    app.activeWebexApi.value = null;
  });

  testWidgets('a fresh typeless snapshot still resolves direct presence',
      (tester) async {
    app.roomsDatabase = _RoomCache({
      '_roomProfile.v1:demo': {
        'data': {'id': 'demo', 'title': 'Cached Avery'},
        'fetchedAt': DateTime.now().millisecondsSinceEpoch,
      }
    });
    final fixture = _Adapter('direct');
    await tester.pumpWidget(_page(_bind(fixture)));
    await tester.pumpAndSettle();
    expect(find.text('In a meeting'), findsOneWidget);
    expect(find.text('Phone (work)'), findsOneWidget);
    expect(find.text('+1 202 555 0101'), findsOneWidget);
    expect(fixture.requests.map((request) => request.uri.path),
        ['/v1/rooms/demo', '/v1/memberships', '/v1/people/peer']);
  });

  testWidgets('direct presence refresh works when room metadata refresh fails',
      (tester) async {
    app.roomsDatabase = _RoomCache({
      '_roomProfile.v1:demo': {
        'data': {'id': 'demo', 'type': 'direct', 'title': 'Cached Avery'},
        'fetchedAt': DateTime.now().millisecondsSinceEpoch,
      }
    });
    final fixture = _Adapter('direct');
    await tester.pumpWidget(_page(_bind(fixture)));
    await tester.pumpAndSettle();
    expect(find.text('In a meeting'), findsOneWidget);
    fixture
      ..roomCode = 403
      ..presence = 'OutOfOffice';
    await _refresh(tester);
    expect(find.text('Out of office'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Cached Avery'), findsWidgets);
  });

  testWidgets('compact direct details use the peer and clear missing presence',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(390, 844));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final fixture = _Adapter('direct')..paginate = true;
    await tester.pumpWidget(_page(_bind(fixture)));
    await tester.pumpAndSettle();
    expect(find.text('In a meeting'), findsOneWidget);
    expect(fixture.requests.map((request) => request.uri.path), [
      '/v1/rooms/demo',
      '/v1/memberships',
      '/v1/memberships',
      '/v1/people/peer'
    ]);
    for (final (wire, label) in [
      ('OutOfOffice', 'Out of office'),
      ('DoNotDisturb', 'Do not disturb'),
      (null, 'Unknown'),
    ]) {
      fixture.presence = wire;
      await _refresh(tester);
      expect(find.text(label), findsOneWidget);
    }
    fixture.personCode = 403;
    fixture.presence = 'active';
    await _refresh(tester);
    expect(find.text('Unknown'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    expect(find.text('Avery Morgan'), findsWidgets);
    fixture.personCode = 200;
    fixture.detailsPerson = 'self';
    await _refresh(tester);
    expect(find.text('Unknown'), findsOneWidget);
  });

  testWidgets('wide group details distinguish locked false and missing mode',
      (tester) async {
    await tester.binding.setSurfaceSize(const Size(1129, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final fixture = _Adapter('group');
    await tester.pumpWidget(_page(_bind(fixture)));
    await tester.pumpAndSettle();
    expect(find.text('Announcement only'), findsOneWidget);
    expect(tester.getTopLeft(find.text('Type')).dy,
        lessThan(tester.getTopLeft(find.text('Status')).dy));
    expect(tester.getTopLeft(find.text('Status')).dy,
        lessThan(tester.getTopLeft(find.text('ID')).dy));
    fixture.announcement = false;
    await _refresh(tester);
    expect(find.text('Standard'), findsOneWidget);
    fixture.announcement = null;
    await _refresh(tester);
    expect(find.text('Unknown'), findsOneWidget);
    expect(
        fixture.requests
            .every((request) => request.uri.path == '/v1/rooms/demo'),
        isTrue);
    expect(find.textContaining('Block'), findsNothing);
  });

  testWidgets('320 px details support twice the text scale', (tester) async {
    await tester.binding.setSurfaceSize(const Size(320, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(_page(_bind(_Adapter('group')), textScale: 2));
    await tester.pumpAndSettle();
    expect(find.text('Announcement only'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a direct room without verified self cannot query a peer',
      (tester) async {
    final fixture = _Adapter('direct')..members = ['peer', 'someone-else'];
    await tester.pumpWidget(_page(_bind(fixture)));
    await tester.pumpAndSettle();
    expect(find.text('Unknown'), findsOneWidget);
    expect(
        fixture.requests
            .any((request) => request.uri.path.contains('/people/')),
        isFalse);
  });

  testWidgets('late peer presence is discarded after account switch',
      (tester) async {
    final fixture = _Adapter('direct')..holdPerson = Completer<void>();
    await tester.pumpWidget(_page(_bind(fixture)));
    await tester.pumpAndSettle();
    expect(fixture.requests.last.uri.path, '/v1/people/peer');
    app.currentAccountGeneration++;
    app.accountCoordinator = null;
    app.activeWebexApi.value = null;
    fixture.holdPerson!.complete();
    await tester.pumpAndSettle();
    expect(find.text('In a meeting'), findsNothing);
    expect(find.text('Unknown'), findsOneWidget);
  });

  testWidgets('refresh supersedes a held presence response', (tester) async {
    final held = Completer<void>();
    final fixture = _Adapter('direct')
      ..presence = 'OutOfOffice'
      ..holdPerson = held;
    await tester.pumpWidget(_page(_bind(fixture)));
    await tester.pumpAndSettle();
    expect(fixture.requests.last.uri.path, '/v1/people/peer');
    fixture
      ..presence = 'active'
      ..holdPerson = null;
    await _refresh(tester);
    expect(find.text('Active'), findsOneWidget);
    held.complete();
    await tester.pumpAndSettle();
    expect(find.text('Out of office'), findsNothing);
    expect(find.text('Active'), findsOneWidget);
  });

  testWidgets('late roster cannot launch a peer lookup after account switch',
      (tester) async {
    final fixture = _Adapter('direct')..holdMemberships = Completer<void>();
    await tester.pumpWidget(_page(_bind(fixture)));
    await tester.pumpAndSettle();
    expect(fixture.requests.last.uri.path, '/v1/memberships');
    app.currentAccountGeneration++;
    app.accountCoordinator = null;
    app.activeWebexApi.value = null;
    fixture.holdMemberships!.complete();
    await tester.pumpAndSettle();
    expect(fixture.requests.last.uri.path, '/v1/memberships');
    expect(find.text('Unknown'), findsOneWidget);
  });
}
