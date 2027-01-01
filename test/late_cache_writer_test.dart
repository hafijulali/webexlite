import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:image/image.dart' as img;
import 'package:packer/logging/logging.dart';
import 'package:packer/network/apiclient.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/custom/widgets/overlay.dart';
import 'package:webexlite/core/services/legacy_database_policy.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/messages_page/bloc/messages_bloc.dart';
import 'package:webexlite/screens/messages_page/messages_page.dart';

// Keep real Webex response decoding and loopback HTTP, without constructing
// Packer's unrelated asynchronous filesystem logger.
class _LoopbackClient implements DioApiClient {
  _LoopbackClient(this.dio);
  final Dio dio;
  @override
  BaseOptions get options => dio.options;
  @override
  Interceptors get interceptors => dio.interceptors;
  @override
  Future<Response<dynamic>> get(String url,
          {Map<String, String>? headers,
          Object? data,
          Map<String, dynamic>? queryParams,
          Options? options}) =>
      dio.get(url, queryParameters: queryParams, options: options);
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('Unexpected transport: ${invocation.memberName}');
}

class _QuietLogger implements PackerLogger {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.memberName == #exportLogs
          ? Future<String>.value('')
          : Future<void>.value();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late HttpServer server;
  late Dio dio;
  late WebexApis api;
  late Box<dynamic> imageBox;
  late Completer<void> requested;
  late Completer<void> release;
  late int generation;
  HttpOverrides? previousHttpOverrides;
  var invalidImage = false;
  var personRequests = 0;
  const sender = 'sender@example.com';

