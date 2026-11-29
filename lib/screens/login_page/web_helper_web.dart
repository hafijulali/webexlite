import 'package:web/web.dart' as web_lib;
import 'callback_uri.dart';

class WebHelper {
  static Uri getCurrentUri() {
    return Uri.parse(web_lib.window.location.href);
  }

  static void reload() {
    web_lib.window.location.reload();
  }

  static void clearOAuthCallback() {
    final cleanUri = clearOAuthParameters(getCurrentUri());
    web_lib.window.history.replaceState(null, '', cleanUri.toString());
  }
}
