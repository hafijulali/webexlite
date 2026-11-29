import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('loading shell uses the same indigo and slate palettes as the app', () {
    final html = File('web/index.html').readAsStringSync();
    for (final color in ['#f8fafc', '#4f46e5', '#0f172a', '#a5b4fc']) {
      expect(html, contains(color));
    }
    expect(html, isNot(contains('#087c64')));
    expect(html, isNot(contains('#75d9b4')));
  });

  test(
      'web shell protects callback referrers and waits for Flutter first frame',
      () {
    final html = File('web/index.html').readAsStringSync();
    expect(html, contains('<meta name="referrer" content="no-referrer">'));
    expect(html, contains("window.addEventListener('flutter-first-frame'"));
    expect(html, isNot(contains('setTimeout(')));
    expect(html, isNot(contains('opentodo')));
    expect(html, contains('prefers-color-scheme: dark'));
  });
}
