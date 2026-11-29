@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Android small icon is monochrome and retained during release shrinking',
      () {
    final icon =
        File('android/app/src/main/res/drawable/res_notification_icon.xml');
    expect(icon.existsSync(), isTrue,
        reason:
            'A launcher icon is not a release-safe notification small icon');
    final contents = icon.readAsStringSync();
    expect(contents, contains('<vector'));
    expect(contents, contains('android:fillColor="#FFFFFFFF"'));
    final keep =
        File('android/app/src/main/res/raw/webexlite_notification_keep.xml');
    expect(keep.existsSync(), isTrue);
    expect(keep.readAsStringSync(),
        contains('tools:keep="@drawable/res_notification_icon"'));
  });
}
