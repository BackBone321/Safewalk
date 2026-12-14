import 'package:flutter_test/flutter_test.dart';
import 'package:safewalk/utils/proximity_calculator.dart';

void main() {
  group('ProximityCalculator.haversineMeters', () {
    test('same point is ~0 m', () {
      final d = ProximityCalculator.haversineMeters(
        lat1: 14.5995,
        lon1: 120.9842,
        lat2: 14.5995,
        lon2: 120.9842,
      );
      expect(d, closeTo(0, 0.01));
    });

    test('known short Manila offset is within expected band', () {
      // ~111 m per 0.001 deg latitude near equator; Manila is close.
      final d = ProximityCalculator.haversineMeters(
        lat1: 14.5995,
        lon1: 120.9842,
        lat2: 14.6005,
        lon2: 120.9842,
      );
      expect(d, greaterThan(90));
      expect(d, lessThan(130));
    });
  });

  group('ProximityCalculator bands + hysteresis', () {
    test('classifies bands', () {
      final calc = ProximityCalculator(
        thresholds: const ProximityThresholds(sameAreaSlackMeters: 0),
      );
      expect(calc.bandForDistance(50), ProximityBand.veryNear);
      expect(calc.bandForDistance(100), ProximityBand.veryNear);
      expect(calc.bandForDistance(101), ProximityBand.nearby);
      expect(calc.bandForDistance(500), ProximityBand.nearby);
      expect(calc.bandForDistance(501), ProximityBand.far);
      expect(calc.bandForDistance(1000), ProximityBand.far);
      expect(calc.bandForDistance(1001), ProximityBand.away);
    });

    test('same-area when within combined GPS accuracy', () {
      final calc = ProximityCalculator(
        thresholds: const ProximityThresholds(
          sameAreaSlackMeters: 10,
          defaultAccuracyMeters: 25,
        ),
      );
      // Combined accuracy = 20 + 20 + 10 = 50 m
      final result = calc.evaluate(
        parentLat: 8.4615,
        parentLng: 123.8040,
        childLat: 8.4615,
        childLng: 123.8040,
        parentFresh: true,
        childFresh: true,
        parentAccuracyMeters: 20,
        childAccuracyMeters: 20,
      );
      expect(result.distanceMeters, closeTo(0, 0.01));
      expect(result.withinGpsUncertainty, isTrue);
      expect(result.band, ProximityBand.sameArea);
      expect(result.label, contains('Same area'));
    });

    test('hysteresis prevents flicker near 100 m', () {
      final calc = ProximityCalculator();
      expect(
        calc.applyHysteresis(95, ProximityBand.veryNear),
        ProximityBand.veryNear,
      );
      // 110 is past 100 but within +25 buffer → stay Very Near
      expect(
        calc.applyHysteresis(110, ProximityBand.veryNear),
        ProximityBand.veryNear,
      );
      // 130 is past 100+25 → leave
      expect(
        calc.applyHysteresis(130, ProximityBand.veryNear),
        ProximityBand.nearby,
      );
    });

    test('unavailable when coords missing', () {
      final calc = ProximityCalculator();
      final missing = calc.evaluate(
        parentLat: 14.6,
        parentLng: 120.98,
        childLat: null,
        childLng: null,
        parentFresh: true,
        childFresh: true,
      );
      expect(missing.band, ProximityBand.unavailable);
    });

    test('requireFresh blocks stale live comparisons', () {
      final calc = ProximityCalculator();
      final stale = calc.evaluate(
        parentLat: 14.6,
        parentLng: 120.98,
        childLat: 14.601,
        childLng: 120.98,
        parentFresh: true,
        childFresh: false,
        requireFresh: true,
      );
      expect(stale.band, ProximityBand.unavailable);
      expect(stale.isAvailable, isFalse);
    });

    test('stale child still yields labeled last-known distance', () {
      final calc = ProximityCalculator();
      final stale = calc.evaluate(
        parentLat: 8.4615,
        parentLng: 123.8040,
        childLat: 8.4625,
        childLng: 123.8040,
        parentFresh: true,
        childFresh: false,
        requireFresh: false,
        parentAccuracyMeters: 15,
        childAccuracyMeters: 15,
      );
      expect(stale.isAvailable, isTrue);
      expect(stale.liveComparison, isFalse);
      expect(stale.label, startsWith('Last known'));
    });

    test('formats distance', () {
      expect(ProximityCalculator.formatDistance(42), '42 m');
      expect(ProximityCalculator.formatDistance(1500), '1.50 km');
      expect(ProximityCalculator.formatDistance(12500), '12.5 km');
    });
  });
}
