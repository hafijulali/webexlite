import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/services/message_attachments.dart';
import 'package:webexlite/screens/messages_page/widgets/message_attachments.dart';

const fileUrl = 'https://webexapis.com/v1/contents/Y2lzY29zcGFyazovL2V1L0ZJTEU';
final pixel = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aWQAAAABJRU5ErkJggg==');

class _LoopbackTestBinding extends AutomatedTestWidgetsFlutterBinding {
  @override
  bool get overrideHttpClient => false;
}

class CredentialsApi implements WebexApis {
  String? credential = 'fixture-credential';
  final refreshes = <bool>[];
  @override
  Future<String?> getValidAccessToken({bool forceRefresh = false}) async {
    refreshes.add(forceRefresh);
    return forceRefresh && credential != null
        ? 'refreshed-fixture'
        : credential;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class AttachmentTransport implements HttpClientAdapter {
  final calls = <RequestOptions>[];
  int status = 200;
  List<int> statuses = [];
  int? declaredSize;
  Uint8List bytes = Uint8List.fromList([1, 2, 3]);
  Completer<ResponseBody>? stalledHeaders;
  Stream<Uint8List>? body;
  int cancelled = 0;
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    calls.add(options);
    unawaited(cancelFuture?.then((_) {
      cancelled++;
    }));
    if (stalledHeaders != null) return stalledHeaders!.future;
    if (body != null) return ResponseBody(body!, 200);
    return ResponseBody.fromBytes(
        bytes, statuses.isEmpty ? status : statuses.removeAt(0),
        headers: {
          'content-type': ['application/pdf'],
          'content-disposition': ['attachment; filename="report.pdf"'],
          if (declaredSize != null) 'content-length': ['$declaredSize']
        });
  }

  @override
  void close({bool force = false}) {}
}

class FilesBoundary {
  final calls = <String>[];
  String mime = 'application/pdf';
  String disposition = 'attachment; filename="report.pdf"';
  bool fail = false;
  Completer<void>? gate;

  Future<AttachmentResponse> request(Uri uri,
      {required bool metadataOnly, required int maxBytes}) async {
    calls.add(metadataOnly ? 'HEAD' : 'GET');
    await gate?.future;
    if (fail) throw const AttachmentException('Could not load attachment.');
    return AttachmentResponse(
      contentType: mime,
      contentDisposition: disposition,
      contentLength: 80,
      bytes: metadataOnly
          ? null
          : (mime == 'image/png' ? pixel : Uint8List.fromList([1, 2, 3])),
    );
  }
}

/// Keep production HTTPS URIs in the client, but deliver each individual hop
/// over a real loopback connection. The IO adapter still handles the HTTP
/// status, Location, streaming, cancellation and automatic-redirect setting.
class LoopbackAttachments implements HttpClientAdapter {
  LoopbackAttachments(this.server);
  final HttpServer server;
  final _io = IOHttpClientAdapter();
  final closedBodies = <String>[];
  final cancelledSources = <String>[];
  void Function(RequestOptions)? onHeaders;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final original = options.uri;
    final response = await _io.fetch(
        options.copyWith(
            path: original
                .replace(scheme: 'http', host: '127.0.0.1', port: server.port)
                .toString(),
            queryParameters: {},
            headers: {...options.headers, 'x-fixture-host': original.host}),
        requestStream,
        cancelFuture);
    late StreamController<Uint8List> source;
    StreamSubscription<Uint8List>? subscription;
    source = StreamController<Uint8List>(
        onListen: () {
          subscription = response.stream.listen(source.add,
              onError: source.addError, onDone: source.close);
        },
        onPause: () => subscription?.pause(),
        onResume: () => subscription?.resume(),
        onCancel: () {
          cancelledSources.add(original.path);
          return subscription?.cancel();
        });
    onHeaders?.call(options);
    return ResponseBody(source.stream, response.statusCode,
        headers: response.headers, onClose: () {
      closedBodies.add(original.path);
    });
  }

  @override
  void close({bool force = false}) => _io.close(force: force);
}

