import 'dart:async';
import 'dart:io';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/logging/logging.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexapis/core/apiexception.dart';
import 'package:webexapis/routes/calls/api.dart';
import 'package:webexlite/core/theme/app_theme.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/core/services/history_snapshot_pages.dart';
import 'package:webexlite/core/services/history_storage.dart';
import 'package:webexlite/screens/calls_page/bloc/calls_bloc.dart';
import 'package:webexlite/screens/calls_page/bloc/calls_event.dart';
import 'package:webexlite/screens/calls_page/bloc/calls_state.dart';
import 'package:webexlite/screens/calls_page/calls_page.dart';
import 'package:webexlite/screens/login_page/login_gateway.dart';

Map<String, dynamic> record(int index) => {
      'type': ['placed', 'received', 'missed'][index % 3],
      'name': 'Caller $index',
      'number': '+1222555$index',
      'privacyEnabled': index == 1,
      'time': DateTime.utc(2026, 11, 28, 12)
          .subtract(Duration(minutes: index))
          .toIso8601String(),
    };

class _Logger implements PackerLogger {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.memberName == #exportLogs
          ? Future<String>.value('')
          : Future<void>.value();
}

class _Api extends WebexApis {
  _Api() : super(logger: _Logger());
  int loads = 0;
  Future<Map<String, dynamic>> Function() response = () async => {
        'items': List.generate(3, record),
      };

  @override
  Future<Map<String, dynamic>> getCalls({
    int max = 10,
    String? callType,
    String? before,
    String? after,
  }) {
    loads++;
    return response();
  }
}

class _GatedCallsPage extends Fake implements Box<dynamic> {
  _GatedCallsPage(this.box, this.pageKey);

