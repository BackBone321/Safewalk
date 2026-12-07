import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';

import '../config/app_config.dart';

/// Parent-facing view of a paired Safewalk ESP32 device.
class ManagedDevice {
  const ManagedDevice({
    required this.assignmentId,
    required this.deviceDocId,
    required this.deviceId,
    required this.deviceName,
    required this.parentUid,
    required this.studentUid,
    required this.studentName,
    required this.isAssignmentActive,
    required this.registrationStatus,
    this.studentProfileId = '',
    this.guardianName = '',
    this.guardianMobileNumber = '',
    this.secondaryGuardianMobileNumber = '',
    this.isEmergencyContactActive = false,
    this.lastSeen,
    this.lastGpsUpdate,
    this.latitude,
    this.longitude,
    this.locationSource = '',
    this.batteryPercent,
    this.deviceStatus = '',
    this.isActive = true,
    this.hasGpsFix = false,
  });

  final String assignmentId;
  final String deviceDocId;
  final String deviceId;
  final String deviceName;
  final String parentUid;
  final String studentUid;
  final String studentName;
  final bool isAssignmentActive;
  final String registrationStatus;
  /// Logical student profile id (no login) — usually assignmentId.
  final String studentProfileId;
  final String guardianName;
  final String guardianMobileNumber;
  final String secondaryGuardianMobileNumber;
  final bool isEmergencyContactActive;
  final DateTime? lastSeen;
  final DateTime? lastGpsUpdate;
  final double? latitude;
  final double? longitude;
  final String locationSource;
  final double? batteryPercent;
  final String deviceStatus;
  final bool isActive;
  final bool hasGpsFix;

  LatLng? get coordinates =>
      (latitude != null && longitude != null) ? LatLng(latitude!, longitude!) : null;

  /// Online only from recent heartbeat / lastSeen — never from stored coords alone.
  bool get isOnline {
    final beat = lastSeen;
    if (beat == null) return false;
    // Wrong modem years (2024/2025) are not live presence.
    if (beat.toUtc().isBefore(DateTime.utc(2026, 1, 1))) return false;
    // Modem clocks can drift into the future; treat that as online.
    final age = DateTime.now().difference(beat);
    if (age.isNegative) return true;
    return age.inSeconds <= AppConfig.deviceOnlineTimeoutSeconds;
  }

  String get connectionLabel => isOnline ? 'Online' : 'Offline';

  String get gpsLabel {
    if (!hasGpsFix) return 'Unavailable';
    final src = locationSource.trim().toLowerCase();
    if (src.contains('lbs') || src.contains('cell')) return 'Approximate (LBS)';
    if (src.startsWith('phone_gps')) return 'Exact (phone GPS)';
    if (src == 'fresh_gps' || src == 'device_gps' || src == 'gps') {
      if (lastGpsUpdate == null) return 'Device GPS';
      final age = DateTime.now().difference(lastGpsUpdate!);
      if (age.inMinutes <= 2) return 'Live GPS';
      return 'Device GPS';
    }
    if (lastGpsUpdate == null) return 'Last known';
    final age = DateTime.now().difference(lastGpsUpdate!);
    if (age.inMinutes <= 2) return 'Live';
    return 'Outdated';
  }

