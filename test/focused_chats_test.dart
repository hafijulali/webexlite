import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/services/focused_chats.dart';
import 'package:webexlite/init.dart' as app;

void main() {
  test(
      'focused ranking gives confirmed sends more weight and isolates accounts',
      () async {
    final directory = await Directory.systemTemp.createTemp('focused-chats-');
    final hive = Hive..init(directory.path);
    addTearDown(() async {
      app.accountPreferencesDatabase = null;
      await hive.close();
      await directory.delete(recursive: true);
    });
    app.accountPreferencesDatabase = await hive.openBox('first');
    await recordFocusedChat('opened');
    final once = focusedChatScores()['opened'];
    await recordFocusedChat('opened');
    expect(focusedChatScores()['opened'], once);
    await recordFocusedChat('sent', sent: true);
    final scores = focusedChatScores();
    expect(scores['sent'], greaterThan(scores['opened']!));

    app.accountPreferencesDatabase = await hive.openBox('other');
    expect(focusedChatScores(), isEmpty);
  });
}
