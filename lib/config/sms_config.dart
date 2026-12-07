import 'app_config.dart';

class SmsGatewayConfig {
  // Prefer `--dart-define=SMS_ENDPOINT=...` and `SMS_API_KEY=...` at build time.
  static String get endpoint => AppConfig.smsEndpoint;
  static String get apiKey => AppConfig.smsApiKey;
  static String get senderId => AppConfig.smsSenderId;

  // Most providers use Authorization: Bearer <token>.
  static const String authHeaderName = 'Authorization';
  static const String authHeaderValuePrefix = 'Bearer ';

  static bool get isConfigured => endpoint.isNotEmpty && apiKey.isNotEmpty;
}
