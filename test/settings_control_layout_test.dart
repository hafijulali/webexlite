import 'dart:io';
import 'dart:ui' as ui;

import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';
import 'package:webexlite/core/constants/constants.dart';
import 'package:webexlite/core/services/chat_notification_preferences.dart';
import 'package:webexlite/core/theme/app_theme.dart';
import 'package:webexlite/init.dart' as app;
import 'package:webexlite/screens/settings_page/settings_choice_tile.dart';
import 'package:webexlite/screens/settings_page/settings_page.dart';

class _SettingsBox extends Fake implements Box<dynamic> {
  final _values = <dynamic, dynamic>{};

  @override
  bool get isOpen => true;

  @override
  dynamic get(dynamic key, {dynamic defaultValue}) =>
      _values[key] ?? defaultValue;

  @override
  Future<void> put(dynamic key, dynamic value) async => _values[key] = value;

  @override
  Stream<BoxEvent> watch({dynamic key}) => const Stream.empty();
}

void main() {
  const captureKey = ValueKey('settings-capture');
  final output = Platform.environment['WEBEXLITE_SETTINGS_CAPTURE_DIR'];
  final fontPath = Platform.environment['WEBEXLITE_SETTINGS_CAPTURE_FONT'];
  final fontDirectory =
      Platform.environment['WEBEXLITE_SETTINGS_CAPTURE_FONT_DIR'];
  var theme = AppTheme.light;

  setUpAll(() async {
    if (output == null || fontPath == null) return;
    final font = ByteData.sublistView(await File(fontPath).readAsBytes());
    await (FontLoader('SettingsCapture')..addFont(Future.value(font))).load();
    if (fontDirectory != null) {
      final icons =
          await File('$fontDirectory/MaterialIcons-Regular.otf').readAsBytes();
      await (FontLoader('MaterialIcons')
            ..addFont(Future.value(ByteData.sublistView(icons))))
          .load();
    }
    await (FontLoader('RobotoMono')..addFont(Future.value(font))).load();
    theme = theme.copyWith(
      textTheme: theme.textTheme.apply(fontFamily: 'SettingsCapture'),
      appBarTheme: theme.appBarTheme.copyWith(
        titleTextStyle: theme.appBarTheme.titleTextStyle
            ?.copyWith(fontFamily: 'SettingsCapture'),
      ),
    );
  });

  Future<void> capture(WidgetTester tester, String name) async {
    if (output == null) return;
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(captureKey),
    );
    await tester.runAsync(() async {
      final image = await boundary.toImage();
      try {
        final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
        await File('$output/$name.png')
            .writeAsBytes(bytes.buffer.asUint8List());
      } finally {
        image.dispose();
      }
    });
  }

  final scenarios = [
    (name: 'wide', width: 1129.0, height: 1027.0, scale: 1.0),
    (name: 'compact', width: 390.0, height: 900.0, scale: 1.0),
    (name: 'large-text', width: 320.0, height: 1300.0, scale: 2.0),
  ];
  const labels = [
    'App theme',
    'Start page',
    'Items per page',
    'Cache refresh interval',
  ];

  for (final scenario in scenarios) {
    testWidgets('Settings selectors at ${scenario.name} size', (tester) async {
      await tester.binding
          .setSurfaceSize(Size(scenario.width, scenario.height));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final originalDatabase = app.settingsDatabase;
      final originalTheme = app.appThemeNotifier.value;
      final box = _SettingsBox();
      app.settingsDatabase = box;
      final originalMaxItems = app.maxItems;
      app.maxItems = 30;
      app.appThemeNotifier.value = Constants().systemTheme;
      addTearDown(() {
        app.settingsDatabase = originalDatabase;
        app.maxItems = originalMaxItems;
        app.appThemeNotifier.value = originalTheme;
      });

      final notificationData = <String, Object>{};
      final prefs = ChatNotificationPreferences(
        read: (key) => notificationData[key],
        write: (key, value) async => notificationData[key] = value,
      );
      addTearDown(prefs.dispose);

      await tester.pumpWidget(RepaintBoundary(
        key: captureKey,
        child: MaterialApp(
          theme: theme,
          debugShowCheckedModeBanner: false,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: TextScaler.linear(scenario.scale)),
            child: child!,
          ),
          home: SettingsPage(
            accountId: 'settings-fixture',
            notificationPreferences: prefs,
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await capture(tester, 'settings-${scenario.name}');

      if (scenario.name == 'wide') {
        final arrow = find.byIcon(Icons.arrow_drop_down).first;
        Focus.of(tester.element(arrow)).requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(find.textContaining(Constants().darkTheme), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.textContaining(Constants().darkTheme), findsNothing);
      }

      double? trailingEdge;
      for (final label in labels) {
        final tile = find.ancestor(
          of: find.text(label),
          matching: find.byType(SettingsChoiceTile),
        );
        await tester.scrollUntilVisible(tile, 160);
        await tester.pumpAndSettle();
        final arrow = find.descendant(
            of: tile, matching: find.byIcon(Icons.arrow_drop_down));
        final labelRect = tester.getRect(find.text(label));
        final arrowRect = tester.getRect(arrow);
        trailingEdge ??= arrowRect.right;
        expect(arrowRect.right, closeTo(trailingEdge, 1));
        expect(arrowRect.left, greaterThan(labelRect.left));
        if (scenario.scale == 2) {
          expect(arrowRect.top, greaterThan(labelRect.bottom));
        } else {
          expect(arrowRect.center.dy, closeTo(tester.getCenter(tile).dy, 1));
        }
        expect(tester.takeException(), isNull);
      }

      final cacheTile = find.ancestor(
        of: find.text(labels.last),
        matching: find.byType(SettingsChoiceTile),
      );
      expect(find.descendant(of: cacheTile, matching: find.text('15 minutes')),
          findsOneWidget);
      if (scenario.scale == 2) {
        await tester.tap(find.descendant(
          of: cacheTile,
          matching: find.byIcon(Icons.arrow_drop_down),
        ));
        await tester.pumpAndSettle();
        expect(find.text('5 minutes').hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        return;
      }

      Future<void> choose(String label, String option) async {
        final tile = find.ancestor(
          of: find.text(label),
          matching: find.byType(SettingsChoiceTile),
        );
        await tester.scrollUntilVisible(tile, -140);
        await tester.pumpAndSettle();
        await tester.tap(find.descendant(
            of: tile, matching: find.byIcon(Icons.arrow_drop_down)));
        await tester.pumpAndSettle();
        if (label == 'Chat notifications' && scenario.name == 'compact') {
          await capture(tester, 'settings-chat-notifications-menu');
        }
        final optionText = label == 'App theme'
            ? find.textContaining(option)
            : find.text(option);
        await tester.tap(optionText.last);
        await tester.pumpAndSettle();
        expect(find.descendant(of: tile, matching: optionText), findsOneWidget);
      }

      await choose('Cache refresh interval', '5 minutes');
      await choose('Items per page', '31');
      await choose('Start page', 'Calls');
      await choose('App theme', Constants().darkTheme);
      final keys = Constants();
      expect(box.get(keys.cacheExpiryTimeSettingsKey), 5);
      expect(box.get(keys.maxItemsSettingsKey), 31);
      expect(box.get(keys.landingPageSettingsKey), 1);
      expect(box.get(keys.appThemeSettingsKey), keys.darkTheme);
      expect(find.text('Chat notifications'), findsNothing);
      await tester.scrollUntilVisible(find.text('Notifications'), 150);
      await tester.tap(find.text('Notifications'));
      await tester.pumpAndSettle();
      await choose('Chat notifications', 'Disabled');
      expect(prefs.globalEnabled('settings-fixture'), isFalse);
      expect(tester.takeException(), isNull);
    });
  }
}
