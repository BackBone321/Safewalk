import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Brand accents preserved across light and dark modes.
class SafewalkBrand {
  static const green = Color(0xFF0B2C1E);
  static const greenMid = Color(0xFF134D33);
  static const bright = Color(0xFF2CA86E);
  static const gold = Color(0xFFC9A551);
  static const goldDark = Color(0xFFA8843A);
  static const goldLt = Color(0xFFE8D08A);
  static const danger = Color(0xFFB45309);
  static const red = Color(0xFFDC2626);
}

/// Semantic surface/text tokens that flip with theme mode.
@immutable
class AppThemeColors extends ThemeExtension<AppThemeColors> {
  const AppThemeColors({
    required this.mainBg,
    required this.secondaryBg,
    required this.card,
    required this.primaryText,
    required this.secondaryText,
    required this.border,
    required this.shadow,
    required this.inputFill,
    required this.navSelected,
    required this.success,
    required this.warning,
  });

  final Color mainBg;
  final Color secondaryBg;
  final Color card;
  final Color primaryText;
  final Color secondaryText;
  final Color border;
  final Color shadow;
  final Color inputFill;
  final Color navSelected;
  final Color success;
  final Color warning;

  static const light = AppThemeColors(
    mainBg: Color(0xFFF8FAFC),
    secondaryBg: Color(0xFFFFFFFF),
    card: Color(0xFFFFFFFF),
    primaryText: Color(0xFF1E293B),
    secondaryText: Color(0xFF64748B),
    border: Color(0xFFE2E8F0),
    shadow: Color(0x14000000),
    inputFill: Color(0xFFF1F5F9),
    navSelected: Color(0xFFEDF7F1),
    success: Color(0xFF2CA86E),
    warning: Color(0xFFB45309),
  );

  static const dark = AppThemeColors(
    mainBg: Color(0xFF121212),
    secondaryBg: Color(0xFF1E1E1E),
    card: Color(0xFF252525),
    primaryText: Color(0xFFF5F5F5),
    secondaryText: Color(0xFFB0B0B0),
    border: Color(0xFF383838),
    shadow: Color(0x66000000),
    inputFill: Color(0xFF2A2A2A),
    navSelected: Color(0xFF1A3328),
    success: Color(0xFF2CA86E),
    warning: Color(0xFFF59E0B),
  );

  @override
  AppThemeColors copyWith({
    Color? mainBg,
    Color? secondaryBg,
    Color? card,
    Color? primaryText,
    Color? secondaryText,
    Color? border,
    Color? shadow,
    Color? inputFill,
    Color? navSelected,
    Color? success,
    Color? warning,
  }) {
    return AppThemeColors(
      mainBg: mainBg ?? this.mainBg,
      secondaryBg: secondaryBg ?? this.secondaryBg,
      card: card ?? this.card,
      primaryText: primaryText ?? this.primaryText,
      secondaryText: secondaryText ?? this.secondaryText,
      border: border ?? this.border,
      shadow: shadow ?? this.shadow,
      inputFill: inputFill ?? this.inputFill,
      navSelected: navSelected ?? this.navSelected,
      success: success ?? this.success,
      warning: warning ?? this.warning,
    );
  }

  @override
  AppThemeColors lerp(ThemeExtension<AppThemeColors>? other, double t) {
    if (other is! AppThemeColors) return this;
    return AppThemeColors(
      mainBg: Color.lerp(mainBg, other.mainBg, t)!,
      secondaryBg: Color.lerp(secondaryBg, other.secondaryBg, t)!,
      card: Color.lerp(card, other.card, t)!,
      primaryText: Color.lerp(primaryText, other.primaryText, t)!,
      secondaryText: Color.lerp(secondaryText, other.secondaryText, t)!,
      border: Color.lerp(border, other.border, t)!,
      shadow: Color.lerp(shadow, other.shadow, t)!,
      inputFill: Color.lerp(inputFill, other.inputFill, t)!,
      navSelected: Color.lerp(navSelected, other.navSelected, t)!,
      success: Color.lerp(success, other.success, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
    );
  }
}

extension AppThemeContext on BuildContext {
  AppThemeColors get colors =>
      Theme.of(this).extension<AppThemeColors>() ?? AppThemeColors.light;

