import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:safewalk/theme/app_theme.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('ThemeController persists dark mode', () async {
    SharedPreferences.setMockInitialValues({});
    final controller = ThemeController();
    await controller.load();
    expect(controller.mode, ThemeMode.light);

    await controller.setMode(ThemeMode.dark);
    expect(controller.isDark, isTrue);

    final again = ThemeController();
    await again.load();
    expect(again.mode, ThemeMode.dark);
  });
}
