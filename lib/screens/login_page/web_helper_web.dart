import 'package:web/web.dart' as web_lib;

class WebHelper {
  static Uri getCurrentUri() {
    return Uri.parse(web_lib.window.location.href);
  }

  static void reload() {
    web_lib.window.location.reload();
  }
}
