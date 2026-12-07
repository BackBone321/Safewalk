import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import '../config/app_config.dart';
import '../models/location_history_event.dart';
import '../models/location_history_point.dart';
import '../models/managed_device.dart';
import '../utils/proximity_calculator.dart';
import '../utils/stay_detection.dart';
import 'parent_device_service.dart';

/// Parent-facing historical GPS query + route reconstruction.
///
/// Live tracking remains on the Child tab; this service is one-shot reads only
/// (no realtime listeners) so large histories stay responsive.
class LocationHistoryService {
  LocationHistoryService({
    FirebaseFirestore? firestore,
    ParentDeviceService? parentDeviceService,
  })  : _firestore = firestore ?? FirebaseFirestore.instance,
        _parentDevices = parentDeviceService ?? ParentDeviceService();

  final FirebaseFirestore _firestore;
  final ParentDeviceService _parentDevices;

  /// Break polyline / distance across gaps longer than this.
  static const Duration gapThreshold = Duration(minutes: 10);

  /// Treat jumps larger than this as GPS outliers (do not connect).
  static const double maxJumpMeters = 2500;

  /// Collapse near-duplicate samples.
  static const double duplicateMeters = 5;
  static const Duration duplicateWindow = Duration(seconds: 8);

  /// Minimum sequential segments / points before showing a distance estimate.
  static const int minPointsForDistance = 2;

  CollectionReference<Map<String, dynamic>> _deviceHistory(String deviceDocId) =>
      _firestore.collection('devices').doc(deviceDocId).collection('location_history');

  /// Devices the authenticated parent may review.
  Future<List<ManagedDevice>> listAssignedDevices(String parentUid) async {
    final devices = await _parentDevices.repairAndListParentDevices(parentUid);
    return devices
        .where((d) {
          final status = d.registrationStatus.toLowerCase();
          return ParentDeviceService.activeStatuses.contains(status) ||
              status == 'removal_pending';
        })
        .toList();
  }

  /// Manila calendar day bounds → UTC query window.
  static ({DateTime startUtc, DateTime endUtc}) dayBoundsUtc(DateTime localDay) {
    final startManila = DateTime(localDay.year, localDay.month, localDay.day);
    // Manila = UTC+8 → UTC = local wall − 8h for naive Manila calendar days.
    final startUtc = startManila.subtract(const Duration(hours: 8)).toUtc();
    final endUtc = startUtc.add(const Duration(days: 1));
    return (startUtc: startUtc, endUtc: endUtc);
  }

  /// Load history for one device on one calendar day (Manila).
  Future<LocationHistoryRoute> loadDayHistory({
    required String parentUid,
    required ManagedDevice device,
    required DateTime day,
    int limit = 1500,
  }) async {
    final uid = parentUid.trim().isNotEmpty
        ? parentUid.trim()
        : (FirebaseAuth.instance.currentUser?.uid ?? '');
    if (uid.isEmpty) {
      throw StateError('Sign in required to view location history.');
    }
    if (device.parentUid.isNotEmpty && device.parentUid != uid) {
      throw StateError('This device is not assigned to your account.');
    }

    final bounds = dayBoundsUtc(day);
    final snap = await _deviceHistory(device.deviceDocId)
        .where(
          'recordedAt',
          isGreaterThanOrEqualTo: Timestamp.fromDate(bounds.startUtc),
        )
        .where('recordedAt', isLessThan: Timestamp.fromDate(bounds.endUtc))
        .orderBy('recordedAt')
        .limit(limit)
        .get();

    var points = snap.docs
        .map(LocationHistoryPoint.fromDoc)
        .where((p) => p.isValidCoordinate)
        .where((p) => !_isLowQualitySource(p.locationSource))
        .toList();

    // Fallback: older student-scoped history when device subcollection is empty.
    if (points.isEmpty && device.studentUid.trim().isNotEmpty) {
      final studentSnap = await _firestore
          .collection('users')
          .doc(device.studentUid.trim())
          .collection('location_history')
          .where(
            'recordedAt',
            isGreaterThanOrEqualTo: Timestamp.fromDate(bounds.startUtc),
          )
          .where('recordedAt', isLessThan: Timestamp.fromDate(bounds.endUtc))
          .orderBy('recordedAt')
          .limit(limit)
          .get();
      points = studentSnap.docs
          .map(LocationHistoryPoint.fromDoc)
          .where((p) => p.isValidCoordinate)
          .where((p) {
            final pointDevice =
                (p.deviceId.isNotEmpty ? p.deviceId : p.deviceDocId).trim();
            if (pointDevice.isEmpty) return true;
            return pointDevice == device.deviceId ||
                pointDevice == device.deviceDocId;
          })
          .where((p) => !_isLowQualitySource(p.locationSource))
          .toList();
    }

    return reconstructRoute(points);
  }

  /// Distinct Manila dates that have at least one history sample (recent window).
  Future<Set<DateTime>> listDatesWithHistory({
    required ManagedDevice device,
    int lookbackDays = 45,
    int limit = 800,
  }) async {
    final since = DateTime.now()
        .toUtc()
        .subtract(Duration(days: lookbackDays));
    final snap = await _deviceHistory(device.deviceDocId)
        .where('recordedAt', isGreaterThanOrEqualTo: Timestamp.fromDate(since))
        .orderBy('recordedAt', descending: true)
        .limit(limit)
        .get();

    final dates = <DateTime>{};
    for (final doc in snap.docs) {
      final point = LocationHistoryPoint.fromDoc(doc);
      if (!point.isValidCoordinate) continue;
      final manila = point.recordedAt.toUtc().add(const Duration(hours: 8));
      dates.add(DateTime(manila.year, manila.month, manila.day));
    }
    return dates;
  }

