import 'package:flutter_test/flutter_test.dart';
import 'package:safewalk/models/managed_device.dart';

void main() {
  group('DevicePairingPayload.parse', () {
    test('parses SAFEWALK:DEVICE tagged QR', () {
      final p = DevicePairingPayload.parse('SAFEWALK:DEVICE:esp32_child_a');
      expect(p?.deviceId, 'esp32_child_a');
    });

    test('parses pipe-delimited QR', () {
      final p = DevicePairingPayload.parse('SAFEWALK|DEVICE|tracker_02');
      expect(p?.deviceId, 'tracker_02');
    });

    test('parses JSON deviceId', () {
      final p = DevicePairingPayload.parse(
        '{"type":"safewalk_device","deviceId":"lilygo_7"}',
      );
      expect(p?.deviceId, 'lilygo_7');
    });

    test('parses plain device id', () {
      final p = DevicePairingPayload.parse('my_device_99');
      expect(p?.deviceId, 'my_device_99');
    });

    test('rejects empty / garbage', () {
      expect(DevicePairingPayload.parse(''), isNull);
      expect(DevicePairingPayload.parse('not a device!!'), isNull);
    });
  });
}
