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
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/messages_page/bloc/messages_bloc.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_event.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_state.dart';
import 'package:webexlite/screens/messages_page/messages_page.dart';

Map<String, dynamic> _message(int id) => {
      'id': 'message-$id',
      'roomId': 'room',
      'roomType': 'group',
      'text': 'Message $id',
      'created': DateTime.utc(2026, 11, 28, 12)
          .subtract(Duration(minutes: id))
          .toIso8601String(),
    };

Map<String, dynamic> _page(int start, int count) => {
      'items': List.generate(count, (i) => _message(start + i)),
    };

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
  final cursors = <String?>[];
  Future<Map<String, dynamic>> Function() older = () async => _page(50, 5);

  @override
  Future<Map<String, dynamic>> getMe() async => {
        'id': 'pagination-account',
        'emails': ['reader@example.com']
      };

  @override
  Future<Map<String, dynamic>> getMessages({
    int max = 10,
    String roomId = '',
    String? before,
    String? after,
  }) {
    if (before == null) {
      loads++;
      return Future.value(_page(0, 50));
    }
    cursors.add(before);
    return older();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Api api;
  late MessagesBloc bloc;
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('message-pages-');
    Hive.init(directory.path);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('plugins.flutter.io/path_provider'),
            // Packer's private logger may initialize after the Hive fixture ends.
            (call) async => call.method == 'getApplicationSupportDirectory'
                ? Directory.systemTemp.path
                : directory.path);
    api = _Api();
    bloc = MessagesBloc(webexApis: api);
  });

  tearDown(() async {
    await bloc.close();
    await Hive.close();
    app.messagesDatabase = null;
    await directory.delete(recursive: true);
  });

  Future<void> load({bool more = false}) async {
    final ready = bloc.stream.firstWhere((state) =>
        state is MessagesLoaded && !state.isLoadingMore && !state.isRefreshing);
    bloc.add(more ? const LoadMoreMessages() : const LoadMessages('room'));
    await ready.timeout(const Duration(seconds: 2));
  }

  Future<void> settleEvents(WidgetTester tester) async {
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> mount(WidgetTester tester) async {
    await tester.pumpWidget(Provider<WebexApis>.value(
      value: api,
      child: BlocProvider.value(
        value: bloc,
        child: const MaterialApp(
          home: MessagesPage(
              roomId: 'room', roomTitle: 'Space', roomType: 'group'),
        ),
      ),
    ));
    await settleEvents(tester);
    expect(bloc.state, isA<MessagesLoaded>(),
        reason: 'Initial load must finish');
  }

  void scrollToOlder(WidgetTester tester) {
    final scrollable = tester.state<ScrollableState>(find
        .descendant(
            of: find.byType(ListView), matching: find.byType(Scrollable))
        .first);
    scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
  }

  testWidgets('scrolling to older messages fetches once without a button',
      (tester) async {
    final pending = Completer<Map<String, dynamic>>();
    api.older = () => pending.future;
    await mount(tester);
    expect(api.cursors, isEmpty);
    scrollToOlder(tester);
    await settleEvents(tester);
    expect(api.cursors, [_message(49)['created']]);
    await tester.pump();
    expect(api.cursors, hasLength(1));
    pending.complete(_page(50, 5));
    await settleEvents(tester);
    await tester.pumpAndSettle();
    expect((bloc.state as MessagesLoaded).messages, hasLength(55));
    expect((bloc.state as MessagesLoaded).hasMore, isFalse);
    expect(find.text('Load older messages'), findsNothing);
  });

  testWidgets('a failed history page stops automatic retries and offers retry',
      (tester) async {
    api.older = () async => throw StateError('offline');
    await mount(tester);
    scrollToOlder(tester);
    await settleEvents(tester);
    await tester.pumpAndSettle();
    expect(api.cursors, hasLength(1));
    expect(find.text('Retry loading messages'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    expect(api.cursors, hasLength(1));
    api.older = () async => _page(50, 5);
    await tester.tap(find.text('Retry loading messages'));
    await settleEvents(tester);
    await tester.pumpAndSettle();
    expect((bloc.state as MessagesLoaded).messages, hasLength(55));
  });

  test('cached conversations retain history pagination', () async {
    app.messagesDatabase = await Hive.openBox('messages');
    await bloc.close();
    bloc = MessagesBloc(webexApis: api);
    await load();
    await bloc.close();
    bloc = MessagesBloc(webexApis: api);
    await load();
    expect(api.loads, 2);
    expect((bloc.state as MessagesLoaded).hasMore, isTrue);
    await load(more: true);
    expect((bloc.state as MessagesLoaded).messages, hasLength(55));
    await bloc.close();
    bloc = MessagesBloc(webexApis: api);
    await load();
    expect((bloc.state as MessagesLoaded).messages, hasLength(55));
    expect((bloc.state as MessagesLoaded).hasMore, isFalse);
  });

  test('malformed history page exits the loading state', () async {
    await load();
    api.older = () async => {'message': 'Unavailable'};
    await load(more: true);
    expect((bloc.state as MessagesLoaded).isLoadingMore, isFalse);
    expect((bloc.state as MessagesLoaded).messages, hasLength(50));
  });
}
