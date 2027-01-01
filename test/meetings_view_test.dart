import 'dart:async';
import 'dart:io';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/logging/logging.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/theme/app_theme.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/calls_page/bloc/calls_bloc.dart';
import 'package:webexlite/screens/calls_page/calls_page.dart';
import 'package:webexlite/screens/meetings_page/bloc/meetings_bloc.dart';
import 'package:webexlite/screens/meetings_page/bloc/meetings_event.dart';
import 'package:webexlite/screens/meetings_page/bloc/meetings_state.dart';
import 'package:webexlite/screens/meetings_page/meeting_info_page/meeting_info_page.dart';
import 'package:webexlite/screens/meetings_page/meetings_page.dart';

class _ObservedHistoryBox extends Fake implements Box<dynamic> {
  final _values = <dynamic, dynamic>{};
  var reads = 0;
  var writes = 0;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) {
    reads++;
    return _values[key] ?? defaultValue;
  }

  @override
  bool containsKey(dynamic key) => _values.containsKey(key);

  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) async {
    writes++;
    _values.addAll(entries);
  }

  @override
  Future<void> flush() async {}
}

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
  int callsLoads = 0;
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
    if (Uri.parse(link).queryParameters['meetingType'] == 'scheduledMeeting') {
      loads++;
      return Future.value(first);
    }
    cursors.add(link);
    return next(link);
  }

  @override
  Future<Map<String, dynamic>> getCalls({
    int max = 10,
    String? callType,
    String? before,
    String? after,
  }) async {
    callsLoads++;
    return {'items': []};
  }

  @override
  Future<Map<String, dynamic>> getMeeting(String id) => details();
}

