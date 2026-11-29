import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/routes/rooms/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/theme/app_theme.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_event.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';
import 'package:webexlite/screens/rooms_page/rooms_page.dart';

class _FavoritesApi extends Fake implements WebexApis {
  static final room = Room(
    id: 'favorite-room',
    title: 'Engineering conversation with a long title',
    type: 'group',
    creatorId: 'person',
    created: '2026-11-29T00:00:00Z',
  );

  @override
  Stream<Map<String, dynamic>> get mercuryMessages => const Stream.empty();

  @override
  Future<Map<String, dynamic>> getRooms({
    String? teamId,
    String? type,
    String? sortBy,
    int? max,
    String? search,
  }) async =>
      {
        'items': [room.toJson()]
      };
}

void main() {
  late Directory directory;
  late _FavoritesApi api;
  late RoomsBloc bloc;

  setUp(() async {
    app.maxItems = 20;
    directory = await Directory.systemTemp.createTemp('webex-room-favorites-');
    Hive.init(directory.path);
    app.favoritesDatabase = await Hive.openBox<dynamic>('favorites');
    api = _FavoritesApi();
    bloc = RoomsBloc(webexApis: api)..add(const LoadRooms());
    await bloc.stream
        .firstWhere((state) => state is RoomsLoaded || state is RoomsError);
    expect(bloc.state, isA<RoomsLoaded>(),
        reason:
            bloc.state is RoomsError ? (bloc.state as RoomsError).error : null);
  });

  tearDown(() async {
    await bloc.close();
    await Hive.close();
    app.favoritesDatabase = null;
    await directory.delete(recursive: true);
  });

  for (final secondaryClick in [false, true]) {
    testWidgets(
        'room padding opens menu with ${secondaryClick ? 'right click' : 'long press'}',
        (tester) async {
      var opened = 0;
      await tester.pumpWidget(Provider<WebexApis?>.value(
        value: api,
        child: BlocProvider<RoomsBloc>.value(
          value: bloc,
          child: MaterialApp(
            home: Scaffold(body: RoomsPage(onRoomSelected: (_) => opened++)),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      final row =
          tester.getRect(find.byKey(const ValueKey('room-favorite-room')));
      // Blank row padding must be interactive, not only the text/avatar.
      final position = Offset(row.right - 4, row.top + 4);
      if (secondaryClick) {
        final gesture = await tester.startGesture(position,
            kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
        await gesture.up();
        await tester.pumpAndSettle();
      } else {
        await tester.longPressAt(position);
        await tester.pumpAndSettle();
      }
      expect(find.text('Add to Favorites'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.text('Add to Favorites'));
        await app.favoritesDatabase!.flush();
      });
      await tester.pumpAndSettle();
      expect(app.favoritesDatabase!.containsKey('favorite-room'), isTrue);
      expect(opened, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final dark in [false, true]) {
    testWidgets(
        'chat rows have no star and favorites work through the menu, dark=$dark',
        (tester) async {
      tester.view.physicalSize = const Size(320, 640);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var opened = 0;

      Future<void> mount({bool favoritesOnly = false}) async {
        await tester.pumpWidget(Provider<WebexApis?>.value(
          value: api,
          child: BlocProvider<RoomsBloc>.value(
            value: bloc,
            child: MaterialApp(
              theme: dark ? AppTheme.dark : AppTheme.light,
              home: Scaffold(
                body: RoomsPage(
                  favoritesOnly: favoritesOnly,
                  onRoomSelected: (_) => opened++,
                ),
              ),
            ),
          ),
        ));
        await tester.pumpAndSettle();
      }

      await mount();
      expect(
          find.byKey(const ValueKey('favorite-favorite-room')), findsNothing);
      expect(find.byIcon(Icons.star_rounded), findsNothing);
      expect(find.byIcon(Icons.star_border_rounded), findsNothing);
      await tester.longPress(find.byKey(const ValueKey('room-favorite-room')));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('Add to Favorites'));
        await app.favoritesDatabase!.flush();
      });
      await tester.pumpAndSettle();
      expect(opened, 0);
      expect(app.favoritesDatabase!.get('favorite-room'),
          containsPair('title', _FavoritesApi.room.title));
      expect(
          find.byKey(const ValueKey('favorite-favorite-room')), findsNothing);
      expect(tester.takeException(), isNull);

      // The context menu also removes a room from the Favorites view.
      await mount(favoritesOnly: true);
      await tester.longPress(find.byKey(const ValueKey('room-favorite-room')));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('Remove from Favorites'));
        await app.favoritesDatabase!.flush();
      });
      await tester.pumpAndSettle();
      expect(opened, 0);
      expect(app.favoritesDatabase!.containsKey('favorite-room'), isFalse);
      expect(find.text('No favorites yet'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await mount();
      expect(
          find.byKey(const ValueKey('favorite-favorite-room')), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
