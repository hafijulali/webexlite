import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

const _enabled =
    kDebugMode && bool.fromEnvironment('WEBEX_DEBUG_MESSAGE_RESPONSES');
const _prefix = '[Webex message response] ';
const _maxLogBytes = 128 * 1024;
const _maxDepth = 48;
const _redacted = '[REDACTED]';

/// Adds opt-in console diagnostics for decoded Webex message reads.
void attachWebexMessageResponseLog(Dio dio) {
  if (!_enabled) return;

  dio.interceptors.add(InterceptorsWrapper(onResponse: (response, handler) {
    try {
      _logMessageResponse(response);
    } catch (_) {
      // Diagnostics must leave the response available even if logging fails.
    }
    handler.next(response);
  }));
}

void _logMessageResponse(Response<dynamic> response) {
  final request = response.requestOptions;
  final status = response.statusCode;
  final data = response.data;
  if (request.method != 'GET' ||
      response.isRedirect ||
      response.redirects.isNotEmpty ||
      status == null ||
      status < 200 ||
      status >= 300 ||
      (data is! Map && data is! List)) {
    return;
  }

  final endpoint = _messageEndpoint(request.uri);
  if (endpoint == null) return;

  final fields = {'endpoint': endpoint, 'status': status};
  final encoded = _encodeResponse(fields, data);
  debugPrint('$_prefix$encoded');
}

String? _messageEndpoint(Uri uri) {
  if (uri.scheme != 'https' ||
      uri.host != 'webexapis.com' ||
      uri.port != 443 ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment) {
    return null;
  }

  const path = '/v1/messages';
  if (uri.path == path) return path;
  if (!uri.path.startsWith('$path/')) return null;

  final segments = uri.pathSegments;
  if (segments.length != 3 ||
      segments.last.isEmpty ||
      segments.last.contains('/')) {
    return null;
  }
  return '$path/{id}';
}

String _encodeResponse(Map<String, Object> fields, Object? data) {
  try {
    final encoded = jsonEncode({...fields, 'body': _BodyRedactor().copy(data)})
        .replaceAll('\u2028', r'\u2028')
        .replaceAll('\u2029', r'\u2029');
    if (utf8.encode(encoded).length <= _maxLogBytes) return encoded;
  } on _BodyLimitExceeded {
    // Emit a complete JSON record when the body exceeds the diagnostic budget.
  }
  return jsonEncode({...fields, 'bodyOmitted': 'size limit'});
}

class _BodyRedactor {
  static final _keySeparator = RegExp('[^a-z0-9]');
  static final _httpUrl =
      RegExp(r'''\bhttps?://[^\s<>"'`]+''', caseSensitive: false);
  static const _credentialKeys = {
    'accesskey',
    'auth',
    'authentication',
    'authorization',
    'authorizationcode',
    'bearer',
    'clientassertion',
    'codeverifier',
    'cookie',
    'cookies',
    'credential',
    'credentials',
    'jwt',
    'oauth',
    'oauthcode',
    'passphrase',
    'privatekey',
    'secretkey',
    'session',
    'sessionid',
    'setcookie',
  };

  int _remaining = _maxLogBytes;

  Object? copy(Object? value, [int depth = 0]) {
    if (depth >= _maxDepth) throw const _BodyLimitExceeded();
    // Budget the walk and allocations before encoding the redacted copy.
    _consume(8);
    if (value is Map) {
      final redacted = <String, Object?>{};
      for (final entry in value.entries) {
        final key = entry.key;
        if (key is! String) throw const FormatException('Invalid JSON key');
        _consume(8 + key.length);
        redacted[key] =
            _isCredential(key) ? _redacted : copy(entry.value, depth + 1);
      }
      return redacted;
    }
    if (value is List) {
      return [for (final item in value) copy(item, depth + 1)];
    }
    if (value is String) {
      _consume(value.length);
      return _stripUrlCredentials(value);
    }
    if (value == null || value is bool || value is num) return value;
    throw const FormatException('Invalid JSON value');
  }

  void _consume(int size) {
    _remaining -= size;
    if (_remaining < 0) throw const _BodyLimitExceeded();
  }

  static bool _isCredential(String field) {
    final key = field.toLowerCase().replaceAll(_keySeparator, '');
    return _credentialKeys.contains(key) ||
        key.endsWith('authorization') ||
        key.endsWith('authorizationcode') ||
        key.endsWith('cookie') ||
        key.endsWith('sessionid') ||
        key.endsWith('token') ||
        key.endsWith('secret') ||
        key.endsWith('password') ||
        key.endsWith('apikey');
  }

  static String _stripUrlCredentials(String value) =>
      value.replaceAllMapped(_httpUrl, (match) {
        final span = match[0]!;
        if (!span.contains('?') && !span.contains('#') && !span.contains('@')) {
          return span;
        }

        // Preserve punctuation and closing delimiters around inline links.
        var end = span.length;
        while (end > 0 && '.,!;:)]}'.contains(span[end - 1])) {
          end--;
        }
        final suffix = span.substring(end);
        final uri = Uri.tryParse(span.substring(0, end));
        if (uri == null || uri.host.isEmpty) return '$_redacted$suffix';
        if (!uri.hasQuery && !uri.hasFragment && uri.userInfo.isEmpty) {
          return span;
        }
        return '${uri.origin}${uri.path}$suffix';
      });
}

class _BodyLimitExceeded implements Exception {
  const _BodyLimitExceeded();
}