  bool get isDarkTheme => Theme.of(this).brightness == Brightness.dark;
}

class AppTheme {
  static ThemeData light() => _base(
        brightness: Brightness.light,
        colors: AppThemeColors.light,
        scaffold: AppThemeColors.light.mainBg,
      );

  static ThemeData dark() => _base(
        brightness: Brightness.dark,
        colors: AppThemeColors.dark,
        scaffold: AppThemeColors.dark.mainBg,
      );

  static ThemeData _base({
    required Brightness brightness,
    required AppThemeColors colors,
    required Color scaffold,
  }) {
    final scheme = ColorScheme(
      brightness: brightness,
      primary: SafewalkBrand.green,
      onPrimary: Colors.white,
      secondary: SafewalkBrand.gold,
      onSecondary: SafewalkBrand.green,
      error: SafewalkBrand.red,
      onError: Colors.white,
      surface: colors.card,
      onSurface: colors.primaryText,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: scaffold,
      fontFamily: 'JosefinSans',
      cardColor: colors.card,
      dividerColor: colors.border,
      dialogTheme: DialogThemeData(
        backgroundColor: colors.card,
        titleTextStyle: TextStyle(
          fontFamily: 'CormorantGaramond',
          color: colors.primaryText,
          fontSize: 22,
          fontWeight: FontWeight.w600,
        ),
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: colors.secondaryBg,
        foregroundColor: colors.primaryText,
        elevation: 0,
        surfaceTintColor: Colors.transparent,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: colors.inputFill,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: colors.border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: colors.border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: const BorderSide(color: SafewalkBrand.bright, width: 1.4),
        ),
        labelStyle: TextStyle(color: colors.secondaryText),
        hintStyle: TextStyle(color: colors.secondaryText),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: SafewalkBrand.green,
          foregroundColor: SafewalkBrand.goldLt,
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        backgroundColor: SafewalkBrand.green,
        contentTextStyle: const TextStyle(color: Colors.white),
        behavior: SnackBarBehavior.floating,
      ),
      extensions: <ThemeExtension<dynamic>>[colors],
    );
  }
}

/// Central theme switcher. Persists across pages and browser refresh.
class ThemeController extends ChangeNotifier {
  ThemeController();

  static const _prefsKey = 'safewalk_theme_mode';

  ThemeMode _mode = ThemeMode.light;
  bool _ready = false;

  ThemeMode get mode => _mode;
  bool get isReady => _ready;
  bool get isDark => _mode == ThemeMode.dark;

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = (prefs.getString(_prefsKey) ?? 'light').toLowerCase();
    _mode = raw == 'dark' ? ThemeMode.dark : ThemeMode.light;
    _ready = true;
    notifyListeners();
  }

  Future<void> setMode(ThemeMode mode) async {
    if (_mode == mode) return;
    _mode = mode;
    notifyListeners();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefsKey,
      mode == ThemeMode.dark ? 'dark' : 'light',
    );
  }

  Future<void> toggle() async {
    await setMode(isDark ? ThemeMode.light : ThemeMode.dark);
  }
}

/// Shared theme toggle used in dashboards and login chrome.
class ThemeToggleButton extends StatelessWidget {
  const ThemeToggleButton({super.key, required this.controller});

  final ThemeController controller;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return IconButton(
      tooltip: controller.isDark ? 'Switch to light mode' : 'Switch to dark mode',
      onPressed: controller.toggle,
      icon: Icon(
        controller.isDark ? Icons.light_mode_outlined : Icons.dark_mode_outlined,
        color: colors.primaryText,
      ),
    );
  }
}
