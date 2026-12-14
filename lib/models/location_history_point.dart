import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';

import '../utils/manila_time.dart';
import 'location_history_event.dart';

/// One append-only GPS sample from a Safewalk device.
class LocationHistoryPoint {
  const LocationHistoryPoint({
    required this.id,
    required this.deviceId,
    required this.latitude,
    required this.longitude,
    required this.recordedAt,
    this.deviceDocId = '',
    this.studentUid = '',
    this.studentProfileId = '',
    this.parentUid = '',
    this.accuracy,
    this.speed,
    this.locationSource = '',
    this.gpsTimestamp,
  });

  final String id;
  final String deviceId;
  final String deviceDocId;
  final String studentUid;
  final String studentProfileId;
  final String parentUid;
  final double latitude;
  final double longitude;
  final double? accuracy;
  final double? speed;
  final String locationSource;
  final DateTime recordedAt;
  final DateTime? gpsTimestamp;

  /// Same rejection rules as live tracking (0,0 + Manila demo seed).
  bool get isValidCoordinate {
    if (!latitude.isFinite || !longitude.isFinite) return false;
    if (latitude.abs() > 90 || longitude.abs() > 180) return false;
    if (latitude.abs() < 0.0001 && longitude.abs() < 0.0001) return false;
    // Demo / placeholder pin used across Safewalk — never treat as real history.
    if ((latitude - 14.5995).abs() < 0.005 &&
        (longitude - 120.9842).abs() < 0.005) {
      return false;
    }
    return true;
  }

  LatLng get latLng => LatLng(latitude, longitude);

  /// Chronology for routes: prefer GPS fix time when it is sane vs server receipt.
  /// Modem CCLK can be years off — fall back to [recordedAt] in that case.
  DateTime get effectiveAt {
    final gps = gpsTimestamp?.toUtc();
    final server = recordedAt.toUtc();
    if (gps == null) return server;
    if (gps.isBefore(DateTime.utc(2026, 1, 1))) return server;
    final skew = gps.difference(server).abs();
    if (skew > const Duration(hours: 6)) return server;
    return gps;
  }

  String get sourceLabel {
    final src = locationSource.trim().toLowerCase();
    if (src.isEmpty) return 'GPS';
    if (src.contains('lbs') || src.contains('cell')) return 'Approximate (LBS)';
    if (src == 'phone_gps_exact') return 'Parent pin (not device)';
    if (src.startsWith('phone_gps')) return 'Phone GPS';
    if (src.contains('fresh') ||
        src.contains('device_gps') ||
        src.contains('gnss') ||
        src == 'gps') {
      return 'Device GPS';
    }
    return locationSource;
  }

  /// Parent-pinned or tower pins must not drive the movement route.
  bool get isAuthoritativeDeviceOrStudentGps {
    final src = locationSource.trim().toLowerCase();
    if (src.contains('lbs') || src.contains('cell')) return false;
    if (src == 'phone_gps_exact') return false;
    return true;
  }

  factory LocationHistoryPoint.fromDoc(
    DocumentSnapshot<Map<String, dynamic>> doc,
  ) {
    final data = doc.data() ?? const <String, dynamic>{};
    return LocationHistoryPoint.fromMap(doc.id, data);
  }

  factory LocationHistoryPoint.fromMap(String id, Map<String, dynamic> data) {
    double? asDouble(dynamic value) {
      if (value is num) return value.toDouble();
      if (value is String) return double.tryParse(value.trim());
      return null;
    }

    final lat = asDouble(data['latitude'] ?? data['lat']) ?? 0;
    final lng = asDouble(data['longitude'] ?? data['lng'] ?? data['lon']) ?? 0;
    // Server receipt is authoritative for day queries; GPS fix kept separately.
    final recorded = ManilaTime.tryParse(
          data['recordedAt'] ?? data['serverTimestamp'],
        ) ??
        ManilaTime.tryParse(data['gpsTimestamp'] ?? data['lastGpsUpdate']) ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);
    final gpsTs = ManilaTime.tryParse(
      data['gpsTimestamp'] ?? data['lastGpsUpdate'] ?? data['lastGpsServerAt'],
    );

    return LocationHistoryPoint(
      id: id,
      deviceId: (data['deviceId'] ?? '').toString(),
      deviceDocId: (data['deviceDocId'] ?? '').toString(),
      studentUid: (data['studentUid'] ?? '').toString(),
      studentProfileId: (data['studentProfileId'] ?? '').toString(),
      parentUid: (data['parentUid'] ?? '').toString(),
      latitude: lat,
      longitude: lng,
      accuracy: asDouble(data['accuracy'] ?? data['hdop'] ?? data['accuracyMeters']),
      speed: asDouble(data['speed']),
      locationSource: (data['locationSource'] ?? data['gpsSource'] ?? '')
          .toString(),
      recordedAt: recorded.toUtc(),
      gpsTimestamp: gpsTs?.toUtc(),
    );
  }
}

/// Daily movement summary built only from recorded points + stay detection.
class LocationHistorySummary {
  const LocationHistorySummary({
    required this.pointCount,
    required this.validPointCount,
    required this.segmentCount,
    required this.hasGaps,
    required this.distanceSufficient,
    this.first,
    this.last,
    this.estimatedDistanceMeters,
    this.recordingDuration,
    this.emptyReason,
    this.stayCount = 0,
    this.longestStay,
    this.totalStayDuration,
    this.totalMovementDuration,
  });

  final int pointCount;
  final int validPointCount;
  final int segmentCount;
  final bool hasGaps;
  final bool distanceSufficient;
  final LocationHistoryPoint? first;
  final LocationHistoryPoint? last;
  final double? estimatedDistanceMeters;
  final Duration? recordingDuration;
  final String? emptyReason;
  final int stayCount;
  final LocationHistoryEvent? longestStay;
  final Duration? totalStayDuration;
  final Duration? totalMovementDuration;

  bool get isEmpty => validPointCount == 0;
}

/// Chronological route with gap-aware polyline segments + stay/movement events.
class LocationHistoryRoute {
  const LocationHistoryRoute({
    required this.points,
    required this.segments,
    required this.summary,
    this.stays = const [],
    this.movements = const [],
  });

  final List<LocationHistoryPoint> points;
  final List<List<LocationHistoryPoint>> segments;
  final LocationHistorySummary summary;
  final List<LocationHistoryEvent> stays;
  final List<LocationHistoryEvent> movements;
}
