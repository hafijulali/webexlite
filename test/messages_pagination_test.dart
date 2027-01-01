import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/logging/logging.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/history_segments.dart';
import 'package:webexlite/core/services/history_storage.dart';
import 'package:webexlite/core/services/message_history_pages.dart';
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
  Future<Map<String, dynamic>> Function() latest = () async => _page(0, 50);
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
      return latest();
    }
    cursors.add(before);
    return older();
  }
}

class _ObservedLazyBox extends Fake implements LazyBox<dynamic> {
  _ObservedLazyBox(this.inner);

  final LazyBox<dynamic> inner;
  final reads = <dynamic>[];
  final decodedIds = <String>[];
  Future<void> Function(dynamic key)? beforeRead;

  @override
  bool containsKey(dynamic key) => inner.containsKey(key);

  @override
  Future<dynamic> get(dynamic key, {dynamic defaultValue}) async {
    reads.add(key);
    await beforeRead?.call(key);
    final page = await inner.get(key, defaultValue: defaultValue);
    if (page is! Map || page['rows'] is! List) return page;
    return {
      ...page,
      'rows': [
        for (final row in page['rows'] as List)
          _ObservedRow(Map<String, dynamic>.from(row as Map), decodedIds),
      ],
    };
  }
}

class _ObservedRow extends MapBase<String, dynamic> {
  _ObservedRow(this.data, this.decodedIds);

  final Map<String, dynamic> data;
  final List<String> decodedIds;

  @override
  Iterable<String> get keys {
    decodedIds.add(data['id'] as String);
    return data.keys;
  }

  @override
  dynamic operator [](Object? key) => data[key];

  @override
  void operator []=(String key, dynamic value) => data[key] = value;

  @override
  void clear() => data.clear();

