import 'webex_rest_diagnostics.dart';
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:webexapis/webexapis.dart';

class AttachmentException implements Exception {
  const AttachmentException(this.message);
  final String message;
  @override
  String toString() => message;
}

class AttachmentResponse {
  const AttachmentResponse(
      {this.contentType,
      this.contentDisposition,
      this.contentLength,
      this.bytes});
  final String? contentType;
  final String? contentDisposition;
  final int? contentLength;
  final Uint8List? bytes;
}

class AttachmentMetadata {
  const AttachmentMetadata(this.name, this.mime, this.size);
  final String name;
  final String mime;
  final int? size;
  bool get isImage => const {
        'image/png',
        'image/jpeg',
        'image/gif',
        'image/webp',
        'image/bmp'
      }.contains(mime);
}

class AttachmentFile extends AttachmentMetadata {
  AttachmentFile(super.name, super.mime, super.size, this.bytes);
  final Uint8List bytes;
  String get downloadName {
    if (RegExp(r'\.[A-Za-z0-9]{1,10}$').hasMatch(name)) return name;
    final extension = const {
          'image/png': 'png',
          'image/jpeg': 'jpg',
          'image/gif': 'gif',
          'image/webp': 'webp',
          'image/bmp': 'bmp',
          'application/pdf': 'pdf',
          'text/plain': 'txt',
          'application/zip': 'zip',
          'audio/mpeg': 'mp3',
          'video/mp4': 'mp4'
        }[mime] ??
        'bin';
    return '$name.$extension';
  }
}

typedef AttachmentRequest = Future<AttachmentResponse> Function(Uri uri,
    {required bool metadataOnly, required int maxBytes});

/// Names come only from response metadata, never Webex's opaque content IDs.
String attachmentFilename(String? disposition, int index) {
  var name = '';
  if (disposition != null) {
    final extended =
        RegExp(r"filename\*\s*=\s*(?:UTF-8)?''([^;]+)", caseSensitive: false)
            .firstMatch(disposition)
            ?.group(1);
    if (extended != null) {
      try {
        name = Uri.decodeComponent(extended.trim());
      } catch (_) {/* fallback */}
    }
    if (name.isEmpty) {
      final match =
          RegExp(r'filename\s*=\s*(?:"([^"]*)"|([^;]*))', caseSensitive: false)
              .firstMatch(disposition);
      name = match?.group(1) ?? match?.group(2) ?? '';
    }
  }
  name = name
      .replaceAll('\\', '/')
      .split('/')
      .last
      .replaceAll(
          RegExp(r'[\x00-\x1f\x7f<>:"|?*\u202a-\u202e\u2066-\u2069]'), '')
      .trim();
  if (name.isEmpty || name == '.' || name == '..') {
    return 'Attachment ${index + 1}';
  }
  return name.length > 180 ? name.substring(name.length - 180) : name;
}

Uri attachmentUri(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment ||
      (uri.hasPort && uri.port != 443) ||
      !const {'webexapis.com', 'api.ciscospark.com'}.contains(uri.host) ||
      !uri.path.startsWith('/v1/contents/') ||
      uri.path.length <= '/v1/contents/'.length ||
      uri.queryParameters.keys.any((key) => const {
            'access_token',
            'authorization',
            'token'
          }.contains(key.toLowerCase()))) {
    throw const AttachmentException(
        'This attachment link is unavailable or unsupported.');
  }
  return uri;
}

/// A deliberately separate transport: Packer GET ignores Options and its debug
/// mode logs credentials. Webex's credential helper still owns OAuth refresh.
class WebexAttachmentClient {
  WebexAttachmentClient(this.api,
      {Dio? dio,
      bool Function()? isCurrent,
      this.requestTimeout = const Duration(seconds: 25)})
      : _dio =
            dio ?? attachWebexRestDiagnostics(Dio(), operation: 'attachment'),
        _isCurrent = isCurrent ?? (() => true);
  final WebexApis api;
  final Dio _dio;
  final bool Function() _isCurrent;
  final Duration requestTimeout;
  static const _maxRedirects = 5;

  Uri _redirectTarget(Uri origin, Uri current, String? location,
      {required bool authenticated}) {
    const failure = AttachmentException(
        'This attachment redirected to an unsupported location and could not be opened safely.');
    if (location == null || location.trim().isEmpty) throw failure;
    final Uri target;
    try {
      target = current.resolve(location);
    } on FormatException {
      throw failure;
    }
    // Only content requests on the ORIGINAL origin may carry the Webex token.
    // Once storage is reached, redirects cannot re-enter authenticated APIs.
    if (authenticated && target.origin == origin.origin) {
      try {
        return attachmentUri(target.toString());
      } on AttachmentException {
        throw failure;
      }
    }
    // Cisco's documented content storage (including legacy retained files).
    // Do not allow all shared cloud providers/CDNs: unrelated tenants can own
    // those hosts. Signed storage queries are allowed, but never logged/cached.
    final storage = const [
      'webexcontent.com',
      'clouddrive.com',
      'rackcdn.com'
    ].any(
        (domain) => target.host == domain || target.host.endsWith('.$domain'));
    if (target.scheme != 'https' ||
        target.userInfo.isNotEmpty ||
        target.hasFragment ||
        (target.hasPort && target.port != 443) ||
        !storage) {
      throw failure;
    }
    return target;
  }

