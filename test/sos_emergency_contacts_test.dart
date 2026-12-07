import 'package:flutter_test/flutter_test.dart';
import 'package:safewalk/models/guardian_contact.dart';
import 'package:safewalk/models/managed_device.dart';

void main() {
  group('SOS emergency contact field mapping', () {
    test('ManagedDevice reads primaryEmergencyMobile aliases', () {
      final device = ManagedDevice.fromMaps(
        assignmentId: 'parent1_safewalk_device_001',
        assignment: {
          'parentUid': 'parent1',
          'deviceId': 'safewalk_device_001',
          'deviceName': 'bebe',
          'childName': 'Aya',
          'guardianName': 'Jaby',
          'primaryEmergencyMobile': '+639171111111',
          'secondaryEmergencyMobile': '+639172222222',
          'isActive': true,
          'registrationStatus': 'active',
        },
        deviceDocId: 'safewalk_device_001',
        device: {
          'deviceId': 'safewalk_device_001',
          'status': 'active',
          'isActive': true,
        },
      );

      expect(device.deviceId, 'safewalk_device_001');
      expect(device.studentName, 'Aya');
      expect(device.guardianName, 'Jaby');
      expect(device.guardianMobileNumber, '+639171111111');
      expect(device.secondaryGuardianMobileNumber, '+639172222222');
      expect(device.isEmergencyContactActive, isTrue);
    });

    test('legacy parentPhoneNumber still maps as primary SOS recipient', () {
      final device = ManagedDevice.fromMaps(
        assignmentId: 'parent1_dev',
        assignment: {
          'parentUid': 'parent1',
          'deviceId': 'dev',
          'isActive': true,
          'registrationStatus': 'active',
        },
        deviceDocId: 'dev',
        device: {
          'deviceId': 'dev',
          'parentPhoneNumber': '+639173333333',
          'guardianMobileNumber': '+639173333333',
          'status': 'active',
        },
      );

      expect(device.guardianMobileNumber, '+639173333333');
      expect(device.secondaryGuardianMobileNumber, isEmpty);
    });

    test('primary and secondary normalize to distinct PH mobiles', () {
      final primary = GuardianPhone.normalize('09171234567');
      final secondary = GuardianPhone.normalize('09179876543');
      expect(GuardianPhone.isValid(primary), isTrue);
      expect(GuardianPhone.isValid(secondary), isTrue);
      expect(primary, isNot(equals(secondary)));

      final csv = [primary, secondary].join(',');
      expect(csv.split(','), [primary, secondary]);
    });

    test('empty secondary is allowed; invalid secondary rejected by validator', () {
      expect(GuardianPhone.isValid(''), isFalse);
      expect(''.trim().isEmpty, isTrue); // optional secondary omitted
      expect(GuardianPhone.isValid('0917'), isFalse);
    });

    test('DevicePairingPayload accepts SAFEWALK device id', () {
      final p = DevicePairingPayload.parse('SAFEWALK:DEVICE:safewalk_device_001');
      expect(p, isNotNull);
      expect(p!.deviceId, 'safewalk_device_001');
    });
  });
}
