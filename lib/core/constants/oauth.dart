import 'package:flutter/foundation.dart';
import 'package:webexlite/init.dart';

class OAuthConstants {
  static String getRedirectUri() {
    const localRedirect = String.fromEnvironment('WEBEX_REDIRECT_URI');
    if (localRedirect.isNotEmpty) return localRedirect;
    final environment = kReleaseMode ? 'production' : 'development';
    if (kIsWeb) {
      return config![environment]['redirect_uri'];
    } else {
      return nativeRedirectUri(defaultTargetPlatform);
    }
  }

  @visibleForTesting
  static String nativeRedirectUri(TargetPlatform platform,
          {bool debug = kDebugMode}) =>
      platform == TargetPlatform.macOS && debug
          ? 'webexlite-debug://callback'
          : 'webexlite://callback';
}
