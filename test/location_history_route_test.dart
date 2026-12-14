import 'package:flutter_test/flutter_test.dart';
import 'package:safewalk/models/location_history_point.dart';
import 'package:safewalk/services/location_history_service.dart';

LocationHistoryPoint _p({
  required String id,
  required double lat,
  required double lng,
  required DateTime at,
  String source = 'fresh_gps',
}) {
  return LocationHistoryPoint(
    id: id,
    deviceId: 'dev1',
    latitude: lat,
    longitude: lng,
    recordedAt: at.toUtc(),
    locationSource: source,
  );
}

void main() {
  // Away from Manila demo seed (14.5995, 120.9842) used by live + history filters.
  const baseLat = 8.46150;
  const baseLng = 123.80400;

  group('LocationHistoryService.dayBoundsUtc', () {
    test('Manila calendar day maps to correct UTC window', () {
      // 2026-05-01 Manila = 2026-04-30 16:00 UTC → 2026-05-01 16:00 UTC
      final bounds = LocationHistoryService.dayBoundsUtc(DateTime(2026, 5, 1));
      expect(bounds.startUtc, DateTime.utc(2026, 4, 30, 16));
      expect(bounds.endUtc, DateTime.utc(2026, 5, 1, 16));
    });
  });

  group('LocationHistoryService.reconstructRoute', () {
    test('connects sequential points and estimates distance', () {
      final t0 = DateTime.utc(2026, 5, 1, 2, 0);
      final route = LocationHistoryService.reconstructRoute([
        _p(id: 'a', lat: baseLat, lng: baseLng, at: t0),
        _p(
          id: 'b',
          lat: baseLat + 0.0010,
          lng: baseLng + 0.0010,
          at: t0.add(const Duration(minutes: 2)),
        ),
        _p(
          id: 'c',
          lat: baseLat + 0.0020,
          lng: baseLng + 0.0020,
          at: t0.add(const Duration(minutes: 4)),
        ),
      ]);

      expect(route.summary.validPointCount, 3);
      expect(route.segments.length, 1);
      expect(route.summary.distanceSufficient, isTrue);
      expect(route.summary.estimatedDistanceMeters, greaterThan(100));
      expect(route.summary.hasGaps, isFalse);
    });

    test('breaks polyline across long time gaps', () {
      final t0 = DateTime.utc(2026, 5, 1, 2, 0);
      final route = LocationHistoryService.reconstructRoute([
        _p(id: 'a', lat: baseLat, lng: baseLng, at: t0),
        _p(
          id: 'b',
          lat: baseLat + 0.0005,
          lng: baseLng + 0.0005,
          at: t0.add(const Duration(minutes: 1)),
        ),
        _p(
          id: 'c',
          lat: baseLat + 0.0010,
          lng: baseLng + 0.0010,
          at: t0.add(const Duration(minutes: 30)),
        ),
      ]);

      expect(route.segments.length, 2);
      expect(route.summary.hasGaps, isTrue);
    });

    test('ignores duplicate near-identical samples', () {
      final t0 = DateTime.utc(2026, 5, 1, 2, 0);
      final route = LocationHistoryService.reconstructRoute([
        _p(id: 'a', lat: baseLat, lng: baseLng, at: t0),
        _p(
          id: 'dup',
          lat: baseLat,
          lng: baseLng,
          at: t0.add(const Duration(seconds: 2)),
        ),
      ]);

      expect(route.summary.validPointCount, 1);
      expect(route.summary.distanceSufficient, isFalse);
    });

    test('empty input yields empty-state summary', () {
      final route = LocationHistoryService.reconstructRoute(const []);
      expect(route.summary.isEmpty, isTrue);
      expect(route.summary.emptyReason, isNotNull);
    });

    test('excludes parent pin and LBS from route', () {
      final t0 = DateTime.utc(2026, 5, 1, 2, 0);
      final route = LocationHistoryService.reconstructRoute([
        _p(id: 'a', lat: baseLat, lng: baseLng, at: t0),
        _p(
          id: 'pin',
          lat: baseLat + 0.0100,
          lng: baseLng + 0.0100,
          at: t0.add(const Duration(minutes: 1)),
          source: 'phone_gps_exact',
        ),
        _p(
          id: 'lbs',
          lat: baseLat + 0.0200,
          lng: baseLng + 0.0200,
          at: t0.add(const Duration(minutes: 2)),
          source: 'device_lbs',
        ),
        _p(
          id: 'b',
          lat: baseLat + 0.0010,
          lng: baseLng + 0.0010,
          at: t0.add(const Duration(minutes: 3)),
        ),
      ]);

      expect(route.summary.validPointCount, 2);
      expect(route.points.every((p) => p.locationSource != 'phone_gps_exact'),
          isTrue);
      expect(route.points.every((p) => !p.locationSource.contains('lbs')),
          isTrue);
    });

    test('rejects Manila demo seed coordinates', () {
      final t0 = DateTime.utc(2026, 5, 1, 2, 0);
      final route = LocationHistoryService.reconstructRoute([
        _p(id: 'seed', lat: 14.5995, lng: 120.9842, at: t0),
        _p(
          id: 'real',
          lat: baseLat,
          lng: baseLng,
          at: t0.add(const Duration(minutes: 1)),
        ),
      ]);
      expect(route.summary.validPointCount, 1);
      expect(route.points.first.id, 'real');
    });
  });
}
