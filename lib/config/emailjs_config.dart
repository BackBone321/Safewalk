import 'app_config.dart';

class EmailJsConfig {
  // Override with --dart-define=EMAILJS_SERVICE_ID / TEMPLATE_ID / PUBLIC_KEY.
  static String get serviceId => AppConfig.emailJsServiceId;
  static String get templateId => AppConfig.emailJsTemplateId;
  static String get publicKey => AppConfig.emailJsPublicKey;
}