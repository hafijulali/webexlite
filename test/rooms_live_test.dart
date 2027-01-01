import 'dart:async';
import 'dart:io';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/logging/logging.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/realtime/mercury_client.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/core/services/background_sync.dart';
import 'package:webexlite/core/services/local_unread.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_event.dart';
import 'package:webexlite/screens/rooms_page/rooms_page.dart';

class _QuietLogger implements PackerLogger {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.memberName == #exportLogs
          ? Future<String>.value('')
          : Future<void>.value();
}

class _Mercury implements MercuryClient {
  int cancellations = 0;
  late final events = StreamController<Map<String, dynamic>>.broadcast(
      onCancel: () => cancellations++);
  @override
  Stream<Map<String, dynamic>> get messages => events.stream;
  @override
  Future<void> connect(String token) async {}
  @override
  Future<void> disconnect() async {}
  @override
  Future<void> sendMessage(Map<String, dynamic> message) async {}
}

class _RoomsApi extends WebexApis {
  _RoomsApi(_Mercury mercury)
      : super(logger: _QuietLogger(), mercuryClientFactory: (_) => mercury);
  int loads = 0;
  int pages = 0;
  bool hasMore = false;
  @override
  Future<Map<String, dynamic>> getRoomsFromLink(String nextLink) async {
    pages++;
    return {
      'items': [
        {
          'id': 'next-room',
          'title': 'Next page space',
          'type': 'group',
          'creatorId': 'person',
          'created': '2026-11-28T06:00:00Z',
        }
      ]
    };
  }

  @override
  Future<Map<String, dynamic>> getRooms({
    String? teamId,
    String? type,
    String? sortBy,
    int? max,
    String? search,
  }) async {
    loads++;
    return {
      if (hasMore) 'nextLink': 'https://webexapis.com/v1/rooms?cursor=next',
      'items': [
        {
          'id': 'room',
          'title': 'Space revision $loads',
          'type': 'group',
          'creatorId': 'person',
          'created': '2026-11-28T06:00:00Z',
        }
      ]
    };
  }
}

Widget _withSync(WebexApis api, Widget child) =>
    ChangeNotifierProvider<LocalUnread>(
      create: (_) => LocalUnread(api: api),
      child: BackgroundSyncScope(child: child),
    );

void main() {
  testWidgets('favorites outside the loaded REST page remain visible',
      (tester) async {
    app.maxItems = 20;
    final directory = await tester.runAsync(() async {
      final directory =
          await Directory.systemTemp.createTemp('webex-favorites-');
      Hive.init(directory.path);
      app.favoritesDatabase = await Hive.openBox('favorites');
      await app.favoritesDatabase!.put('saved', {
        'id': 'saved',
        'title': 'Saved elsewhere',
        'type': 'group',
        'creatorId': 'person',
        'created': '2026-11-28T06:00:00Z',
      });
      return directory;
    });
    final mercury = _Mercury();
    final api = _RoomsApi(mercury)..hasMore = true;
    final bloc = RoomsBloc(webexApis: api)..add(const LoadRooms());
    addTearDown(() async {
      await bloc.close();
      await mercury.events.close();
      await Hive.close();
      app.favoritesDatabase = null;
      await directory!.delete(recursive: true);
    });
    await tester.pumpWidget(Provider<WebexApis?>.value(
      value: api,
      child: BlocProvider<RoomsBloc>.value(
          value: bloc,
          child: _withSync(
              api,
              const MaterialApp(
                  home: Scaffold(body: RoomsPage(favoritesOnly: true))))),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Saved elsewhere'), findsOneWidget);
    expect(find.text('No favorites yet'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('blocked first page does not strand remaining room pages',
      (tester) async {
    app.maxItems = 20;
    final directory = await tester.runAsync(() async {
      final directory = await Directory.systemTemp.createTemp('webex-blocked-');
      Hive.init(directory.path);
      app.blockDatabase = await Hive.openBox('blocked');
      await app.blockDatabase!.put('room', true);
      return directory;
    });
    final mercury = _Mercury();
    final api = _RoomsApi(mercury)..hasMore = true;
    final bloc = RoomsBloc(webexApis: api)..add(const LoadRooms());
    addTearDown(() async {
      await bloc.close();
      await mercury.events.close();
      await Hive.close();
      app.blockDatabase = null;
      await directory!.delete(recursive: true);
    });
    await tester.pumpWidget(Provider<WebexApis?>.value(
      value: api,
      child: BlocProvider<RoomsBloc>.value(
          value: bloc,
          child: _withSync(
              api, const MaterialApp(home: Scaffold(body: RoomsPage())))),
    ));
    await tester.pumpAndSettle();
    expect(api.pages, 1);
    expect(find.text('Next page space'), findsOneWidget);
    expect(find.text('Load more spaces'), findsNothing);
    expect(find.text('No spaces yet'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'inbox coalesces live activity, resyncs readiness, cancels on dispose',
      (tester) async {
    app.maxItems = 20;
    final mercury = _Mercury();
    final api = _RoomsApi(mercury);
    final bloc = RoomsBloc(webexApis: api)..add(const LoadRooms());
    addTearDown(() async {
      await bloc.close();
      await mercury.events.close();
    });
    await tester.pumpWidget(Provider<WebexApis?>.value(
      value: api,
      child: BlocProvider<RoomsBloc>.value(
        value: bloc,
        child: _withSync(
            api, const MaterialApp(home: Scaffold(body: RoomsPage()))),
      ),
    ));
    await tester.pumpAndSettle();
    expect(api.loads, 1);
    final activity = <String, dynamic>{
      'data': {
        'eventType': 'conversation.activity',
        'activity': {
          'target': {'id': 'new-room'},
          'verb': 'post'
        },
      }
    };
    for (var i = 0; i < 5; i++) {
      mercury.events.add(activity);
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    expect(api.loads, 2,
        reason: 'A burst must trigger one authoritative reload');
    expect(find.text('Space revision 2'), findsOneWidget);
    mercury.events.add({'type': 'pong'});
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(api.loads, 2);
    mercury.events.add({
      'data': {'eventType': 'mercury.buffer_state'}
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    expect(api.loads, 3, reason: 'Reconnect must recover missed room updates');
    mercury.events.add(activity);
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    expect(mercury.cancellations, 1);
    expect(api.loads, 3,
        reason: 'Disposed inbox must cancel its pending refresh');
  });
}
