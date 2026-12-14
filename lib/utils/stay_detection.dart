import '../config/app_config.dart';
import '../models/location_history_event.dart';
import '../models/location_history_point.dart';
import 'proximity_calculator.dart';

/// Configurable stay / movement detection (single source of thresholds).
class StayDetectionConfig {
  const StayDetectionConfig({
    this.minStay = const Duration(seconds: 300),
    this.stayRadiusMeters = 30,
    this.exitRadiusMeters = 45,
    this.maxGpsGap = const Duration(seconds: 600),
  });

  final Duration minStay;
  final double stayRadiusMeters;
  final double exitRadiusMeters;
  final Duration maxGpsGap;

  /// Defaults from [AppConfig] dart-defines (one place for tuning).
  factory StayDetectionConfig.fromAppConfig() {
    return StayDetectionConfig(
      minStay: Duration(seconds: AppConfig.locationStayMinSeconds),
      stayRadiusMeters: AppConfig.locationStayRadiusMeters.toDouble(),
      exitRadiusMeters: AppConfig.locationStayExitRadiusMeters.toDouble(),
      maxGpsGap: Duration(seconds: AppConfig.locationStayMaxGpsGapSeconds),
    );
  }

  static StayDetectionConfig get defaults => StayDetectionConfig.fromAppConfig();
}

/// Result of classifying GPS history into stays + movements.
class StayDetectionResult {
  const StayDetectionResult({
    required this.stays,
    required this.movements,
  });

  final List<LocationHistoryEvent> stays;
  final List<LocationHistoryEvent> movements;

  List<LocationHistoryEvent> get chronological {
    final all = <LocationHistoryEvent>[...stays, ...movements];
    all.sort((a, b) {
      final at = a.arrivalTime ?? a.movementStartTime ?? DateTime.fromMillisecondsSinceEpoch(0);
      final bt = b.arrivalTime ?? b.movementStartTime ?? DateTime.fromMillisecondsSinceEpoch(0);
      return at.compareTo(bt);
    });
    return all;
  }
}

/// Pure GPS-based stay / movement classifier.
///
/// Runs offline from timestamped points (backend or client). Does not invent
/// coordinates. One continuous presence → one stay (updated duration), not
/// one stay per GPS sample.
class StayDetector {
  StayDetector._();

