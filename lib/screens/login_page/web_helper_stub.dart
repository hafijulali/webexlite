class WebHelper {
  static void clearOAuthCallback() {}
  static Uri getCurrentUri() {
    throw UnimplementedError(
        'WebHelper.getCurrentUri is only available on web');
  }

  static void reload() {
    throw UnimplementedError('WebHelper.reload is only available on web');
  }
}
