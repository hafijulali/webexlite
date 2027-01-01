import 'dart:io';
import 'dart:ui' as ui;

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:packer/packer.dart';
import 'package:provider/provider.dart';
import 'package:webexapis/webexapis.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/init.dart';
import 'package:webexlite/main.dart';
import 'package:webexlite/screens/settings_page/app_theme/app_theme.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    // Native link delivery is a platform boundary, not available in widget tests.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('com.llfbandit.app_links/events'),
            (_) async => null);
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
            const MethodChannel('com.llfbandit.app_links/events'), null);
  });
  setUpAll(() async {
    final font = Platform.environment['WEBEXLITE_CAPTURE_FONT'];
    if (font == null) return;
    await (FontLoader('Roboto')
          ..addFont(Future.value(
              ByteData.sublistView(await File(font).readAsBytes()))))
        .load();
    final icons = File('${File(font).parent.path}/MaterialIcons-Regular.otf');
    if (await icons.exists()) {
      await (FontLoader('MaterialIcons')
            ..addFont(
                Future.value(ByteData.sublistView(await icons.readAsBytes()))))
          .load();
    }
  });
  testWidgets('theme dropdown applies preset colors immediately',
      (tester) async {
    final originalTheme = appThemeNotifier.value;
    final originalDatabase = settingsDatabase;
    settingsDatabase = null;
    addTearDown(() {
      settingsDatabase = originalDatabase;
      appThemeNotifier.value = originalTheme;
    });
    appThemeNotifier.value = 'Dark';
    await tester.pumpWidget(Provider<WebexApis?>.value(
      value: null,
      child: const MyApp(),
    ));
    await tester.pumpAndSettle();
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.push(MaterialPageRoute<void>(
      builder: (context) => Scaffold(body: appTheme(context)),
    ));
    await tester.pumpAndSettle();

    for (final name in ['Dracula', 'Solarized Dark', 'Solarized Light']) {
      await tester.tap(find.byType(DropdownButton<String>));
      await tester.pumpAndSettle();
      final option = find.textContaining(name, findRichText: true).last;
      await tester.ensureVisible(option);
      await tester.tap(option);
      await tester.pumpAndSettle();
      final actual = Theme.of(tester.element(find.byType(ListTile)));
      final preset = PackerThemes.getTheme(name);
      expect(appThemeNotifier.value, name);
      expect(actual.brightness, preset.brightness);
      expect(actual.colorScheme.primary, preset.colorScheme.primary,
          reason: '$name must apply its palette, not just its brightness');
      expect(actual.colorScheme.surface, preset.colorScheme.surface);
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('theme selection persists across closing and reopening storage',
      (tester) async {
    final originalDatabase = settingsDatabase;
    final originalTheme = appThemeNotifier.value;
    addTearDown(() {
      settingsDatabase = originalDatabase;
      appThemeNotifier.value = originalTheme;
    });
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: Builder(builder: appTheme)),
    ));
    final dropdown = tester
        .widget<DropdownButton<String>>(find.byType(DropdownButton<String>));
    await tester.runAsync(() async {
      final directory = await Directory.systemTemp.createTemp('webex-themes-');
      Hive.init(directory.path);
      final box = await Hive.openBox<dynamic>('theme-settings');
      settingsDatabase = box;
      try {
        dropdown.onChanged!('Dracula');
        await box.flush();
        await box.close();
        final reopened = await Hive.openBox<dynamic>('theme-settings');
        expect(reopened.get(Constants().appThemeSettingsKey), 'Dracula');
        await reopened.close();
      } finally {
        if (box.isOpen) await box.close();
        await directory.delete(recursive: true);
      }
    });
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets(
      'logged-out app renders usable sign-in and reacts to theme changes',
      (tester) async {
    final capturePath = Platform.environment['WEBEXLITE_CAPTURE_DIR'];
    if (capturePath != null) {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
    }
    final originalTheme = appThemeNotifier.value;
    addTearDown(() => appThemeNotifier.value = originalTheme);
    appThemeNotifier.value = 'Light';
    await tester.pumpWidget(Provider<WebexApis?>.value(
      value: null,
      child:
          const RepaintBoundary(key: ValueKey('login-capture'), child: MyApp()),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Continue with Webex'), findsOneWidget);
    expect(find.byType(MaterialApp), findsOneWidget);
    expect(
        tester.widget<MaterialApp>(find.byType(MaterialApp))
            .debugShowCheckedModeBanner,
        isTrue,
        reason: 'Debug builds must display the DEBUG banner.');
    expect(Theme.of(tester.element(find.byType(Scaffold))).brightness,
        Brightness.light);
    expect(tester.takeException(), isNull);
    Future<void> capture(String name) async {
      if (capturePath == null) return;
      final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(const ValueKey('login-capture')));
      await tester.runAsync(() async {
        await Directory(capturePath).create(recursive: true);
        final rendered = await boundary.toImage(pixelRatio: 1);
        final bytes = await rendered.toByteData(format: ui.ImageByteFormat.png);
        await File('$capturePath/$name.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
        rendered.dispose();
      });
    }

    await capture('login-light');
    appThemeNotifier.value = 'Dark';
    await tester.pumpAndSettle();
    expect(find.text('Continue with Webex'), findsOneWidget);
    expect(Theme.of(tester.element(find.byType(Scaffold))).brightness,
        Brightness.dark);
    expect(tester.takeException(), isNull);
    await capture('login-dark');
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    appThemeNotifier.value = 'System Theme';
    for (final brightness in [Brightness.light, Brightness.dark]) {
      tester.platformDispatcher.platformBrightnessTestValue = brightness;
      await tester.pumpAndSettle();
      expect(Theme.of(tester.element(find.byType(Scaffold))).brightness,
          brightness);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
