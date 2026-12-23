import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:packer/logging/logging.dart';
import 'package:packer/network/apiclient.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/messages_page/bloc/messages_bloc.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_event.dart';
import 'package:webexlite/screens/messages_page/bloc/messages_state.dart';

Map<String, dynamic> message(int number) => {
      'id': 'synthetic-$number',
      'roomId': 'test-room',
      'roomType': 'group',
      'text': 'Plain message',
      'created': DateTime.utc(2026, 1, 1, 12)
          .subtract(Duration(minutes: number))
          .toIso8601String(),
    };

Map<String, dynamic> card(Map<String, dynamic> content) => {
      'contentType': 'application/vnd.microsoft.card.adaptive',
      'content': {'type': 'AdaptiveCard', 'version': '1.2', ...content},
    };

Map<String, dynamic> cardMessage(int number) => {
      ...message(number),
      'text': 'Synthetic card fallback',
      'parentId': 'synthetic-parent',
      'files': ['https://example.invalid/synthetic'],
      'attachments': [
        card({
          'body': [
            {'type': 'TextBlock', 'text': 'Synthetic card'}
          ]
        }),
        card({
          'body': [
            {'type': 'ColumnSet', 'columns': []},
          ],
          'actions': [],
        }),
        card({
          'body': [],
          'actions': [
            {'type': 'Action.Submit', 'title': 'Submit', 'data': {}},
          ],
        }),
        card({
          'body': [
            {'type': 'TextBlock', 'text': 'Supported card'},
          ],
          'actions': [],
        }),
      ],
    };

class RecordingLogger implements PackerLogger {
  final errors = <(String, String?)>[];

  @override
  Future<void> error(String message,
      {String? source,
      StackTrace? stackTrace,
      Map<String, dynamic>? extra,
      Map<String, String>? tags}) async {
    errors.add((message, source));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory logs;
  setUpAll(() async {
    logs = await Directory.systemTemp.createTemp('message-parser-test-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (_) async => logs.path,
    );
  });
  tearDownAll(() => logs.delete(recursive: true));

  late Dio dio;
  late MessagesBloc bloc;
  late RecordingLogger logger;
  late List<String?> beforeRequests;
  late List<Map<String, dynamic>> latestRows;

  setUp(() {
    logger = RecordingLogger();
    app.logger = logger;
    beforeRequests = <String?>[];
    latestRows = [for (var n = 0; n < 49; n++) message(n), cardMessage(49)];
    dio = Dio(BaseOptions(baseUrl: 'https://example.invalid/v1'));
    dio.interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
      expect(options.path, '/messages');
      expect(options.queryParameters['roomId'], 'test-room');
      expect(options.queryParameters['max'], 50);
      final before = options.queryParameters['before'] as String?;
      beforeRequests.add(before);
      final rows = before == null
          ? latestRows
          : [
              cardMessage(50),
              {...message(51), 'text': 'Synthetic sibling'},
            ];
      handler.resolve(Response<dynamic>(
        requestOptions: options,
        statusCode: 200,
        data: {'items': rows},
      ));
    }));
    bloc = MessagesBloc(
      webexApis: WebexApis(
        customApiClient: DioApiClient(dio: dio),
        logger: logger,
      ),
    );
  });

  tearDown(() async {
    await bloc.close();
    dio.close();
    app.logger = null;
  });

  test('keeps card message metadata, supported attachments, and older pages',
      () async {
    final initial = bloc.stream.whereTypeLoaded().first;
    bloc.add(const LoadMessages('test-room'));
    final loaded = await initial.timeout(const Duration(seconds: 3));
    expect(loaded.messages.map((row) => row.id),
        List.generate(50, (n) => 'synthetic-$n'));
    expect(loaded.hasMore, isTrue);
    final card = loaded.messages.last;
    expect(card.text, 'Synthetic card fallback');
    expect(card.parentId, 'synthetic-parent');
    expect(card.files, ['https://example.invalid/synthetic']);
    expect(card.attachments!.single.content.body.single.text, 'Supported card');
    expect(logger.errors, isEmpty);

    final next = bloc.stream.whereTypeLoaded().first;
    bloc.add(const LoadMoreMessages());
    final older = await next.timeout(const Duration(seconds: 3));
    expect(beforeRequests, [null, message(49)['created']]);
    expect(older.messages, hasLength(52));
    expect(older.messages.last.id, 'synthetic-51');
    expect(older.hasMore, isFalse);
    expect(logger.errors, isEmpty);
  });

  test('room search keeps card fallback text and matches from the next page',
      () async {
    final result = bloc.stream
        .whereTypeLoaded()
        .where((state) => state is MessagesSearchLoaded && !state.isSearching)
        .first;
    bloc.add(const SearchMessages(roomId: 'test-room', query: 'Synthetic'));
    final completed = await result.timeout(const Duration(seconds: 3));
    expect(completed.messages.map((row) => row.id),
        ['synthetic-49', 'synthetic-50', 'synthetic-51']);
    expect(completed.paginationError, isNull);
    expect(beforeRequests, [null, message(49)['created']]);
  });

  test('accepts absent or null attachments and still rejects invalid rows',
      () async {
    latestRows = [
      message(0),
      {...message(1), 'attachments': null, 'isVoiceClip': true, 'text': null},
      {...cardMessage(2), 'roomType': null},
      cardMessage(3)..remove('roomType'),
    ];
    final initial = bloc.stream.whereTypeLoaded().first;
    bloc.add(const LoadMessages('test-room'));
    final loaded = await initial.timeout(const Duration(seconds: 3));
    expect(
        loaded.messages.map((row) => row.id), ['synthetic-0', 'synthetic-1']);
    expect(loaded.messages.last.isVoiceClip, isTrue);
    expect(loaded.messages.last.attachments, isNull);
    expect(logger.errors,
        List.filled(2, ('Error parsing API message', 'MessagesBloc')));
  });
}

extension on Stream<MessagesState> {
  Stream<MessagesLoaded> whereTypeLoaded() =>
      where((state) => state is MessagesLoaded && !state.isLoadingMore)
          .cast<MessagesLoaded>();
}
