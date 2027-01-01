import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexapis/apis/messaging/webex_messaging_generated.dart'
    show Team;
import 'package:webexlite/core/accounts/account_storage.dart';
import 'package:webexlite/core/services/history_storage.dart';
import 'package:webexlite/core/services/teams_cache.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';
import 'package:webexlite/screens/teams_page/teams_page.dart';

class _Reader implements WebexTeamsReader {
  final responses = <Completer<List<Team>>>[];
  @override
  Future<List<Team>> listTeams({CancelToken? cancelToken}) {
    final response = Completer<List<Team>>();
    responses.add(response);
    return response.future;
  }
}

class _MemoryBox extends Fake implements Box<dynamic> {
  final _values = <dynamic, dynamic>{};
  final reads = <dynamic>[];
  @override
  dynamic get(dynamic key, {dynamic defaultValue}) {
    reads.add(key);
    return _values[key] ?? defaultValue;
  }

  @override
  Future<void> putAll(Map<dynamic, dynamic> entries) async =>
      _values.addAll(entries);
}

void main() {
  const first = '11111111-1111-4111-8111-111111111111';
  const second = '22222222-2222-4222-8222-222222222222';
  final team = Team((team) => team
    ..id = 'eng'
    ..name = 'Engineering');
  late Directory directory;
  late String active;
  late HistoryStorage storage;
  HistoryCache scope(String uid) => storage.scope(
      AccountStorage.namespace(uid, AccountStorage.teamsCacheName),
      isCurrent: () => active == uid);
  setUp(() async {
    active = first;
    directory = await Directory.systemTemp.createTemp('teams-store-test-');
    Hive.init(directory.path);
    storage = HistoryStorage(directory.path, segmentRecords: true);
  });
  tearDown(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('segmented Teams snapshot survives reopen and is account fenced',
      () async {
    final original = TeamsCache(scope(first));
    await original.write([team], isCurrent: () => true);
    storage = HistoryStorage(directory.path, segmentRecords: true);
    expect((await TeamsCache(scope(first)).read())?.teams, [team]);
    active = second;
    expect(await original.read(), isNull);
    await original.write([], isCurrent: () => true);
    final other = TeamsCache(scope(second));
    expect(await other.read(), isNull);
    await other.write([], isCurrent: () => true);
    expect((await other.read())?.teams, isEmpty);
    active = first;
    expect((await original.read())?.teams, [team]);
  });

  test('malformed Teams records are misses and can be replaced', () async {
    final history = scope(first);
    await history.putAll({
      'teams.snapshot.v1': {
        'fetchedAt': 1,
        'items': [42]
      },
    });
    final cache = TeamsCache(history);
    expect(await cache.read(), isNull);
    await cache.write([team], isCurrent: () => true);
    expect((await cache.read())?.teams.single, team);
  });

  testWidgets('warm Teams reads only the head before startup paint',
      (tester) async {
    final box = _MemoryBox();
    final cache =
        TeamsCache(HistoryCache(() async => box, isCurrent: () => true));
    await cache.write(
        List.generate(
            60,
            (i) => Team((team) => team
              ..id = 'team-$i'
              ..name = 'Fixture team $i')),
        isCurrent: () => true);
    final reader = _Reader();
    final watch = Stopwatch()..start();
    var painted = false;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: TeamsPage(
                reader: reader,
                cache: cache,
                beforeRequest: () async {
                  await tester.binding.endOfFrame;
                  expect(find.text('Fixture team 0'), findsOneWidget);
                  expect(box.reads, ['teams.head.v1']);
                  debugPrint(
                      'PROFILE teams cached=true paint=${watch.elapsedMicroseconds}us '
                      'reads=1 rows=${TeamsCache.firstPageSize}');
                  painted = true;
                }))));
    await tester.pumpAndSettle();
    expect(painted, isTrue);
    expect(box.reads, ['teams.head.v1', 'teams.snapshot.v1']);
    expect(reader.responses, isEmpty);
    await tester.enterText(find.byType(TextField), 'team 59');
    await tester.pump();
    expect(find.text('Fixture team 59'), findsOneWidget);
  });

  testWidgets(
      'old Teams load offline and only explicit refresh replaces the snapshot',
      (tester) async {
    final box = _MemoryBox();
    TeamsCache reopen() =>
        TeamsCache(HistoryCache(() async => box, isCurrent: () => true));
    final cache = reopen();
    await cache.history.putAll({
      'teams.snapshot.v1': {
        'fetchedAt': 0,
        'items': [
          {'id': 'eng', 'name': 'Engineering'}
        ],
      },
    });
    final reader = _Reader();
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: TeamsPage(reader: reader, cache: cache))));
    await tester.pumpAndSettle();
    expect(reader.responses, isEmpty);
    expect(find.text('Engineering'), findsOneWidget);
    await tester.tap(find.byTooltip('Refresh teams'));
    await tester.pump();
    expect(reader.responses, hasLength(1));
    expect(find.text('Engineering'), findsOneWidget);
    reader.responses.single.completeError(StateError('Offline'));
    await tester.pumpAndSettle();
    expect(find.text('Engineering'), findsOneWidget);
    await tester.tap(find.text('Retry'));
    await tester.pump();
    reader.responses.last.complete([]);
    await tester.pumpAndSettle();
    final reopened = await reopen().read();
    expect(reopened?.teams, isEmpty);
  });
}
