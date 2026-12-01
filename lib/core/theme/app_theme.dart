import 'package:flutter/material.dart';
import 'package:packer/packer.dart';

/// One component system, with selectable palettes and indigo/slate defaults.
abstract final class AppTheme {
  static final ThemeData light = _build(Brightness.light);
  static final ThemeData dark = _build(Brightness.dark);
  static final Map<String, ThemeData> _presets = {};

  static ThemeData lightFor(String setting) => _presetFor(setting) ?? light;

  static ThemeData darkFor(String setting) => _presetFor(setting) ?? dark;

  static ThemeData? _presetFor(String setting) {
    if (setting == 'Light' ||
        setting == 'Dark' ||
        !PackerThemes.presetNames.contains(setting)) {
      return null;
    }
    return _presets.putIfAbsent(setting, () {
      final preset = PackerThemes.getTheme(setting);
      return _build(preset.brightness,
          palette: preset.colorScheme,
          background: preset.scaffoldBackgroundColor);
    });
  }

  /// Named presets keep their own brightness; System follows the device.
  static ThemeMode modeFor(String setting) {
    if (setting == 'System Theme') return ThemeMode.system;
    if (setting == 'Light' || setting == 'Light Theme') return ThemeMode.light;
    if (setting == 'Dark' || setting == 'Dark Theme') return ThemeMode.dark;
    if (PackerThemes.presetNames.contains(setting)) {
      return PackerThemes.getTheme(setting).brightness == Brightness.dark
          ? ThemeMode.dark
          : ThemeMode.light;
    }
    return ThemeMode.system;
  }

  static ThemeData _build(Brightness brightness,
      {ColorScheme? palette, Color? background}) {
    final isDark = brightness == Brightness.dark;
    final surface = palette?.surface ?? Color(isDark ? 0xff111827 : 0xffffffff);
    final base = background ?? Color(isDark ? 0xff0f172a : 0xfff8fafc);
    final text = palette?.onSurface ?? Color(isDark ? 0xffe8ecf7 : 0xff1e293b);
    final muted =
        palette?.onSurfaceVariant ?? Color(isDark ? 0xffa0abc0 : 0xff64748b);
    final border =
        palette?.outlineVariant ?? Color(isDark ? 0xff2c354b : 0xffe2e8f0);
    final accent = palette?.primary ?? Color(isDark ? 0xffa5b4fc : 0xff4f46e5);
    final tint =
        palette?.primaryContainer ?? Color(isDark ? 0xff262d57 : 0xffeef2ff);
    final field =
        palette?.surfaceContainer ?? Color(isDark ? 0xff1e293b : 0xfff1f5f9);
    final scheme = palette ??
        ColorScheme.fromSeed(
          seedColor: accent,
          brightness: brightness,
        ).copyWith(
          primary: accent,
          onPrimary: Color(isDark ? 0xff1e1b4b : 0xffffffff),
          primaryContainer: tint,
          onPrimaryContainer: accent,
          surface: surface,
          onSurface: text,
          onSurfaceVariant: muted,
          surfaceContainerLowest: surface,
          surfaceContainerLow: base,
          surfaceContainer: field,
          surfaceContainerHigh: Color(isDark ? 0xff253149 : 0xffedf0fa),
          surfaceContainerHighest: Color(isDark ? 0xff303963 : 0xffe0e7ff),
          outline: muted,
          outlineVariant: border,
        );
    final theme = ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: base,
      visualDensity: VisualDensity.standard,
      dividerColor: border,
    );
    return theme.copyWith(
      actionIconTheme: ActionIconThemeData(
        backButtonIconBuilder: (context) => SizedBox.square(
          dimension: 40,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: Theme.of(context).colorScheme.surfaceContainerHigh,
              shape: BoxShape.circle,
            ),
            child: Icon(Icons.chevron_left_rounded,
                size: 30, color: Theme.of(context).colorScheme.onSurface),
          ),
        ),
      ),
      textTheme: theme.textTheme.apply(bodyColor: text, displayColor: text),
      appBarTheme: AppBarTheme(
        backgroundColor: surface,
        foregroundColor: text,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        centerTitle: false,
        titleTextStyle: theme.textTheme.titleMedium?.copyWith(
          color: text,
          fontWeight: FontWeight.w600,
        ),
      ),
      cardTheme: CardThemeData(
        color: surface,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: field,
        hintStyle: TextStyle(color: muted, fontSize: 14),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: accent, width: 2),
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: surface,
        indicatorColor: tint,
        elevation: 0,
        labelTextStyle: WidgetStateProperty.resolveWith((states) => TextStyle(
              fontSize: 11,
              fontWeight: states.contains(WidgetState.selected)
                  ? FontWeight.w600
                  : FontWeight.w400,
              color: states.contains(WidgetState.selected) ? accent : muted,
            )),
      ),
      navigationRailTheme: NavigationRailThemeData(
        backgroundColor: base,
        indicatorColor: tint,
        selectedIconTheme: IconThemeData(color: accent),
        unselectedIconTheme: IconThemeData(color: muted),
        selectedLabelTextStyle:
            theme.textTheme.labelSmall?.copyWith(color: accent, fontSize: 11),
        unselectedLabelTextStyle:
            theme.textTheme.labelSmall?.copyWith(color: muted, fontSize: 11),
      ),
      dividerTheme: DividerThemeData(color: border, thickness: 1, space: 1),
      filledButtonTheme: FilledButtonThemeData(
          style: FilledButton.styleFrom(
        minimumSize: const Size(44, 48),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      )),
      iconButtonTheme: IconButtonThemeData(
          style: IconButton.styleFrom(
        minimumSize: const Size(44, 44),
      )),
    );
  }
}
