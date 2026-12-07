import 'package:flutter/material.dart';

import 'app_theme.dart';

/// Theme-aware SafeWalk palette.
///
/// Surface/text tokens flip with [ThemeController]. Brand accents (green/gold)
/// stay constant. Call sites that use surface tokens cannot be `const`.
class AppColors {
  static bool isDark = false;

  static const Color _whiteLight = Color(0xFFFFFFFF);
  static const Color _offWhiteLight = Color(0xFFF7F5F0);
  static const Color _creamLight = Color(0xFFF0EBE0);
  static const Color _borderLight = Color(0x55C9A551);
  static const Color _shadowLight = Color(0x14000000);
  static const Color _textMainLight = Color(0xFF1A1A1A);
  static const Color _textSubLight = Color(0xFF888880);
  static const Color _forestLight = Color(0xFFEDF7F1);

  static Color white = _whiteLight;
  static Color offWhite = _offWhiteLight;
  static Color cream = _creamLight;
  static const Color gold = SafewalkBrand.gold;
  static const Color goldDark = SafewalkBrand.goldDark;
  static const Color goldLt = SafewalkBrand.goldLt;
  static const Color green = SafewalkBrand.green;
  static const Color greenMid = SafewalkBrand.greenMid;
  static const Color bright = SafewalkBrand.bright;
  static Color border = _borderLight;
  static Color glass = _whiteLight;
  static Color shadow = _shadowLight;
  static Color textMain = _textMainLight;
  static Color textSub = _textSubLight;
  static Color deep = _offWhiteLight;
  static Color forest = _forestLight;
  static const Color emerald = SafewalkBrand.greenMid;

  static void syncFromController(ThemeController controller) {
    applyDark(controller.isDark);
  }

  static void applyDark(bool dark) {
    isDark = dark;
    if (dark) {
      white = AppThemeColors.dark.card;
      offWhite = AppThemeColors.dark.mainBg;
      cream = AppThemeColors.dark.secondaryBg;
      border = AppThemeColors.dark.border;
      glass = AppThemeColors.dark.card;
      shadow = AppThemeColors.dark.shadow;
      textMain = AppThemeColors.dark.primaryText;
      textSub = AppThemeColors.dark.secondaryText;
      deep = AppThemeColors.dark.mainBg;
      forest = AppThemeColors.dark.navSelected;
    } else {
      white = _whiteLight;
      offWhite = _offWhiteLight;
      cream = _creamLight;
      border = _borderLight;
      glass = _whiteLight;
      shadow = _shadowLight;
      textMain = _textMainLight;
      textSub = _textSubLight;
      deep = _offWhiteLight;
      forest = _forestLight;
    }
  }
}