  @override
  dynamic remove(Object? key) => data.remove(key);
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
    expect((bloc.state as MessagesLoaded).messages, hasLength(50));
    expect((bloc.state as MessagesLoaded).hasMore, isTrue);
    final requests = api.cursors.length;
    await load(more: true);
    expect((bloc.state as MessagesLoaded).messages, hasLength(55));
    expect((bloc.state as MessagesLoaded).hasMore, isFalse);
    expect(api.cursors, hasLength(requests));
  });

  test('unchanged head refresh reuses packed continuation after scrolling',
      () async {
    final box = app.messagesDatabase = await Hive.openBox('messages');
    await bloc.close();
    bloc = MessagesBloc(webexApis: api);
    await load();
    await load(more: true);
    expect((bloc.state as MessagesLoaded).messages, hasLength(55));

    // The first refresh repacks the loaded tail. Subsequent refreshes with
    // the same rows and frontier must keep that continuation reachable.
    await load();
    final keys = box.keys.toSet();
    final head = MessageHistoryPages.headKey('room');
    final refreshPage = (box.get(head) as Map)['next'];
    for (var attempt = 0; attempt < 5; attempt++) {
      await load();
      expect((box.get(head) as Map)['next'], refreshPage);
      expect(box.keys.toSet(), keys);
    }

    await bloc.close();
    await box.close();
    app.messagesDatabase = await Hive.openBox('messages');
    api.latest = () async => throw StateError('offline');
    bloc = MessagesBloc(webexApis: api);
    await load();
    expect((bloc.state as MessagesLoaded).messages, hasLength(50));
    final requests = api.cursors.length;
    await load(more: true);
    final restored = bloc.state as MessagesLoaded;
    expect(restored.messages, hasLength(55));
    expect(restored.messages.last.id, 'message-54');
    expect(restored.hasMore, isFalse);
    expect(api.cursors, hasLength(requests));
  });

  test('native message refresh and offline scroll keep unrelated banks closed',
      () async {
    final legacy = await Hive.openBox<dynamic>('messages');
    final oldRows = [_message(99)];
    await legacy.put('retained-legacy', oldRows);
    await legacy.close();
    final legacyFile = File('${directory.path}/messages.hive');
    final originalBytes = await legacyFile.readAsBytes();
    var legacyOpens = 0;
    final bankDirectory =
        Directory('${directory.path}/history-segments-v1/messages');
    Map<String, int> banks() => {
          for (final entry in bankDirectory.listSync().whereType<File>())
            if (entry.path.endsWith('.hive')) entry.path: entry.lengthSync(),
        };

    final logical = openSegmentedHistory(directory.path, 'messages', () async {
      legacyOpens++;
      return Hive.openLazyBox<dynamic>('messages', crashRecovery: false);
    });
    MessageHistoryPages history(SegmentedHistoryBox cache) =>
        MessageHistoryPages(
            HistoryCache(() async => cache, isCurrent: () => true));
    await bloc.close();
    bloc = MessagesBloc(webexApis: api, history: history(logical));
    await load();
    await load(more: true);
    expect((bloc.state as MessagesLoaded).messages, hasLength(55));
    await load();
    await load();
    // Reclamation retires the old slot after each publication. Compare
    // logical bank stems, sizes and file count as the slots alternate.
    Map<String, int> footprint(Map<String, int> files) => {
          for (final entry in files.entries)
            entry.key.replaceFirst(RegExp(r'_[01]\.hive$'), ''): entry.value,
        };
    final warm = footprint(banks());
    expect(banks().length, warm.length);
    for (var attempt = 0; attempt < 5; attempt++) {
      await load();
      final current = banks();
      expect(current.length, warm.length);
      expect(footprint(current), warm);
    }
    final beforeUnrelated = banks();
    await logical.putAll({
      'other-native-room': [_message(150)]
    });
    final unrelated = File(
        banks().keys.toSet().difference(beforeUnrelated.keys.toSet()).single);
    await unrelated.writeAsBytes(const [0, 0, 0, 0], flush: true);

    await bloc.close();
    await Hive.close();
    legacyOpens = 0;
    final reopened = openSegmentedHistory(directory.path, 'messages', () async {
      legacyOpens++;
      return Hive.openLazyBox<dynamic>('messages', crashRecovery: false);
    });
    api.latest = () async => throw StateError('offline');
    final reopenedHistory = history(reopened);
    bloc = MessagesBloc(webexApis: api, history: reopenedHistory);
    await load();
    expect((bloc.state as MessagesLoaded).messages, hasLength(50));
    final requests = api.cursors.length;
    await load(more: true);
    expect((bloc.state as MessagesLoaded).messages.last.id, 'message-54');
    expect(api.cursors, hasLength(requests));
    expect(await reopenedHistory.searchValues(limit: 1).first, hasLength(50));
    expect(legacyOpens, 0);
    await expectLater(reopened.get('other-native-room'), throwsFormatException);
    expect(await reopened.get('retained-legacy'), oldRows);
    expect(legacyOpens, 1);
    expect(await legacyFile.readAsBytes(), originalBytes);
  });

  test('opening and scrolling get one lazy value and decode only its rows',
      () async {
    final box = await Hive.openLazyBox<dynamic>('paged-messages');
    final store = MessageHistoryPages(
        HistoryCache(() async => box, isCurrent: () => true));
    final head = MessageHistoryPages.headKey('room');
    final older = MessageHistoryPages.newPageKey();
    await store.writePage(
      older,
      MessageHistoryPage(
        rows: [_message(2), _message(3)],
        next: MessageHistoryPages.newPageKey(),
        before: _message(3)['created'] as String,
        requestedBefore: _message(1)['created'] as String,
        hasMore: false,
        readNext: false,
      ),
      () => true,
    );
    await store.writePage(
      head,
      MessageHistoryPage(
        rows: [_message(0), _message(1)],
        next: older,
        before: _message(1)['created'] as String,
        hasMore: true,
        readNext: true,
      ),
      () => true,
    );
    await box.put('room', [_message(90)]);
    await box.put('other-room', [_message(100)]);
    final observed = _ObservedLazyBox(box);
    final latest = Completer<Map<String, dynamic>>();
    api.latest = () => latest.future;
    await bloc.close();
    bloc = MessagesBloc(
      webexApis: api,
      history: MessageHistoryPages(
          HistoryCache(() async => observed, isCurrent: () => true)),
    );
    final initial = bloc.stream.firstWhere((state) => state is MessagesLoaded);
    bloc.add(const LoadMessages('room'));
    expect((await initial as MessagesLoaded).messages.map((m) => m.id),
        ['message-0', 'message-1']);
    expect(observed.reads, [head]);
    expect(observed.decodedIds, ['message-0', 'message-1']);
    final done = bloc.stream
        .firstWhere((state) => state is MessagesLoaded && !state.isRefreshing);
    latest.completeError(StateError('offline'));
    await done;
    await load(more: true);
    expect(observed.reads, [head, older]);
    expect(observed.decodedIds,
        ['message-0', 'message-1', 'message-2', 'message-3']);
    expect((bloc.state as MessagesLoaded).messages.length, 4);
    expect(api.cursors, isEmpty);
  });

  test('a delayed cold page never decodes or publishes after account switch',
      () async {
    final box = await Hive.openLazyBox<dynamic>('paged-messages');
    final account = app.currentAccountGeneration;
    final store = MessageHistoryPages(
        HistoryCache(() async => box, isCurrent: () => true));
    final head = MessageHistoryPages.headKey('room');
    final older = MessageHistoryPages.newPageKey();
    await store.writePage(
      older,
      MessageHistoryPage(
        rows: [_message(1)],
        next: MessageHistoryPages.newPageKey(),
        before: _message(1)['created'] as String,
        requestedBefore: _message(0)['created'] as String,
        hasMore: false,
        readNext: false,
      ),
      () => true,
    );
    await store.writePage(
      head,
      MessageHistoryPage(
        rows: [_message(0)],
        next: older,
        before: _message(0)['created'] as String,
        hasMore: true,
        readNext: true,
      ),
      () => true,
    );
    final entered = Completer<void>();
    final release = Completer<void>();
    final observed = _ObservedLazyBox(box)
      ..beforeRead = (key) async {
        if (key == older) {
          entered.complete();
          await release.future;
        }
      };
    api.latest = () async => throw StateError('offline');
    await bloc.close();
    bloc = MessagesBloc(
      webexApis: api,
      history: MessageHistoryPages(HistoryCache(() async => observed,
          isCurrent: () => account == app.currentAccountGeneration)),
    );
    await load();
    bloc.add(const LoadMoreMessages());
    await entered.future.timeout(const Duration(seconds: 2));
    ++app.currentAccountGeneration;
    release.complete();
    await bloc.close();
    expect((bloc.state as MessagesLoaded).messages.map((m) => m.id),
        ['message-0']);
    expect(observed.reads, [head, older]);
    expect(observed.decodedIds, ['message-0']);
    expect(api.cursors, isEmpty);
  });

  test('legacy fallback remains intact and an indexed gap resumes from REST',
      () async {
    final box = app.messagesDatabase = await Hive.openBox('messages');
    final legacy = List.generate(90, (i) => _message(200 + i));
    await box.putAll({'room': legacy, 'room_has_more': false});
    await bloc.close();
    bloc = MessagesBloc(webexApis: api);
    await load();
    expect(box.get('room'), legacy);
    expect(box.get('room_has_more'), isFalse);

    await bloc.close();
    api.latest = () async => throw StateError('offline refresh');
    bloc = MessagesBloc(webexApis: api);
    await load();
    expect((bloc.state as MessagesLoaded).messages, hasLength(50));
    await load(more: true);
    expect((bloc.state as MessagesLoaded).messages.last.id, 'message-249');
    await load(more: true);
    expect((bloc.state as MessagesLoaded).messages.last.id, 'message-289');
    expect(api.cursors, isEmpty);
    await load(more: true);
    expect(api.cursors, [_message(49)['created']]);
    final ids = (bloc.state as MessagesLoaded).messages.map((m) => m.id);
    expect(ids.take(55).last, 'message-54');
    expect(ids.last, 'message-289');
    expect(box.get('room'), legacy);
  });

  test('malformed history page exits the loading state', () async {
    await load();
    api.older = () async => {'message': 'Unavailable'};
    await load(more: true);
    expect((bloc.state as MessagesLoaded).isLoadingMore, isFalse);
    expect((bloc.state as MessagesLoaded).messages, hasLength(50));
  });
}
