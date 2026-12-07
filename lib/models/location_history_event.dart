import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';

import '../utils/manila_time.dart';

enum LocationEventType { stay, movement }

enum StayStatus { ongoing, completed, interrupted }

/// Derived stay or movement event (does not replace raw GPS history points).
class LocationHistoryEvent {
  const LocationHistoryEvent({
    required this.id,
    required this.eventType,
    required this.deviceId,
    required this.latitude,
    required this.longitude,
    this.studentId = '',
    this.parentId = '',
    this.endLatitude,
    this.endLongitude,
    this.arrivalTime,
    this.departureTime,
    this.movementStartTime,
    this.movementEndTime,
    this.durationSeconds,
    this.estimatedDistanceMeters,
    this.gpsAccuracy,
    this.status,
    this.addressLabel = '',
  });

  final String id;
  final LocationEventType eventType;
  final String deviceId;
  final String studentId;
  final String parentId;

  /// Stay center, or movement start.
  final double latitude;
  final double longitude;

  /// Movement destination (null for stays).
  final double? endLatitude;
  final double? endLongitude;

  final DateTime? arrivalTime;
  final DateTime? departureTime;
  final DateTime? movementStartTime;
  final DateTime? movementEndTime;
  final int? durationSeconds;
  final double? estimatedDistanceMeters;
  final double? gpsAccuracy;
  final StayStatus? status;
  final String addressLabel;

  bool get isStay => eventType == LocationEventType.stay;
  bool get isMovement => eventType == LocationEventType.movement;

  LatLng get latLng => LatLng(latitude, longitude);

  LatLng? get endLatLng {
    final lat = endLatitude;
    final lng = endLongitude;
    if (lat == null || lng == null) return null;
    return LatLng(lat, lng);
  }

  Duration? get duration =>
      durationSeconds == null ? null : Duration(seconds: durationSeconds!);

  String get statusLabel {
    switch (status) {
      case StayStatus.ongoing:
        return 'Ongoing';
      case StayStatus.completed:
        return 'Stay Completed';
      case StayStatus.interrupted:
        return 'Interrupted';
      case null:
        return isMovement ? 'Movement' : '—';
    }
  }

  String get displayTitle {
    if (addressLabel.trim().isNotEmpty) return addressLabel.trim();
    if (isStay) {
      return 'Stay · ${latitude.toStringAsFixed(5)}, ${longitude.toStringAsFixed(5)}';
    }
    return 'Movement';
  }

  factory LocationHistoryEvent.fromMap(String id, Map<String, dynamic> data) {
    double? asDouble(dynamic value) {
      if (value is num) return value.toDouble();
      if (value is String) return double.tryParse(value.trim());
      return null;
    }

    int? asInt(dynamic value) {
      if (value is int) return value;
      if (value is num) return value.round();
      if (value is String) return int.tryParse(value.trim());
      return null;
    }

    StayStatus? parseStatus(dynamic raw) {
      final s = (raw ?? '').toString().trim().toUpperCase();
      switch (s) {
        case 'ONGOING':
          return StayStatus.ongoing;
        case 'COMPLETED':
          return StayStatus.completed;
        case 'INTERRUPTED':
          return StayStatus.interrupted;
        default:
          return null;
      }
    }

    final typeRaw = (data['eventType'] ?? '').toString().trim().toUpperCase();
    final type = typeRaw == 'MOVEMENT'
        ? LocationEventType.movement
        : LocationEventType.stay;

    return LocationHistoryEvent(
      id: id,
      eventType: type,
      deviceId: (data['deviceId'] ?? '').toString(),
      studentId: (data['studentId'] ?? data['studentUid'] ?? '').toString(),
      parentId: (data['parentId'] ?? data['parentUid'] ?? '').toString(),
      latitude: asDouble(data['latitude'] ?? data['startLatitude']) ?? 0,
      longitude: asDouble(data['longitude'] ?? data['startLongitude']) ?? 0,
      endLatitude: asDouble(data['endLatitude']),
      endLongitude: asDouble(data['endLongitude']),
      arrivalTime: ManilaTime.tryParse(data['arrivalTime'])?.toUtc(),
      departureTime: ManilaTime.tryParse(data['departureTime'])?.toUtc(),
      movementStartTime: ManilaTime.tryParse(data['movementStartTime'])?.toUtc(),
      movementEndTime: ManilaTime.tryParse(data['movementEndTime'])?.toUtc(),
      durationSeconds: asInt(data['durationSeconds']),
      estimatedDistanceMeters: asDouble(data['estimatedDistanceMeters']),
      gpsAccuracy: asDouble(data['gpsAccuracy'] ?? data['accuracy']),
      status: parseStatus(data['status']),
      addressLabel: (data['addressLabel'] ?? data['locationName'] ?? '').toString(),
    );
  }

  factory LocationHistoryEvent.fromDoc(
    DocumentSnapshot<Map<String, dynamic>> doc,
  ) {
    return LocationHistoryEvent.fromMap(doc.id, doc.data() ?? const {});
  }

  Map<String, dynamic> toMap() {
    return {
      'eventType': isStay ? 'STAY' : 'MOVEMENT',
      'deviceId': deviceId,
      'studentId': studentId,
      'parentId': parentId,
      'latitude': latitude,
      'longitude': longitude,
      if (endLatitude != null) 'endLatitude': endLatitude,
      if (endLongitude != null) 'endLongitude': endLongitude,
      if (isStay) 'startLatitude': latitude,
      if (isStay) 'startLongitude': longitude,
      if (arrivalTime != null) 'arrivalTime': Timestamp.fromDate(arrivalTime!),
      if (departureTime != null)
        'departureTime': Timestamp.fromDate(departureTime!),
      if (movementStartTime != null)
        'movementStartTime': Timestamp.fromDate(movementStartTime!),
      if (movementEndTime != null)
        'movementEndTime': Timestamp.fromDate(movementEndTime!),
      if (durationSeconds != null) 'durationSeconds': durationSeconds,
      if (estimatedDistanceMeters != null)
        'estimatedDistanceMeters': estimatedDistanceMeters,
      if (gpsAccuracy != null) 'gpsAccuracy': gpsAccuracy,
      if (status != null)
        'status': switch (status!) {
          StayStatus.ongoing => 'ONGOING',
          StayStatus.completed => 'COMPLETED',
          StayStatus.interrupted => 'INTERRUPTED',
        },
      if (addressLabel.isNotEmpty) 'addressLabel': addressLabel,
    };
  }
}