class _UnwritableMeetingsBox extends Fake implements Box<dynamic> {
  _UnwritableMeetingsBox([this.entries = const {}]);
  final Map<dynamic, dynamic> entries;
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      entries[key] ?? defaultValue;
  @override
  bool containsKey(dynamic key) => entries.containsKey(key);
  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) async =>
      throw StateError('disk full');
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
    final ready = bloc.stream.firstWhere((state) =>
        state is MeetingsLoaded && !state.isLoadingMore && !state.isRefreshing);
    bloc.add(
        more ? const LoadMoreMeetings() : LoadMeetings(forceRefresh: refresh));
    return await ready.timeout(const Duration(seconds: 2)) as MeetingsLoaded;
  }

  Map<String, dynamic> todayMeeting(String id, {DateTime? start}) {
    final now = DateTime.now();
    final date = start ?? DateTime(now.year, now.month, now.day, 12);
    return {
      ...meeting(id),
      'start': date.toUtc().toIso8601String(),
      'end': date.add(const Duration(hours: 1)).toUtc().toIso8601String(),
    };
  }

  Future<MeetingsBloc> mountMeetings(WidgetTester tester,
      {bool settle = true}) async {
    final bloc = MeetingsBloc(webexApis: api);
    addTearDown(bloc.close);
    await tester.pumpWidget(BlocProvider.value(
      value: bloc,
      child: MaterialApp(
        theme: AppTheme.light,
        home: Scaffold(body: MeetingsPage(onGoToFirstPage: () {})),
      ),
    ));
    if (settle) {
      await tester.pumpAndSettle();
    } else {
      await tester.pump();
      await tester.pump();
    }
    return bloc;
  }

  testWidgets('IndexedStack tabs load Calls and Meetings only while visible',
      (tester) async {
    final activeTab = ValueNotifier(0);
    final meetingsCache = _ObservedHistoryBox();
    final callsCache = _ObservedHistoryBox();
    app.meetingsDatabase = meetingsCache;
    app.callsDatabase = callsCache;
    addTearDown(() {
      app.meetingsDatabase = null;
      app.callsDatabase = null;
    });
    final meetings = MeetingsBloc(webexApis: api);
    final calls = CallsBloc(webexApis: api);
    addTearDown(activeTab.dispose);
    addTearDown(meetings.close);
    addTearDown(calls.close);

    await tester.pumpWidget(MultiBlocProvider(
      providers: [
        BlocProvider.value(value: meetings),
        BlocProvider.value(value: calls),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder<int>(
            valueListenable: activeTab,
            builder: (context, tab, _) => IndexedStack(
              index: tab,
              children: [
                const SizedBox.expand(),
                MeetingsPage(onGoToFirstPage: () {}, visible: tab == 1),
                CallsPage(onGoToFirstPage: () {}, visible: tab == 2),
              ],
            ),
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(api.callsLoads, 0);
    expect(api.loads, 0);
    expect(api.cursors, isEmpty);
    expect((callsCache.reads, meetingsCache.reads), (0, 0));
    expect((callsCache.writes, meetingsCache.writes), (0, 0));

    activeTab.value = 1;
    await tester.pumpAndSettle();
    expect(api.callsLoads, 0);
    expect(api.loads, 1);
    expect(api.cursors, ['next-page']);

    activeTab.value = 2;
    await tester.pumpAndSettle();
    expect(api.callsLoads, 1);
    expect(api.loads, 1);

    activeTab.value = 0;
    await tester.pump();
    final reads = (callsCache.reads, meetingsCache.reads);
    final writes = (callsCache.writes, meetingsCache.writes);
    expect(reads.$1, greaterThan(0));
    expect(reads.$2, greaterThan(0));
    await tester.pump(const Duration(minutes: 61));
    await tester.pumpAndSettle();
    expect(api.callsLoads, 1);
    expect(api.loads, 1);
    expect(api.cursors, ['next-page']);
    expect((callsCache.reads, meetingsCache.reads), reads);
    expect((callsCache.writes, meetingsCache.writes), writes);
  });

  testWidgets('Today finds all seven meetings across later pages',
      (tester) async {
    api.first = {
      'items': [todayMeeting('0')],
      'nextLink': 'page-1',
    };
    api.next = (link) async => {
          'items': [
            for (var i = link == 'page-1' ? 1 : 4;
                i < (link == 'page-1' ? 4 : 7);
                i++)
              todayMeeting('$i')
          ],
          if (link == 'page-1') 'nextLink': 'page-2',
        };
    final bloc = await mountMeetings(tester);
    expect(api.cursors, ['page-1', 'page-2']);
    expect(find.text("Today's Meetings (7)"), findsOneWidget);
    expect((bloc.state as MeetingsLoaded).meetings, hasLength(7));
    expect(find.text('All Meetings'), findsNothing);
  });

  testWidgets('Today continues paging fresh API rows when persistence fails',
      (tester) async {
    final previous = app.meetingsDatabase;
    app.meetingsDatabase = _UnwritableMeetingsBox();
    addTearDown(() => app.meetingsDatabase = previous);
    api.first = {
      'items': [meeting('tomorrow')],
      'nextLink': 'next-page'
    };
    api.next = (_) async => {
          'items': [todayMeeting('today')]
        };
    final bloc = await mountMeetings(tester, settle: false);
    await tester.pump();
    expect(api.cursors, ['next-page']);
    await tester.pumpAndSettle();
    expect(find.text('Meeting today'), findsOneWidget);
    expect(find.textContaining('could not be saved'), findsOneWidget);
    expect((bloc.state as MeetingsLoaded).hasMore, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'offline refresh retains meetings without pretending pagination is running',
      (tester) async {
    final previous = app.meetingsDatabase;
    addTearDown(() => app.meetingsDatabase = previous);
    final now = DateTime.now();
    app.meetingsDatabase = _UnwritableMeetingsBox({
      'meetings': [todayMeeting('saved')],
      'meetings_cached_at': 0,
      'meetings_query_version': 1,
      'meetings_query_day':
          DateTime(now.year, now.month, now.day).toIso8601String(),
      'meetings_next_link': 'next-page',
    });
    api.first = {'items': 'malformed'};
    await mountMeetings(tester, settle: false);
    await tester.pump();
    expect(find.text('Meeting saved'), findsOneWidget);
    expect(find.textContaining('Could not load meetings'), findsOneWidget);
    expect(find.text('Checking remaining meetings…'), findsNothing);
    expect(api.cursors, isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final empty in [false, true]) {
    testWidgets('Today scans past a first page without matches empty=$empty',
        (tester) async {
      api.first = {
        'items': [if (!empty) meeting('tomorrow')],
        'nextLink': 'next-page',
      };
      api.next = (_) async => {
            'items': [todayMeeting('found')]
          };
      await mountMeetings(tester);
      expect(api.cursors, ['next-page']);
      expect(find.text("Today's Meetings (1)"), findsOneWidget);
      expect(find.text('Meeting found'), findsOneWidget);
      expect(find.text('No Meetings Today'), findsNothing);
    });
  }

  testWidgets('Today scans later pages even when its list fills the viewport',
      (tester) async {
    api.first = {
      'items': [for (var i = 0; i < 20; i++) todayMeeting('$i')],
      'nextLink': 'next-page',
    };
    api.next = (_) async => {
          'items': [todayMeeting('later')]
        };
    await mountMeetings(tester);
    expect(api.cursors, ['next-page']);
    expect(find.text("Today's Meetings (21)"), findsOneWidget);
  });

  testWidgets('Today page failure preserves rows and waits for explicit retry',
      (tester) async {
    api.first = {
      'items': [todayMeeting('first')],
      'nextLink': 'next-page',
    };
    var fail = true;
    api.next = (_) async {
      if (fail) {
        throw StateError('offline');
      }
      return {
        'items': [todayMeeting('second')]
      };
    };
    await mountMeetings(tester);
    expect(find.text('Meeting first'), findsOneWidget);
    expect(find.text('Retry loading meetings'), findsOneWidget);
    expect(find.text('Some meetings may still be missing.'), findsOneWidget);
    await tester.pump(const Duration(seconds: 30));
    expect(api.cursors, ['next-page']);
    fail = false;
    await tester.tap(find.text('Retry loading meetings'));
    await tester.pumpAndSettle();
    expect(api.cursors, ['next-page', 'next-page']);
    expect(find.text("Today's Meetings (2)"), findsOneWidget);
    expect(find.text('Retry loading meetings'), findsNothing);
  });

  testWidgets('Today stops when the server repeats a pagination cursor',
      (tester) async {
    api.first = {
      'items': [todayMeeting('first')],
      'nextLink': 'repeated-page',
    };
    api.next = (_) async => {
          'items': [todayMeeting('first'), todayMeeting('second')],
          'nextLink': 'repeated-page',
        };
    await mountMeetings(tester);
    expect(api.cursors, ['repeated-page']);
    expect(find.text("Today's Meetings (1)"), findsOneWidget);
    expect(find.text('Continue loading meetings'), findsNothing);
    expect(find.text('Retry loading meetings'), findsOneWidget);
  });

  testWidgets('Today bounds automatic paging and offers another explicit batch',
      (tester) async {
    api.first = {
      'items': [for (var i = 0; i < 20; i++) todayMeeting('initial-$i')],
      'nextLink': '1',
    };
    api.next = (link) async {
      final page = int.parse(link);
      return {
        'items': [todayMeeting('page-$page')],
        if (page < 11) 'nextLink': '${page + 1}',
      };
    };
    await mountMeetings(tester);
    expect(api.cursors, hasLength(10));
    expect(find.text('Continue loading meetings'), findsOneWidget);
    expect(find.text('Some meetings may still be missing.'), findsOneWidget);
    await tester.tap(find.text('Show All (30)'));
    await tester.pumpAndSettle();
    expect(api.cursors, hasLength(10),
        reason: 'All mode keeps viewport-based lazy pagination');
    await tester.tap(find.text('Show Today Only'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Continue loading meetings'));
    await tester.pumpAndSettle();
    expect(api.cursors, hasLength(11));
    expect(find.text("Today's Meetings (31)"), findsOneWidget);
    expect(find.text('Continue loading meetings'), findsNothing);
    expect(find.text('Some meetings may still be missing.'), findsNothing);
  });

  testWidgets('Today shows progress while its remaining page is pending',
      (tester) async {
    final pending = Completer<Map<String, dynamic>>();
    api.first = {
      'items': [todayMeeting('first')],
      'nextLink': 'next-page',
    };
    api.next = (_) => pending.future;
    await mountMeetings(tester, settle: false);
    expect(api.cursors, ['next-page']);
    expect(find.text('Checking remaining meetings…'), findsOneWidget);
    expect(find.text('Some meetings may still be missing.'), findsOneWidget);
    pending.complete({'items': <Map<String, dynamic>>[]});
    await tester.pumpAndSettle();
    expect(find.text('Checking remaining meetings…'), findsNothing);
    expect(find.text('Some meetings may still be missing.'), findsNothing);
  });

  testWidgets(
      'Today includes midnight but not the previous fraction of a second',
      (tester) async {
    final now = DateTime.now();
    final start = DateTime(now.year, now.month, now.day);
    final end = DateTime(now.year, now.month, now.day + 1);
    api.first = {
      'items': [
        todayMeeting('previous',
            start: start.subtract(const Duration(milliseconds: 500))),
        todayMeeting('midnight', start: start),
        todayMeeting('last',
            start: end.subtract(const Duration(milliseconds: 1))),
        todayMeeting('tomorrow', start: end),
      ]
    };
    await mountMeetings(tester);
    expect(find.text("Today's Meetings (2)"), findsOneWidget);
    expect(find.text('Meeting midnight'), findsOneWidget);
    expect(find.text('Meeting last'), findsOneWidget);
    expect(find.text('Meeting previous'), findsNothing);
    expect(find.text('Meeting tomorrow'), findsNothing);
  });

  testWidgets(
      'Today does not declare no meetings while later pages are pending',
      (tester) async {
    final pending = Completer<Map<String, dynamic>>();
    api.first = {'items': <Map<String, dynamic>>[], 'nextLink': 'next-page'};
    api.next = (_) => pending.future;
    await mountMeetings(tester, settle: false);
    expect(api.cursors, ['next-page']);
    expect(find.text('Checking remaining meetings…'), findsOneWidget);
    expect(find.text('No Meetings'), findsNothing);
    expect(find.text('No Meetings Today'), findsNothing);
    pending.complete({'items': <Map<String, dynamic>>[]});
    await tester.pumpAndSettle();
    expect(find.text('No Meetings'), findsOneWidget);
  });

  for (final all in [false, true]) {
    testWidgets(
        'Forced reload updates meetings without a header refresh in all=$all mode',
        (tester) async {
      api.first = {
        'items': [todayMeeting('first')]
      };
      final bloc = await mountMeetings(tester);
      if (all) {
        await tester.tap(find.text('Show All (1)'));
        await tester.pumpAndSettle();
      }
      api.first = {
        'items': [todayMeeting('fresh')]
      };
      expect(find.byTooltip('Refresh meetings'), findsNothing);
      bloc.add(const LoadMeetings(forceRefresh: true));
      await tester.pumpAndSettle();
      expect(api.loads, 2);
      expect(find.text('Meeting fresh'), findsOneWidget);
      expect(find.text('Meeting first'), findsNothing);
      expect(tester.takeException(), isNull);
    });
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
      final now = DateTime.now();
      await app.meetingsDatabase!.putAll({
        'meetings': [meeting('outdated')],
        'meetings_cached_at': DateTime.now()
            .subtract(const Duration(days: 2))
            .millisecondsSinceEpoch,
        'meetings_next_link': 'old-page',
        'meetings_query_version': 1,
        'meetings_query_day':
            DateTime(now.year, now.month, now.day).toIso8601String(),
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
    await tester.tap(find.text('Show All (2)'));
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

  for (final (wire, label) in [
    ('scheduled', 'Scheduled'),
    ('inProgress', 'In Progress'),
    ('canceled', 'Cancelled'),
  ]) {
    testWidgets('Meeting details show authoritative $label and copy SIP',
        (tester) async {
      const sip = 'cedar@meet.example.invalid';
      api.details = () async => {
            ...meeting('first'),
            'state': wire,
            'sipAddress': sip,
            'webLink': 'https://meet.example.invalid/cedar',
          };
      String? copied;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      });
      addTearDown(() =>
          messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await tester.pumpWidget(Provider<WebexApis>.value(
        value: api,
        child: const MaterialApp(home: MeetingInfoPage(meetingId: 'first')),
      ));
      await tester.pumpAndSettle();
      final status = find.widgetWithText(ListTile, 'Status');
      expect(find.descendant(of: status, matching: find.text(label)),
          findsOneWidget);
      expect(
          find.descendant(
              of: status, matching: find.byIcon(Icons.monitor_heart_outlined)),
          findsOneWidget);
      final address = find.widgetWithText(ListTile, 'SIP Address');
      expect(find.descendant(of: address, matching: find.text(sip)),
          findsOneWidget);
      await tester.ensureVisible(address);
      await tester
          .tap(find.descendant(of: address, matching: find.byIcon(Icons.copy)));
      expect(copied, sip);
      expect(find.text('Join Meeting'),
          wire == 'canceled' ? findsNothing : findsOneWidget);
    });
  }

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