  static StayDetectionResult detect(
    List<LocationHistoryPoint> raw, {
    StayDetectionConfig? config,
    String deviceId = '',
    String studentId = '',
    String parentId = '',
  }) {
    final cfg = config ?? StayDetectionConfig.fromAppConfig();
    final points = List<LocationHistoryPoint>.from(raw)
      ..sort((a, b) => a.effectiveAt.compareTo(b.effectiveAt));

    if (points.isEmpty) {
      return const StayDetectionResult(stays: [], movements: []);
    }

    final stays = <LocationHistoryEvent>[];
    final movements = <LocationHistoryEvent>[];

    var i = 0;
    var eventSeq = 0;
    LocationHistoryPoint? movementOrigin;

    String nextId(String prefix) {
      eventSeq++;
      return '${prefix}_$eventSeq';
    }

    while (i < points.length) {
      final start = points[i];
      var centerLat = start.latitude;
      var centerLng = start.longitude;
      var weight = 1;
      // Cluster membership for snapping the map pin to a real GPS sample.
      final cluster = <LocationHistoryPoint>[start];
      final arrival = start.effectiveAt;
      var lastInside = start;
      var confirmed = false;
      LocationHistoryEvent? openStay;
      var j = i + 1;

      while (j < points.length) {
        final p = points[j];
        final gap = p.effectiveAt.difference(lastInside.effectiveAt);

        if (gap > cfg.maxGpsGap) {
          if (confirmed && openStay != null) {
            stays.add(
              _finalizeStay(
                openStay,
                departure: lastInside.effectiveAt,
                status: StayStatus.interrupted,
              ),
            );
            openStay = null;
          }
          // Gap is not confirmed presence — start fresh at p.
          movementOrigin = null;
          break;
        }

        final dist = ProximityCalculator.haversineMeters(
          lat1: centerLat,
          lon1: centerLng,
          lat2: p.latitude,
          lon2: p.longitude,
        );
        final radius =
            confirmed ? cfg.exitRadiusMeters : cfg.stayRadiusMeters;

        if (dist <= radius) {
          // Still in area — fold into cluster center (noise smoothing only).
          weight++;
          centerLat = ((centerLat * (weight - 1)) + p.latitude) / weight;
          centerLng = ((centerLng * (weight - 1)) + p.longitude) / weight;
          lastInside = p;
          cluster.add(p);

          final dwell = lastInside.effectiveAt.difference(arrival);
          // Map pin must be an actual recorded point, not the smoothed center.
          final pin = _nearestRecordedPoint(cluster, centerLat, centerLng);
          if (!confirmed && dwell >= cfg.minStay) {
            confirmed = true;
            if (movementOrigin != null) {
              final moved = ProximityCalculator.haversineMeters(
                lat1: movementOrigin.latitude,
                lon1: movementOrigin.longitude,
                lat2: pin.latitude,
                lon2: pin.longitude,
              );
              if (moved >= 5) {
                movements.add(
                  LocationHistoryEvent(
                    id: nextId('mov'),
                    eventType: LocationEventType.movement,
                    deviceId: deviceId.isNotEmpty ? deviceId : start.deviceId,
                    studentId: studentId,
                    parentId: parentId,
                    latitude: movementOrigin.latitude,
                    longitude: movementOrigin.longitude,
                    endLatitude: pin.latitude,
                    endLongitude: pin.longitude,
                    movementStartTime: movementOrigin.effectiveAt,
                    movementEndTime: arrival,
                    estimatedDistanceMeters: moved,
                    durationSeconds: arrival
                        .difference(movementOrigin.effectiveAt)
                        .inSeconds
                        .clamp(0, 86400 * 7),
                  ),
                );
              }
              movementOrigin = null;
            }
            openStay = LocationHistoryEvent(
              id: nextId('stay'),
              eventType: LocationEventType.stay,
              deviceId: deviceId.isNotEmpty ? deviceId : start.deviceId,
              studentId: studentId,
              parentId: parentId,
              latitude: pin.latitude,
              longitude: pin.longitude,
              arrivalTime: arrival,
              departureTime: lastInside.effectiveAt,
              durationSeconds: dwell.inSeconds,
              gpsAccuracy: lastInside.accuracy ?? start.accuracy,
              status: StayStatus.ongoing,
            );
          } else if (confirmed && openStay != null) {
            openStay = LocationHistoryEvent(
              id: openStay.id,
              eventType: LocationEventType.stay,
              deviceId: openStay.deviceId,
              studentId: openStay.studentId,
              parentId: openStay.parentId,
              latitude: pin.latitude,
              longitude: pin.longitude,
              arrivalTime: arrival,
              departureTime: lastInside.effectiveAt,
              durationSeconds: dwell.inSeconds,
              gpsAccuracy: lastInside.accuracy ?? openStay.gpsAccuracy,
              status: StayStatus.ongoing,
            );
          }
          j++;
          continue;
        }

        // Left the geographical area.
        if (confirmed && openStay != null) {
          final pin = _nearestRecordedPoint(cluster, centerLat, centerLng);
          stays.add(
            _finalizeStay(
              openStay.copyWithCenter(pin.latitude, pin.longitude),
              departure: lastInside.effectiveAt,
              status: StayStatus.completed,
            ),
          );
          openStay = null;
          movementOrigin = lastInside;
        } else {
          // Candidate never reached min stay — treat as travel origin.
          movementOrigin ??= start;
        }
        break;
      }

      if (j >= points.length) {
        if (confirmed && openStay != null) {
          final pin = _nearestRecordedPoint(cluster, centerLat, centerLng);
          stays.add(
            _finalizeStay(
              openStay.copyWithCenter(pin.latitude, pin.longitude),
              departure: lastInside.effectiveAt,
              status: StayStatus.completed,
            ),
          );
        } else if (!confirmed && movementOrigin == null && j > i + 1) {
          // Short presence at end — not a stay.
        }
        break;
      }

      // Continue from the exit / gap point.
      i = j;
    }

    // Trailing movement to last point if we left a stay and kept moving.
    if (movementOrigin != null && points.isNotEmpty) {
      final last = points.last;
      final moved = ProximityCalculator.haversineMeters(
        lat1: movementOrigin.latitude,
        lon1: movementOrigin.longitude,
        lat2: last.latitude,
        lon2: last.longitude,
      );
      if (moved >= 5 &&
          last.effectiveAt.isAfter(movementOrigin.effectiveAt)) {
        movements.add(
          LocationHistoryEvent(
            id: nextId('mov'),
            eventType: LocationEventType.movement,
            deviceId: deviceId.isNotEmpty ? deviceId : last.deviceId,
            studentId: studentId,
            parentId: parentId,
            latitude: movementOrigin.latitude,
            longitude: movementOrigin.longitude,
            endLatitude: last.latitude,
            endLongitude: last.longitude,
            movementStartTime: movementOrigin.effectiveAt,
            movementEndTime: last.effectiveAt,
            estimatedDistanceMeters: moved,
            durationSeconds: last
                .effectiveAt
                .difference(movementOrigin.effectiveAt)
                .inSeconds
                .clamp(0, 86400 * 7),
          ),
        );
      }
    }

    return StayDetectionResult(stays: stays, movements: movements);
  }

