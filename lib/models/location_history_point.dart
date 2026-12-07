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

  bool get isValidCoordinate =>
      latitude.isFinite &&
      longitude.isFinite &&
      latitude.abs() <= 90 &&
      longitude.abs() <= 180 &&
      !(latitude.abs() < 0.0001 && longitude.abs() < 0.0001);

  LatLng get latLng => LatLng(latitude, longitude);

  String get sourceLabel {
    final src = locationSource.trim().toLowerCase();
    if (src.isEmpty) return 'GPS';
    if (src.contains('lbs') || src.contains('cell')) return 'Approximate (LBS)';
    if (src.startsWith('phone_gps')) return 'Phone GPS';
    if (src.contains('fresh') || src.contains('gnss') || src.contains('gps')) {
      return 'Device GPS';
    }
    return locationSource;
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
    final lng = asDouble(data['longitude'] ?? data['lng']) ?? 0;
    final recorded = ManilaTime.tryParse(
          data['recordedAt'] ?? data['serverTimestamp'] ?? data['gpsTimestamp'],
        ) ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

    return LocationHistoryPoint(
      id: id,
      deviceId: (data['deviceId'] ?? '').toString(),
      deviceDocId: (data['deviceDocId'] ?? '').toString(),
      studentUid: (data['studentUid'] ?? '').toString(),
      studentProfileId: (data['studentProfileId'] ?? '').toString(),
      parentUid: (data['parentUid'] ?? '').toString(),
      latitude: lat,
      longitude: lng,
      accuracy: asDouble(data['accuracy'] ?? data['hdop']),
      speed: asDouble(data['speed']),
      locationSource: (data['locationSource'] ?? data['gpsSource'] ?? '')
          .toString(),
      recordedAt: recorded.toUtc(),
      gpsTimestamp: ManilaTime.tryParse(data['gpsTimestamp'])?.toUtc(),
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
