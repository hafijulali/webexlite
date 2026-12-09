import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/favorites_page/favorites_page.dart';

class _ObservedFavorites implements Box<dynamic> {
  _ObservedFavorites(this.box);

  final Box<dynamic> box;
  final reads = <dynamic>{};

  @override
  Iterable<dynamic> get keys => box.keys;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) {
    reads.add(key);
    return box.get(key, defaultValue: defaultValue);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory directory;
  late int generation;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('favorites-refresh-');
    Hive.init(directory.path);
    app.favoritesDatabase = await Hive.openBox<dynamic>('favorites');
    app.blockDatabase = await Hive.openBox<dynamic>('blocked');
    generation = app.currentAccountGeneration;
  });

  tearDown(() async {
    await Hive.close();
    app.favoritesDatabase = null;
    app.blockDatabase = null;
    app.currentAccountGeneration = generation;
    await directory.delete(recursive: true);
  });

  Map<String, dynamic> room(String id) => {
        'id': id,
        'title': 'Room $id',
        'type': 'group',
        'creatorId': 'synthetic-person',
        'created': '2026-12-01T00:00:00Z',
      };

  for (final initiallyEmpty in [true, false]) {
    testWidgets('pull rereads ${initiallyEmpty ? 'empty' : 'short'} favorites',
        (tester) async {
      if (!initiallyEmpty) {
        await tester
            .runAsync(() => app.favoritesDatabase!.put('first', room('first')));
      }
      await tester.pumpWidget(Provider<WebexApis?>.value(
        value: null,
        child: const MaterialApp(home: FavoritesPage()),
      ));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await app.favoritesDatabase!.put('new', room('new'));
      });
      expect(find.text('Room new'), findsNothing);
      await tester.drag(find.byType(Scrollable).first, const Offset(0, 400));
      await tester.pumpAndSettle();
      expect(find.text('Room new'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('standalone favorites read values only as rows become visible',
      (tester) async {
    final box = app.favoritesDatabase!;
    final observed = _ObservedFavorites(box);
    await tester.runAsync(() => box.putAll({
          for (var index = 0; index < 80; index++) '$index': room('$index'),
        }));
    app.favoritesDatabase = observed;

    await tester.pumpWidget(Provider<WebexApis?>.value(
      value: null,
      child: const MaterialApp(home: FavoritesPage()),
    ));
    await tester.pumpAndSettle();
    expect(observed.reads, contains('0'));
    expect(observed.reads.length, lessThan(12));
    expect(observed.reads, isNot(contains('79')));

    final initial = observed.reads.length;
    await tester.drag(find.byType(ListView), const Offset(0, -500));
    await tester.pumpAndSettle();
    expect(observed.reads.length, greaterThan(initial));
    expect(observed.reads, isNot(contains('79')));
  });

  testWidgets('old refresh callback cannot read the next account favorites',
      (tester) async {
    await tester.pumpWidget(Provider<WebexApis?>.value(
      value: null,
      child: const MaterialApp(home: FavoritesPage()),
    ));
    await tester.pumpAndSettle();
    final refresh = tester
        .widget<RefreshIndicator>(find.byType(RefreshIndicator))
        .onRefresh;
    final next =
        await tester.runAsync(() => Hive.openBox<dynamic>('next-favorites'));
    await tester.runAsync(() => next!.put('private', room('private')));
    app.currentAccountGeneration++;
    app.favoritesDatabase = next;
    await refresh();
    await tester.pumpAndSettle();
    expect(find.text('Room private'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
