import 'dart:io';

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/settings_page/thread_expansion_settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('thread-setting-');
    Hive.init(directory.path);
    app.accountPreferencesDatabase = null;
    app.settingsDatabase = await Hive.openBox<dynamic>('settings');
  });
  tearDown(() async {
    await Hive.close();
    app.settingsDatabase = null;
    app.accountPreferencesDatabase = null;
    await directory.delete(recursive: true);
  });

  Future<void> showSetting(WidgetTester tester) => tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: ThreadExpansionSettings())));

  Future<void> drainWrites(WidgetTester tester) async {
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)));
      await tester.pump();
      if (tester
              .widget<SwitchListTile>(find.byType(SwitchListTile))
              .onChanged !=
          null) {
        return;
      }
    }
    fail('Settings save did not complete');
  }

  testWidgets('defaults off and survives closing and reopening the database',
      (tester) async {
    await showSetting(tester);
    expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isFalse);
    await tester.tap(find.text('Expand message threads'));
    await tester.pumpAndSettle();
    await drainWrites(tester);
    await tester.runAsync(() async {
      await app.settingsDatabase!.flush();
    });
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      await app.settingsDatabase!.close();
      app.settingsDatabase = await Hive.openBox<dynamic>('settings');
    });
    await showSetting(tester);
    expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isTrue);
  });

  testWidgets('uses account preferences without changing other accounts',
      (tester) async {
    await tester.runAsync(() async {
      app.accountPreferencesDatabase = await Hive.openBox<dynamic>('account-a');
    });
    await showSetting(tester);
    await tester.tap(find.text('Expand message threads'));
    await tester.pumpAndSettle();
    await drainWrites(tester);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      await app.accountPreferencesDatabase!.flush();
      app.accountPreferencesDatabase = await Hive.openBox<dynamic>('account-b');
    });
    await showSetting(tester);
    expect(tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value,
        isFalse);
    expect(app.settingsDatabase!.isEmpty, isTrue);
  });
}
