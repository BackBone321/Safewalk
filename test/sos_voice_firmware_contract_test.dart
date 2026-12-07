import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Static contract checks against the LilyGo firmware source.
/// Hardware SMS / HELP utterance tests still require a physical device.
void main() {
  final firmware = File(
    'firmware/brain_lilygo_t_a7670/brain_lilygo_t_a7670.ino',
  );

  test('firmware file exists for SOS/voice contract checks', () {
    expect(firmware.existsSync(), isTrue);
  });

  late String src;
  setUpAll(() {
    src = firmware.readAsStringSync();
  });

  test('button and voice share triggerEmergencyAlertProcess', () {
    expect(src.contains('triggerEmergencyAlertProcess("sos")'), isTrue);
    expect(src.contains('triggerEmergencyAlertProcess("voice_help")'), isTrue);
    expect(
      RegExp(r'void\s+triggerEmergencyAlertProcess\s*\(').hasMatch(src),
      isTrue,
    );
  });

  test('routine GPS update SMS is skipped', () {
    expect(src.contains('triggerType.endsWith("_update")'), isTrue);
    expect(src.contains('Skipping location-update SMS'), isTrue);
  });

  test('no hardcoded guardian phone fallback in recipient collector', () {
    expect(src.contains('collectConfiguredSmsRecipients'), isTrue);
    expect(src.contains('No hardcoded recipients'), isTrue);
    expect(src.contains('refusing silent hardcoded SMS'), isTrue);
  });

  test('instant HELP uses near-strong threshold', () {
    expect(src.contains('HELP_SCORE_NEAR_STRONG = 0.75f'), isTrue);
    expect(
      src.contains('helpInstant = helpHit && (helpStrong || helpNearStrong)'),
      isTrue,
    );
  });

  test('voice latency diagnostics T1-T9 are present', () {
    for (final t in [
      'voiceDiagT1',
      'voiceDiagT2',
      'voiceDiagT3',
      'voiceDiagT4',
      'voiceDiagT5',
      'voiceDiagT6',
      'voiceDiagT7',
      'voiceDiagT8',
      'voiceDiagT9',
    ]) {
      expect(src.contains(t), isTrue, reason: '$t missing');
    }
    expect(src.contains('[VOICE][LATENCY]'), isTrue);
  });

  test('SOS SMS parses device-specific emergency mobiles', () {
    expect(src.contains('primaryEmergencyMobile'), isTrue);
    expect(src.contains('secondaryEmergencyMobile'), isTrue);
    expect(src.contains('SAFEWALK EMERGENCY'), isTrue);
  });

  test('GPS SOS wait shortened so SMS is not blocked for 8s', () {
    expect(src.contains('GPS_SOS_FIX_WAIT_MS = 3000UL'), isTrue);
    expect(src.contains('GPS_SOS_FIX_WAIT_MS = 8000UL'), isFalse);
  });
}
