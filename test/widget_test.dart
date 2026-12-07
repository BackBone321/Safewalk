import 'package:flutter_test/flutter_test.dart';
import 'package:safewalk/main.dart';
import 'package:safewalk/theme/app_theme.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('SafeWalk app builds with theme controller', (tester) async {
    final controller = ThemeController();
    await tester.pumpWidget(SafewalkApp(themeController: controller));
    await tester.pump();
    expect(find.byType(SafewalkApp), findsOneWidget);
  });
}
