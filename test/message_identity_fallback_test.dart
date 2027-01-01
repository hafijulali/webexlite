import 'dart:async';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/routes/messages/model.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/local_unread.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_bloc.dart';
import 'package:webexlite/screens/messages_page/messages_page.dart';

class _IdentityApi extends Fake implements WebexApis {
  bool failIdentity = true;
  Completer<Map<String, dynamic>>? identity;
  final identityResponses = <Completer<Map<String, dynamic>>>[];
  final roomOwners = <String, String>{};
  final sent = <Map<String, dynamic>>[];

  @override
  Stream<Map<String, dynamic>> get mercuryMessages => const Stream.empty();

  @override
  Future<Map<String, dynamic>> getMe() async {
    if (identityResponses.isNotEmpty) {
      return identityResponses.removeAt(0).future;
    }
    if (identity != null) return identity!.future;
    if (failIdentity) throw StateError('Synthetic unavailable profile');
    return {
      'id': 'fixture-self',
      'emails': ['self@example.invalid'],
      'displayName': 'Fixture Self',
    };
  }

  @override
  Future<Map<String, dynamic>> getPeople(
          {String? email, String? displayName, int max = 10}) async =>
      {'items': <dynamic>[]};

  @override
  Future<Map<String, dynamic>> getMessages(
          {int max = 10,
          String roomId = '',
          String? before,
          String? after}) async =>
      {
        'items': [
          {
            'id': 'fixture-message',
            'roomId': roomId,
            'roomType': 'group',
            'personId': roomOwners[roomId] ?? 'fixture-self',
            'personEmail': roomOwners.containsKey(roomId)
                ? 'other@example.invalid'
                : 'self@example.invalid',
            'text': 'Visible without a profile response',
            'created': '2026-12-06T10:00:00Z',
          }
        ]
      };

  @override
  Future<Map<String, dynamic>> getMessage(String messageId,
          {required String roomId}) async =>
      ((await getMessages(roomId: roomId))['items'] as List).single
          as Map<String, dynamic>;

  @override
  Future<Map<String, dynamic>> postMessage(Map<String, dynamic> message) async {
    sent.add(Map.of(message));
    return {'id': 'fixture-created-message'};
  }
}

class _UnreadProbe extends Fake implements LocalUnread {
  int acknowledgements = 0;
  @override
  void addListener(VoidCallback listener) {}
  @override
  void removeListener(VoidCallback listener) {}
  @override
  bool hasUnread(String roomId) => false;
  @override
  String? persistenceWarning(String roomId) => null;
  @override
  List<Message> unreadMessages(String roomId) => [];
  @override
  void acknowledgeRendered(String roomId, Iterable<Message> messages) {
    acknowledgements++;
  }
}