  final Box<dynamic> box;
  final String pageKey;
  final entered = Completer<void>();
  final resumeRead = Completer<void>();

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) {
    if (key != pageKey) return box.get(key, defaultValue: defaultValue);
    entered.complete();
    return resumeRead.future.then((_) => box.get(key));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Api api;

  test('OAuth requests the permission required by Call Controls GET APIs', () {
    expect(WebexLoginGateway.scopes, contains('spark:calls_read'));
  });

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => Directory.systemTemp.path);
    api = _Api();
    app.maxItems = 1;
  });

  Future<CallsLoaded> load(CallsBloc bloc) async {
    final ready = bloc.stream.firstWhere((state) => state is CallsLoaded);
    bloc.add(const LoadCalls());
    return await ready.timeout(const Duration(seconds: 2)) as CallsLoaded;
  }

  test('documented history records are not discarded or treated as pages',
      () async {
    final bloc = CallsBloc(webexApis: api);
    try {
      final state = await load(bloc);
      expect(state.calls, hasLength(3));
      expect(state.hasMore, isFalse);
      bloc.add(const LoadMoreCalls());
      await Future<void>.delayed(Duration.zero);
      expect(api.loads, 1);
    } finally {
      await bloc.close();
    }
  });

  test('fresh saved calls open one page and scroll without REST', () async {
    final directory = await Directory.systemTemp.createTemp('calls-pages-');
    Hive.init(directory.path);
    final box = await Hive.openBox<dynamic>('calls');
    app.callsDatabase = box;
    final pages = HistorySnapshotPages(
        HistoryCache(() async => box, isCurrent: () => true), 'calls');
    final bloc = CallsBloc(webexApis: api);
    try {
      await pages.write(List.generate(41, record),
          {'fetchedAt': DateTime.now().millisecondsSinceEpoch},
          isCurrent: () => true);
      expect((await load(bloc)).calls, hasLength(20));
      for (final expected in [40, 41]) {
        final next = bloc.stream.firstWhere(
            (state) => state is CallsLoaded && state.calls.length == expected);
        bloc.add(const LoadMoreCalls());
        await next.timeout(const Duration(seconds: 2));
      }
      expect(api.loads, 0);
      expect((bloc.state as CallsLoaded).hasMore, isFalse);
    } finally {
      await bloc.close();
      app.callsDatabase = null;
      await Hive.close();
      await directory.delete(recursive: true);
    }
  });

  test('a fresh load cannot orphan in-flight saved call pagination', () async {
    final directory = await Directory.systemTemp.createTemp('call-race-');
    Hive.init(directory.path);
    final box = await Hive.openBox<dynamic>('calls');
    final pages = HistorySnapshotPages(
        HistoryCache(() async => box, isCurrent: () => true), 'calls');
    final index = await pages.write(List.generate(41, record),
        {'fetchedAt': DateTime.now().millisecondsSinceEpoch},
        isCurrent: () => true);
    final gated = _GatedCallsPage(box, index.keys[1]);
    app.callsDatabase = gated;
    final bloc = CallsBloc(webexApis: api);
    try {
      expect((await load(bloc)).calls, hasLength(20));
      bloc.add(const LoadMoreCalls());
      await gated.entered.future.timeout(const Duration(seconds: 2));
      bloc.add(const LoadCalls());
      await Future<void>.delayed(Duration.zero);
      final saved = bloc.stream.firstWhere(
          (state) => state is CallsLoaded && state.calls.length == 40);
      gated.resumeRead.complete();
      await saved.timeout(const Duration(seconds: 2));
      expect((bloc.state as CallsLoaded).isLoadingMore, isFalse);
      expect(api.loads, 0);
    } finally {
      if (!gated.resumeRead.isCompleted) gated.resumeRead.complete();
      await bloc.close();
      app.callsDatabase = null;
      await Hive.close();
      await directory.delete(recursive: true);
    }
  });

  test('old history cache is refreshed once to repair discarded records',
      () async {
    final directory = await Directory.systemTemp.createTemp('calls-cache-');
    CallsBloc? bloc;
    try {
      Hive.init(directory.path);
      app.callsDatabase = await Hive.openBox('calls');
      await app.callsDatabase!.put('calls', <dynamic>[]);
      bloc = CallsBloc(webexApis: api);
      final state = await load(bloc);
      expect(api.loads, 1);
      expect(state.calls, hasLength(3));
      await bloc.close();
      bloc = CallsBloc(webexApis: api);
      expect((await load(bloc)).calls, hasLength(3));
      expect(api.loads, 1);
    } finally {
      await bloc?.close();
      await Hive.close();
      app.callsDatabase = null;
      await directory.delete(recursive: true);
    }
  });

  for (final empty in [false, true]) {
    test('expired ${empty ? 'empty' : 'populated'} calls stay visible offline',
        () async {
      final directory = await Directory.systemTemp.createTemp('calls-stale-');
      CallsBloc? bloc;
      final response = Completer<Map<String, dynamic>>();
      try {
        Hive.init(directory.path);
        app.callsDatabase = await Hive.openBox('calls');
        await app.callsDatabase!.putAll({
          'calls': empty ? <dynamic>[] : [record(0)],
          'calls_cached_at': 0,
          'calls_history_schema': 1,
        });
        api.response = () => response.future;
        bloc = CallsBloc(webexApis: api);
        bloc.add(const LoadCalls());
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(bloc.state, isA<CallsLoaded>());
        expect((bloc.state as CallsLoaded).calls.length, empty ? 0 : 1);
        expect((bloc.state as CallsLoaded).isRefreshing, isTrue);
        expect((bloc.state as CallsLoaded).isStale, isTrue);
        bloc.add(const LoadCalls(forceRefresh: true));
        await Future<void>.delayed(Duration.zero);
        expect(api.loads, 1);
        response.completeError(StateError('offline'));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(bloc.state, isA<CallsLoaded>());
        expect((bloc.state as CallsLoaded).calls.length, empty ? 0 : 1);
        expect((bloc.state as CallsLoaded).refreshError, isNotNull);
        expect((bloc.state as CallsLoaded).isRefreshing, isFalse);
      } finally {
        if (!response.isCompleted) response.complete({'items': <dynamic>[]});
        await bloc?.close();
        await Hive.close();
        app.callsDatabase = null;
        await directory.delete(recursive: true);
      }
    });
  }

  for (final problem in [
    'index shape',
    'metadata',
    'missing page',
    'empty page',
    'malformed row',
  ]) {
    test('calls with $problem use retained legacy history offline', () async {
      final directory =
          await Directory.systemTemp.createTemp('calls-fallback-');
      Hive.init(directory.path);
      final box = await Hive.openBox<dynamic>('calls');
      app.callsDatabase = box;
      const page = 'calls.page.v2:0:0';
      await box.putAll({
        'calls': [record(0)],
        'calls_cached_at': 0,
        'calls_history_schema': 1,
        'calls.index.v2': {
          'bank': 0,
          'keys': problem == 'index shape' ? 'bad index' : [page],
          'metadata': {'fetchedAt': problem == 'metadata' ? 'bad time' : 0},
        },
        if (problem != 'missing page')
          page: problem == 'empty page'
              ? []
              : problem == 'malformed row'
                  ? [false]
                  : [record(1)],
      });
      api.response = () async => throw StateError('offline');
      final bloc = CallsBloc(webexApis: api);
      try {
        await bloc.refresh();
        final saved = bloc.state as CallsLoaded;
        expect(saved.calls.single.name, 'Caller 0');
        expect(saved.hasMore, isFalse);
        expect(saved.refreshError, isNotNull);
        expect(api.loads, 1);
        expect(box.get('calls'), [record(0)]);
      } finally {
        await bloc.close();
        app.callsDatabase = null;
        await Hive.close();
        await directory.delete(recursive: true);
      }
    });
  }

  test('call history survives a cache write failure', () async {
    final directory = await Directory.systemTemp.createTemp('calls-write-');
    CallsBloc? bloc;
    final response = Completer<Map<String, dynamic>>();
    try {
      Hive.init(directory.path);
      app.callsDatabase = await Hive.openBox('calls');
      api.response = () => response.future;
      bloc = CallsBloc(webexApis: api);
      bloc.add(const LoadCalls());
      await Future<void>.delayed(Duration.zero);
      await app.callsDatabase!.close();
      response.complete({
        'items': [record(0)]
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(bloc.state, isA<CallsLoaded>());
      expect((bloc.state as CallsLoaded).calls.single.name, 'Caller 0');
      expect((bloc.state as CallsLoaded).refreshError, contains('offline use'));
    } finally {
      if (!response.isCompleted) response.complete({'items': <dynamic>[]});
      await bloc?.close();
      await Hive.close();
      app.callsDatabase = null;
      await directory.delete(recursive: true);
    }
  });

  for (final invalidation in ['restore', 'api']) {
    test('held call response is ignored after $invalidation invalidation',
        () async {
      final published = app.activeWebexApi.value;
      final response = Completer<Map<String, dynamic>>();
      CallsBloc? bloc;
      try {
        app.activeWebexApi.value = api;
        bloc = CallsBloc(webexApis: api);
        await load(bloc);
        api.response = () => response.future;
        bloc.add(const LoadCalls(forceRefresh: true));
        await Future<void>.delayed(Duration.zero);
        if (invalidation == 'restore') {
          app.databaseRestoreInProgress.value = true;
        }
        if (invalidation == 'api') app.activeWebexApi.value = null;
        response.complete({
          'items': [record(9)]
        });
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect((bloc.state as CallsLoaded).calls.first.name, 'Caller 0');
      } finally {
        if (!response.isCompleted) response.complete({'items': <dynamic>[]});
        await bloc?.close();
        app.databaseRestoreInProgress.value = false;
        app.activeWebexApi.value = published;
      }
    });
  }

  testWidgets('Calls shows party, type and time while respecting privacy',
      (tester) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bloc = CallsBloc(webexApis: api);
    addTearDown(bloc.close);
    await tester.pumpWidget(BlocProvider.value(
      value: bloc,
      child: MaterialApp(
        theme: AppTheme.dark,
        builder: (context, child) => MediaQuery(
          data:
              MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(2)),
          child: child!,
        ),
        home: Scaffold(body: CallsPage(onGoToFirstPage: () {})),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Caller 0'), findsOneWidget);
    expect(find.text('Private caller'), findsOneWidget);
    expect(find.text('Caller 1'), findsNothing);
    expect(find.textContaining('+12225551'), findsNothing);
    expect(find.textContaining('Outgoing call'), findsOneWidget);
    expect(find.textContaining('Incoming call'), findsOneWidget);
    expect(find.textContaining('Missed call'), findsOneWidget);
    expect(find.textContaining('N/A'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'refresh failure keeps calls and entitlement retry usable at large text',
      (tester) async {
    tester.view.physicalSize = const Size(320, 500);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final bloc = CallsBloc(webexApis: api);
    addTearDown(bloc.close);
    await tester.pumpWidget(BlocProvider.value(
      value: bloc,
      child: MaterialApp(
        builder: (context, child) => MediaQuery(
          data:
              MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(2)),
          child: child!,
        ),
        home: Scaffold(body: CallsPage(onGoToFirstPage: () {})),
      ),
    ));
    await tester.pumpAndSettle();
    api.response = () async => throw CallHistoryAuthorizationException(
        'Webex did not authorize your account to read call history (HTTP 400, code 9601). '
        'Ask your Webex administrator to verify your Webex Calling Multi Tenant license '
        'and Calling service provisioning in Control Hub. The integration also needs spark:calls_read.');
    bloc.add(const LoadCalls(forceRefresh: true));
    await tester.pumpAndSettle();
    expect(find.text('Caller 0'), findsOneWidget);
    expect(find.textContaining('code 9601'), findsOneWidget);
    expect(find.text('Check access again'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a stale call list scrolls to row 21 after REST fails',
      (tester) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.runAsync(() async {
      final directory = await Directory.systemTemp.createTemp('calls-scroll-');
      addTearDown(() async {
        app.callsDatabase = null;
        await Hive.close();
        await directory.delete(recursive: true);
      });
      Hive.init(directory.path);
      final box = await Hive.openBox<dynamic>('calls');
      app.callsDatabase = box;
      final pages = HistorySnapshotPages(
          HistoryCache(() async => box, isCurrent: () => true), 'calls');
      await pages.write(List.generate(21, record), {'fetchedAt': 0},
          isCurrent: () => true);
    });

    api.response = () async => throw StateError('offline');
    final bloc = CallsBloc(webexApis: api);
    addTearDown(bloc.close);
    await tester.pumpWidget(BlocProvider.value(
      value: bloc,
      child: MaterialApp(
        home: Scaffold(body: CallsPage(onGoToFirstPage: () {})),
      ),
    ));
    await tester.pumpAndSettle();
    final offline = bloc.state as CallsLoaded;
    expect(offline.calls, hasLength(20));
    expect(offline.isStale, isTrue);
    expect(offline.refreshError, isNotNull);
    expect(offline.hasMore, isTrue);

    final lastCall = find.text('Caller 20');
    expect(lastCall, findsNothing);
    await tester.scrollUntilVisible(
      lastCall,
      250,
      scrollable: find.descendant(
          of: find.byType(ListView), matching: find.byType(Scrollable)),
    );
    await tester.pumpAndSettle();
    expect(lastCall.hitTestable(), findsOneWidget);
    final scrolled = bloc.state as CallsLoaded;
    expect(scrolled.calls, hasLength(21));
    expect(scrolled.hasMore, isFalse);
    expect(scrolled.refreshError, offline.refreshError);
    expect(api.loads, 1);
  });

  testWidgets('HTTP 400 guidance and tracking ID fit without empty success',
      (tester) async {
    tester.view.physicalSize = const Size(320, 500);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    api.response = () async => throw ApiException(
        'Webex rejected the call history request (HTTP 400). '
            'Ask your administrator to verify Webex Calling Multi Tenant '
            'access and the spark:calls_read permission. This API does not '
            'provide UCM or Dedicated Instance call history. If access '
            'changed, sign in again.\nWebex tracking ID: ROUTER_test-123',
        'Calls');
    final bloc = CallsBloc(webexApis: api);
    addTearDown(bloc.close);
    await tester.pumpWidget(BlocProvider.value(
      value: bloc,
      child: MaterialApp(
        builder: (context, child) => MediaQuery(
          data:
              MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(2)),
          child: child!,
        ),
        home: Scaffold(body: CallsPage(onGoToFirstPage: () {})),
      ),
    ));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.textContaining('HTTP 400'), findsOneWidget);
    expect(find.textContaining('Webex tracking ID: ROUTER_test-123'),
        findsOneWidget);
    expect(find.text('No recent calls'), findsNothing);
    expect(bloc.state, isA<CallsError>());
    final retry = find.text('Retry');
    await tester.ensureVisible(retry);
    api.response = () async => {
          'items': [record(0)]
        };
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(find.text('Caller 0'), findsOneWidget);
  });

  testWidgets('9601 authorization rejection asks for access correction',
      (tester) async {
    tester.view.physicalSize = const Size(320, 500);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    api.response = () async => throw CallHistoryAuthorizationException(
        'Webex did not authorize your account to read call history '
        '(HTTP 400, code 9601). Ask your Webex administrator to verify '
        'your Webex Calling Multi Tenant license and Calling service '
        'provisioning in Control Hub. The integration also needs '
        'spark:calls_read; OAuth permission alone does not enable '
        'Calling. UCM and Dedicated Instance history are not available '
        'through this API. After access is corrected, sign in again '
        'and check access again.\nWebex tracking ID: CXAPI_test-123');
    final bloc = CallsBloc(webexApis: api);
    addTearDown(bloc.close);
    await tester.pumpWidget(BlocProvider.value(
      value: bloc,
      child: MaterialApp(
        builder: (context, child) => MediaQuery(
          data:
              MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(2)),
          child: child!,
        ),
        home: Scaffold(body: CallsPage(onGoToFirstPage: () {})),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Call history access not authorized'), findsOneWidget);
    expect(find.textContaining('code 9601'), findsOneWidget);
    expect(find.text('Retry'), findsNothing);
    expect(find.text('No recent calls'), findsNothing);
    expect(bloc.state, isA<CallsError>());
    expect(tester.takeException(), isNull);
    final checkAccess = find.text('Check access again');
    await tester.ensureVisible(checkAccess);
    api.response = () async => {
          'items': [record(0)]
        };
    await tester.tap(checkAccess);
    await tester.pumpAndSettle();
    expect(find.text('Caller 0'), findsOneWidget);
  });
}
