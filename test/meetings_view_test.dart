import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/logging/logging.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/theme/app_theme.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/meetings_page/bloc/meetings_bloc.dart';
import 'package:webexlite/screens/meetings_page/bloc/meetings_event.dart';
import 'package:webexlite/screens/meetings_page/bloc/meetings_state.dart';
import 'package:webexlite/screens/meetings_page/meeting_info_page/meeting_info_page.dart';
import 'package:webexlite/screens/meetings_page/meetings_page.dart';

class _QuietLogger implements PackerLogger {
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      invocation.memberName == #exportLogs
          ? Future<String>.value('')
          : Future<void>.value();
}

Map<String, dynamic> meeting(String id) {
  final tomorrow = DateTime.now().add(const Duration(days: 1));
  return {
    'id': id,
    'title': 'Meeting $id',
    'start': tomorrow.toUtc().toIso8601String(),
    'end': tomorrow.add(const Duration(hours: 1)).toUtc().toIso8601String(),
  };
}

class _Api extends WebexApis {
  _Api() : super(logger: _QuietLogger());
  int loads = 0;
  final cursors = <String>[];
  Map<String, dynamic> first = {
    'items': [meeting('first')],
    'nextLink': 'next-page',
  };
  Future<Map<String, dynamic>> Function(String) next = (_) async => {
        'items': [meeting('second')]
      };
  Future<Map<String, dynamic>> Function() details = () async => {};

  @override
  Future<Map<String, dynamic>> getMeetings({int max = 10}) async {
    loads++;
    return first;
  }

  @override
  Future<Map<String, dynamic>> getMeetingsFromLink(String link) {
    cursors.add(link);
    return next(link);
  }

  @override
  Future<Map<String, dynamic>> getMeeting(String id) => details();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Api api;

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            (_) async => Directory.systemTemp.path);
    api = _Api();
    app.maxItems = 1;
  });

  Future<MeetingsLoaded> load(MeetingsBloc bloc,
      {bool more = false, bool refresh = false}) async {
    final ready = bloc.stream
        .firstWhere((state) => state is MeetingsLoaded && !state.isLoadingMore);
    bloc.add(
        more ? const LoadMoreMeetings() : LoadMeetings(forceRefresh: refresh));
    return await ready.timeout(const Duration(seconds: 2)) as MeetingsLoaded;
  }

  test('pagination uses the next cursor and stops without a next link',
      () async {
    final bloc = MeetingsBloc(webexApis: api);
    try {
      await load(bloc);
      final result = await load(bloc, more: true);
      expect(api.loads, 1);
      expect(api.cursors, ['next-page']);
      expect(result.meetings.map((meeting) => meeting.id), ['first', 'second']);
      expect(result.hasMore, isFalse);
    } finally {
      await bloc.close();
    }
  });

  test('malformed next page exits loading and retains existing meetings',
      () async {
    final bloc = MeetingsBloc(webexApis: api);
    try {
      await load(bloc);
      api.next = (_) async => {'message': 'Unavailable'};
      final result = await load(bloc, more: true);
      expect(result.meetings.single.id, 'first');
      expect(result.isLoadingMore, isFalse);
      expect(api.cursors, ['next-page']);
    } finally {
      await bloc.close();
    }
  });

  test('expired cache is refreshed instead of reused forever', () async {
    final directory = await Directory.systemTemp.createTemp('meetings-cache-');
    MeetingsBloc? bloc;
    try {
      Hive.init(directory.path);
      app.meetingsDatabase = await Hive.openBox('meetings');
      await app.meetingsDatabase!.putAll({
        'meetings': [meeting('outdated')],
        'meetings_cached_at': DateTime.now()
            .subtract(const Duration(days: 2))
            .millisecondsSinceEpoch,
        'meetings_next_link': 'old-page',
      });
      bloc = MeetingsBloc(webexApis: api);
      final result = await load(bloc);
      expect(api.loads, 1);
      expect(result.meetings.single.id, 'first');
    } finally {
      await bloc?.close();
      await Hive.close();
      app.meetingsDatabase = null;
      await directory.delete(recursive: true);
    }
  });

  testWidgets('Today heading matches the filter and All reveals other days',
      (tester) async {
    final bloc = MeetingsBloc(webexApis: api);
    addTearDown(bloc.close);
    await tester.pumpWidget(BlocProvider.value(
      value: bloc,
      child: MaterialApp(
        theme: AppTheme.light,
        home: Scaffold(body: MeetingsPage(onGoToFirstPage: () {})),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text("Today's Meetings (0)"), findsOneWidget);
    expect(find.text('No Meetings Today'), findsOneWidget);
    await tester.tap(find.text('Show All (1)'));
    await tester.pumpAndSettle();
    expect(find.text('Meeting first'), findsOneWidget);
  });

  testWidgets('meeting filter controls fit a narrow screen with large text',
      (tester) async {
    tester.view.physicalSize = const Size(320, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    api.first = {
      'items': [meeting('first')]
    };
    final bloc = MeetingsBloc(webexApis: api);
    addTearDown(bloc.close);
    await tester.pumpWidget(BlocProvider.value(
      value: bloc,
      child: MaterialApp(
        theme: AppTheme.dark,
        builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(2)),
            child: child!),
        home: Scaffold(body: MeetingsPage(onGoToFirstPage: () {})),
      ),
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show All (1)'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('incomplete meeting details stop loading and offer retry',
      (tester) async {
    await tester.pumpWidget(Provider<WebexApis>.value(
      value: api,
      child: const MaterialApp(home: MeetingInfoPage(meetingId: 'first')),
    ));
    await tester.pump();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('Retry'), findsOneWidget);
    api.details = () async => meeting('first');
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('Meeting first'), findsOneWidget);
  });

  testWidgets('closing meeting details ignores a late successful response',
      (tester) async {
    final pending = Completer<Map<String, dynamic>>();
    api.details = () => pending.future;
    await tester.pumpWidget(Provider<WebexApis>.value(
      value: api,
      child: const MaterialApp(home: MeetingInfoPage(meetingId: 'first')),
    ));
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    pending.complete(meeting('first'));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