void main() {
  late _IdentityApi api;
  late MessagesBloc bloc;
  late _UnreadProbe unread;
  setUp(() {
    api = _IdentityApi();
    unread = _UnreadProbe();
  });

  void initializeBloc() {
    // Keep synthetic stream dispatch and its close in the widget fake clock.
    bloc = MessagesBloc(webexApis: api);
    addTearDown(bloc.close);
  }

  Future<void> frames(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> mount(WidgetTester tester,
      {Message? target, double textScale = 1}) async {
    await tester.pumpWidget(Provider<WebexApis>.value(
        value: api,
        child: ListenableProvider<LocalUnread?>.value(
            value: unread,
            child: BlocProvider<MessagesBloc>.value(
                value: bloc,
                child: MaterialApp(
                    builder: (context, child) => MediaQuery(
                        data: MediaQuery.of(context)
                            .copyWith(textScaler: TextScaler.linear(textScale)),
                        child: child!),
                    home: MessagesPage(
                        roomId: 'fixture-room',
                        roomTitle: 'Fixture conversation',
                        roomType: 'group',
                        initialMessage: target))))));
    await frames(tester);
  }

  testWidgets(
      'profile failure keeps neutral messages and authenticated sending',
      (tester) async {
    initializeBloc();
    await mount(tester);
    final neutral =
        find.byKey(const ValueKey('neutral-message-fixture-message'));
    expect(neutral, findsOneWidget);
    expect(tester.widget<Align>(neutral).alignment, Alignment.centerLeft);
    expect(find.text('Visible without a profile response'), findsOneWidget);
    expect(find.byKey(const ValueKey('own-message-fixture-message')),
        findsNothing);
    expect(find.byKey(const ValueKey('incoming-message-fixture-message')),
        findsNothing);
    expect(find.text('Unable to identify your account'), findsNothing);
    expect(unread.acknowledgements, 0);
    await tester.longPress(neutral);
    await tester.pumpAndSettle();
    expect(find.text('Delete'), findsNothing);
    expect(find.text('Edit'), findsNothing);
    await tester.tapAt(const Offset(8, 8));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('message-draft')),
        'Synthetic outgoing message');
    await tester.pump();
    await tester.tap(find.byTooltip('Send message'));
    await tester.pumpAndSettle();
    expect(api.sent, [
      {'roomId': 'fixture-room', 'text': 'Synthetic outgoing message'}
    ]);
    expect(unread.acknowledgements, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('first timeline bubbles wait for ownership classification',
      (tester) async {
    initializeBloc();
    api.identity = Completer<Map<String, dynamic>>();
    await mount(tester);
    expect(find.text('Preparing conversation…'), findsOneWidget);
    expect(find.byKey(const ValueKey('neutral-message-fixture-message')),
        findsNothing);
    api.identity!.complete({'id': 'fixture-self'});
    await frames(tester);
    final own = find.byKey(const ValueKey('own-message-fixture-message'));
    expect(own, findsOneWidget);
    expect(tester.widget<Align>(own).alignment, Alignment.centerRight);
    expect(find.text('Preparing conversation…'), findsNothing);
  });

  testWidgets('nonblocking profile retry recovers normal ownership',
      (tester) async {
    initializeBloc();
    await mount(tester);
    expect(find.byKey(const ValueKey('neutral-message-fixture-message')),
        findsOneWidget);
    api.failIdentity = false;
    await tester.tap(find.text('Retry account'));
    await tester.pumpAndSettle();
    final own = find.byKey(const ValueKey('own-message-fixture-message'));
    expect(own, findsOneWidget);
    expect(find.byKey(const ValueKey('neutral-message-fixture-message')),
        findsNothing);
    await tester.longPress(own);
    await tester.pumpAndSettle();
    expect(find.text('Delete'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('neutral fallback remains usable on narrow large-text mobile',
      (tester) async {
    initializeBloc();
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await mount(tester, textScale: 1.8);
    expect(find.byKey(const ValueKey('neutral-message-fixture-message')),
        findsOneWidget);
    expect(find.byKey(const ValueKey('message-draft')), findsOneWidget);
    expect(find.text('Retry account'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('unread target navigation does not await unknown identity',
      (tester) async {
    initializeBloc();
    api.identity = Completer<Map<String, dynamic>>();
    final started = tester.binding.clock.now();
    await mount(tester,
        target: Message.fromJson({
          'id': 'fixture-message',
          'roomId': 'fixture-room',
          'roomType': 'group',
          'text': 'Visible without a profile response',
          'created': '2026-12-06T10:00:00Z',
        }));
    expect(tester.binding.clock.now().difference(started),
        lessThan(const Duration(seconds: 5)));
    expect(find.byKey(const ValueKey('unread-target-fixture-message')),
        findsOneWidget);
    expect(find.byKey(const ValueKey('neutral-message-fixture-message')),
        findsOneWidget);
    expect(unread.acknowledgements, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    api.identity!.completeError(StateError('Synthetic offline identity'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'concurrent profile responses cannot replace first verified owner',
      (tester) async {
    initializeBloc();
    final first = Completer<Map<String, dynamic>>();
    final second = Completer<Map<String, dynamic>>();
    api.identityResponses.addAll([first, second]);
    api.roomOwners['race-b'] = 'wrong-owner';
    final otherBloc = MessagesBloc(webexApis: api);
    addTearDown(otherBloc.close);
    try {
      await tester.pumpWidget(Provider<WebexApis>.value(
          value: api,
          child: ListenableProvider<LocalUnread?>.value(
              value: unread,
              child: MaterialApp(
                  home: Row(children: [
                for (final entry
                    in {'race-a': bloc, 'race-b': otherBloc}.entries)
                  Expanded(
                      child: BlocProvider<MessagesBloc>.value(
                          value: entry.value,
                          child: MessagesPage(
                              key: ValueKey(entry.key),
                              roomId: entry.key,
                              roomTitle: 'Synthetic race conversation',
                              roomType: 'group'))),
              ])))));
      await frames(tester);
      first.complete({
        'id': 'fixture-self',
        'emails': ['self@example.invalid'],
        'displayName': 'First verified owner',
      });
      await frames(tester);
      second.complete({
        'id': 'wrong-owner',
        'emails': ['other@example.invalid'],
        'displayName': 'Wrong later owner',
      });
      await frames(tester);
      final otherPage = find.byKey(const ValueKey('race-b'));
      expect(
          find.descendant(
              of: otherPage,
              matching:
                  find.byKey(const ValueKey('own-message-fixture-message'))),
          findsNothing);
      final neutral = find.descendant(
          of: otherPage,
          matching:
              find.byKey(const ValueKey('neutral-message-fixture-message')));
      expect(neutral, findsOneWidget);
      await tester.longPress(neutral);
      await tester.pumpAndSettle();
      expect(find.text('Delete'), findsNothing);
      await tester.tapAt(const Offset(8, 8));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      await mount(tester);
      expect(find.byKey(const ValueKey('own-message-fixture-message')),
          findsOneWidget);
      expect(find.text('Wrong later owner'), findsNothing);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      if (!first.isCompleted) first.completeError(StateError('Synthetic end'));
      if (!second.isCompleted) {
        second.completeError(StateError('Synthetic end'));
      }
      await tester.pumpAndSettle();
    }
  });
}
