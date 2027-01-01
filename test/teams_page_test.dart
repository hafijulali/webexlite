import 'dart:async';

import 'package:dio/dio.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/apis/messaging/webex_messaging_generated.dart'
    show Team;
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/home_page/home_page.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_bloc.dart';
import 'package:webexlite/screens/rooms_page/bloc/rooms_state.dart';
import 'package:webexlite/screens/search_page/bloc/search_bloc.dart';

import 'support/notification_test_fakes.dart';

class _FixtureTeamsApi extends NotificationApi implements WebexTeamsReader {
  final requests = <Completer<List<Team>>>[];
  final cancellations = <CancelToken?>[];

  @override
  Future<List<Team>> listTeams({CancelToken? cancelToken}) {
    cancellations.add(cancelToken);
    final response = Completer<List<Team>>();
    requests.add(response);
    return response.future;
  }
}

class _LoadedRooms extends RoomsBloc {
  _LoadedRooms(WebexApis api) : super(webexApis: api) {
    emit(const RoomsLoaded(rooms: [], hasMore: false));
  }
}

Team _team(String id, String name, {String? description}) => Team((team) => team
  ..id = id
  ..name = name
  ..description = description);

void main() {
  late _FixtureTeamsApi api;
  late ValueNotifier<WebexApis?> account;

  setUp(() {
    app.currentPageIndex = 0;
    api = _FixtureTeamsApi();
    account = ValueNotifier<WebexApis?>(api);
  });
  tearDown(() {
    app.currentPageIndex = 0;
    account.dispose();
  });

  Future<void> mount(WidgetTester tester, double width) async {
    tester.view.physicalSize = Size(width, 850);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(ValueListenableBuilder<WebexApis?>(
      valueListenable: account,
      builder: (_, api, __) => Provider<WebexApis?>.value(
        value: api,
        child: MultiBlocProvider(
          providers: [
            BlocProvider<RoomsBloc>(create: (_) => _LoadedRooms(api!)),
            BlocProvider<SearchBloc>(
                create: (_) => SearchBloc(webexApis: api!)),
          ],
          child: MaterialApp(
            home: const HomePage(),
            routes: {
              Constants().settingsPageRoute: (_) =>
                  const Scaffold(body: Text('Settings destination')),
            },
          ),
        ),
      ),
    ));
    await tester.pumpAndSettle();
  }

  Future<void> openTeams(WidgetTester tester) async {
    await tester.tap(find.text('Teams'));
    await tester.pump();
    // The first Teams frame paints the cache before starting the request.
    await tester.pump();
  }

  testWidgets(
      'mobile uses Teams as the fourth tab and keeps direct access to Settings',
      (tester) async {
    await mount(tester, 390);
    final nav = tester.widget<NavigationBar>(find.byType(NavigationBar));
    expect(
        nav.destinations.cast<NavigationDestination>().map((tab) => tab.label),
        ['Messages', 'Calls', 'Meetings', 'Teams', 'AI']);
    expect(api.requests, isEmpty);

    await openTeams(tester);
    expect(
        find.byWidgetPredicate((widget) =>
            widget is LinearProgressIndicator &&
            widget.semanticsLabel == 'Refreshing teams'),
        findsOneWidget);
    api.requests.single.complete([
      _team('engineering', 'Engineering', description: 'Builds tools'),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('Engineering'), findsOneWidget);
    expect(find.text('Builds tools'), findsOneWidget);
    expect(
        tester.widget<NavigationBar>(find.byType(NavigationBar)).selectedIndex,
        3);

    await tester.tap(find.text('Messages'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('Workspace options'), findsNothing);
    expect(app.routes.containsKey('/FavoritesPage'), isFalse);
    expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, 'Favorites'))
            .selected,
        isTrue);
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Settings destination'), findsOneWidget);
  });

  testWidgets('Teams selection survives resizing and desktop retains Settings',
      (tester) async {
    await mount(tester, 390);
    await openTeams(tester);
    api.requests.single.complete([_team('ops', 'Operations')]);
    await tester.pumpAndSettle();

    tester.view.physicalSize = const Size(1440, 850);
    await tester.pumpAndSettle();
    final rail = tester.widget<NavigationRail>(find.byType(NavigationRail));
    expect(rail.selectedIndex, 3);
    expect(rail.destinations.map((tab) => (tab.label as Text).data),
        ['Messages', 'Calls', 'Meetings', 'Teams', 'AI']);
    expect(find.text('Operations'), findsOneWidget);
    expect(api.requests, hasLength(1));
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Settings destination'), findsOneWidget);
  });

  testWidgets('refresh failure preserves membership and retry can show empty',
      (tester) async {
    await mount(tester, 390);
    await openTeams(tester);
    api.requests.single.complete([_team('ops', 'Operations')]);
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Refresh teams'));
    await tester.pump();
    api.requests.last.completeError(StateError('synthetic failure'));
    await tester.pumpAndSettle();
    expect(find.text('Operations'), findsOneWidget);
    expect(find.text('Could not load teams.'), findsOneWidget);

    await tester.tap(find.text('Retry'));
    await tester.pump();
    api.requests.last.complete([]);
    await tester.pumpAndSettle();
    expect(find.text('Operations'), findsNothing);
    expect(find.text('You are not a member of any teams.'), findsOneWidget);
    expect(api.requests, hasLength(3));
  });

  testWidgets('Teams search filters membership locally and clears on demand',
      (tester) async {
    await mount(tester, 390);
    await openTeams(tester);
    api.requests.single.complete([
      _team('eng', 'Engineering', description: 'Builds tools'),
      _team('ops', 'Operations', description: 'Keeps systems running'),
    ]);
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), '  TOOLS ');
    await tester.pumpAndSettle();
    expect(find.text('Engineering'), findsOneWidget);
    expect(find.text('Operations'), findsNothing);

    await tester.enterText(find.byType(TextField), 'no match');
    await tester.pumpAndSettle();
    expect(find.text('No teams match your search.'), findsOneWidget);

    await tester.tap(find.byTooltip('Clear search'));
    await tester.pumpAndSettle();
    expect(find.text('Engineering'), findsOneWidget);
    expect(find.text('Operations'), findsOneWidget);
    expect(api.requests, hasLength(1));
  });

  testWidgets('account change cancels old load and ignores a delayed response',
      (tester) async {
    await mount(tester, 390);
    await openTeams(tester);
    final replacement = _FixtureTeamsApi();

    account.value = replacement;
    await tester.pump();
    await tester.pump();
    expect(api.cancellations.single?.isCancelled, isTrue);
    replacement.requests.single
        .complete([_team('new', 'Current account team')]);
    api.requests.single.complete([_team('old', 'Previous account team')]);
    await tester.pumpAndSettle();
    expect(find.text('Current account team'), findsOneWidget);
    expect(find.text('Previous account team'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
