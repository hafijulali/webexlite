import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexlite/core/services/webex_rest_transport.dart';

const _logPrefix = '[Webex message response] ';
const _optedIn = bool.fromEnvironment('WEBEX_DEBUG_MESSAGE_RESPONSES');
const _expectRelease = bool.fromEnvironment('WEBEX_TEST_EXPECT_RELEASE');

void main() {
  late List<String> logs;
  late _MessageAdapter adapter;
  late Dio dio;

  setUp(() {
    logs = [];
    final originalDebugPrint = debugPrint;
    debugPrint = (message, {wrapWidth}) {
      if (message != null && message.startsWith(_logPrefix)) {
        logs.add(message.substring(_logPrefix.length));
      }
    };
    addTearDown(() => debugPrint = originalDebugPrint);

    adapter = _MessageAdapter();
    dio = createWebexRestDio(adapter: adapter);
    addTearDown(() => dio.close(force: true));
  });

  test('message reads preserve unknown fields and redact credentials in logs',
      () async {
    if (_expectRelease) expect(kReleaseMode, isTrue);

    final response = await dio.get<dynamic>(
      '/messages',
      queryParameters: {'roomId': 'fixture-query-value'},
      options: Options(headers: {'Authorization': 'Bearer fixture-header'}),
    );
    expect(response.data, _MessageAdapter.listBody);

    await dio.get<dynamic>('/messages/fixture-message');

    if (!kDebugMode || !_optedIn) {
      expect(logs, isEmpty);
      return;
    }

    expect(logs, hasLength(2));
    for (final log in logs) {
      expect(log, isNot(contains('\n')));
      expect(log, isNot(contains('fixture-secret')));
      expect(log, isNot(contains('fixture-query-value')));
      expect(log, isNot(contains('fixture-header')));
      expect(log, isNot(contains('webexapis.com')));
      expect(log, isNot(contains('fixture-message')));
    }

    final listLog = jsonDecode(logs.first) as Map<String, dynamic>;
    expect(listLog, {
      'endpoint': '/v1/messages',
      'status': 200,
      'body': {
        'items': [
          {
            'id': 'sample',
            'text': 'Line one\nLine two',
            'reactions': [
              {
                'futureReactionProperty': {
                  'kind': 'heart',
                  'asset': 'https://example.invalid/asset',
                },
                'refresh_token': '[REDACTED]',
              }
            ],
          },
        ],
        'Authorization': '[REDACTED]',
        'x-API-Key': '[REDACTED]',
      },
    });
    final detailLog = jsonDecode(logs.last) as Map<String, dynamic>;
    expect(detailLog, {
      'endpoint': '/v1/messages/{id}',
      'status': 200,
      'body': {
        'id': 'sample',
        'reactionSummary': {'count': 1},
        'Set-Cookie': '[REDACTED]',
      },
    });
  });

  test('excludes unrelated origins, routes, writes, redirects, and non-JSON',
      () async {
    for (final path in [
      '/access_token',
      '/authorize',
      '/rooms',
      '/messages/',
      '/messages/sample/other',
      '/messages/sample%2Fother',
      'http://webexapis.com/v1/messages',
      'https://webexapis.com:444/v1/messages',
      'https://example.invalid/v1/messages',
      'https://webexapis.com.example.invalid/v1/messages',
    ]) {
      await dio.get<dynamic>(path);
    }

    await dio.post<dynamic>('/messages', data: {'text': 'fixture-request'});
    await dio.put<dynamic>('/messages/sample');
    await dio.delete<dynamic>('/messages/sample');

    adapter.redirected = true;
    await dio.get<dynamic>('/messages');

    adapter.redirected = false;
    adapter.json = false;
    await dio.get<dynamic>('/messages');
    expect(logs, isEmpty);
  });

  test('strips URL credentials in prose, Markdown, and HTML', () async {
    const body = {
      'text': 'See https://example.invalid/file?signature=fixture-prose, '
          'or (https://example.invalid/other?sig=fixture-parenthesis).',
      'markdown': '[File](https://example.invalid/file?sig=fixture-markdown) '
          'and <https://example.invalid/other#fixture-autolink>',
      'html': '<a href="https://fixture-user@example.invalid/file'
          '?signature=fixture-html&amp;version=1">File</a>',
    };
    adapter.bodyOverride = body;
    final response = await dio.get<dynamic>('/messages/fixture-message');

    expect(response.data, body);
    if (!kDebugMode || !_optedIn) {
      expect(logs, isEmpty);
      return;
    }
    expect(logs.single, isNot(contains('fixture-')));
    expect(jsonDecode(logs.single)['body'], {
      'text': 'See https://example.invalid/file, '
          'or (https://example.invalid/other).',
      'markdown': '[File](https://example.invalid/file) '
          'and <https://example.invalid/other>',
      'html': '<a href="https://example.invalid/file">File</a>',
    });
  });

  test('oversized bodies produce a valid omission record', () async {
    final oversizedBody = {'text': 'x' * (256 * 1024)};
    adapter.bodyOverride = oversizedBody;
    final response = await dio.get<dynamic>('/messages');

    expect(response.data, oversizedBody);
    if (!kDebugMode || !_optedIn) {
      expect(logs, isEmpty);
      return;
    }
    expect(jsonDecode(logs.single), {
      'endpoint': '/v1/messages',
      'status': 200,
      'bodyOmitted': 'size limit',
    });
  });

  test('a logging failure leaves the response available to callers', () async {
    debugPrint = (message, {wrapWidth}) => throw StateError('fixture logger');

    final response = await dio.get<dynamic>('/messages');
    expect(response.data, _MessageAdapter.listBody);
  });
}

class _MessageAdapter implements HttpClientAdapter {
  static const listBody = {
    'items': [
      {
        'id': 'sample',
        'text': 'Line one\nLine two',
        'reactions': [
          {
            'futureReactionProperty': {
              'kind': 'heart',
              'asset': 'https://fixture-secret-user@example.invalid/asset'
                  '?signature=fixture-secret-signature#fixture-secret-fragment',
            },
            'refresh_token': 'fixture-secret-refresh',
          }
        ],
      },
    ],
    'Authorization': 'fixture-secret-auth',
    'x-API-Key': 'fixture-secret-api-key',
  };

  bool redirected = false;
  bool json = true;
  Map<String, dynamic>? bodyOverride;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final body = bodyOverride ??
        (options.uri.path == '/v1/messages/fixture-message'
            ? {
                'id': 'sample',
                'reactionSummary': {'count': 1},
                'Set-Cookie': 'fixture-secret-cookie',
              }
            : listBody);
    return ResponseBody.fromString(
      json ? jsonEncode(body) : 'fixture-non-json',
      200,
      isRedirect: redirected,
      headers: {
        Headers.contentTypeHeader: [
          json ? Headers.jsonContentType : 'text/plain'
        ],
        'set-cookie': ['fixture-header-cookie'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