  Future<AttachmentResponse> request(Uri uri,
      {required bool metadataOnly, required int maxBytes}) async {
    attachmentUri(uri.toString());
    final cancellation = CancelToken();
    StreamIterator<Uint8List>? body;
    try {
      // One deadline covers credential lookup/refresh, connection, headers,
      // both possible HTTP attempts, all redirects and the streamed body.
      return await _request(uri,
              metadataOnly: metadataOnly,
              maxBytes: maxBytes,
              cancellation: cancellation,
              onBody: (iterator) => body = iterator)
          .timeout(requestTimeout, onTimeout: () {
        cancellation.cancel('Attachment deadline exceeded');
        unawaited(body?.cancel().catchError((Object _) {}));
        throw const AttachmentException(
            'Attachment request timed out. Try again.');
      });
    } finally {
      // Consumer cancellation alone does not stop Dio's eagerly subscribed
      // upstream HTTP stream. Always cancel the request, including early exits.
      unawaited(body?.cancel().catchError((Object _) {}));
      if (!cancellation.isCancelled) {
        cancellation.cancel('Attachment request finished');
      }
    }
  }

  Future<AttachmentResponse> _request(Uri uri,
      {required bool metadataOnly,
      required int maxBytes,
      required CancelToken cancellation,
      required void Function(StreamIterator<Uint8List>) onBody}) async {
    void checkActive() {
      _checkCurrent();
      if (cancellation.isCancelled) {
        throw const AttachmentException(
            'Attachment request timed out. Try again.');
      }
    }

    try {
      for (var attempt = 0; attempt < 2; attempt++) {
        checkActive();
        final token = await api.getValidAccessToken(forceRefresh: attempt > 0);
        checkActive();
        if (token == null || token.isEmpty) {
          throw const AttachmentException('Sign in again to open attachments.');
        }
        var target = uri;
        var authenticated = true;
        var redirects = 0;
        String? redirectDisposition;
        while (true) {
          checkActive();
          final hop = CancelToken();
          unawaited(cancellation.whenCancel.then((_) {
            if (!hop.isCancelled) hop.cancel('Attachment request cancelled');
          }));
          StreamIterator<Uint8List>? iterator;
          try {
            // Fresh options avoid inheriting Dio base credentials, cookies or
            // query parameters onto a signed storage URL. Never use automatic
            // redirects: validate each destination before dispatching that hop.
            final response = await _dio.fetch<ResponseBody>(RequestOptions(
                path: target.toString(),
                cancelToken: hop,
                method: metadataOnly ? 'HEAD' : 'GET',
                responseType: ResponseType.stream,
                headers:
                    authenticated ? {'Authorization': 'Bearer $token'} : {},
                followRedirects: false,
                maxRedirects: 0,
                connectTimeout: requestTimeout,
                sendTimeout: requestTimeout,
                receiveTimeout: requestTimeout,
                validateStatus: (_) => true));
            // Claim the consumer immediately: an obsolete account can reject the
            // headers below, before any body is read. Cleanup must still own it.
            final stream = response.data?.stream;
            if (stream != null) {
              iterator = StreamIterator(stream);
              onBody(iterator);
            }
            checkActive();
            final status = response.statusCode ?? 0;
            if (status == 401 && authenticated && attempt == 0) {
              break; // Refresh once, restarting from the original content URL.
            }
            if (const {301, 302, 303, 307, 308}.contains(status)) {
              if (redirects++ >= _maxRedirects) {
                throw const AttachmentException(
                    'This attachment has too many redirects. Try again.');
              }
              redirectDisposition ??=
                  response.headers.value('content-disposition');
              target = _redirectTarget(
                  uri, target, response.headers.value('location'),
                  authenticated: authenticated);
              authenticated = authenticated && target.origin == uri.origin;
              continue;
            }
            if (status < 200 || status >= 300) {
              throw AttachmentException(
                  'Could not load attachment (HTTP $status). Try again.');
            }
            final size =
                int.tryParse(response.headers.value('content-length') ?? '');
            final contentType = response.headers.value('content-type');
            final disposition = response.headers.value('content-disposition') ??
                redirectDisposition;
            if (metadataOnly) {
              return AttachmentResponse(
                  contentType: contentType,
                  contentDisposition: disposition,
                  contentLength: size);
            }
            if (size != null && size > maxBytes) {
              throw const AttachmentException(
                  'This attachment exceeds the safe size limit.');
            }
            final builder = BytesBuilder(copy: false);
            if (iterator == null) {
              throw const AttachmentException(
                  'The attachment response was empty.');
            }
            while (await iterator.moveNext()) {
              checkActive();
              final chunk = iterator.current;
              if (builder.length + chunk.length > maxBytes) {
                throw const AttachmentException(
                    'This attachment exceeds the safe size limit.');
              }
              builder.add(chunk);
            }
            checkActive();
            return AttachmentResponse(
                contentType: contentType,
                contentDisposition: disposition,
                contentLength: size,
                bytes: builder.takeBytes());
          } finally {
            // Cancel our consumer first, so Dio's cancellation error cannot
            // become an unhandled stream error. Then abort the actual HTTP hop
            // (including redirects/HEAD/errors) without cancelling its successor.
            try {
              await iterator?.cancel();
            } finally {
              if (!hop.isCancelled) hop.cancel('Attachment hop finished');
              await hop.whenCancel;
            }
          }
        }
      }
      throw const AttachmentException('Sign in again to open attachments.');
    } on AttachmentException {
      rethrow;
    } catch (_) {
      // Never expose Dio's URL, request headers, or raw browser error.
      throw const AttachmentException(
          'Could not load attachment. Check your connection or sign in again; browser access may be blocked.');
    }
  }