  /// Pure reconstruction used by UI and unit tests.
  ///
  /// Also classifies [StayDetectionConfig]-based STAY / MOVEMENT events from
  /// the same GPS samples (does not invent coordinates).
  static LocationHistoryRoute reconstructRoute(
    List<LocationHistoryPoint> raw, {
    StayDetectionConfig? stayConfig,
  }) {
    final sorted = List<LocationHistoryPoint>.from(raw)
      ..sort((a, b) => a.recordedAt.compareTo(b.recordedAt));

    final deduped = <LocationHistoryPoint>[];
    for (final point in sorted) {
      if (!point.isValidCoordinate) continue;
      if (deduped.isNotEmpty) {
        final prev = deduped.last;
        final dt = point.recordedAt.difference(prev.recordedAt).abs();
        final dist = ProximityCalculator.haversineMeters(
          lat1: prev.latitude,
          lon1: prev.longitude,
          lat2: point.latitude,
          lon2: point.longitude,
        );
        if (dt <= duplicateWindow && dist < duplicateMeters) {
          continue;
        }
      }
      deduped.add(point);
    }

    if (deduped.isEmpty) {
      return LocationHistoryRoute(
        points: const [],
        segments: const [],
        summary: const LocationHistorySummary(
          pointCount: 0,
          validPointCount: 0,
          segmentCount: 0,
          hasGaps: false,
          distanceSufficient: false,
          emptyReason: 'No valid GPS records for the selected date.',
        ),
      );
    }

    final segments = <List<LocationHistoryPoint>>[];
    var current = <LocationHistoryPoint>[deduped.first];
    var gapCount = 0;

    for (var i = 1; i < deduped.length; i++) {
      final prev = deduped[i - 1];
      final next = deduped[i];
      final dt = next.recordedAt.difference(prev.recordedAt);
      final dist = ProximityCalculator.haversineMeters(
        lat1: prev.latitude,
        lon1: prev.longitude,
        lat2: next.latitude,
        lon2: next.longitude,
      );

      final gapByTime = dt > gapThreshold;
      final gapByJump = dist > maxJumpMeters;
      if (gapByTime || gapByJump) {
        gapCount++;
        if (current.isNotEmpty) segments.add(current);
        current = <LocationHistoryPoint>[next];
        continue;
      }
      current.add(next);
    }
    if (current.isNotEmpty) segments.add(current);

    double? distanceMeters;
    var distanceableLegs = 0;
    for (final segment in segments) {
      for (var i = 1; i < segment.length; i++) {
        final a = segment[i - 1];
        final b = segment[i];
        distanceMeters = (distanceMeters ?? 0) +
            ProximityCalculator.haversineMeters(
              lat1: a.latitude,
              lon1: a.longitude,
              lat2: b.latitude,
              lon2: b.longitude,
            );
        distanceableLegs++;
      }
    }

    final first = deduped.first;
    final last = deduped.last;
    final duration = last.recordedAt.difference(first.recordedAt);
    final distanceSufficient =
        distanceableLegs >= 1 && deduped.length >= minPointsForDistance;

    final detected = StayDetector.detect(
      deduped,
      config: stayConfig ?? StayDetectionConfig.defaults,
      deviceId: first.deviceId,
      studentId: first.studentUid,
      parentId: first.parentUid,
    );

    LocationHistoryEvent? longestStay;
    var totalStaySeconds = 0;
    for (final stay in detected.stays) {
      final sec = stay.durationSeconds ?? 0;
      totalStaySeconds += sec;
      if (longestStay == null ||
          sec > (longestStay.durationSeconds ?? 0)) {
        longestStay = stay;
      }
    }
    var totalMoveSeconds = 0;
    for (final mov in detected.movements) {
      totalMoveSeconds += mov.durationSeconds ?? 0;
    }

    return LocationHistoryRoute(
      points: deduped,
      segments: segments,
      stays: detected.stays,
      movements: detected.movements,
      summary: LocationHistorySummary(
        pointCount: raw.length,
        validPointCount: deduped.length,
        segmentCount: segments.length,
        hasGaps: gapCount > 0,
        distanceSufficient: distanceSufficient,
        first: first,
        last: last,
        estimatedDistanceMeters: distanceSufficient ? distanceMeters : null,
        recordingDuration: duration.isNegative ? Duration.zero : duration,
        stayCount: detected.stays.length,
        longestStay: longestStay,
        totalStayDuration:
            totalStaySeconds > 0 ? Duration(seconds: totalStaySeconds) : null,
        totalMovementDuration:
            totalMoveSeconds > 0 ? Duration(seconds: totalMoveSeconds) : null,
      ),
    );
  }

  static bool _isLowQualitySource(String source) {
    final src = source.trim().toLowerCase();
    // Keep history focused on GNSS / phone GPS; LBS tower pins distort routes.
    if (src.contains('lbs') || src.contains('cell')) return true;
    return false;
  }

  /// Throttle constants mirrored for documentation / client-side helpers.
  static int get minIntervalMs => AppConfig.locationHistoryMinIntervalMs;
  static int get minDistanceMeters => AppConfig.locationHistoryMinDistanceMeters;
}