  setUp(() async {
    generation = app.currentAccountGeneration;
    previousHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
    requested = Completer<void>();
    release = Completer<void>();
    invalidImage = false;
    personRequests = 0;
    directory = await Directory.systemTemp.createTemp('webex-late-cache-');
    Hive.init(directory.path);
    app.settingsDatabase = await Hive.openBox<dynamic>('late-settings');
    app.peopleDatabase = await Hive.openBox<dynamic>('late-people');
    app.messagesDatabase = await Hive.openBox<dynamic>('late-messages');
    imageBox = await Hive.openBox<dynamic>('webexlite');
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final path = request.uri.path;
      if (path == '/people') personRequests++;
      if (path == '/people' || path == '/image') {
        if (!requested.isCompleted) requested.complete();
        await release.future;
      }
      if (path == '/image') {
        request.response.headers.contentType = ContentType('image', 'png');
        request.response.add(invalidImage
            ? utf8.encode('Synthetic non-image content with enough bytes for '
                'all image format signature probes to return false safely.')
            : img.encodePng(img.Image(width: 1000, height: 1)));
      } else {
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode(switch (path) {
          '/people/me' => {
              'id': 'current-person',
              'emails': ['current@example.com'],
              'displayName': 'Current person',
            },
          '/people' => {
              'items': [
                {
                  'id': 'old-person',
                  'emails': [sender],
                  'displayName': 'Old account sender',
                }
              ],
            },
          '/messages' => {
              'items': [
                {
                  'id': 'old-message',
                  'roomId': 'room',
                  'roomType': 'group',
                  'personId': 'old-person',
                  'personEmail': sender,
                  'text': 'A pending sender lookup',
                  'created': '2026-11-30T00:00:00Z',
                }
              ],
            },
          _ => throw StateError('Unexpected loopback endpoint $path'),
        }));
      }
      await request.response.close();
    });
    dio = Dio(BaseOptions(baseUrl: 'http://127.0.0.1:${server.port}'));
    api = WebexApis(
        customApiClient: _LoopbackClient(dio), logger: _QuietLogger());
  });

  tearDown(() async {
    if (!release.isCompleted) release.complete();
    dio.close(force: true);
    await server.close(force: true);
    await Hive.close();
    app.settingsDatabase = null;
    app.peopleDatabase = null;
    app.messagesDatabase = null;
    app.currentAccountGeneration = generation;
    HttpOverrides.global = previousHttpOverrides;
    await directory.delete(recursive: true);
  });

  Future<void> waitForRequest(WidgetTester tester) async {
    for (var attempt = 0; attempt < 100 && !requested.isCompleted; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      await tester.pump();
    }
    expect(requested.isCompleted, isTrue,
        reason: 'The actual widget must start its held loopback request.');
  }

  testWidgets('cached sender stays visible during manual refresh',
      (tester) async {
    await tester.runAsync(() async {
      await app.peopleDatabase!.put(sender, {
        'id': 'old-person',
        'emails': [sender],
        'displayName': 'Cached sender',
      });
      final bloc = MessagesBloc(webexApis: api);
      try {
        await tester.pumpWidget(Provider<WebexApis?>.value(
          value: api,
          child: BlocProvider<MessagesBloc>.value(
            value: bloc,
            child: const MaterialApp(
                home: MessagesPage(
                    roomId: 'room', roomTitle: 'Space', roomType: 'group')),
          ),
        ));
        for (var attempt = 0;
            attempt < 100 && find.text('Cached sender').evaluate().isEmpty;
            attempt++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
        }
        expect(find.text('Cached sender'), findsOneWidget);
        expect(personRequests, 0);
        await tester.tap(find.byTooltip('Conversation options'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Refresh'));
        await tester.pump();
        await waitForRequest(tester);
        await tester.pump();
        expect(find.text('Cached sender'), findsOneWidget);
        release.complete();
        for (var attempt = 0;
            attempt < 100 && find.text('Old account sender').evaluate().isEmpty;
            attempt++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
        }
        expect(find.text('Old account sender'), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await bloc.close();
      }
    });
  });

  testWidgets('sender keeps a long cache on an active route', (tester) async {
    await tester.runAsync(() async {
      release.complete();
      final bloc = MessagesBloc(webexApis: api);
      Widget page(String title) => Provider<WebexApis?>.value(
          value: api,
          child: BlocProvider<MessagesBloc>.value(
              value: bloc,
              child: MaterialApp(
                  home: MessagesPage(
                      roomId: 'room', roomTitle: title, roomType: 'group'))));
      try {
        await tester.pumpWidget(page('Space'));
        await waitForRequest(tester);
        for (var n = 0;
            n < 100 && find.text('Old account sender').evaluate().isEmpty;
            n++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
        }
        expect(find.text('Old account sender'), findsOneWidget);
        await app.peopleDatabase!.put('_personCacheTimes.v1', {sender: 0});
        await tester.pumpWidget(page('Renamed space'));
        await tester.pumpAndSettle();
        expect(personRequests, 1);
        expect(find.text('Old account sender'), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await bloc.close();
      }
    });
  });

  testWidgets('sender refresh does not refetch when cache storage closes',
      (tester) async {
    await tester.runAsync(() async {
      final bloc = MessagesBloc(webexApis: api);
      try {
        await tester.pumpWidget(Provider<WebexApis?>.value(
            value: api,
            child: BlocProvider<MessagesBloc>.value(
                value: bloc,
                child: const MaterialApp(
                    home: MessagesPage(
                        roomId: 'room',
                        roomTitle: 'Space',
                        roomType: 'group')))));
        await waitForRequest(tester);
        await app.peopleDatabase!.close();
        release.complete();
        for (var n = 0; n < 20; n++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
        }
        expect(find.text('Old account sender'), findsOneWidget);
        expect(personRequests, 1);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await bloc.close();
      }
    });
  });

  testWidgets('sender memo is isolated when the provided API changes',
      (tester) async {
    await tester.runAsync(() async {
      Future<void> seed(String label) async {
        await app.peopleDatabase!.put(sender, {
          'id': 'old-person',
          'emails': [sender],
          'displayName': label
        });
        await app.peopleDatabase!.put('_personCacheTimes.v1',
            {sender: DateTime.now().millisecondsSinceEpoch});
      }

      final bloc = MessagesBloc(webexApis: api);
      Widget page(WebexApis owner) => Provider<WebexApis?>.value(
          value: owner,
          child: BlocProvider<MessagesBloc>.value(
              value: bloc,
              child: MaterialApp(
                  home: MessagesPage(
                      roomId: 'room',
                      roomTitle:
                          identical(owner, api) ? 'Space' : 'Other space',
                      roomType: 'group'))));
      try {
        await seed('First account label');
        await tester.pumpWidget(page(api));
        for (var n = 0;
            n < 100 && find.text('First account label').evaluate().isEmpty;
            n++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
        }
        expect(find.text('First account label'), findsOneWidget);
        await seed('Second account label');
        final second = WebexApis(
            customApiClient: _LoopbackClient(dio), logger: _QuietLogger());
        await tester.pumpWidget(page(second));
        for (var n = 0; n < 30; n++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          await tester.pump();
        }
        expect(find.text('Second account label'), findsOneWidget);
        expect(find.text('First account label'), findsNothing);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await bloc.close();
      }
    });
  });

  for (final boundary in ['none', 'disposal', 'account change']) {
    testWidgets('sender lookup respects $boundary before caching',
        (tester) async {
      await tester.runAsync(() async {
        final bloc = MessagesBloc(webexApis: api);
        try {
          await tester.pumpWidget(Provider<WebexApis?>.value(
            value: api,
            child: BlocProvider<MessagesBloc>.value(
              value: bloc,
              child: const MaterialApp(
                home: MessagesPage(
                    roomId: 'room', roomTitle: 'Space', roomType: 'group'),
              ),
            ),
          ));
          await waitForRequest(tester);
          final lookup = tester
              .widget<FutureBuilder<String>>(find.byWidgetPredicate(
                  (widget) => widget is FutureBuilder<String>))
              .future!;
          if (boundary == 'disposal') {
            await tester.pumpWidget(const SizedBox.shrink());
          } else if (boundary == 'account change') {
            app.currentAccountGeneration++;
          }
          const restored = {
            'id': 'imported-person',
            'emails': [sender],
            'displayName': 'Imported sender',
          };
          await app.peopleDatabase!.put(sender, restored);
          release.complete();
          // Await the real widget operation, including its cache write; no
          // sleep-based inference that the network response has been consumed.
          await lookup.timeout(const Duration(seconds: 3));
          expect((app.peopleDatabase!.get(sender) as Map)['displayName'],
              boundary == 'none' ? 'Old account sender' : 'Imported sender');
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await bloc.close();
        }
      });
    });
  }

  for (final boundary in ['none', 'disposal', 'account change']) {
    for (final invalid in [false, true]) {
      testWidgets(
          '${invalid ? 'invalid' : 'valid'} image response respects $boundary before cache mutation',
          (tester) async {
        await tester.runAsync(() async {
          final legacyWasEnabled = useLegacyDatabases;
          useLegacyDatabases = true;
          addTearDown(() => useLegacyDatabases = legacyWasEnabled);
          invalidImage = invalid;
          final url = 'http://127.0.0.1:${server.port}/image';
          await tester.pumpWidget(MaterialApp(
            home: ImageOverlayContent(
                urls: [url], accessToken: 'fixture-only', onClose: () {}),
          ));
          await waitForRequest(tester);
          final loading = tester
              .widget<FutureBuilder<Uint8List?>>(find.byWidgetPredicate(
                  (widget) => widget is FutureBuilder<Uint8List?>))
              .future!;
          if (boundary == 'disposal') {
            await tester.pumpWidget(const SizedBox.shrink());
          } else if (boundary == 'account change') {
            app.currentAccountGeneration++;
          }
          final restored = Uint8List.fromList([9, 8, 7]);
          await imageBox.put(url, restored);
          release.complete();
          await loading.timeout(const Duration(seconds: 3));
          if (boundary != 'none') {
            expect(imageBox.get(url), orderedEquals(restored));
          } else if (invalid) {
            expect(imageBox.get(url), orderedEquals(restored),
                reason: 'An invalid response cannot remove retained bytes.');
          } else {
            expect(imageBox.get(url), isNot(orderedEquals(restored)),
                reason: 'An active successful download still populates cache.');
          }
          await tester.pumpWidget(const SizedBox.shrink());
        });
      });
    }
  }
}