  factory ManagedDevice.fromMaps({
    required String assignmentId,
    required Map<String, dynamic> assignment,
    required String deviceDocId,
    required Map<String, dynamic> device,
  }) {
    final lat = _asDouble(device['latitude'] ?? device['lat']);
    final lng = _asDouble(device['longitude'] ?? device['lng'] ?? device['lon']);
    GeoPoint? geo;
    final loc = device['location'] ?? device['coordinates'] ?? device['currentLocation'];
    if (loc is GeoPoint) geo = loc;

    final latitude = lat ?? geo?.latitude;
    final longitude = lng ?? geo?.longitude;
    final hasGps = latitude != null &&
        longitude != null &&
        !(latitude.abs() < 0.0001 && longitude.abs() < 0.0001);

    final guardianPhone = (assignment['guardianMobileNumber'] ??
            assignment['primaryEmergencyMobile'] ??
            device['guardianMobileNumber'] ??
            device['primaryEmergencyMobile'] ??
            device['parentPhoneNumber'] ??
            '')
        .toString()
        .trim();
    final secondaryPhone = (assignment['secondaryGuardianMobileNumber'] ??
            assignment['secondaryEmergencyMobile'] ??
            device['secondaryGuardianMobileNumber'] ??
            device['secondaryEmergencyMobile'] ??
            '')
        .toString()
        .trim();
    final guardianName = (assignment['guardianName'] ??
            device['guardianName'] ??
            '')
        .toString()
        .trim();
    final studentName = (assignment['childName'] ??
            assignment['studentName'] ??
            device['childName'] ??
            device['studentName'] ??
            'Child')
        .toString()
        .trim();
    final profileId = (assignment['studentProfileId'] ?? assignmentId)
        .toString()
        .trim();

    return ManagedDevice(
      assignmentId: assignmentId,
      deviceDocId: deviceDocId,
      deviceId: (device['deviceId'] ?? assignment['deviceId'] ?? deviceDocId)
          .toString()
          .trim(),
      deviceName: (assignment['deviceName'] ??
              device['deviceName'] ??
              'Safewalk Device')
          .toString()
          .trim(),
      parentUid: (assignment['parentUid'] ?? device['parentUid'] ?? '')
          .toString()
          .trim(),
      studentUid: (assignment['studentUid'] ?? device['studentUid'] ?? '')
          .toString()
          .trim(),
      studentName: studentName.isEmpty ? 'Child' : studentName,
      studentProfileId: profileId.isEmpty ? assignmentId : profileId,
      guardianName: guardianName,
      guardianMobileNumber: guardianPhone,
      secondaryGuardianMobileNumber: secondaryPhone,
      isEmergencyContactActive: assignment['isEmergencyContactActive'] == true ||
          device['isEmergencyContactActive'] == true ||
          guardianPhone.isNotEmpty,
      isAssignmentActive: assignment['isActive'] == true ||
          (assignment['registrationStatus'] ?? '')
                  .toString()
                  .toLowerCase() ==
              'active' ||
          (assignment['registrationStatus'] ?? '')
                  .toString()
                  .toLowerCase() ==
              'approved',
      registrationStatus: (assignment['registrationStatus'] ??
              device['registrationStatus'] ??
              device['status'] ??
              'active')
          .toString(),
      lastSeen: _asDate(device['lastSeen'] ?? device['updatedAt']),
      lastGpsUpdate: _asDate(
        device['lastLocationUpdate'] ??
            device['lastSeen'] ??
            device['updatedAt'],
      ),
      latitude: latitude,
      longitude: longitude,
      locationSource:
          (device['locationSource'] ?? device['gpsSource'] ?? '').toString(),
      batteryPercent: _asDouble(device['batteryPercent'] ?? device['battery']),
      deviceStatus: (device['status'] ?? '').toString(),
      isActive: device['isActive'] != false &&
          (device['status'] ?? 'active').toString().toLowerCase() != 'deleted' &&
          (device['status'] ?? '').toString().toLowerCase() != 'inactive',
      hasGpsFix: hasGps,
    );
  }

  static double? _asDouble(dynamic value) {
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value.trim());
    return null;
  }

  static DateTime? _asDate(dynamic value) {
    if (value is Timestamp) return value.toDate().toLocal();
    if (value is DateTime) return value.toLocal();
    if (value is String) return DateTime.tryParse(value.trim())?.toLocal();
    if (value is int) {
      if (value > 1000000000000) {
        return DateTime.fromMillisecondsSinceEpoch(value).toLocal();
      }
      return DateTime.fromMillisecondsSinceEpoch(value * 1000).toLocal();
    }
    return null;
  }
}

/// Parsed QR / manual device identity payload.
class DevicePairingPayload {
  const DevicePairingPayload({required this.deviceId, this.raw = ''});

  final String deviceId;
  final String raw;

  /// Accepts:
  /// - `SAFEWALK:DEVICE:<id>`
  /// - `SAFEWALK|DEVICE|<id>`
  /// - JSON `{"deviceId":"..."}` / `{"type":"safewalk_device","deviceId":"..."}`
  /// - plain device id
  static DevicePairingPayload? parse(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;

    final tagged = RegExp(
      r'SAFEWALK\s*[:|]\s*DEVICE\s*[:|]\s*([A-Za-z0-9_\-]+)',
      caseSensitive: false,
    ).firstMatch(text);
    if (tagged != null) {
      return DevicePairingPayload(deviceId: tagged.group(1)!.trim(), raw: text);
    }

    if (text.startsWith('{')) {
      try {
        // Lightweight JSON extract without dart:convert dependency here —
        // callers may pass already-decoded maps; keep regex fallback.
        final idMatch = RegExp(
          r'"deviceId"\s*:\s*"([A-Za-z0-9_\-]+)"',
        ).firstMatch(text);
        if (idMatch != null) {
          return DevicePairingPayload(
            deviceId: idMatch.group(1)!.trim(),
            raw: text,
          );
        }
      } catch (_) {}
    }

    if (RegExp(r'^[A-Za-z0-9_\-]{4,64}$').hasMatch(text)) {
      return DevicePairingPayload(deviceId: text, raw: text);
    }
    return null;
  }
}
