import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'auth/auth_gate.dart';
import 'firebase/firebase_options.dart';
import 'login_dashboard/landing_page.dart';
import 'theme/app_colors_bridge.dart';
import 'theme/app_theme.dart';
import 'User/shared_location_page.dart';

final ThemeController themeController = ThemeController();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);
  await themeController.load();
  AppColors.syncFromController(themeController);
  themeController.addListener(() {
    AppColors.syncFromController(themeController);
  });

  runApp(SafewalkApp(themeController: themeController));
}



class SafewalkApp extends StatelessWidget {
  const SafewalkApp({super.key, required this.themeController});

  final ThemeController themeController;

  String? _sharedLocationToken() {
    if (!kIsWeb) return null;
    final fragment = Uri.base.fragment;
    if (fragment.contains('shared-location')) {
      final qIndex = fragment.indexOf('?');
      if (qIndex >= 0) {
        final params = Uri.splitQueryString(fragment.substring(qIndex + 1));
        final token = (params['token'] ?? '').trim();
        if (token.isNotEmpty) return token;
      }
    }
    final queryToken = Uri.base.queryParameters['token']?.trim();
    if (Uri.base.path.contains('shared-location') &&
        queryToken != null &&
        queryToken.isNotEmpty) {
      return queryToken;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: themeController,
      builder: (context, _) {
        final shareToken = _sharedLocationToken();
        return MaterialApp(
          title: 'Safewalk',
          debugShowCheckedModeBanner: false,
          theme: AppTheme.light(),
          darkTheme: AppTheme.dark(),
          themeMode: themeController.mode,
          home: shareToken != null
              ? SharedLocationPage(token: shareToken)
              : (kIsWeb ? const LandingPage() : const AuthGate()),
        );
      },
    );
  }
}
