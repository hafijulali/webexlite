import 'package:webexlite/core/theme/material_compat.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:packer/packer.dart';
import 'package:webexlite/core/theme/app_theme.dart';

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('back navigation uses a circular chevron in $brightness',
        (tester) async {
      var pressed = false;
      final theme =
          brightness == Brightness.dark ? AppTheme.dark : AppTheme.light;
      await tester.pumpWidget(MaterialApp(
        theme: theme,
        home: Scaffold(
          appBar: AppBar(
            leading: BackButton(onPressed: () => pressed = true),
          ),
        ),
      ));
      expect(find.byIcon(Icons.chevron_left_rounded), findsOneWidget);
      final circle = tester.widget<DecoratedBox>(find
          .descendant(
              of: find.byType(BackButton), matching: find.byType(DecoratedBox))
          .first);
      expect((circle.decoration as BoxDecoration).shape, BoxShape.circle);
      expect((circle.decoration as BoxDecoration).color,
          theme.colorScheme.surfaceContainerHigh);
      expect(tester.getSize(find.byType(BackButton)).shortestSide,
          greaterThanOrEqualTo(48));
      await tester.tap(find.byTooltip('Back'));
      expect(pressed, isTrue);
    });
  }

  testWidgets('automatic app-bar back uses the same chevron and still pops',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.dark,
      home: Builder(
          builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute<void>(
                          builder: (_) => Scaffold(
                              appBar: AppBar(title: const Text('Next'))))),
                  child: const Text('Open'),
                ),
              )),
    ));
    expect(find.byTooltip('Back'), findsNothing);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.chevron_left_rounded), findsOneWidget);
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.text('Open'), findsOneWidget);
    expect(find.byTooltip('Back'), findsNothing);
  });

  test(
      'every named preset applies its palette without changing component layout',
      () {
    for (final name in PackerThemes.presetNames) {
      if (name == 'Light' || name == 'Dark') continue;
      final preset = PackerThemes.getTheme(name);
      final theme = AppTheme.modeFor(name) == ThemeMode.dark
          ? AppTheme.darkFor(name)
          : AppTheme.lightFor(name);
      expect(theme.colorScheme, preset.colorScheme, reason: name);
      expect(theme.scaffoldBackgroundColor, preset.scaffoldBackgroundColor,
          reason: name);
      expect(theme.appBarTheme.backgroundColor, preset.colorScheme.surface);
      expect(theme.inputDecorationTheme.fillColor,
          preset.colorScheme.surfaceContainer);
      expect(theme.textTheme.bodyMedium?.color, preset.colorScheme.onSurface);
      expect(theme.navigationRailTheme.selectedIconTheme?.color,
          preset.colorScheme.primary);
      expect(theme.inputDecorationTheme.contentPadding,
          AppTheme.light.inputDecorationTheme.contentPadding);
      expect(theme.textTheme.bodyMedium?.fontSize,
          AppTheme.light.textTheme.bodyMedium?.fontSize);
    }
  });

  test('system, explicit modes, and unknown settings retain default palettes',
      () {
    for (final name in [
      'System Theme',
      'Light',
      'Dark',
      'Light Theme',
      'Dark Theme',
      'unknown'
    ]) {
      expect(AppTheme.lightFor(name), same(AppTheme.light));
      expect(AppTheme.darkFor(name), same(AppTheme.dark));
    }
  });

  test('both accent and main text combinations meet readable contrast', () {
    double ratio(Color a, Color b) {
      final lighter = a.computeLuminance() > b.computeLuminance() ? a : b;
      final darker = lighter == a ? b : a;
      return (lighter.computeLuminance() + .05) /
          (darker.computeLuminance() + .05);
    }

    for (final theme in [AppTheme.light, AppTheme.dark]) {
      expect(ratio(theme.colorScheme.primary, theme.colorScheme.onPrimary),
          greaterThanOrEqualTo(4.5));
      expect(ratio(theme.colorScheme.surface, theme.colorScheme.onSurface),
          greaterThanOrEqualTo(4.5));
    }
  });
  test('light and dark use indigo accents with neutral slate surfaces', () {
    expect(AppTheme.light.colorScheme.surface, const Color(0xffffffff));
    expect(AppTheme.light.scaffoldBackgroundColor, const Color(0xfff8fafc));
    expect(AppTheme.light.colorScheme.primary, const Color(0xff4f46e5));
    expect(
        AppTheme.light.colorScheme.primaryContainer, const Color(0xffeef2ff));
    expect(AppTheme.light.colorScheme.surfaceContainerHighest,
        const Color(0xffe0e7ff));
    expect(AppTheme.dark.colorScheme.surface, const Color(0xff111827));
    expect(AppTheme.dark.scaffoldBackgroundColor, const Color(0xff0f172a));
    expect(AppTheme.dark.colorScheme.primary, const Color(0xffa5b4fc));
    expect(AppTheme.dark.colorScheme.primaryContainer, const Color(0xff262d57));
    expect(AppTheme.dark.colorScheme.surfaceContainerHighest,
        const Color(0xff303963));
    expect(AppTheme.light.textTheme.bodyMedium?.fontSize,
        AppTheme.dark.textTheme.bodyMedium?.fontSize);
    expect(AppTheme.light.visualDensity, AppTheme.dark.visualDensity);
    expect(AppTheme.light.inputDecorationTheme.contentPadding,
        AppTheme.dark.inputDecorationTheme.contentPadding);
  });

  test(
      'theme mode honors system, explicit choices and legacy preset brightness',
      () {
    expect(AppTheme.modeFor('System Theme'), ThemeMode.system);
    expect(AppTheme.modeFor('Light'), ThemeMode.light);
    expect(AppTheme.modeFor('Dark'), ThemeMode.dark);
    expect(AppTheme.modeFor('Light Theme'), ThemeMode.light);
    expect(AppTheme.modeFor('Dark Theme'), ThemeMode.dark);
    expect(AppTheme.modeFor('Solarized Dark'), ThemeMode.dark);
    expect(AppTheme.modeFor('Solarized Light'), ThemeMode.light);
    expect(AppTheme.modeFor('unknown old theme'), ThemeMode.system);
  });
}
