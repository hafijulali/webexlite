import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/apis/messaging/webex_messaging_generated.dart'
    show Team;
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/app_shell.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';
import 'package:webexlite/init.dart' as app;

import 'calls_view_test.dart' show record;
import 'meetings_view_test.dart' show meeting;

class _ObservedBox extends Fake implements Box<dynamic> {
  _ObservedBox(this.storeName, this.events, this.data);
  final String storeName;
  final List<String> events;
  final Map<String, dynamic> data;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) {
    events.add('$storeName:$key');
    return data[key] ?? defaultValue;
  }
}

class _OfflineApi extends Fake implements WebexApis, WebexTeamsReader {
  _OfflineApi(this.events);
  final List<String> events;

  Never _request(String name) {
    events.add('api:$name');
    throw StateError('synthetic offline');
  }

  @override
  Stream<Map<String, dynamic>> get mercuryMessages => const Stream.empty();

  @override
  Future<void> connectMercury() async => _request('mercury');

  @override
  Future<Map<String, dynamic>> getRooms({
    int max = 10,
    String sortBy = 'lastactivity',
    String? search,
    String? teamId,
    String? type,
  }) async =>
      _request('rooms');

  @override
  Future<Map<String, dynamic>> getMe() async => _request('identity');

  @override
  Future<Map<String, dynamic>> getCalls({
    int max = 10,
    String? callType,
    String? before,
    String? after,
  }) async =>
      _request('calls');

  @override
  Future<Map<String, dynamic>> getMeetingsFromLink(String nextLink) async =>
      _request('meetings');

  @override
  Future<List<Team>> listTeams({CancelToken? cancelToken}) async =>
      _request('teams');
}

void main() {
  const baseline = bool.fromEnvironment('STARTUP_BASELINE');

  test('profile fresh and reopened native prerequisite stores', () async {
    final root = await Directory.systemTemp.createTemp('startup-profile-');
    addTearDown(() async {
      await Hive.close();
      app.settingsDatabase = null;
      app.accountsDatabase = null;
      app.restoreControlDatabase = null;
      await root.delete(recursive: true);
    });
    Hive.init(root.path);
    for (final state in ['fresh', 'reopened']) {
      final watch = Stopwatch()..start();
      await app.openStartupDatabases(
          directory: root.path,
          catalogOpener: () => Hive.openBox<dynamic>('accounts'));
      final us = watch.elapsedMicroseconds;
      final names = ['settings', 'accounts', 'restore_control'];
      expect(names.every(Hive.isBoxOpen), isTrue);
      expect(
          ['rooms', 'calls', 'meetings', 'people', 'webexlite']
              .where(Hive.isBoxOpen),
          isEmpty);
      debugPrint('PROFILE prerequisites $state ${us}us stores=${names.length}');
      await Hive.close();
    }
  });

  if (!baseline) {
    testWidgets(
        'navigation while calls cache is opening gates startup on Teams',
        (tester) async {
      final events = <String>[];
      final pending = Completer<dynamic>();
      final calls = _ObservedBox('calls', events, {
        'calls.index.v2': pending.future,
      });
      final api = _OfflineApi(events);
      app.currentPageIndex = 1;
      app.callsDatabase = calls;
      addTearDown(() {
        app.currentPageIndex = 0;
        app.callsDatabase = null;
      });
      await tester.pumpWidget(Provider<WebexApis?>.value(
          value: api, child: const MaterialApp(home: AppShell())));
      expect(events, ['calls:calls.index.v2']);
      await tester.tap(find.text('Teams').last);
      for (var i = 0; i < 4; i++) {
        await tester.pump();
      }
      expect(events, contains('api:teams'));
      expect(events, isNot(contains('api:calls')));
      pending.complete(null);
      await tester.pump();
      expect(events, isNot(contains('api:calls')));
      await tester.tap(find.text('Calls').last);
      for (var i = 0; i < 4; i++) {
        await tester.pump();
      }
      expect(events.where((event) => event == 'api:calls'), hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final (page, selected)
      in ['rooms', 'calls', 'meetings', 'teams'].indexed) {
    for (final cached in [false, true]) {
      if (cached && selected == 'teams') continue;
      testWidgets('profile $selected startup cached=$cached with offline API',
          (tester) async {
        final events = <String>[];
        final api = _OfflineApi(events);
        app.currentPageIndex = page;
        app.maxItems = 20;
        final marker = switch (selected) {
          'calls' => cached ? 'Caller 0' : 'No recent calls',
          'meetings' => cached ? 'Meeting 0' : 'No Meetings',
          'rooms' => 'No favorites yet',
          _ => 'Refreshing teams',
        };
        final now = DateTime.now();
        final today = DateTime(now.year, now.month, now.day);
        for (final name in ['calls', 'meetings']) {
          final head = '$name.page.v2:0:0';
          final data = cached
              ? <String, dynamic>{
                  '$name.index.v2': {
                    'bank': 0,
                    'keys': [for (var i = 0; i < 60; i++) '$name.page.v2:0:$i'],
                    'metadata': {
                      'fetchedAt': 0,
                      'day': today.toIso8601String(),
                      'next': null
                    },
                  },
                  head: name == 'calls'
                      ? List.generate(20, record)
                      : List.generate(20, (i) {
                          final row = meeting('$i');
                          return {
                            ...row,
                            'start': today
                                .add(const Duration(hours: 8))
                                .toIso8601String()
                          };
                        }),
                }
              : <String, dynamic>{};
          final box = _ObservedBox(name, events, data);
          if (name == 'calls') app.callsDatabase = box;
          if (name == 'meetings') app.meetingsDatabase = box;
        }
        app.roomsDatabase =
            _ObservedBox('rooms', events, cached ? {'rooms': <dynamic>[]} : {});
        addTearDown(() {
          app.roomsDatabase = null;
          app.callsDatabase = null;
          app.meetingsDatabase = null;
          app.currentPageIndex = 0;
        });

        int? paintUs, paintFrame;
        int frame = 0;
        final watch = Stopwatch()..start();
        void observePaint(Duration _) {
          final content = selected == 'teams'
              ? find.byWidgetPredicate((widget) =>
                  widget is LinearProgressIndicator &&
                  widget.semanticsLabel == marker)
              : find.text(marker);
          if (content.evaluate().isNotEmpty) {
            paintUs = watch.elapsedMicroseconds;
            paintFrame = frame;
            events.add('paint:$selected');
          } else if (frame < 8) {
            tester.binding.addPostFrameCallback(observePaint);
          }
        }

        tester.binding.addPostFrameCallback(observePaint);
        await tester.pumpWidget(Provider<WebexApis?>.value(
            value: api, child: const MaterialApp(home: AppShell())));
        for (frame = 1; frame <= 9; frame++) {
          await tester.pump();
        }
        debugPrint(
            'PROFILE $selected cached=$cached paint=${paintUs}us frame=$paintFrame $events');
        if (!baseline) {
          final paint = events.indexOf('paint:$selected');
          expect(paint, isNonNegative);
          expect(events.indexOf('api:$selected'), greaterThan(paint));
          expect(
              events.take(paint).where((event) =>
                  event.startsWith('api:') ||
                  (selected != 'rooms' && event.startsWith('rooms:'))),
              isEmpty);
          if (cached && selected != 'rooms') {
            final beforePaint = events.take(events.indexOf('paint:$selected'));
            expect(
                beforePaint,
                ['$selected.index.v2', '$selected.page.v2:0:0']
                    .map((key) => '$selected:$key'));
          }
        }
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      });
    }
  }
}
