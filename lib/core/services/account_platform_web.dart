import 'dart:async';
import 'dart:js_interop';
import 'package:hive_ce/hive.dart';
import 'package:web/web.dart' as web;

Future<void>? _acquiring;
Completer<JSAny?>? _holding;
Future<void>? _released;

Future<void> acquireStorageOwnership() => _acquiring ??= _acquire();

Future<void> _acquire() async {
  final acquired = Completer<void>();
  final hold = Completer<JSAny?>();
  try {
    if (!web.window.isSecureContext) throw StateError('Secure origin required.');
    final callback = ((web.Lock? lock) {
      if (lock == null) {
        acquired.completeError(StateError('WebexLite is already open in '
            'another tab. Close that tab and try again.'));
        return null;
      }
      _holding = hold;
      acquired.complete();
      return hold.future.toJS;
    }).toJS;
    final request = web.window.navigator.locks.request(
        'webexlite.storage.writer.v1',
        web.LockOptions(mode: 'exclusive', ifAvailable: true),
        callback);
    _released = request.toDart.then<void>((_) {}, onError: (Object _) {
      if (!acquired.isCompleted) {
        acquired.completeError(StateError('Exclusive browser storage '
            'ownership is unavailable in this browser.'));
      }
    });
  } catch (_) {
    throw StateError('Exclusive browser storage ownership is unavailable. '
        'Use a browser supporting Web Locks on HTTPS or localhost.');
  }
  await acquired.future;
}

Future<void> releaseStorageOwnership() async {
  await Hive.close();
  final hold = _holding;
  _holding = null;
  if (hold != null && !hold.isCompleted) hold.complete(null);
  await _released;
  _released = null;
  _acquiring = null;
}

// Browser storage is an origin boundary, not protection against same-origin
// scripts. Never present a JS-accessible encryption key as an XSS defense.
Future<Box<dynamic>> openAccountCatalog() {
  if (_holding == null) throw StateError('Storage ownership is required.');
  return Hive.openBox<dynamic>('accounts', crashRecovery: false);
}
