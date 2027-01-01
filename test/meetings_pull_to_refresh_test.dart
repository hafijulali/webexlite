import 'dart:async';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/logging/logging.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/meetings_page/bloc/meetings_bloc.dart';
import 'package:webexlite/screens/meetings_page/bloc/meetings_event.dart';
import 'package:webexlite/screens/meetings_page/bloc/meetings_state.dart';
import 'package:webexlite/screens/meetings_page/meetings_page.dart';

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
  Future<Map<String, dynamic>> Function(String) response =
      (_) async => {'items': []};
  @override
  Future<Map<String, dynamic>> getMeetingsFromLink(String link) {
    loads++;
    return response(link);
  }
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
    app.maxItems = 1;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => '/tmp');
  });
  for (final mode in [
    'empty',
    'short',
    'filtered empty',
    'error',
    'failed refresh'
  ]) {
    testWidgets('pull refreshes $mode meetings until API finishes',
        (tester) async {
      final now =
          DateTime.now().add(Duration(days: mode == 'filtered empty' ? 1 : 0));
      final items = mode == 'short' || mode == 'filtered empty'
          ? [
              {
                'id': 'test',
                'title': 'Test meeting',
                'start': now.toUtc().toIso8601String(),
                'end':
                    now.add(const Duration(hours: 1)).toUtc().toIso8601String()
              }
            ]
          : [];
      final api = _Api()
        ..response = (_) async {
          if (mode == 'error') throw StateError('offline');
          return {'items': items};
        };
      final bloc = MeetingsBloc(webexApis: api);
      addTearDown(bloc.close);
      await tester.pumpWidget(BlocProvider.value(
          value: bloc,
          child: MaterialApp(
              home: Scaffold(body: MeetingsPage(onGoToFirstPage: () {})))));
      await tester.pumpAndSettle();
      expect(api.loads, 1);
      final pending = Completer<Map<String, dynamic>>();
      addTearDown(() {
        if (!pending.isCompleted) pending.complete({'items': items});
      });
      api.response = (_) => pending.future;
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
    });
  }

  test('refresh waits for persistence and is coalesced', () async {
    final box = _PendingBox();
    app.meetingsDatabase = box;
    final api = _Api();
    final bloc = MeetingsBloc(webexApis: api);
    addTearDown(() async {
      if (!box.written.isCompleted) box.written.complete();
      await bloc.close();
      app.meetingsDatabase = null;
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
    expect(bloc.state, isA<MeetingsLoaded>());
  });

  test('refresh while close is in progress is ignored safely', () async {
    final pending = Completer<Map<String, dynamic>>();
    final api = _Api()..response = (_) => pending.future;
    final bloc = MeetingsBloc(webexApis: api);
    bloc.add(const LoadMeetings(forceRefresh: true));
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
    final api = _Api()..response = (_) => pending.future;
    final bloc = MeetingsBloc(webexApis: api);
    bloc.add(const LoadMeetings(forceRefresh: true));
    await Future<void>.delayed(Duration.zero);
    var completed = false;
    final joined = bloc.refresh().then((_) => completed = true);
    await Future<void>.delayed(Duration.zero);
    expect(api.loads, 1);
    expect(completed, isFalse);
    pending.complete({'items': []});
    await joined;
    expect(bloc.state, isA<MeetingsLoaded>());
    await bloc.close();
  });

  test(
      'closing releases pending refresh and superseded account discards result',
      () async {
    final api = _Api();
    final pending = Completer<Map<String, dynamic>>();
    api.response = (_) => pending.future;
    final bloc = MeetingsBloc(webexApis: api);
    final refreshing = bloc.refresh();
    await Future<void>.delayed(Duration.zero);
    final generation = app.currentAccountGeneration;
    app.currentAccountGeneration++;
    final closing = bloc.close();
    await refreshing;
    pending.complete({
      'items': [
        {'id': 'wrong-account'}
      ]
    });
    await closing;
    app.currentAccountGeneration = generation;
    await bloc.refresh();
    expect(bloc.state, isA<MeetingsLoading>());
  });

  test('refresh during pagination waits for fresh snapshot not old page',
      () async {
    final api = _Api()
      ..response = (_) async => {'items': [], 'nextLink': 'page-2'};
    final bloc = MeetingsBloc(webexApis: api);
    await bloc.refresh();
    final page = Completer<Map<String, dynamic>>();
    final fresh = Completer<Map<String, dynamic>>();
    api.response = (link) => link == 'page-2' ? page.future : fresh.future;
    bloc.add(const LoadMoreMeetings());
    await Future<void>.delayed(Duration.zero);
    var completed = false;
    final refresh = bloc.refresh().then((_) => completed = true);
    await Future<void>.delayed(Duration.zero);
    page.complete({
      'items': [
        {'id': 'old-page'}
      ]
    });
    await Future<void>.delayed(Duration.zero);
    expect(completed, isFalse);
    fresh.complete({'items': []});
    await refresh;
    expect((bloc.state as MeetingsLoaded).meetings, isEmpty);
    await bloc.close();
    await bloc.refresh();
  });
}
