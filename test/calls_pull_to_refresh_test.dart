import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/logging/logging.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/calls_page/bloc/calls_bloc.dart';
import 'package:webexlite/screens/calls_page/bloc/calls_event.dart';
import 'package:webexlite/screens/calls_page/bloc/calls_state.dart';
import 'package:webexlite/screens/calls_page/calls_page.dart';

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
  Future<Map<String, dynamic>> Function() response = () async => {'items': []};
  @override
  Future<Map<String, dynamic>> getCalls(
      {int max = 10, String? callType, String? before, String? after}) {
    loads++;
    return response();
  }
}

class _CallRecordProbe extends MapBase<String, dynamic> {
  _CallRecordProbe(this.row);

  final Map<String, dynamic> row;
  int fullReads = 0;

  @override
  Iterable<String> get keys {
    fullReads++;
    return row.keys;
  }

  @override
  bool containsKey(Object? key) => row.containsKey(key);

  @override
  dynamic operator [](Object? key) => row[key];

  @override
  void operator []=(String key, dynamic value) => row[key] = value;

  @override
  dynamic remove(Object? key) => row.remove(key);

  @override
  void clear() => row.clear();
}

class _PendingBox extends Fake implements Box<dynamic> {
  final written = Completer<void>();
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) => defaultValue;
  @override
  Future<void> flush() async {}

  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) => written.future;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => '/tmp');
  });
  for (final mode in ['empty', 'short', 'error', 'failed refresh']) {
    testWidgets('pull refreshes $mode calls until API finishes',
        (tester) async {
      final api = _Api();
      final items = mode == 'short'
          ? [
              {
                'type': 'placed',
                'name': 'Test caller',
                'privacyEnabled': false,
                'time': '2026-01-01T00:00:00Z'
              }
            ]
          : [];
      api.response = () async {
        if (mode == 'error') throw StateError('offline');
        return {'items': items};
      };
      final bloc = CallsBloc(webexApis: api);
      addTearDown(bloc.close);
      await tester.pumpWidget(BlocProvider.value(
          value: bloc,
          child: MaterialApp(
              home: Scaffold(body: CallsPage(onGoToFirstPage: () {})))));
      await tester.pumpAndSettle();
      expect(api.loads, 1);
      final pending = Completer<Map<String, dynamic>>();
      addTearDown(() {
        if (!pending.isCompleted) pending.complete({'items': items});
      });
      api.response = () => pending.future;
      await tester.drag(find.byType(Scrollable).last, const Offset(0, 400));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(api.loads, 2);
      expect(find.byType(RefreshProgressIndicator), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(RefreshProgressIndicator), findsOneWidget);
      if (mode == 'failed refresh') {
        pending.completeError(StateError('offline'));
      } else {
        pending.complete({'items': items});
      }
      await tester.pumpAndSettle();
      expect(find.byType(RefreshProgressIndicator), findsNothing);
      expect(bloc.state, isA<CallsLoaded>());
    });
  }

  for (final persist in [false, true]) {
    test('offscreen REST calls are modeled only on demand (cache: $persist)',
        () async {
      final directory = persist
          ? await Directory.systemTemp.createTemp('calls-demand-')
          : null;
      if (directory != null) {
        Hive.init(directory.path);
        app.callsDatabase = await Hive.openBox<dynamic>('calls');
        addTearDown(() async {
          app.callsDatabase = null;
          await Hive.close();
          await directory.delete(recursive: true);
        });
      }
      Map<String, dynamic> row(int i) => {
            'id': 'call-$i',
            'name': 'Caller $i',
            'created': DateTime.utc(2026, 1, 2)
                .subtract(Duration(minutes: i))
                .toIso8601String(),
            if (i == 20) 'duration': 'invalid model field',
          };
      final offscreen = _CallRecordProbe(row(21));
      final api = _Api();
      api.response = () async => {
            'items': [offscreen, for (var i = 20; i >= 0; i--) row(i)],
          };
      final bloc = CallsBloc(webexApis: api);
      addTearDown(bloc.close);
      await bloc.refresh();
      final initial = bloc.state as CallsLoaded;
      expect(initial.calls.map((call) => call.id),
          List.generate(20, (i) => 'call-$i'));
      expect(initial.hasMore, isTrue);
      expect(offscreen.fullReads, 0);
      final paged = bloc.stream
          .firstWhere((state) => state is CallsLoaded && !state.isLoadingMore);
      bloc.add(const LoadMoreCalls());
      final afterDemand =
          await paged.timeout(const Duration(seconds: 3)) as CallsLoaded;
      expect(afterDemand.calls.map((call) => call.id),
          [...initial.calls.map((call) => call.id), 'call-21']);
      expect(afterDemand.hasMore, isFalse);
      if (!persist) expect(offscreen.fullReads, greaterThan(0));
      expect(api.loads, 1);
    });
  }

  test('pull coalesces requests and waits for persistence', () async {
    final box = _PendingBox();
    app.callsDatabase = box;
    final api = _Api();
    final bloc = CallsBloc(webexApis: api);
    addTearDown(() async {
      if (!box.written.isCompleted) box.written.complete();
      await bloc.close();
      app.callsDatabase = null;
    });
    final first = bloc.refresh();
    expect(identical(first, bloc.refresh()), isTrue);
    var completed = false;
    first.then((_) => completed = true);
    await Future<void>.delayed(Duration.zero);
    expect(api.loads, 1);
    expect(completed, isFalse);
    box.written.complete();
    await first;
    expect(completed, isTrue);
    expect(bloc.state, isA<CallsLoaded>());
  });

  test('refresh while close is in progress is ignored safely', () async {
    final pending = Completer<Map<String, dynamic>>();
    final api = _Api()..response = () => pending.future;
    final bloc = CallsBloc(webexApis: api);
    bloc.add(const LoadCalls(forceRefresh: true));
    await Future<void>.delayed(Duration.zero);
    final closing = bloc.close();
    try {
      await bloc.refresh();
      expect(api.loads, 1);
    } finally {
      pending.complete({'items': []});
      await closing;
    }
  });

  test('pull joins an already running background load', () async {
    final pending = Completer<Map<String, dynamic>>();
    final api = _Api()..response = () => pending.future;
    final bloc = CallsBloc(webexApis: api);
    bloc.add(const LoadCalls(forceRefresh: true));
    await Future<void>.delayed(Duration.zero);
    var completed = false;
    final joined = bloc.refresh().then((_) => completed = true);
    await Future<void>.delayed(Duration.zero);
    expect(api.loads, 1);
    expect(completed, isFalse);
    pending.complete({'items': []});
    await joined;
    expect(bloc.state, isA<CallsLoaded>());
    await bloc.close();
  });

  test('refresh during a fresh legacy cache read still makes a request',
      () async {
    final directory = await Directory.systemTemp.createTemp('calls-refresh-');
    Hive.init(directory.path);
    final box = app.callsDatabase = await Hive.openBox<dynamic>('calls');
    final api = _Api();
    final bloc = CallsBloc(webexApis: api);
    addTearDown(() async {
      await bloc.close();
      app.callsDatabase = null;
      await Hive.close();
      await directory.delete(recursive: true);
    });
    await box.putAll({
      'calls_history_schema': 1,
      'calls_cached_at': DateTime.now()
          .subtract(const Duration(hours: 23))
          .millisecondsSinceEpoch,
      'calls': [],
    });
    bloc.add(const LoadCalls());
    await bloc.refresh();
    expect(api.loads, 1);
    expect(bloc.state, isA<CallsLoaded>());
  });

  test('closing releases a pending refresh without late state', () async {
    final api = _Api();
    final pending = Completer<Map<String, dynamic>>();
    api.response = () => pending.future;
    final bloc = CallsBloc(webexApis: api);
    final refreshing = bloc.refresh();
    await Future<void>.delayed(Duration.zero);
    final closing = bloc.close();
    await refreshing;
    pending.complete({'items': []});
    await closing;
    await bloc.refresh();
    expect(bloc.state, isA<CallsLoading>());
  });

  test('refresh future waits through failure and ignores superseded account',
      () async {
    final api = _Api();
    final pending = Completer<Map<String, dynamic>>();
    api.response = () => pending.future;
    final bloc = CallsBloc(webexApis: api);
    var completed = false;
    final refresh = bloc.refresh().then((_) => completed = true);
    await Future<void>.delayed(Duration.zero);
    expect(completed, isFalse);
    final oldGeneration = app.currentAccountGeneration;
    app.currentAccountGeneration++;
    pending.completeError(StateError('offline'));
    await refresh;
    expect(bloc.state, isA<CallsLoading>());
    app.currentAccountGeneration = oldGeneration;
    await bloc.close();
    await bloc.refresh();
  });
}
