import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('retired message-send overlay code is absent', () {
    final source = File('lib/custom/widgets/overlay.dart').readAsStringSync();
    for (final symbol in [
      '_sendMessagesOverlayEntry',
      'openSendMessagesOverlay',
      '_closeSendMessagesOverlay',
      'SendMessagesOverlay',
    ]) {
      expect(source, isNot(contains(symbol)), reason: '$symbol is retired');
    }
  });
}
