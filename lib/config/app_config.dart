/// Runtime configuration via `--dart-define` so builds are not locked to
/// hardcoded secrets, demo IDs, or campus routes.
///
/// Example:
/// ```
/// flutter run --dart-define=SMS_ENDPOINT=https://... --dart-define=SMS_API_KEY=...
/// ```
class AppConfig {
  static const String demoDeviceId = String.fromEnvironment(
    'DEMO_DEVICE_ID',
    defaultValue: 'safewalk_device_001',
  );

  /// Empty by default — filled from active walk sessions when available.
  static const String defaultRouteLabel = String.fromEnvironment(
    'DEFAULT_ROUTE_LABEL',
    defaultValue: '',
  );

  static const String smsEndpoint = String.fromEnvironment(
    'SMS_ENDPOINT',
    defaultValue: '',
  );
  static const String smsApiKey = String.fromEnvironment(
    'SMS_API_KEY',
    defaultValue: '',
  );
  static const String smsSenderId = String.fromEnvironment(
    'SMS_SENDER_ID',
    defaultValue: 'SAFEWALK',
  );

  static const String emailJsServiceId = String.fromEnvironment(
    'EMAILJS_SERVICE_ID',
    defaultValue: 'service_lwz097m',
  );
  static const String emailJsTemplateId = String.fromEnvironment(
    'EMAILJS_TEMPLATE_ID',
    defaultValue: 'template_cp368bp',
  );
  static const String emailJsPublicKey = String.fromEnvironment(
    'EMAILJS_PUBLIC_KEY',
    defaultValue: 'ORSGxHfkgWz4A7WVd',
  );

  /// Minimum gap between location_history samples (ms).
  static const int locationHistoryMinIntervalMs = int.fromEnvironment(
    'LOCATION_HISTORY_MIN_INTERVAL_MS',
    defaultValue: 15000,
  );

  /// Minimum meters moved before another history point is stored.
  static const int locationHistoryMinDistanceMeters = int.fromEnvironment(
    'LOCATION_HISTORY_MIN_DISTANCE_M',
    defaultValue: 25,
  );

  /// Minimum continuous presence (seconds) before a STAY event is created.
  static const int locationStayMinSeconds = int.fromEnvironment(
    'LOCATION_STAY_MIN_SECONDS',
    defaultValue: 300,
  );

  /// Radius (meters) for "same geographical area" stay clustering.
  static const int locationStayRadiusMeters = int.fromEnvironment(
    'LOCATION_STAY_RADIUS_METERS',
    defaultValue: 30,
  );

  /// Exit hysteresis (meters). Must leave farther than [locationStayRadiusMeters]
  /// before a confirmed stay is finalized — reduces GPS-drift flicker.
  static const int locationStayExitRadiusMeters = int.fromEnvironment(
    'LOCATION_STAY_EXIT_RADIUS_METERS',
    defaultValue: 45,
  );

  /// Max gap between valid GPS samples (seconds) still counted as one stay.
  /// Longer gaps mark the stay INTERRUPTED (missing GPS ≠ confirmed presence).
  static const int locationStayMaxGpsGapSeconds = int.fromEnvironment(
    'LOCATION_STAY_MAX_GPS_GAP_SECONDS',
    defaultValue: 600,
  );

  /// While stationary, how often CF may append a history sample for stay timing.
  static const int locationStaySampleIntervalMs = int.fromEnvironment(
    'LOCATION_STAY_SAMPLE_INTERVAL_MS',
    defaultValue: 60000,
  );

  /// Voice SOS expected end-to-end window shown in UI (seconds).
  static const int voiceSosExpectedSeconds = int.fromEnvironment(
    'VOICE_SOS_EXPECTED_SECONDS',
    defaultValue: 12,
  );

  static const String voiceHardwareNotes = String.fromEnvironment(
    'VOICE_HARDWARE_NOTES',
    defaultValue:
        'Recommended: ESP32-S3 + INMP441 mic, Edge Impulse HELP keyword on-device, '
        'confirm window ≤3.5s (2 hits), GPS fix wait ≤8s, SOS cooldown ≥20s. '
        'Cloud Speech re-check runs after alert is already live.',
  );

  /// Google Maps / Directions key (same project key as Android/web maps).
  /// Override with `--dart-define=MAPS_API_KEY=...` when needed.
  static const String googleMapsApiKey = String.fromEnvironment(
    'MAPS_API_KEY',
    defaultValue: 'AIzaSyBgYE5B6V17GMhOUjiJs6Ygd98ya3LUUVw',
  );

  /// Device heartbeat timeout — older `lastSeen` means Offline.
  /// Must stay above firmware telemetry interval (60–180s) plus network slack.
  static const int deviceOnlineTimeoutSeconds = int.fromEnvironment(
    'DEVICE_ONLINE_TIMEOUT_SECONDS',
    defaultValue: 300,
  );

  /// Live child GPS older than this is STALE (not compared as live distance).
  static const int liveChildGpsStaleSeconds = int.fromEnvironment(
    'LIVE_CHILD_GPS_STALE_SECONDS',
    defaultValue: 120,
  );

  /// Extra meters added to parent+child accuracy when deciding "same area".
  static const int liveGpsSameAreaSlackMeters = int.fromEnvironment(
    'LIVE_GPS_SAME_AREA_SLACK_METERS',
    defaultValue: 15,
  );

  /// Default assumed accuracy when a source does not report horizontal accuracy.
  static const int liveGpsDefaultAccuracyMeters = int.fromEnvironment(
    'LIVE_GPS_DEFAULT_ACCURACY_METERS',
    defaultValue: 50,
  );

  /// Reject live parent stream jumps larger than this (meters) in a short window.
  static const int liveParentMaxJumpMeters = int.fromEnvironment(
    'LIVE_PARENT_MAX_JUMP_METERS',
    defaultValue: 400,
  );
}
