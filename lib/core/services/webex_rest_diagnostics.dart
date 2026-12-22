import 'package:dio/dio.dart';

import 'app_logging.dart';

void attachWebexRestDiagnostics(Dio dio) {
  final requests = Expando<Stopwatch>();

  void report(RequestOptions request, int? status, {bool cancelled = false}) {
    final clock = requests[request];
    requests[request] = null;
    if (clock == null || !appDebugLoggingEnabled) return;
    final uri = request.uri;
    if (uri.scheme != 'https' ||
        uri.host != 'webexapis.com' ||
        uri.port != 443 ||
        uri.userInfo.isNotEmpty) {
      return;
    }
    final segments = uri.pathSegments;
    if (segments.length < 2 || segments.first != 'v1') return;
    final event = switch (segments[1]) {
      'people' => AppDebugEvent.apiPeople,
      'rooms' => AppDebugEvent.apiRooms,
      'memberships' => AppDebugEvent.apiMemberships,
      'messages' => AppDebugEvent.apiMessages,
      'teams' => AppDebugEvent.apiTeams,
      _ => AppDebugEvent.apiOther,
    };
    final outcome = cancelled
        ? AppDebugOutcome.cancelled
        : status != null && status >= 200 && status < 300
            ? AppDebugOutcome.complete
            : AppDebugOutcome.failed;
    logAppDebug(event, outcome, clock: clock, httpStatus: status);
  }

  dio.interceptors.add(InterceptorsWrapper(
    onRequest: (request, handler) {
      if (appDebugLoggingEnabled) requests[request] = Stopwatch()..start();
      handler.next(request);
    },
    onResponse: (response, handler) {
      try {
        report(response.requestOptions, response.statusCode);
      } catch (_) {
        // Diagnostics must not interfere with a request.
      }
      handler.next(response);
    },
    onError: (error, handler) {
      try {
        report(error.requestOptions, error.response?.statusCode,
            cancelled: error.type == DioExceptionType.cancel);
      } catch (_) {
        // Preserve the original transport failure.
      }
      handler.next(error);
    },
  ));
}
