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
  group('LocationHistoryService.reconstructRoute', () {
    test('connects sequential points and estimates distance', () {
      final t0 = DateTime.utc(2026, 5, 1, 2, 0);
      final route = LocationHistoryService.reconstructRoute([
        _p(id: 'a', lat: 14.6000, lng: 120.9800, at: t0),
        _p(
          id: 'b',
          lat: 14.6010,
          lng: 120.9810,
          at: t0.add(const Duration(minutes: 2)),
        ),
        _p(
          id: 'c',
          lat: 14.6020,
          lng: 120.9820,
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
        _p(id: 'a', lat: 14.6000, lng: 120.9800, at: t0),
        _p(
          id: 'b',
          lat: 14.6005,
          lng: 120.9805,
          at: t0.add(const Duration(minutes: 1)),
        ),
        _p(
          id: 'c',
          lat: 14.6010,
          lng: 120.9810,
          at: t0.add(const Duration(minutes: 30)),
        ),
      ]);

      expect(route.segments.length, 2);
      expect(route.summary.hasGaps, isTrue);
    });

    test('ignores duplicate near-identical samples', () {
      final t0 = DateTime.utc(2026, 5, 1, 2, 0);
      final route = LocationHistoryService.reconstructRoute([
        _p(id: 'a', lat: 14.6000, lng: 120.9800, at: t0),
        _p(
          id: 'dup',
          lat: 14.6000,
          lng: 120.9800,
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
  });
}
