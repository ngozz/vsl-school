import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'l10n/app_localizations.dart';
import 'services/settings_service.dart';
import 'services/lesson_service.dart';
import 'services/download_service.dart';
import 'services/update_service.dart';
import 'screens/home_screen.dart';
import 'config.dart' show AppConfig;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Default orientation: portrait on mobile (fullscreen video rotates later).
  SystemChrome.setPreferredOrientations(const [DeviceOrientation.portraitUp]);
  // Load persisted settings (theme, language) before the first frame so a
  // saved English UI never flashes Vietnamese on launch. Failures fall
  // through: HomeScreen surfaces load errors in its own error state.
  try {
    await App.settings.load();
  } catch (_) {
    // ignore — handled by the first screen
  }
  runApp(const VslSchoolApp());
}

final _lightTheme = _buildTheme(ThemeChoice.light);
final _darkTheme = _buildTheme(ThemeChoice.dark);
final _blackTheme = _buildTheme(ThemeChoice.black);

/// Material You themes seeded from green — same logic as vsl-dictionary.
///  - light: standard M3 light
///  - dark : standard M3 dark
///  - black: pure-black ("AMOLED") dark variant
ThemeData _buildTheme(ThemeChoice choice) {
  switch (choice) {
    case ThemeChoice.light:
      final scheme = ColorScheme.fromSeed(
          seedColor: AppConfig.seedColor, brightness: Brightness.light);
      return _common(ThemeData(
        useMaterial3: true,
        colorScheme: scheme,
        scaffoldBackgroundColor: scheme.surfaceContainerLowest,
      ));
    case ThemeChoice.dark:
      final scheme = ColorScheme.fromSeed(
          seedColor: AppConfig.seedColor, brightness: Brightness.dark);
      return _common(ThemeData(
        useMaterial3: true,
        colorScheme: scheme,
        // A step above the near-black surfaceContainerLowest: matches the
        // settings sheet, so the home screen no longer looks pitch black.
        scaffoldBackgroundColor: scheme.surfaceContainerLow,
      ));
    case ThemeChoice.black:
      const scheme = ColorScheme(
        brightness: Brightness.dark,
        primary: Color(0xFF81C995),
        onPrimary: Color(0xFF00210C),
        primaryContainer: Color(0xFF00391C),
        onPrimaryContainer: Color(0xFF9CD6AE),
        secondary: Color(0xFFB0CCB5),
        onSecondary: Color(0xFF1B3221),
        secondaryContainer: Color(0xFF334835),
        onSecondaryContainer: Color(0xFFCCE8D1),
        tertiary: Color(0xFFA2CFDF),
        onTertiary: Color(0xFF003544),
        tertiaryContainer: Color(0xFF204B5A),
        onTertiaryContainer: Color(0xFFBEEBF8),
        error: Color(0xFFFFB4AB),
        onError: Color(0xFF690005),
        errorContainer: Color(0xFF93000A),
        onErrorContainer: Color(0xFFFFDAD6),
        surface: Colors.black,
        onSurface: Color(0xFFDDE5DC),
        surfaceContainerLowest: Colors.black,
        surfaceContainerLow: Color(0xFF0A0D0A),
        surfaceContainer: Color(0xFF121512),
        surfaceContainerHigh: Color(0xFF1A1E1B),
        surfaceContainerHighest: Color(0xFF252925),
        onSurfaceVariant: Color(0xFFBDC9BE),
        outline: Color(0xFF879388),
        outlineVariant: Color(0xFF414942),
      );
      return _common(ThemeData(
        useMaterial3: true,
        colorScheme: scheme,
        scaffoldBackgroundColor: Colors.black,
      ));
  }
}

/// Small shared polish applied to all three variants.
ThemeData _common(ThemeData t) {
  return t.copyWith(
    appBarTheme: t.appBarTheme.copyWith(
      // Newer Flutter swaps the app bar background to
      // colorScheme.surfaceContainer as soon as content scrolls under it —
      // even with scrolledUnderElevation: 0. Pinning the background to the
      // scaffold color makes the "frozen" area constant while scrolling.
      backgroundColor: t.scaffoldBackgroundColor,
      foregroundColor: t.colorScheme.onSurface,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 0,
      centerTitle: false,
    ),
    cardTheme: const CardThemeData(elevation: 0),
    snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
    segmentedButtonTheme: SegmentedButtonThemeData(
      style: ButtonStyle(
        visualDensity: VisualDensity.compact,
        side: WidgetStatePropertyAll(
          BorderSide(color: t.colorScheme.outlineVariant),
        ),
      ),
    ),
  );
}

class VslSchoolApp extends StatefulWidget {
  const VslSchoolApp({super.key});

  @override
  State<VslSchoolApp> createState() => _VslSchoolAppState();
}

class _VslSchoolAppState extends State<VslSchoolApp> {
  @override
  void initState() {
    super.initState();
    // Settings are already loaded: main() awaits them before runApp.
    App.settings.addListener(_onSettings);
  }

  void _onSettings() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    App.settings.removeListener(_onSettings);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final choice = App.settings.theme;
    return MaterialApp(
      onGenerateTitle: (context) => AppLocalizations.of(context).appWindowTitle,
      debugShowCheckedModeBanner: false,
      locale: App.settings.language.locale,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: _lightTheme,
      darkTheme: choice == ThemeChoice.black ? _blackTheme : _darkTheme,
      themeMode: choice == ThemeChoice.light ? ThemeMode.light : ThemeMode.dark,
      home: const HomeScreen(),
    );
  }
}

/// App-scoped singleton holder.
class App {
  static final settings = SettingsService();
  static final lessons = LessonService();
  static final DownloadService downloads = DownloadService(
    referencedVideos: () => lessons.referencedVideos(),
    refreshManifest: () => updates.check(),
  );
  static final UpdateService updates = UpdateService(downloads);
}
