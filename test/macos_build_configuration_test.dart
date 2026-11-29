@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('CocoaPods plugin installation stays enabled for the macOS Runner', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    expect(
      pubspec,
      matches(RegExp(
        r'^flutter:\s*\n  config:\s*\n    enable-swift-package-manager: false\s*$',
        multiLine: true,
      )),
      reason: 'Runner uses CocoaPods, not FlutterGeneratedPluginSwiftPackage. '
          'Enabling SPM skips required plugin pods and breaks native imports.',
    );
  });
}
