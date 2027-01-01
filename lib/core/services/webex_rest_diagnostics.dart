import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import 'app_logging.dart';

final _foregroundMessageRead = Object();

Future<T> withForegroundMessageResponseDiagnostics<T>(
    Future<T> Function() read) {
  if (!appDebugLoggingEnabled) return read();
  return runZoned(read, zoneValues: {_foregroundMessageRead: true});
}

Dio attachWebexRestDiagnostics(Dio dio, {String? operation}) {
  dio.interceptors.add(webexRestDiagnosticInterceptor(operation: operation));
  return dio;
}

Interceptor webexRestDiagnosticInterceptor({String? operation}) {
  final requests = Expando<({Stopwatch clock, bool foreground})>();

  void report(RequestOptions request, int? status,
      {DioExceptionType? failure, Response<dynamic>? response}) {
    final pending = requests[request];
    requests[request] = null;
    if (pending == null || !appDebugLoggingEnabled) return;
    final clock = pending.clock;
    final uri = request.uri;
    if (operation == null &&
        (uri.scheme != 'https' ||
            uri.host != 'webexapis.com' ||
            uri.port != 443 ||
            uri.userInfo.isNotEmpty)) {
      return;
    }
    final segments = uri.pathSegments;
    if (operation == null && (segments.length < 2 || segments.first != 'v1')) {
      return;
    }
    final event = switch ((segments.length > 1 ? segments[1] : null)) {
      'people' => AppDebugEvent.apiPeople,
      'rooms' => AppDebugEvent.apiRooms,
      'memberships' => AppDebugEvent.apiMemberships,
      'messages' => AppDebugEvent.apiMessages,
      'teams' => AppDebugEvent.apiTeams,
      _ => AppDebugEvent.apiOther,
    };
    final outcome = failure == DioExceptionType.cancel
        ? AppDebugOutcome.cancelled
        : status != null && status >= 200 && status < 300
            ? AppDebugOutcome.complete
            : AppDebugOutcome.failed;
    final method = const {'GET', 'POST', 'PUT', 'PATCH', 'DELETE', 'HEAD'}
            .contains(request.method)
        ? request.method
        : 'OTHER';
    final shape = switch (response?.data) {
      {'items': final List<dynamic> items} =>
        'collection items=${items.length}',
      Map() => 'object',
      List<dynamic> rows => 'array items=${rows.length}',
      null => 'empty',
      _ => 'other',
    };
    logWebexRestSummary('$method resource=${operation ?? event.name} '
        'outcome=${outcome.name} status=${status ?? 'none'} '
        'elapsedMs=${clock.elapsedMilliseconds} response=$shape'
        '${failure == null ? '' : ' transport=${failure.name}'}');
    if (operation == null &&
        pending.foreground &&
        request.method == 'GET' &&
        uri.path == '/v1/messages' &&
        !uri.hasFragment &&
        request.responseType == ResponseType.json &&
        status != null &&
        outcome == AppDebugOutcome.complete &&
        response != null &&
        !response.isRedirect &&
        response.redirects.isEmpty &&
        _isJson(response.headers) &&
        logAppDebugMessageResponse(() {
          final body =
              _MessageResponseProjection(request).encode(response.data);
          return body == null
              ? null
              : 'GET /v1/messages status=$status '
                  'elapsedMs=${clock.elapsedMilliseconds} '
                  '${body.truncated ? 'bodyTruncated=true ' : ''}'
                  'body=${body.json}';
        })) {
      return;
    }
    final messageContent = event == AppDebugEvent.apiMessages;
    if (!segments.contains('access_token') &&
        operation != 'oauth' &&
        operation != 'attachment' &&
        operation != 'updateDownload' &&
        !messageContent &&
        failure != DioExceptionType.cancel &&
        status != null &&
        response != null &&
        !response.isRedirect &&
        response.redirects.isEmpty &&
        _isJson(response.headers)) {
      logAppDebugMessageResponse(() {
        final body = _MessageResponseProjection(request).encode(response.data);
        if (body == null) return null;
        return '$method resource=${operation ?? event.name} status=$status '
            'elapsedMs=${clock.elapsedMilliseconds} '
            '${body.truncated ? 'bodyTruncated=true ' : ''}body=${body.json}';
      });
    }
    if (operation == null) {
      logAppDebug(event, outcome, clock: clock, httpStatus: status);
    }
  }

  return InterceptorsWrapper(
    onRequest: (request, handler) {
      if (appDebugLoggingEnabled) {
        requests[request] = (
          clock: Stopwatch()..start(),
          foreground: Zone.current[_foregroundMessageRead] == true,
        );
      }
      handler.next(request);
    },
    onResponse: (response, handler) {
      try {
        report(response.requestOptions, response.statusCode,
            response: response);
      } catch (_) {
        // Diagnostics must not interfere with a request.
      }
      handler.next(response);
    },
    onError: (error, handler) {
      try {
        report(error.requestOptions, error.response?.statusCode,
            failure: error.type, response: error.response);
      } catch (_) {
        // Preserve the original transport failure.
      }
      handler.next(error);
    },
  );
}

bool _isJson(Headers headers) {
  final type = headers[Headers.contentTypeHeader]
      ?.firstOrNull
      ?.split(';')
      .first
      .trim()
      .toLowerCase();
  return type == Headers.jsonContentType ||
      (type != null &&
          type.startsWith('application/') &&
          type.endsWith('+json'));
}

