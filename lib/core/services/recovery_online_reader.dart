import 'webex_rest_diagnostics.dart';
import 'package:dio/dio.dart';
import 'package:webexapis/apis/messaging/webex_messaging_generated.dart';

typedef RecoveryOnlineRow = ({String id, String text});
typedef RecoveryOnlineResult = ({List<RecoveryOnlineRow> rows, Uri? next});

abstract interface class RecoveryOnlineReader {
  Future<RecoveryOnlineResult> spaces(Uri? next);
  Future<RecoveryOnlineResult> messages(String roomId, Uri? next);
  void close();
}

class RecoveryOnlineFailure implements Exception {
  const RecoveryOnlineFailure({this.authenticationRequired = false});
  final bool authenticationRequired;
}

/// Auth is provided by an independently authorized, in-memory session.
/// Use the generated read endpoints for every page, with validated Link cursors.
class WebexRecoveryOnlineReader implements RecoveryOnlineReader {
  WebexRecoveryOnlineReader(String token, {HttpClientAdapter? adapter}) {
    if (token.isEmpty || token.length > 8192 || token.contains(RegExp(r'\s'))) {
      throw const RecoveryOnlineFailure(authenticationRequired: true);
    }
    _dio = Dio(BaseOptions(
        baseUrl: 'https://webexapis.com/v1',
        followRedirects: false,
        sendTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 20),
        connectTimeout: const Duration(seconds: 12)));
    attachWebexRestDiagnostics(_dio, operation: 'recoveryRead');
    if (adapter != null) _dio.httpClientAdapter = adapter;
    _generated = WebexMessagingGenerated(dio: _dio, interceptors: [
      InterceptorsWrapper(onRequest: (request, handler) {
        final original = request.uri;
        final candidate = request.extra.remove(_cursorKey) as Uri?;
        if (request.method != 'GET' ||
            !_valid(original, original.path) ||
            (candidate != null && !_valid(candidate, original.path))) {
          handler.reject(DioException(requestOptions: request));
          return;
        }
        if (candidate != null) {
          final room = request.queryParameters['roomId'];
          if (original.path == '/v1/messages' &&
              (candidate.queryParametersAll['roomId']?.length != 1 ||
                  candidate.queryParameters['roomId'] != room)) {
            handler.reject(DioException(requestOptions: request));
            return;
          }
          request.path = candidate.path;
          request.baseUrl = 'https://webexapis.com';
          request.queryParameters
            ..clear()
            ..addAll(candidate.queryParameters);
        }
        request.queryParameters['max'] = _pageSize;
        request.headers['Authorization'] = 'Bearer $token';
        handler.next(request);
      }),
    ]);
  }

  static const _pageSize = 20;
  static const _cursorKey = 'webexlite-recovery-cursor';
  late final Dio _dio;
  late final WebexMessagingGenerated _generated;

  static bool _valid(Uri uri, String endpoint) =>
      const {'/v1/rooms', '/v1/messages'}.contains(endpoint) &&
      uri.scheme == 'https' &&
      uri.host == 'webexapis.com' &&
      uri.port == 443 &&
      uri.userInfo.isEmpty &&
      !uri.hasFragment &&
      uri.path == endpoint;

  static String _bounded(String value) =>
      value.length <= 4096 ? value : value.substring(0, 4096);

  static Uri? _next(Headers headers, String endpoint) {
    final header = headers['link']?.join(',');
    if (header == null || header.length > 8192) return null;
    final raw =
        RegExp(r'<([^>]+)>\s*;\s*rel="?next"?').firstMatch(header)?.group(1);
    final uri = raw == null ? null : Uri.tryParse(raw);
    return uri != null && _valid(uri, endpoint) ? uri : null;
  }

  @override
  Future<RecoveryOnlineResult> spaces(Uri? next) async {
    try {
      final response = await _generated.getRoomsApi().listRooms(
          max: _pageSize, extra: next == null ? null : {_cursorKey: next});
      return (
        rows: [
          for (final room
              in (response.data?.items?.take(_pageSize) ?? const <Room>[]))
            if (room.id != null)
              (id: room.id!, text: _bounded(room.title ?? 'Webex space')),
        ],
        next: _next(response.headers, '/v1/rooms')
      );
    } on DioException catch (error) {
      throw RecoveryOnlineFailure(
          authenticationRequired: error.response?.statusCode == 401);
    }
  }

  @override
  Future<RecoveryOnlineResult> messages(String roomId, Uri? next) async {
    try {
      final response = await _generated.getMessagesApi().listMessages(
          roomId: roomId,
          max: _pageSize,
          extra: next == null ? null : {_cursorKey: next});
      return (
        rows: [
          for (final message in (response.data?.items?.take(_pageSize) ??
              const <ListMessage>[]))
            if (message.id != null)
              (
                id: message.id!,
                text: _bounded(message.text ?? 'Message without text')
              ),
        ],
        next: _next(response.headers, '/v1/messages')
      );
    } on DioException catch (error) {
      throw RecoveryOnlineFailure(
          authenticationRequired: error.response?.statusCode == 401);
    }
  }

  @override
  void close() {
    _dio.interceptors.clear();
    _dio.close(force: true);
  }
}
