import 'dart:async';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/core/services/person_cache.dart';
import 'package:webexlite/screens/profile_page/profile_page.dart';

class _ProfileApi extends Fake implements WebexApis {
  final response = Completer<Map<String, dynamic>>();
  int requests = 0;
  @override
  Future<Map<String, dynamic>> getMe() {
    requests++;
    return response.future;
  }

  @override
  Future<Map<String, dynamic>> getPeople(
      {String? email, String? displayName, int max = 10}) {
    requests++;
    return response.future;
  }

  @override
  Future<Map<String, dynamic>> getPerson(String personId) {
    requests++;
    return response.future;
  }

  @override
  Future<Map<String, dynamic>> getRoom(String roomId) {
    requests++;
    return response.future;
  }
}

class _ProfileBox extends Fake implements Box<dynamic> {
  final entries = <dynamic, dynamic>{};
  @override
  bool get isOpen => true;
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      entries[key] ?? defaultValue;
  @override
  Future<void> put(dynamic key, dynamic value) async => entries[key] = value;
}

Widget _page(_ProfileApi api, {String? email, String? roomId}) =>
    Provider<WebexApis>.value(
        value: api,
        child:
            MaterialApp(home: ProfilePage(personEmail: email, roomId: roomId)));

const _alice = <String, dynamic>{
  'id': 'person-a',
  'displayName': 'Alice',
  'emails': ['alice@example.invalid', 'alias@example.invalid'],
};