Future<Dio> attachmentServer(
    FutureOr<void> Function(HttpRequest request) handler) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    try {
      await handler(request);
    } on HttpException {
      // Tests intentionally abort incomplete HTTP responses.
    } on SocketException {
      // Tests intentionally abort incomplete HTTP responses.
    } finally {
      try {
        await request.response.close();
      } on HttpException {
        // The client may already have aborted its response.
      } on SocketException {
        // The client may already have aborted its response.
      }
    }
  });
  final dio = Dio()..httpClientAdapter = LoopbackAttachments(server);
  addTearDown(() async {
    dio.close(force: true);
    await server.close(force: true);
  });
  return dio;
}

Future<void> mount(WidgetTester tester, FilesBoundary boundary,
    {List<String> files = const [fileUrl],
    Brightness brightness = Brightness.light,
    AttachmentDownloader? download,
    WebexAttachmentStore? store}) async {
  await tester.pumpWidget(MaterialApp(
    theme: ThemeData(brightness: brightness),
    home: Scaffold(
        body: MessageAttachments(
      files: files,
      store: store ?? WebexAttachmentStore(request: boundary.request),
      downloader: download ?? (_) async {},
    )),
  ));
}

void main() {
  _LoopbackTestBinding();
  for (final rejection in [
    'declared oversize',
    'streamed oversize',
    'unsupported redirect',
    'HTTP error',
    'obsolete account at headers'
  ]) {
    test('aborts the upstream HTTP body after $rejection', () async {
      final finish = Completer<void>();
      var current = true;
      final dio = await attachmentServer((request) async {
        request.response.bufferOutput = false;
        if (rejection == 'declared oversize') {
          request.response.contentLength = 500;
        } else if (rejection == 'unsupported redirect') {
          request.response.statusCode = 302;
          request.response.headers
              .set('location', 'https://attacker.example/file');
        } else if (rejection == 'HTTP error') {
          request.response.statusCode = 500;
        }
        request.response.add([1, 2, 3]);
        await request.response.flush();
        await finish
            .future; // Body deliberately never completes during request.
      });
      addTearDown(() => finish.complete());
      final transport = dio.httpClientAdapter as LoopbackAttachments;
      if (rejection == 'obsolete account at headers') {
        transport.onHeaders = (_) => current = false;
      }
      final client = WebexAttachmentClient(CredentialsApi(),
          dio: dio, isCurrent: () => current);
      await expectLater(
          client.request(Uri.parse(fileUrl), metadataOnly: false, maxBytes: 2),
          throwsA(isA<AttachmentException>()));
      await Future<void>.delayed(Duration.zero);
      expect(transport.closedBodies, [Uri.parse(fileUrl).path]);
      expect(transport.cancelledSources, [Uri.parse(fileUrl).path]);
    });
  }

  test('aborts each redirect body before dispatching the next HTTP hop',
      () async {
    final finishRedirect = Completer<void>();
    late LoopbackAttachments transport;
    var abortedBeforeStorage = false;
    final dio = await attachmentServer((request) async {
      if (request.uri.path.startsWith('/v1/contents/')) {
        request.response.bufferOutput = false;
        request.response.statusCode = 302;
        request.response.headers
            .set('location', 'https://files.webexcontent.com/file');
        request.response.add([1]);
        await request.response.flush();
        await finishRedirect.future;
      } else {
        abortedBeforeStorage =
            transport.closedBodies.contains(Uri.parse(fileUrl).path) &&
                transport.cancelledSources.contains(Uri.parse(fileUrl).path);
        request.response.add([2]);
      }
    });
    addTearDown(() => finishRedirect.complete());
    transport = dio.httpClientAdapter as LoopbackAttachments;
    final result = await WebexAttachmentClient(CredentialsApi(), dio: dio)
        .request(Uri.parse(fileUrl), metadataOnly: false, maxBytes: 100);
    expect(result.bytes, [2]);
    expect(abortedBeforeStorage, isTrue);
  });

  for (final metadataOnly in [true, false]) {
    test(
        'follows content-to-storage redirects without sending storage a token '
        '(${metadataOnly ? 'HEAD' : 'GET'})', () async {
      final calls = <String>[];
      final credentials = <String?>[];
      final api = CredentialsApi();
      final dio = await attachmentServer((request) {
        final host = request.headers.value('x-fixture-host');
        calls.add('${request.method} $host${request.uri.path}');
        credentials.add(request.headers.value('authorization'));
        if (request.uri.path.startsWith('/v1/contents/')) {
          request.response.statusCode = 302;
          request.response.headers.set('location',
              'https://files.webexcontent.com/store?token=fixture-signed-url');
          request.response.headers
              .set('content-disposition', 'attachment; filename="report.pdf"');
        } else if (request.uri.path == '/store') {
          request.response.statusCode = 307;
          request.response.headers.set('location', '/final');
        } else {
          request.response.headers.contentType =
              ContentType('application', 'pdf');
          request.response.contentLength = 3;
          if (request.method == 'GET') request.response.add([1, 2, 3]);
        }
      });
      final result = await WebexAttachmentClient(api, dio: dio).request(
          Uri.parse(fileUrl),
          metadataOnly: metadataOnly,
          maxBytes: 100);
      expect(calls, [
        '${metadataOnly ? 'HEAD' : 'GET'} webexapis.com${Uri.parse(fileUrl).path}',
        '${metadataOnly ? 'HEAD' : 'GET'} files.webexcontent.com/store',
        '${metadataOnly ? 'HEAD' : 'GET'} files.webexcontent.com/final',
      ]);
      expect(credentials, ['Bearer fixture-credential', null, null]);
      expect(api.refreshes, [false]);
      expect(result.contentDisposition, 'attachment; filename="report.pdf"');
      expect(result.contentLength, 3);
      expect(result.bytes, metadataOnly ? isNull : [1, 2, 3]);
    });
  }

  test('relative content redirect retains same-origin authentication',
      () async {
    final credentials = <String?>[];
    final dio = await attachmentServer((request) {
      credentials.add(request.headers.value('authorization'));
      if (credentials.length == 1) {
        request.response.statusCode = 308;
        request.response.headers.set('location', '/v1/contents/region');
      } else {
        request.response.add([1]);
      }
    });
    final result = await WebexAttachmentClient(CredentialsApi(), dio: dio)
        .request(Uri.parse(fileUrl), metadataOnly: false, maxBytes: 100);
    expect(result.bytes, [1]);
    expect(credentials,
        ['Bearer fixture-credential', 'Bearer fixture-credential']);
  });

  test('documented legacy storage redirects never receive bearer credentials',
      () async {
    var host = '';
    final calls = <String?>[];
    final dio = await attachmentServer((request) {
      calls.add(request.headers.value('authorization'));
      if (request.uri.path.startsWith('/v1/contents/')) {
        request.response.statusCode = 301;
        request.response.headers.set('location', 'https://$host/file');
      } else {
        request.response.add([1]);
      }
    });
    final client = WebexAttachmentClient(CredentialsApi(), dio: dio);
    for (final storage in ['storage.clouddrive.com', 'files.rackcdn.com']) {
      host = storage;
      final result = await client.request(Uri.parse(fileUrl),
          metadataOnly: false, maxBytes: 100);
      expect(result.bytes, [1]);
    }
    expect(calls,
        ['Bearer fixture-credential', null, 'Bearer fixture-credential', null]);
  });

  test('storage HTTP 401 never refreshes or retries bearer authentication',
      () async {
    final api = CredentialsApi();
    final credentials = <String?>[];
    final dio = await attachmentServer((request) {
      credentials.add(request.headers.value('authorization'));
      if (credentials.length == 1) {
        request.response.statusCode = 302;
        request.response.headers
            .set('location', 'https://files.webexcontent.com/file');
      } else {
        request.response.statusCode = 401;
      }
    });
    await expectLater(
        WebexAttachmentClient(api, dio: dio)
            .request(Uri.parse(fileUrl), metadataOnly: false, maxBytes: 100),
        throwsA(isA<AttachmentException>().having(
            (error) => error.message, 'message', contains('HTTP 401'))));
    expect(credentials, ['Bearer fixture-credential', null]);
    expect(api.refreshes, [false]);
  });

  test('storage cannot redirect back to an authenticated content request',
      () async {
    final credentials = <String?>[];
    final dio = await attachmentServer((request) {
      credentials.add(request.headers.value('authorization'));
      request.response.statusCode = 302;
      request.response.headers.set(
          'location',
          credentials.length == 1
              ? 'https://files.webexcontent.com/file'
              : fileUrl);
    });
    await expectLater(
        WebexAttachmentClient(CredentialsApi(), dio: dio)
            .request(Uri.parse(fileUrl), metadataOnly: false, maxBytes: 100),
        throwsA(isA<AttachmentException>()));
    expect(credentials, ['Bearer fixture-credential', null]);
  });

  test('fresh hop requests do not inherit Dio default credentials or queries',
      () async {
    final calls = <String?>[];
    final dio = await attachmentServer((request) {
      calls.add(request.headers.value('authorization'));
      expect(request.uri.queryParameters.containsKey('access_token'), isFalse);
      expect(request.headers.value('cookie'), isNull);
      if (calls.length == 1) {
        request.response.statusCode = 303;
        request.response.headers
            .set('location', 'https://files.webexcontent.com/file');
      } else {
        request.response.add([1]);
      }
    });
    dio.options.headers['Authorization'] = 'Bearer default-must-not-leak';
    dio.options.headers['Cookie'] = 'session=default-must-not-leak';
    dio.options.queryParameters['access_token'] = 'default-must-not-leak';
    final result = await WebexAttachmentClient(CredentialsApi(), dio: dio)
        .request(Uri.parse(fileUrl), metadataOnly: false, maxBytes: 100);
    expect(result.bytes, [1]);
    expect(calls, ['Bearer fixture-credential', null]);
  });

  test('untrusted, malformed and downgrade redirects fail before dispatch',
      () async {
    var location = '';
    var calls = 0;
    final dio = await attachmentServer((request) {
      calls++;
      request.response.statusCode = 302;
      request.response.headers.set('location', location);
    });
    final client = WebexAttachmentClient(CredentialsApi(), dio: dio);
    for (final target in [
      'https://attacker.example/private',
      'https://webexcontent.com.attacker.example/private',
      'https://files.webexcontent.com:444/private',
      'http://files.webexcontent.com/private',
      'https://user:secret@files.webexcontent.com/private',
      'https://files.webexcontent.com/private#fragment',
      'https://webexapis.com/v1/people/me',
      'https://api.ciscospark.com/v1/contents/another-origin',
      'https://[malformed',
      '',
    ]) {
      location = target;
      final before = calls;
      await expectLater(
          client.request(Uri.parse(fileUrl),
              metadataOnly: false, maxBytes: 100),
          throwsA(isA<AttachmentException>()));
      expect(calls, before + 1, reason: 'must not request $target');
    }
  });

  test('redirect loops stop at a fixed hop limit', () async {
    var calls = 0;
    final dio = await attachmentServer((request) {
      calls++;
      request.response.statusCode = 302;
      request.response.headers
          .set('location', 'https://files.webexcontent.com/loop-$calls');
    });
    await expectLater(
        WebexAttachmentClient(CredentialsApi(), dio: dio)
            .request(Uri.parse(fileUrl), metadataOnly: false, maxBytes: 100),
        throwsA(isA<AttachmentException>().having(
            (error) => error.message, 'message', contains('redirect'))));
    expect(calls, 6);
  });

  test('redirected unknown-size bodies still enforce the streaming byte limit',
      () async {
    var calls = 0;
    final dio = await attachmentServer((request) {
      calls++;
      if (calls == 1) {
        request.response.statusCode = 302;
        request.response.headers
            .set('location', 'https://files.webexcontent.com/file');
      } else {
        request.response.add([1, 2, 3]);
      }
    });
    await expectLater(
        WebexAttachmentClient(CredentialsApi(), dio: dio)
            .request(Uri.parse(fileUrl), metadataOnly: false, maxBytes: 2),
        throwsA(isA<AttachmentException>().having(
            (error) => error.message, 'message', contains('size limit'))));
    expect(calls, 2);
  });

  for (final metadataOnly in [true, false]) {
    test(
        'end-to-end deadline cancels stalled ${metadataOnly ? 'HEAD headers' : 'GET first byte'} and deduplicated retry recovers',
        () async {
      final transport = AttachmentTransport();
      final headers = Completer<ResponseBody>();
      var bodyCancelled = false;
      final body = StreamController<Uint8List>(onCancel: () {
        bodyCancelled = true;
      });
      if (metadataOnly) {
        transport.stalledHeaders = headers;
      } else {
        transport.body = body.stream;
      }
      final client = WebexAttachmentClient(CredentialsApi(),
          dio: Dio()..httpClientAdapter = transport,
          requestTimeout: const Duration(milliseconds: 100));
      final store = WebexAttachmentStore(request: client.request);
      Future<Object> load() =>
          metadataOnly ? store.metadata(fileUrl, 0) : store.load(fileUrl, 0);
      final first = load();
      final second = load();
      try {
        await expectLater(
            Future.wait([first, second]).timeout(const Duration(seconds: 1),
                onTimeout: () => throw StateError(
                    'Attachment request remained stuck after deadline')),
            throwsA(isA<AttachmentException>().having(
                (error) => error.message, 'message', contains('timed out'))));
        await Future<void>.delayed(Duration.zero);
        expect(transport.calls, hasLength(1));
        expect(transport.cancelled, 1);
        if (!metadataOnly) expect(bodyCancelled, isTrue);
        expect(transport.calls.single.connectTimeout,
            const Duration(milliseconds: 100));
        transport.stalledHeaders = null;
        transport.body = null;
        await load();
        expect(transport.calls, hasLength(2));
      } finally {
        if (!headers.isCompleted) {
          headers.complete(ResponseBody.fromBytes([1], 200));
        }
        unawaited(body.close());
      }
    });
  }
  testWidgets('one compact paperclip and count; never fetches before expansion',
      (tester) async {
    final boundary = FilesBoundary();
    await mount(tester, boundary, files: List.filled(5, fileUrl));
    expect(find.byIcon(Icons.attach_file), findsOneWidget);
    expect(find.text('5'), findsOneWidget);
    expect(find.textContaining('Y2lz'), findsNothing);
    expect(boundary.calls, isEmpty);
    await tester.tap(find.byType(OutlinedButton));
    await tester.pumpAndSettle();
    expect(find.text('Attachments (5)'), findsOneWidget);
    expect(find.byTooltip('Download'), findsNWidgets(5));
    expect(boundary.calls, ['HEAD']);
  });

  testWidgets('PDF has filename and file fallback without downloading its body',
      (tester) async {
    final boundary = FilesBoundary();
    AttachmentFile? saved;
    await mount(tester, boundary, download: (file) async {
      saved = file;
    });
    await tester.tap(find.byType(OutlinedButton));
    await tester.pumpAndSettle();
    expect(find.text('report.pdf'), findsOneWidget);
    expect(find.byIcon(Icons.picture_as_pdf_outlined), findsOneWidget);
    expect(boundary.calls, ['HEAD']);
    await tester.tap(find.byTooltip('Download'));
    await tester.pumpAndSettle();
    expect(saved?.name, 'report.pdf');
    expect(saved?.bytes, [1, 2, 3]);
  });

  testWidgets('image MIME loads authenticated bytes and shows memory preview',
      (tester) async {
    final boundary = FilesBoundary()
      ..mime = 'image/png'
      ..disposition = 'inline; filename="photo.png"';
    await mount(tester, boundary);
    await tester.tap(find.byType(OutlinedButton));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    final image = tester.widget<Image>(find.byType(Image));
    expect((image.image as ResizeImage).imageProvider, isA<MemoryImage>());
    expect(boundary.calls, ['HEAD', 'GET']);
    await tester.tap(find.byTooltip('Download'));
    await tester.pumpAndSettle();
    expect(boundary.calls, ['HEAD', 'GET']);
  });

  testWidgets('errors stop loading and retry can recover', (tester) async {
    final boundary = FilesBoundary()..fail = true;
    await mount(tester, boundary);
    await tester.tap(find.byType(OutlinedButton));
    await tester.pumpAndSettle();
    expect(find.textContaining('Could not load'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    boundary.fail = false;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('report.pdf'), findsOneWidget);
  });

  for (final brightness in Brightness.values) {
    testWidgets('narrow $brightness dialog has no overflow or encoded names',
        (tester) async {
      tester.view.physicalSize = const Size(320, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final boundary = FilesBoundary()..disposition = '';
      await mount(tester, boundary, brightness: brightness);
      await tester.tap(find.byType(OutlinedButton));
      await tester.pumpAndSettle();
      expect(find.text('Attachment 1'), findsOneWidget);
      expect(find.textContaining('Y2lz'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  test('deduplicates in-flight requests and evicts errors for retry', () async {
    final boundary = FilesBoundary()..gate = Completer<void>();
    final store = WebexAttachmentStore(request: boundary.request);
    final first = store.metadata(fileUrl, 0);
    final second = store.metadata(fileUrl, 1);
    expect(boundary.calls, ['HEAD']);
    boundary.gate!.complete();
    expect((await first).name, (await second).name);
    await store.metadata(fileUrl, 0);
    expect(boundary.calls, ['HEAD']);
    boundary.fail = true;
    await expectLater(
        store.load(fileUrl, 0), throwsA(isA<AttachmentException>()));
    boundary.fail = false;
    await store.load(fileUrl, 0);
    expect(boundary.calls, ['HEAD', 'GET', 'GET']);
  });

  test(
      'friendly disposition names are decoded and paths removed; opaque URL never used',
      () async {
    final boundary = FilesBoundary()
      ..disposition = "attachment; filename*=UTF-8''Quarterly%20report.pdf";
    final store = WebexAttachmentStore(request: boundary.request);
    expect((await store.metadata(fileUrl, 0)).name, 'Quarterly report.pdf');
    final fallback = WebexAttachmentStore(
        request: (uri, {required metadataOnly, required maxBytes}) async =>
            const AttachmentResponse());
    expect((await fallback.metadata(fileUrl, 2)).name, 'Attachment 3');
    expect(attachmentFilename('attachment; filename="../../secret.txt"', 0),
        'secret.txt');
  });

  test('invalid and untrusted URLs never reach HTTP boundary', () async {
    final boundary = FilesBoundary();
    final store = WebexAttachmentStore(request: boundary.request);
    for (final url in [
      '',
      'not a URL',
      'http://webexapis.com/v1/contents/a',
      'https://evil.example/v1/contents/a',
      'https://webexapis.com.evil.example/v1/contents/a',
      'https://user:password@webexapis.com/v1/contents/a'
    ]) {
      await expectLater(
          store.metadata(url, 0), throwsA(isA<AttachmentException>()));
    }
    expect(boundary.calls, isEmpty);
  });

  test('obsolete account responses are rejected and not cached', () async {
    var current = true;
    final boundary = FilesBoundary()..gate = Completer<void>();
    final store = WebexAttachmentStore(
        request: boundary.request, isCurrent: () => current);
    final future = store.metadata(fileUrl, 0);
    current = false;
    boundary.gate!.complete();
    await expectLater(future, throwsA(isA<AttachmentException>()));
    await expectLater(
        store.load(fileUrl, 0), throwsA(isA<AttachmentException>()));
    expect(boundary.calls, ['HEAD']);
  });

  test(
      'transport uses bearer header only on allowlisted URLs and disables redirects',
      () async {
    final api = CredentialsApi();
    final transport = AttachmentTransport();
    final client =
        WebexAttachmentClient(api, dio: Dio()..httpClientAdapter = transport);
    final data = await client.request(Uri.parse(fileUrl),
        metadataOnly: false, maxBytes: 100);
    expect(data.bytes, [1, 2, 3]);
    expect(transport.calls.single.headers['Authorization'],
        'Bearer fixture-credential');
    expect(transport.calls.single.uri.queryParameters, isEmpty);
    expect(transport.calls.single.followRedirects, isFalse);
    expect(transport.calls.single.maxRedirects, 0);
    await expectLater(
        client.request(Uri.parse('https://evil.example/v1/contents/a'),
            metadataOnly: false, maxBytes: 100),
        throwsA(isA<AttachmentException>()));
    expect(transport.calls, hasLength(1));
  });

  test('401 refreshes once through Webex helper, never loops', () async {
    final api = CredentialsApi();
    final transport = AttachmentTransport()..statuses = [401, 401];
    final client =
        WebexAttachmentClient(api, dio: Dio()..httpClientAdapter = transport);
    await expectLater(
        client.request(Uri.parse(fileUrl), metadataOnly: false, maxBytes: 100),
        throwsA(isA<AttachmentException>()));
    expect(api.refreshes, [false, true]);
    expect(transport.calls, hasLength(2));
    expect(transport.calls.last.headers['Authorization'],
        'Bearer refreshed-fixture');
  });

  test(
      'missing credentials never dispatch; scan-blocked and redirected responses rejected',
      () async {
    final api = CredentialsApi()..credential = null;
    final transport = AttachmentTransport();
    final client =
        WebexAttachmentClient(api, dio: Dio()..httpClientAdapter = transport);
    await expectLater(
        client.request(Uri.parse(fileUrl), metadataOnly: true, maxBytes: 0),
        throwsA(isA<AttachmentException>()));
    expect(transport.calls, isEmpty);
    api.credential = 'fixture';
    for (final code in [302, 410, 423, 428, 500]) {
      transport.status = code;
      await expectLater(
          client.request(Uri.parse(fileUrl),
              metadataOnly: false, maxBytes: 100),
          throwsA(isA<AttachmentException>()));
    }
    expect(transport.calls, hasLength(5));
  });

  test('byte limit rejects both declared size and unknown-size streamed body',
      () async {
    final transport = AttachmentTransport()..declaredSize = 500;
    final client = WebexAttachmentClient(CredentialsApi(),
        dio: Dio()..httpClientAdapter = transport);
    await expectLater(
        client.request(Uri.parse(fileUrl), metadataOnly: false, maxBytes: 2),
        throwsA(isA<AttachmentException>()));
    transport.declaredSize = null;
    await expectLater(
        client.request(Uri.parse(fileUrl), metadataOnly: false, maxBytes: 2),
        throwsA(isA<AttachmentException>()));
  });

  testWidgets('active content MIME never becomes an image preview',
      (tester) async {
    final boundary = FilesBoundary()
      ..mime = 'image/svg+xml'
      ..disposition = 'inline; filename="drawing.svg"';
    await mount(tester, boundary);
    await tester.tap(find.byType(OutlinedButton));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsNothing);
    expect(find.byTooltip('Download'), findsOneWidget);
    expect(boundary.calls, ['HEAD']);
  });

  test('fallback download filenames always have a safe extension', () async {
    final file =
        AttachmentFile('Attachment 1', 'application/pdf', 3, Uint8List(3));
    expect(file.downloadName, 'Attachment 1.pdf');
    expect(AttachmentFile('unknown', '', null, Uint8List(1)).downloadName,
        'unknown.bin');
  });

  test('downloads support the standard Webex 100 MiB ceiling', () {
    expect(WebexAttachmentStore.downloadLimit, 100 * 1024 * 1024);
  });

  testWidgets('download error Retry repeats saving instead of only metadata',
      (tester) async {
    final boundary = FilesBoundary();
    var saves = 0;
    await mount(tester, boundary, download: (_) async {
      saves++;
      if (saves == 1) throw StateError('cancelled by platform');
    });
    await tester.tap(find.byType(OutlinedButton));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Download'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(saves, 2);
  });
}