  /// Prefer a real GPS sample for map pins (never invent a coordinate).
  static LocationHistoryPoint _nearestRecordedPoint(
    List<LocationHistoryPoint> cluster,
    double centerLat,
    double centerLng,
  ) {
    var best = cluster.first;
    var bestDist = double.infinity;
    for (final p in cluster) {
      final d = ProximityCalculator.haversineMeters(
        lat1: centerLat,
        lon1: centerLng,
        lat2: p.latitude,
        lon2: p.longitude,
      );
      if (d < bestDist) {
        bestDist = d;
        best = p;
      }
    }
    return best;
  }

  static LocationHistoryEvent _finalizeStay(
    LocationHistoryEvent open, {
    required DateTime departure,
    required StayStatus status,
  }) {
    final arrival = open.arrivalTime ?? departure;
    final seconds = departure.difference(arrival).inSeconds.clamp(0, 86400 * 7);
    return LocationHistoryEvent(
      id: open.id,
      eventType: LocationEventType.stay,
      deviceId: open.deviceId,
      studentId: open.studentId,
      parentId: open.parentId,
      latitude: open.latitude,
      longitude: open.longitude,
      arrivalTime: arrival,
      departureTime: departure,
      durationSeconds: seconds,
      gpsAccuracy: open.gpsAccuracy,
      status: status,
      addressLabel: open.addressLabel,
    );
  }
}

extension on LocationHistoryEvent {
  LocationHistoryEvent copyWithCenter(double lat, double lng) {
    return LocationHistoryEvent(
      id: id,
      eventType: eventType,
      deviceId: deviceId,
      studentId: studentId,
      parentId: parentId,
      latitude: lat,
      longitude: lng,
      endLatitude: endLatitude,
      endLongitude: endLongitude,
      arrivalTime: arrivalTime,
      departureTime: departureTime,
      movementStartTime: movementStartTime,
      movementEndTime: movementEndTime,
      durationSeconds: durationSeconds,
      estimatedDistanceMeters: estimatedDistanceMeters,
      gpsAccuracy: gpsAccuracy,
      status: status,
      addressLabel: addressLabel,
    );
  }
}
