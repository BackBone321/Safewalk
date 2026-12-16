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
    this.configurationVersion = 0,
    this.appliedConfigurationVersion = 0,
    this.synchronizationStatus = '',
    this.emergencyContactUpdatedAt,
    this.configSyncedAt,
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
  final int configurationVersion;
  /// Version the ESP32 last ACK'd as applied (from devices/{id}).
  final int appliedConfigurationVersion;
  final String synchronizationStatus;
  final DateTime? emergencyContactUpdatedAt;
  final DateTime? configSyncedAt;
  final DateTime? lastSeen;
  final DateTime? lastGpsUpdate;
  final double? latitude;
  final double? longitude;
  final String locationSource;
  final double? batteryPercent;
  final String deviceStatus;
  final bool isActive;
  final bool hasGpsFix;

  /// True when the device has ACK'd the exact current configuration version.
  bool get isSosConfigSynced {
    if (configurationVersion <= 0) return false;
    if (appliedConfigurationVersion > 0 &&
        appliedConfigurationVersion >= configurationVersion) {
      return true;
    }
    return synchronizationStatus.trim().toUpperCase() == 'SYNCED' &&
        (appliedConfigurationVersion <= 0 ||
            appliedConfigurationVersion >= configurationVersion);
  }

  /// Parent-facing SOS contact sync label (device must ACK before SYNCED).
  String get sosSyncLabel {
    final raw = synchronizationStatus.trim().toUpperCase();
    if (guardianMobileNumber.trim().isEmpty) return 'No primary number';
    // Parent save bumps version → stay PENDING until appliedVersion catches up.
    if (configurationVersion > 0 &&
        appliedConfigurationVersion > 0 &&
        appliedConfigurationVersion < configurationVersion) {
      return isOnline ? 'Synchronization pending' : 'Device offline';
    }
    if (raw == 'PENDING') {
      return isOnline ? 'Synchronization pending' : 'Device offline';
    }
    if (raw == 'FAILED') return 'Synchronization failed';
    if (raw == 'OFFLINE') return 'Device offline';
    if (raw == 'SYNCED' && isSosConfigSynced) return 'Synchronized';
    if (!isOnline) return 'Device offline';
    if (raw == 'SYNCED') return 'Synchronized';
    return 'Awaiting device sync';
  }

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

    final rawLat = lat ?? geo?.latitude;
    final rawLng = lng ?? geo?.longitude;
    // Drop NMEA mis-parses (0.14,1.39) and Manila demo seed — not real device pins.
    final coordsPlausible = rawLat != null &&
        rawLng != null &&
        !(rawLat.abs() < 0.0001 && rawLng.abs() < 0.0001) &&
        !((rawLat - 14.5995).abs() < 0.005 &&
            (rawLng - 120.9842).abs() < 0.005) &&
        rawLat >= 4.0 &&
        rawLat <= 21.5 &&
        rawLng >= 116.0 &&
        rawLng <= 127.5;
    final latitude = coordsPlausible ? rawLat : null;
    final longitude = coordsPlausible ? rawLng : null;
    final hasGps = latitude != null && longitude != null;

    // devices/{id} is authoritative for SOS SMS (ESP32 reads this doc).
    // Assignment is fallback only when the device doc has not been stamped yet.
    String pickPhone(List<dynamic> candidates) {
      for (final c in candidates) {
        final s = (c ?? '').toString().trim();
        if (s.isNotEmpty) return s;
      }
      return '';
    }

    final guardianPhone = pickPhone([
      device['primaryEmergencyMobile'],
      device['parentPhoneNumber'],
      device['guardianMobileNumber'],
      assignment['primaryEmergencyMobile'],
      assignment['parentPhoneNumber'],
      assignment['guardianMobileNumber'],
    ]);
    final secondaryPhone = pickPhone([
      device['secondaryEmergencyMobile'],
      device['secondaryGuardianMobileNumber'],
      assignment['secondaryEmergencyMobile'],
      assignment['secondaryGuardianMobileNumber'],
    ]);
    final guardianName = pickPhone([
      device['guardianName'],
      assignment['guardianName'],
    ]);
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
      isEmergencyContactActive: device['isEmergencyContactActive'] == true ||
          assignment['isEmergencyContactActive'] == true ||
          guardianPhone.isNotEmpty,
      // Prefer the higher version so assignment lag cannot hide a device bump
      // (and vice versa) while screens converge on devices/{id}.
      configurationVersion: () {
        final deviceVer = _asInt(device['configurationVersion']) ?? 0;
        final assignVer = _asInt(assignment['configurationVersion']) ?? 0;
        if (deviceVer >= assignVer) return deviceVer;
        return assignVer;
      }(),
      appliedConfigurationVersion: _asInt(
            device['appliedConfigurationVersion'] ??
                device['configSyncedVersion'] ??
                assignment['appliedConfigurationVersion'],
          ) ??
          0,
      synchronizationStatus: () {
        final deviceVer = _asInt(device['configurationVersion']) ?? 0;
        final assignVer = _asInt(assignment['configurationVersion']) ?? 0;
        // When device is the newer/authoritative SOS doc, prefer its sync flag.
        if (deviceVer >= assignVer) {
          return (device['synchronizationStatus'] ??
                  assignment['synchronizationStatus'] ??
                  '')
              .toString()
              .trim();
        }
        return (assignment['synchronizationStatus'] ??
                device['synchronizationStatus'] ??
                '')
            .toString()
            .trim();
      }(),
      emergencyContactUpdatedAt: _asDate(
        device['emergencyContactUpdatedAt'] ??
            assignment['emergencyContactUpdatedAt'] ??
            device['updatedAt'],
      ),
      configSyncedAt: _asDate(
        device['configSyncedAt'] ??
            device['appliedAt'] ??
            assignment['configSyncedAt'],
      ),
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
        device['lastGpsUpdate'] ??
            device['lastLocationUpdate'] ??
            device['gpsTimestamp'],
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

  static int? _asInt(dynamic value) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim());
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

  /// Turns a bare number into the canonical firmware id.
  /// `1` / `01` / `001` → `safewalk_device_001`
  static String normalizeDeviceId(String input) {
    final text = input.trim();
    if (text.isEmpty) return text;
    if (RegExp(r'^\d{1,6}$').hasMatch(text)) {
      final n = int.parse(text);
      if (n < 0) return text;
      return 'safewalk_device_${n.toString().padLeft(3, '0')}';
    }
    return text;
  }

  /// Accepts:
  /// - `SAFEWALK:DEVICE:<id>`
  /// - `SAFEWALK|DEVICE|<id>`
  /// - JSON `{"deviceId":"..."}` / `{"type":"safewalk_device","deviceId":"..."}`
  /// - plain device id (`safewalk_device_001`)
  /// - number only (`1`, `001`) → `safewalk_device_001`
  static DevicePairingPayload? parse(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return null;

    final tagged = RegExp(
      r'SAFEWALK\s*[:|]\s*DEVICE\s*[:|]\s*([A-Za-z0-9_\-]+)',
      caseSensitive: false,
    ).firstMatch(text);
    if (tagged != null) {
      return DevicePairingPayload(
        deviceId: normalizeDeviceId(tagged.group(1)!.trim()),
        raw: text,
      );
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
            deviceId: normalizeDeviceId(idMatch.group(1)!.trim()),
            raw: text,
          );
        }
      } catch (_) {}
    }

    // Number-only shortcut for Add Device (e.g. "2" → safewalk_device_002).
    if (RegExp(r'^\d{1,6}$').hasMatch(text)) {
      return DevicePairingPayload(
        deviceId: normalizeDeviceId(text),
        raw: text,
      );
    }

    if (RegExp(r'^[A-Za-z0-9_\-]{4,64}$').hasMatch(text)) {
      return DevicePairingPayload(
        deviceId: normalizeDeviceId(text),
        raw: text,
      );
    }
    return null;
  }
}
