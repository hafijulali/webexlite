import 'dart:async';

import 'package:flutter/material.dart';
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

class _PendingBox extends Fake implements Box<dynamic> {
  final written = Completer<void>();
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) => defaultValue;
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
