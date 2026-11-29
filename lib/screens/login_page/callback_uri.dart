/// Remove only OAuth response data; preserve routing fragments and app filters.
Uri clearOAuthParameters(Uri uri) {
  final parameters = Map<String, dynamic>.from(uri.queryParametersAll)
    ..removeWhere((key, _) => const {
          'code',
          'state',
          'error',
          'error_description',
          'error_uri',
        }.contains(key));
  if (parameters.isNotEmpty) return uri.replace(queryParameters: parameters);
  if (!uri.hasQuery) return uri;
  // Uri.replace(query: '') retains an empty '?' marker. Remove that marker,
  // leaving any fragment (including question marks inside it) untouched.
  return Uri.parse(uri.replace(query: '').toString().replaceFirst('?', ''));
}
