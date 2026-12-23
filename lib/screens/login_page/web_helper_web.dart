import 'dart:async';
import 'dart:js_interop';

import 'package:web/web.dart' as web_lib;
import 'app_login_popup.dart';
import 'callback_uri.dart';

@JS('webexLiteAppLoginCallback')
external set _callback(JSFunction? value);

class WebHelper {
  static AppLoginPopup? openAppLoginPopup() {
    try {
      final window = web_lib.window.open('about:blank', '_blank', 'popup');
      return window == null ? null : _BrowserAppLoginPopup(window);
    } catch (_) {
      return null;
    }
  }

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

class _BrowserAppLoginPopup implements AppLoginPopup {
  _BrowserAppLoginPopup(this._window);

  final web_lib.Window _window;
  final _result = Completer<Uri?>();
  static _BrowserAppLoginPopup? _registered;
  Timer? _watch;
  Timer? _timeout;

  @override
  Future<Uri?> authorize(Uri uri) async {
    if (_result.isCompleted || _window.closed) return null;
    final redirect = Uri.parse(uri.queryParameters['redirect_uri'] ?? '');
    if (redirect.origin != WebHelper.getCurrentUri().origin) {
      throw StateError('App Login requires a same-origin redirect');
    }
    _registered = this;
    _callback = ((web_lib.Window source) {
      // Read the URL from the actual popup. No callback data is accepted from
      // another window or a message, and this read requires the same origin.
      if (!_window.strictEquals(source).toDart || _result.isCompleted) {
        return false.toJS;
      }
      final callback = Uri.tryParse(_window.location.href);
      if (callback == null ||
          callback.origin != WebHelper.getCurrentUri().origin ||
          !hasOAuthResponse(callback)) {
        return false.toJS;
      }
      _result.complete(callback);
      return true.toJS;
    }).toJS;
    try {
      _window.location.replace(uri.toString());
      _watch = Timer.periodic(const Duration(milliseconds: 250), (_) {
        if (_window.closed) close();
      });
      _timeout = Timer(const Duration(minutes: 15), close);
      return await _result.future;
    } finally {
      close();
    }
  }

  @override
  void close() {
    if (identical(_registered, this)) {
      _callback = null;
      _registered = null;
    }
    _watch?.cancel();
    _timeout?.cancel();
    if (!_result.isCompleted) _result.complete(null);
    if (!_window.closed) _window.close();
  }
}
