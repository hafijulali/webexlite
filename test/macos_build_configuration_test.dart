@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('macOS launch requests desktop content before displaying its window',
      () {
    final source =
        File('macos/Runner/MainFlutterWindow.swift').readAsStringSync();
    expect(
        source,
        matches(
            RegExp(r'setContentSize\(NSSize\(width: 1280, height: 800\)\)')));
    expect(source, contains('setFrame(initialFrame, display: false)'));
    expect(source, isNot(contains('setFrame(windowFrame, display: true)')));
    expect(source.indexOf('contentViewController = flutterViewController'),
        lessThan(source.indexOf('setContentSize(')));
  });

  test('macOS launch clamps and centers the frame without a minimum or restore',
      () {
    final source =
        File('macos/Runner/MainFlutterWindow.swift').readAsStringSync();
    final nib = File('macos/Runner/Base.lproj/MainMenu.xib').readAsStringSync();
    expect(source, contains('(screen ?? NSScreen.main)?.visibleFrame'));
    expect(source, contains('min(initialFrame.width, visibleFrame.width)'));
    expect(source, contains('min(initialFrame.height, visibleFrame.height)'));
    expect(source, contains('visibleFrame.midX - initialFrame.width / 2'));
    expect(source, contains('visibleFrame.midY - initialFrame.height / 2'));
    expect(source, contains('isRestorable = false'));
    expect(source, isNot(contains('setFrameAutosaveName(')));
    expect(source, isNot(contains('minSize =')));
    expect(source, isNot(contains('contentMinSize =')));
    expect(nib, contains('resizable="YES"'));
  });

  test('macOS nib starts with matching desktop window and content sizes', () {
    final nib = File('macos/Runner/Base.lproj/MainMenu.xib').readAsStringSync();
    expect(
        RegExp(r'<rect key="(?:contentRect|frame)"[^>]*width="1280" height="800"')
            .allMatches(nib),
        hasLength(2));
  });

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
