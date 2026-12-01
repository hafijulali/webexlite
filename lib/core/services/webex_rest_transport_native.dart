import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:dio_http2_adapter/dio_http2_adapter.dart';

HttpClientAdapter createWebexRestAdapter(
    {SecurityContext? securityContext, HttpClientAdapter? fallbackAdapter}) {
  final fallback = fallbackAdapter ??
      IOHttpClientAdapter(
          createHttpClient: () => HttpClient(context: securityContext)
            ..idleTimeout = const Duration(seconds: 15));
  return _OwnedHttp2Adapter(
      Http2Adapter(
          ConnectionManager(
            idleTimeout: const Duration(seconds: 15),
            handshakeTimeout: const Duration(seconds: 15),
            supportedProtocols: const ['h2', 'http/1.1'],
            onClientCreate: (_, settings) {
              settings.context = securityContext;
            },
          ),
          fallbackAdapter: fallback),
      fallback);
}

// Http2Adapter 2.9 closes its manager but not its fallback. Own both, including
// an HTTP/1 pool created after ALPN says h2 is unsupported, until API retirement.
class _OwnedHttp2Adapter implements HttpClientAdapter {
  final Http2Adapter _http2;
  final HttpClientAdapter _fallback;
  bool _closed = false;
  _OwnedHttp2Adapter(this._http2, this._fallback);

  @override
  Future<ResponseBody> fetch(RequestOptions options,
          Stream<Uint8List>? requestStream, Future<void>? cancelFuture) =>
      _http2.fetch(options, requestStream, cancelFuture);

  @override
  void close({bool force = false}) {
    if (_closed) return;
    _closed = true;
    try {
      _http2.close(force: force);
    } finally {
      _fallback.close(force: force);
    }
  }
}