void main() {
  tearDown(() {
    app.currentUserDatabase = null;
    app.peopleDatabase = null;
    app.roomsDatabase = null;
    app.currentUserEmail = null;
    app.activeWebexApi.value = null;
  });

  testWidgets('room list cache paints while full details refresh is held',
      (tester) async {
    final api = _ProfileApi();
    final box = _ProfileBox()
      ..entries['rooms'] = [
        {'id': 'room-a', 'title': 'Cached room', 'type': 'group'}
      ];
    app.roomsDatabase = box;
    app.activeWebexApi.value = api;
    await tester.pumpWidget(_page(api, roomId: 'room-a'));
    await tester.pump();
    expect(find.text('Cached room'), findsWidgets);
    expect(api.requests, 1,
        reason: 'A room-list row is not full detail freshness');
    api.response.completeError(StateError('offline'));
    await tester.pumpAndSettle();
    expect(find.text('Cached room'), findsWidgets);
    expect(find.text('Retry'), findsOneWidget);
    expect(box.entries['rooms'], [
      {'id': 'room-a', 'title': 'Cached room', 'type': 'group'}
    ]);
  });

  testWidgets('only fresh full room details avoid API and never replace list',
      (tester) async {
    final api = _ProfileApi();
    final box = _ProfileBox()
      ..entries['rooms'] = [
        {'id': 'room-a', 'title': 'List title'}
      ]
      ..entries['_roomProfile.v1:room-a'] = {
        'data': {'id': 'room-a', 'title': 'Full details', 'type': 'group'},
        'fetchedAt': DateTime.now().millisecondsSinceEpoch,
      };
    app.roomsDatabase = box;
    await tester.pumpWidget(_page(api, roomId: 'room-a'));
    await tester.pumpAndSettle();
    expect(find.text('Full details'), findsWidgets);
    expect(api.requests, 0);
    await tester.tap(find.byTooltip('Refresh profile'));
    await tester.pump();
    api.response.complete({'id': 'room-a', 'title': 'Refreshed details'});
    await tester.pumpAndSettle();
    expect(find.text('Refreshed details'), findsWidgets);
    expect(box.entries['rooms'], [
      {'id': 'room-a', 'title': 'List title'}
    ]);
  });

  for (final recovery in [false, true]) {
    testWidgets(
        'held room details cannot write during restore recovery=$recovery',
        (tester) async {
      final api = _ProfileApi();
      final box = _ProfileBox();
      final previousControl = app.restoreControlDatabase;
      app.roomsDatabase = box;
      await tester.pumpWidget(_page(api, roomId: 'room-a'));
      if (recovery) {
        app.restoreControlDatabase = _ProfileBox()..entries['pending'] = true;
      } else {
        app.databaseRestoreInProgress.value = true;
      }
      addTearDown(() {
        app.restoreControlDatabase = previousControl;
        app.databaseRestoreInProgress.value = false;
      });
      api.response.complete({'id': 'room-a', 'title': 'Pre-restore details'});
      await tester.pump();
      expect(box.entries, isEmpty);
      expect(find.text('Pre-restore details'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('a mismatched published API cannot fetch or cache room details',
      (tester) async {
    final api = _ProfileApi();
    final box = _ProfileBox();
    app.roomsDatabase = box;
    app.activeWebexApi.value = _ProfileApi();
    api.response.complete({'id': 'room-a', 'title': 'Wrong account details'});
    await tester.pumpWidget(_page(api, roomId: 'room-a'));
    await tester.pumpAndSettle();
    expect(api.requests, 0);
    expect(box.entries, isEmpty);
    expect(find.text('Wrong account details'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  for (final person in [true, false]) {
    testWidgets(
        'malformed ${person ? 'person' : 'room'} cache is repaired safely',
        (tester) async {
      final api = _ProfileApi();
      final box = _ProfileBox();
      final at = DateTime.now().millisecondsSinceEpoch;
      if (person) {
        box.entries['alice@example.invalid'] = {..._alice, 'title': 42};
        box.entries['_personCacheTimes.v1'] = {'alice@example.invalid': at};
        app.peopleDatabase = box;
      } else {
        box.entries['_roomProfile.v1:room-a'] = {
          'data': {'id': 'room-a', 'title': 'Invalid cache', 'nickName': 42},
          'fetchedAt': at,
        };
        app.roomsDatabase = box;
      }
      await tester.pumpWidget(_page(api,
          email: person ? 'alice@example.invalid' : null,
          roomId: person ? null : 'room-a'));
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(api.requests, 1);
      api.response.complete(person
          ? {
              'items': [_alice]
            }
          : {'id': 'room-a', 'title': 'Repaired room'});
      await tester.pumpAndSettle();
      expect(find.text(person ? 'Alice' : 'Repaired room'), findsWidgets);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('legacy cached person survives an offline manual refresh',
      (tester) async {
    final api = _ProfileApi();
    final box = _ProfileBox()..entries['alice@example.invalid'] = _alice;
    app.peopleDatabase = box;
    app.activeWebexApi.value = api;
    await tester.pumpWidget(_page(api, email: ' ALICE@Example.Invalid '));
    await tester.pump();
    expect(find.text('Alice'), findsWidgets);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(api.requests, 0);
    await tester.tap(find.byTooltip('Refresh profile'));
    await tester.pump();
    expect(api.requests, 1);
    expect(find.text('Alice'), findsWidgets);
    api.response.completeError(StateError('offline private transport'));
    await tester.pumpAndSettle();
    expect(find.text('Alice'), findsWidgets);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.textContaining('private transport'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('long person snapshots coalesce requests and stay fresh indefinitely',
      () async {
    final api = _ProfileApi();
    app.peopleDatabase = _ProfileBox();
    var now = DateTime.utc(2026, 12, 1);
    final cache = PersonCache(api, now: () => now);
    final first = cache.load(email: ' ALICE@Example.Invalid ');
    final second =
        PersonCache(api, now: () => now).load(email: 'alice@example.invalid');
    expect(api.requests, 1);
    api.response.complete({
      'items': [_alice]
    });
    expect(await first, _alice);
    expect(await second, _alice);
    expect(cache.read(personId: 'person-a')!.data, _alice);
    now = now.add(const Duration(days: 365));
    expect(cache.read(email: 'alice@example.invalid')!.isFresh, isTrue);
    await cache.load(email: 'alice@example.invalid');
    expect(api.requests, 1);
    await cache.load(email: 'alice@example.invalid', force: true);
    expect(api.requests, 2);
  });

  test('person lookup rejects unrelated response and invalid legacy cache',
      () async {
    final api = _ProfileApi();
    final box = _ProfileBox()..entries['bob@example.invalid'] = _alice;
    app.peopleDatabase = box;
    final cache = PersonCache(api);
    expect(cache.read(email: 'bob@example.invalid'), isNull);
    final request = cache.load(email: 'bob@example.invalid');
    api.response.complete({
      'items': [_alice]
    });
    await expectLater(request, throwsStateError);
    expect(box.entries.keys, ['bob@example.invalid']);
  });

  test('old account person responses cannot write to either account', () async {
    final api = _ProfileApi();
    final oldBox = _ProfileBox();
    final newBox = _ProfileBox();
    app.peopleDatabase = oldBox;
    app.activeWebexApi.value = api;
    final request = PersonCache(api).load(email: 'alice@example.invalid');
    app.currentAccountGeneration++;
    app.peopleDatabase = newBox;
    app.activeWebexApi.value = _ProfileApi();
    api.response.complete({
      'items': [_alice]
    });
    await expectLater(request, throwsStateError);
    expect(oldBox.entries, isEmpty);
    expect(newBox.entries, isEmpty);
  });

  testWidgets('fresh cached person opens without API and manual refresh works',
      (tester) async {
    final api = _ProfileApi();
    app.peopleDatabase = _ProfileBox();
    app.activeWebexApi.value = api;
    api.response.complete({
      'items': [_alice]
    });
    await PersonCache(api).load(email: 'alice@example.invalid');
    expect(api.requests, 1);
    await tester.pumpWidget(_page(api, email: 'alice@example.invalid'));
    await tester.pumpAndSettle();
    expect(find.text('Alice'), findsWidgets);
    expect(api.requests, 1);
    await tester.tap(find.byTooltip('Refresh profile'));
    await tester.pumpAndSettle();
    expect(api.requests, 2);
  });

  testWidgets(
      'held profile response cannot write into a newly selected account',
      (tester) async {
    final api = _ProfileApi();
    final oldBox = _ProfileBox();
    final newBox = _ProfileBox();
    app.currentUserDatabase = oldBox;
    app.activeWebexApi.value = api;
    await tester.pumpWidget(_page(api));

    app.currentAccountGeneration++;
    app.currentUserDatabase = newBox;
    app.currentUserEmail = 'bob@example.invalid';
    app.activeWebexApi.value = _ProfileApi();
    api.response.complete(_alice);
    await tester.pump();
    expect(oldBox.entries, isEmpty);
    expect(newBox.entries, isEmpty);
    expect(app.currentUserEmail, 'bob@example.invalid');
    expect(find.text('Alice'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a disposed profile ignores late completion and cache writes',
      (tester) async {
    final api = _ProfileApi();
    final box = _ProfileBox();
    app.currentUserDatabase = box;
    await tester.pumpWidget(_page(api));
    await tester.pumpWidget(const SizedBox());
    api.response.complete(_alice);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(box.entries, isEmpty);
  });

  testWidgets('current profile uses Webex emails list for identity and display',
      (tester) async {
    final api = _ProfileApi();
    final box = _ProfileBox();
    app.currentUserDatabase = box;
    await tester.pumpWidget(_page(api));
    api.response.complete(_alice);
    await tester.pumpAndSettle();
    expect(app.currentUserEmail, 'alice@example.invalid');
    expect(box.entries['me'], _alice);
    expect(find.text('alice@example.invalid'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('profile timestamps are readable in the device local timezone',
      (tester) async {
    const created = '2018-11-13T23:48:31.499Z';
    const lastActivity = '2026-11-30T02:07:44.934Z';
    final api = _ProfileApi();
    final box = _ProfileBox();
    app.currentUserDatabase = box;
    await tester.pumpWidget(_page(api));
    api.response.complete({
      ..._alice,
      'created': created,
      'lastActivity': lastActivity,
    });
    await tester.pumpAndSettle();

    final readable = DateFormat('MMM d, yyyy h:mm a');
    expect(find.text('Created'), findsOneWidget);
    expect(find.text('Last Activity'), findsOneWidget);
    expect(find.text(readable.format(DateTime.parse(created).toLocal())),
        findsOneWidget);
    expect(find.text(readable.format(DateTime.parse(lastActivity).toLocal())),
        findsOneWidget);
    expect(find.text(created), findsNothing);
    expect(find.text(lastActivity), findsNothing);
    expect((box.entries['me'] as Map)['created'], created);
    expect((box.entries['me'] as Map)['lastActivity'], lastActivity);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unavailable profile timestamps have a safe readable fallback',
      (tester) async {
    final api = _ProfileApi();
    app.currentUserDatabase = _ProfileBox();
    await tester.pumpWidget(_page(api));
    api.response.complete({
      ..._alice,
      'created': 'not-a-date',
      'lastActivity': '',
    });
    await tester.pumpAndSettle();

    expect(find.text('N/A'), findsNWidgets(2));
    expect(find.text('not-a-date'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
