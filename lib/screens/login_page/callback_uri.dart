const _oauthParameters = {
  'code',
  'state',
  'error',
  'error_description',
  'error_uri',
};

String? _parameterName(String part) {
  final separator = part.indexOf('=');
  try {
    return Uri.decodeQueryComponent(
        separator < 0 ? part : part.substring(0, separator));
  } on FormatException {
    return null;
  }
}

/// Detect response keys without decoding potentially malformed response values.
bool hasOAuthResponse(Uri uri) => uri.query.split('&').any((part) {
      final name = _parameterName(part);
      return name == 'code' || name == 'error';
    });

/// Remove only OAuth response data; preserve routing fragments and app filters.
Uri clearOAuthParameters(Uri uri) {
  // Cleanup must not decode a returned code or unrelated raw query values.
  final query = uri.query
      .split('&')
      .where((part) => !_oauthParameters.contains(_parameterName(part)))
      .join('&');
  if (query.isNotEmpty) return uri.replace(query: query);
  if (!uri.hasQuery) return uri;
  // Uri.replace(query: '') retains an empty '?' marker. Remove that marker,
  // leaving any fragment (including question marks inside it) untouched.
  return Uri.parse(uri.replace(query: '').toString().replaceFirst('?', ''));
}
