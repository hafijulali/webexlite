import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/core/apicontract.dart';
import 'package:webexlite/core/services/app_logging.dart';
import 'package:webexlite/core/services/webex_rest_diagnostics.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';

class _FixtureAdapter implements HttpClientAdapter {
  String body = '{}';
  int status = 200;
  String type = Headers.jsonContentType;
  final redirects = <RedirectRecord>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options, Stream<Uint8List>? stream,
          Future<void>? cancelled) async =>
      ResponseBody.fromString(body, status, headers: {
        Headers.contentTypeHeader: [type],
        'set-cookie': ['response-header-sentinel'],
      })
        ..redirects = redirects;

  @override
  void close({bool force = false}) {}
}

class _LogPicker extends FilePicker {
  Uint8List? bytes;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    this.bytes = bytes;
    return '/selected/logs.zip';
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.flutter.io/path_provider');
  late Directory directory;
  late _FixtureAdapter adapter;
  late Dio dio;
  late bool debug;

  setUp(() async {
    debug = true;
    directory = await Directory.systemTemp.createTemp('webexlite-response-');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (_) async => directory.path);
    adapter = _FixtureAdapter();
    dio = createWebexRestDio(adapter: adapter);
  });

  tearDown(() async {
    dio.close(force: true);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    await directory.delete(recursive: true);
  });

  Future<Response<dynamic>> read({String route = '/messages'}) =>
      withForegroundMessageResponseDiagnostics(() => dio.get<dynamic>(route,
          queryParameters: {'roomId': 'private-query-sentinel'},
          options: Options(headers: {
            'Authorization': 'Bearer request-token-sentinel',
            'Cookie': 'request-cookie-sentinel',
          })));

  test('SDK foreground response logs one compact record and exports it intact',
      () async {
    final logger = await createAppLogger(debugEnabled: () => debug);
    addTearDown(logger.dispose);
    final api = createWebexRestApi(
        token: Token(
          accessToken: 'request-token-sentinel',
          refreshToken: 'refresh-token-sentinel',
          expiresIn: DateTime.now().add(const Duration(days: 1)),
        ),
        dio: dio);
    adapter.body = jsonEncode({
      'items': [
        {
          'roomType': 'group',
          'text': 42,
          'html': null,
          'accessToken': 'access-key-sentinel',
          'attachments': [
            {
              'content': {
                'CLIENT_SECRET': 'nested-secret-sentinel',
                'url':
                    'https://username:password@example.invalid/?x=url-sentinel',
              },
            },
          ],
        },
        {'text': 'A synthetic message\nsecond line'},
        {'text': 'request-token-sentinel', 'roomId': 'private-query-sentinel'},
        {'text': 'password=embedded-secret-sentinel'},
        null,
      ],
    });
    final response = await withForegroundMessageResponseDiagnostics(
        () => api.getMessages(roomId: 'private-query-sentinel'));
    expect(response, jsonDecode(adapter.body));
    final lines = await logger.logFile.readAsLines();
    final entry = lines.singleWhere((line) => line.contains(' body='));
    expect(
        entry,
        matches(RegExp(
            r'\[DEBUG\] \[WebexLite\] GET /v1/messages status=200 elapsedMs=\d+ body=')));
    expect(entry, isNot(contains('sentinel')));
    final items =
        (jsonDecode(entry.split(' body=').last) as Map)['items'] as List;
    expect(items[0], {
      'roomType': 'group',
      'text': 42,
      'html': null,
      'accessToken': '[REDACTED]',
      'attachments': [
        {
          'content': {
            'CLIENT_SECRET': '[REDACTED]',
            'url': '[REDACTED]',
          },
        },
      ],
    });
    expect(items[1], {'text': 'A synthetic message\nsecond line'});
    expect(items[2], {'text': '[REDACTED]', 'roomId': '[REDACTED]'});
    expect(items[3], {'text': '[REDACTED]'});
    expect(items[4], isNull);

    final picker = _LogPicker();
    FilePicker.platform = picker;
    await logger.exportLogs();
    final archived =
        ZipDecoder().decodeBytes(picker.bytes!).findFile('app.log');
    expect(utf8.decode(archived!.content), '${lines.join('\n')}\n');
  });

  test('opt-out leaves responses and errors with normal Dio decoding',
      () async {
    debug = false;
    final logger = await createAppLogger(debugEnabled: () => debug);
    addTearDown(logger.dispose);
    expect(
      logAppDebugMessageResponse(() => fail('Debug-off projection was called')),
      isFalse,
    );
    adapter.body = '{"items":[{"text":"opt-out-sentinel"}]}';
    expect((await read()).data, jsonDecode(adapter.body));
    adapter.body = '{"items":';
    await expectLater(read(), throwsA(isA<DioException>()));
    expect(await logger.logFile.readAsString(),
        isNot(contains(RegExp('sentinel|apiMessages| body='))));
  });

  test('errors, invalid JSON, other routes, binary and redirects are body-free',
      () async {
    final logger = await createAppLogger(debugEnabled: () => debug);
    addTearDown(logger.dispose);
    adapter.body = '{"items":[{"text":"body-sentinel"}]}';
    await dio.get<dynamic>('/messages');
    await read(route: '/access_token');
    await read(route: 'https://userinfo-sentinel@webexapis.com/v1/messages');
    adapter.status = 403;
    await expectLater(read(), throwsA(isA<DioException>()));
    adapter.status = 200;
    adapter.body = '{"items":';
    await expectLater(read(), throwsA(isA<DioException>()));
    adapter.type = 'application/octet-stream';
    adapter.body = 'binary-sentinel';
    expect((await read()).data, 'binary-sentinel');
    adapter.type = Headers.jsonContentType;
    adapter.body = '{"items":[{"text":"redirect-sentinel"}]}';
    adapter.redirects.add(RedirectRecord(
        302, 'GET', Uri.parse('https://webexapis.com/v1/messages')));
    await read();
    final text = await logger.logFile.readAsString();
    expect(text, contains('apiMessages outcome=failed'));
    expect(text, contains('status=403'));
    expect(text, isNot(contains(RegExp('sentinel| body='))));
  });

  test('large payload and active log size guards omit bodies', () async {
    final logger = await createAppLogger(debugEnabled: () => debug);
    addTearDown(logger.dispose);
    adapter.body = jsonEncode({
      'items': [
        {'text': 'a' * 2030}
      ]
    });
    expect((await read()).data, jsonDecode(adapter.body));
    expect(await logger.logFile.readAsString(), isNot(contains(' body=')));
    await Future<void>.delayed(const Duration(milliseconds: 1050));
    final file = await logger.logFile.open(mode: FileMode.append);
    await file.truncate(2 * 1024 * 1024);
    await file.close();
    adapter.body = '{"items":[{"text":"too-full-sentinel"}]}';
    await read();
    final text = await logger.logFile.readAsString();
    expect(text, contains('apiMessages outcome=complete'));
    expect(text, isNot(contains(RegExp('sentinel| body='))));
  });

  test('large pages keep complete rows and mark the omitted suffix', () async {
    final logger = await createAppLogger(debugEnabled: () => debug);
    addTearDown(logger.dispose);
    adapter.body = jsonEncode({
      'items': [
        {'text': 42, 'html': null},
        {'text': 'a' * 2030},
      ],
    });
    expect((await read()).data, jsonDecode(adapter.body));
    final lines = await logger.logFile.readAsLines();
    final entry = lines.singleWhere((line) => line.contains(' body='));
    expect(entry, contains('bodyTruncated=true'));
    expect(utf8.encode(entry).length, lessThanOrEqualTo(2048));
    expect(jsonDecode(entry.split(' body=').last), {
      'items': [
        {'text': 42, 'html': null},
      ],
    });
  });

  test('back-to-back foreground reads preserve responses and bound log rate',
      () async {
    final logger = await createAppLogger(debugEnabled: () => debug);
    addTearDown(logger.dispose);
    adapter.body = '{"items":[]}';
    final responses = await Future.wait([read(), read(), read()]);
    expect(responses.map((response) => response.data),
        everyElement(equals({'items': []})));
    final lines = await logger.logFile.readAsLines();
    expect(lines.where((line) => line.contains(' body=')), hasLength(1));
    expect(
        lines.where((line) =>
            line.contains('[WebexREST] GET resource=apiMessages') &&
            line.contains('response=collection items=0')),
        hasLength(3));
    expect(
        lines.where((line) =>
            line.contains('[WebexLite] apiMessages outcome=complete')),
        hasLength(2));
  });
}