class _MessageResponseProjection {
  _MessageResponseProjection(RequestOptions request)
      : _authorization = request.headers['authorization']?.toString() ??
            request.headers['Authorization']?.toString(),
        _privateQueryValues = [
          for (final name in ['roomId', 'before', 'after'])
            if (request.queryParameters[name] case final String value
                when value.isNotEmpty)
              value,
        ];

  static const _redacted = '[REDACTED]';
  static const _fields = {
    'errors',
    'message',
    'error',
    'errorCode',
    'error_description',
    'description',
    'emails',
    'firstName',
    'lastName',
    'name',
    'status',
    'tag_name',
    'assets',
    'browser_download_url',
    'filename',
    'created_at',
    'items',
    'id',
    'roomId',
    'roomType',
    'parentId',
    'text',
    'markdown',
    'html',
    'files',
    'personId',
    'personEmail',
    'mentionedPeople',
    'mentionedGroups',
    'attachments',
    'contentType',
    'content',
    'type',
    'title',
    'body',
    'actions',
    'url',
    'created',
    'updated',
    'isVoiceClip',
    'displayName',
    'level',
    'size',
  };
  static const _credentialFields = {
    'code',
    'state',
    'codeverifier',
    'accesstoken',
    'authtoken',
    'authorization',
    'apikey',
    'clientsecret',
    'cookie',
    'credential',
    'credentials',
    'idtoken',
    'password',
    'passwd',
    'passphrase',
    'privatekey',
    'proxyauthorization',
    'refreshtoken',
    'secret',
    'setcookie',
    'sessionid',
    'sessiontoken',
    'token',
  };
  static final _keySeparators = RegExp(r'[-_]');
  static final _keyName = RegExp(r'^[a-zA-Z_-]{1,40}$');
  static final _credentialText = RegExp(
    r'(?:\b(?:bearer|basic)\s+\S+|'
    r'\b(?:access[-_ ]?token|refresh[-_ ]?token|token|authorization|api[-_ ]?key|'
    r'private[-_ ]?key|password|passwd|passphrase|(?:client[-_ ]?)?secret|cookie)\s*[:=]|'
    r'-----BEGIN [A-Z ]*PRIVATE KEY-----|'
    r'\beyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+)',
    caseSensitive: false,
  );
  static final _url = RegExp(r'(?:(?:[a-z][a-z0-9+.-]*:)?//)[^\s<>"\x27]+',
      caseSensitive: false);

  final String? _authorization;
  final List<String> _privateQueryValues;
  final _clock = Stopwatch();
  var _nodes = 0;
  var _characters = 0;

  ({String json, bool truncated})? encode(Object? data) {
    if (data == null) return null;
    _clock.start();
    final credential = _authorization?.split(' ').last;
    try {
      if (data case {'items': final List<dynamic> items}
          when data.length <= 128 && items is! TypedData) {
        // Pages commonly exceed one diagnostic line. Keep complete projected
        // rows from the start of the page and mark the omitted suffix.
        final root = <Object?, Object?>{...data, 'items': <Object?>[]};
        final projected = _project(root, credential, 0) as Map<String, Object?>;
        final rows = projected['items'] as List;
        var json = _compact(projected);
        for (final item in items) {
          try {
            rows.add(_project(item, credential, 2));
          } on FormatException {
            break;
          }
          final candidate = _compact(projected);
          if (utf8.encode(candidate).length > 1850 ||
              _clock.elapsedMilliseconds >= 5) {
            rows.removeLast();
            break;
          }
          json = candidate;
        }
        if (rows.isEmpty && items.isNotEmpty) return null;
        return (json: json, truncated: rows.length < items.length);
      }

      final json = _compact(_project(data, credential, 0));
      return _clock.elapsedMilliseconds >= 5
          ? null
          : (json: json, truncated: false);
    } on FormatException {
      return null;
    }
  }

  String _compact(Object? data) => jsonEncode(data)
      .replaceAll('\u0085', r'\u0085')
      .replaceAll('\u2028', r'\u2028')
      .replaceAll('\u2029', r'\u2029');

  Object? _project(Object? value, String? credential, int depth) {
    if (++_nodes > 128 || depth > 8 || _clock.elapsedMilliseconds >= 5) {
      throw const FormatException();
    }
    if (value == null || value is bool || value is num) return value;
    if (value is String) {
      _characters += value.length;
      if (_characters > 2048) throw const FormatException();
      if ((credential != null &&
              credential.isNotEmpty &&
              value.contains(credential)) ||
          _privateQueryValues.any(value.contains) ||
          _credentialText.hasMatch(value) ||
          _url.allMatches(value).any((match) {
            final uri = Uri.tryParse(match.group(0)!);
            return uri == null || uri.userInfo.isNotEmpty || uri.hasQuery;
          })) {
        return _redacted;
      }
      return value;
    }
    if (value is List && value is! TypedData) {
      if (value.length > 128 - _nodes) throw const FormatException();
      return [
        for (final element in value) _project(element, credential, depth + 1),
      ];
    }
    if (value is Map) {
      if (value.length > 128 - _nodes) throw const FormatException();
      final result = <String, Object?>{};
      for (final entry in value.entries) {
        final key = entry.key;
        if (key is! String || !_keyName.hasMatch(key)) continue;
        if (_credentialFields
            .contains(key.toLowerCase().replaceAll(_keySeparators, ''))) {
          result[key] = _redacted;
        } else if (_fields.contains(key)) {
          result[key] = _project(entry.value, credential, depth + 1);
        }
      }
      return result;
    }
    throw const FormatException();
  }
}