  void _checkCurrent() {
    if (!_isCurrent()) {
      throw const AttachmentException(
          'Your account changed. Reopen this attachment.');
    }
  }
}

class WebexAttachmentStore {
  WebexAttachmentStore(
      {required AttachmentRequest request, bool Function()? isCurrent})
      : _request = request,
        _isCurrent = isCurrent ?? (() => true);
  static const previewLimit = 8 * 1024 * 1024;
  static const downloadLimit = 100 * 1024 * 1024;
  static const _cacheLimit = 12 * 1024 * 1024;
  static final _sessions = Expando<_AttachmentSession>();

  static WebexAttachmentStore forApi(
      WebexApis api, int generation, int Function() currentGeneration) {
    final previous = _sessions[api];
    if (previous?.generation == generation) return previous!.store;
    bool current() => generation == currentGeneration();
    final client = WebexAttachmentClient(api, isCurrent: current);
    final store =
        WebexAttachmentStore(request: client.request, isCurrent: current);
    _sessions[api] = _AttachmentSession(generation, store);
    return store;
  }

  final AttachmentRequest _request;
  final bool Function() _isCurrent;
  bool get isCurrent => _isCurrent();
  final _metadata = <String, AttachmentResponse>{};
  final _files = <String, AttachmentResponse>{};
  final _pending = <String, Future<AttachmentResponse>>{};
  int _cachedBytes = 0;

  Future<AttachmentMetadata> metadata(String url, int index) async {
    final result = await _get(url, metadataOnly: true, maxBytes: 0);
    return _describe(result, index);
  }

  Future<AttachmentFile> load(String url, int index,
      {bool preview = false}) async {
    final limit = preview ? previewLimit : downloadLimit;
    final result = await _get(url, metadataOnly: false, maxBytes: limit);
    final info = _describe(result, index);
    final bytes = result.bytes;
    if (bytes == null || bytes.isEmpty) {
      throw const AttachmentException('The attachment is empty.');
    }
    if (bytes.length > limit) {
      throw const AttachmentException(
          'This attachment exceeds the safe size limit.');
    }
    return AttachmentFile(info.name, info.mime, info.size, bytes);
  }

  AttachmentMetadata _describe(AttachmentResponse data, int index) =>
      AttachmentMetadata(
          attachmentFilename(data.contentDisposition, index),
          (data.contentType ?? '').split(';').first.trim().toLowerCase(),
          data.contentLength);

  Future<AttachmentResponse> _get(String url,
      {required bool metadataOnly, required int maxBytes}) async {
    final uri = attachmentUri(url);
    _checkCurrent();
    final cache = metadataOnly ? _metadata : _files;
    final cached = cache.remove(url);
    if (cached != null) {
      cache[url] = cached;
      return cached;
    }
    final key = '$url:${metadataOnly ? 'HEAD' : maxBytes}';
    return _pending[key] ??= _fetch(uri, key, metadataOnly, maxBytes);
  }

  Future<AttachmentResponse> _fetch(
      Uri uri, String key, bool metadataOnly, int maxBytes) async {
    try {
      final data =
          await _request(uri, metadataOnly: metadataOnly, maxBytes: maxBytes);
      _checkCurrent();
      final url = uri.toString();
      _metadata[url] = AttachmentResponse(
          contentType: data.contentType,
          contentDisposition: data.contentDisposition,
          contentLength: data.contentLength);
      while (_metadata.length > 64) {
        _metadata.remove(_metadata.keys.first);
      }
      final bytes = data.bytes;
      if (bytes != null &&
          bytes.length <= maxBytes &&
          bytes.length <= _cacheLimit) {
        final old = _files.remove(url);
        _cachedBytes -= old?.bytes?.length ?? 0;
        while (_files.isNotEmpty && _cachedBytes + bytes.length > _cacheLimit) {
          _cachedBytes -= _files.remove(_files.keys.first)!.bytes!.length;
        }
        _files[url] = data;
        _cachedBytes += bytes.length;
      }
      return data;
    } finally {
      _pending.remove(key);
    }
  }

  void _checkCurrent() {
    if (!_isCurrent()) {
      throw const AttachmentException(
          'Your account changed. Reopen this attachment.');
    }
  }
}

class _AttachmentSession {
  _AttachmentSession(this.generation, this.store);
  final int generation;
  final WebexAttachmentStore store;
}
