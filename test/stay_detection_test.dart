import 'package:flutter_test/flutter_test.dart';
import 'package:safewalk/models/location_history_event.dart';
import 'package:safewalk/models/location_history_point.dart';
import 'package:safewalk/utils/stay_detection.dart';

LocationHistoryPoint _p({
  required String id,
  required double lat,
  required double lng,
  required DateTime at,
}) {
  return LocationHistoryPoint(
    id: id,
    deviceId: 'dev1',
    latitude: lat,
    longitude: lng,
    recordedAt: at.toUtc(),
    locationSource: 'fresh_gps',
  );
}

void main() {
  // ~1e-4 deg ≈ 11 m near equator; keep clusters well inside 30 m radius.
  const baseLat = 8.46150;
  const baseLng = 123.80400;
  const config = StayDetectionConfig(
    minStay: Duration(minutes: 5),
    stayRadiusMeters: 30,
    exitRadiusMeters: 45,
    maxGpsGap: Duration(minutes: 10),
  );

  group('StayDetector acceptance', () {
    test('3 minutes in one area → no stay event', () {
      final t0 = DateTime.utc(2026, 5, 1, 0, 0);
      final result = StayDetector.detect(
        [
          _p(id: 'a', lat: baseLat, lng: baseLng, at: t0),
          _p(
            id: 'b',
            lat: baseLat + 0.00005,
            lng: baseLng,
            at: t0.add(const Duration(minutes: 1)),
          ),
          _p(
            id: 'c',
            lat: baseLat,
            lng: baseLng + 0.00005,
            at: t0.add(const Duration(minutes: 3)),
          ),
        ],
        config: config,
      );
      expect(result.stays, isEmpty);
    });

    test('5 minutes in one area → one stay event', () {
      final t0 = DateTime.utc(2026, 5, 1, 0, 0);
      final result = StayDetector.detect(
        [
          _p(id: 'a', lat: baseLat, lng: baseLng, at: t0),
          _p(
            id: 'b',
            lat: baseLat + 0.00004,
            lng: baseLng,
            at: t0.add(const Duration(minutes: 2)),
          ),
          _p(
            id: 'c',
            lat: baseLat,
            lng: baseLng + 0.00004,
            at: t0.add(const Duration(minutes: 5)),
          ),
        ],
        config: config,
      );
      expect(result.stays.length, 1);
      expect(result.stays.first.durationSeconds, greaterThanOrEqualTo(300));
      expect(result.stays.first.status, StayStatus.completed);
    });

    test('30 minutes continuous → one stay, not duplicates', () {
      final t0 = DateTime.utc(2026, 5, 1, 0, 0);
      final points = <LocationHistoryPoint>[];
      for (var m = 0; m <= 30; m += 3) {
        points.add(
          _p(
            id: 'p$m',
            lat: baseLat + (m % 2) * 0.00003,
            lng: baseLng,
            at: t0.add(Duration(minutes: m)),
          ),
        );
      }
      final result = StayDetector.detect(points, config: config);
      expect(result.stays.length, 1);
      expect(result.stays.first.durationSeconds, greaterThanOrEqualTo(1800));
    });

    test('leaving the area finalizes stay and starts movement', () {
      final t0 = DateTime.utc(2026, 5, 1, 0, 0);
      // ~200 m north ≈ 0.0018 deg
      final result = StayDetector.detect(
        [
          _p(id: 'a', lat: baseLat, lng: baseLng, at: t0),
          _p(
            id: 'b',
            lat: baseLat,
            lng: baseLng,
            at: t0.add(const Duration(minutes: 6)),
          ),
          _p(
            id: 'c',
            lat: baseLat + 0.002,
            lng: baseLng,
            at: t0.add(const Duration(minutes: 7)),
          ),
          _p(
            id: 'd',
            lat: baseLat + 0.003,
            lng: baseLng,
            at: t0.add(const Duration(minutes: 8)),
          ),
        ],
        config: config,
      );
      expect(result.stays.length, 1);
      expect(result.stays.first.status, StayStatus.completed);
      expect(result.movements, isNotEmpty);
    });

    test('return later creates a new stay event', () {
      final t0 = DateTime.utc(2026, 5, 1, 0, 0);
      final result = StayDetector.detect(
        [
          _p(id: 'a', lat: baseLat, lng: baseLng, at: t0),
          _p(
            id: 'b',
            lat: baseLat,
            lng: baseLng,
            at: t0.add(const Duration(minutes: 6)),
          ),
          _p(
            id: 'c',
            lat: baseLat + 0.002,
            lng: baseLng,
            at: t0.add(const Duration(minutes: 8)),
          ),
          _p(
            id: 'd',
            lat: baseLat,
            lng: baseLng,
            at: t0.add(const Duration(minutes: 20)),
          ),
          _p(
            id: 'e',
            lat: baseLat,
            lng: baseLng,
            at: t0.add(const Duration(minutes: 26)),
          ),
        ],
        config: config,
      );
      expect(result.stays.length, 2);
    });

    test('minor GPS drift does not break a stay', () {
      final t0 = DateTime.utc(2026, 5, 1, 0, 0);
      // ~8–12 m jitter inside 30 m radius
      final result = StayDetector.detect(
        [
          _p(id: 'a', lat: baseLat, lng: baseLng, at: t0),
          _p(
            id: 'b',
            lat: baseLat + 0.00008,
            lng: baseLng,
            at: t0.add(const Duration(minutes: 2)),
          ),
          _p(
            id: 'c',
            lat: baseLat - 0.00006,
            lng: baseLng + 0.00005,
            at: t0.add(const Duration(minutes: 4)),
          ),
          _p(
            id: 'd',
            lat: baseLat + 0.00004,
            lng: baseLng - 0.00004,
            at: t0.add(const Duration(minutes: 6)),
          ),
        ],
        config: config,
      );
      expect(result.stays.length, 1);
    });

    test('long GPS gap marks stay interrupted, not fake continuous presence', () {
      final t0 = DateTime.utc(2026, 5, 1, 0, 0);
      final result = StayDetector.detect(
        [
          _p(id: 'a', lat: baseLat, lng: baseLng, at: t0),
          _p(
            id: 'b',
            lat: baseLat,
            lng: baseLng,
            at: t0.add(const Duration(minutes: 6)),
          ),
          // 20 min gap > maxGpsGap (10 min)
          _p(
            id: 'c',
            lat: baseLat,
            lng: baseLng,
            at: t0.add(const Duration(minutes: 26)),
          ),
        ],
        config: config,
      );
      expect(result.stays.length, 1);
      expect(result.stays.first.status, StayStatus.interrupted);
      // Gap sample alone is not enough for a second 5-minute stay.
      expect(result.stays.where((s) => s.status == StayStatus.completed), isEmpty);
    });
  });
}
