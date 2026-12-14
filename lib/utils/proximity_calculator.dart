import 'dart:math' as math;

import '../config/app_config.dart';

/// Haversine distance + proximity bands with hysteresis near thresholds.
///
/// Bands (configurable via [ProximityThresholds]):
/// - Same area: within combined GPS accuracy
/// - 0–100 m: Very Near
/// - 101–500 m: Nearby
/// - 501 m–1 km: Far
/// - > 1 km: Away
class ProximityThresholds {
  const ProximityThresholds({
    this.veryNearMeters = 100,
    this.nearbyMeters = 500,
    this.farMeters = 1000,
    this.hysteresisMeters = 25,
    this.sameAreaSlackMeters = 15,
    this.defaultAccuracyMeters = 50,
  });

  /// Thresholds from [AppConfig] dart-defines (runtime, still fixed per build).
  factory ProximityThresholds.fromAppConfig() {
    return ProximityThresholds(
      sameAreaSlackMeters: AppConfig.liveGpsSameAreaSlackMeters.toDouble(),
      defaultAccuracyMeters: AppConfig.liveGpsDefaultAccuracyMeters.toDouble(),
    );
  }

  final double veryNearMeters;
  final double nearbyMeters;
  final double farMeters;

  /// Extra buffer applied when leaving a band so GPS jitter does not flicker.
  final double hysteresisMeters;

  /// Added to parent+child accuracy when deciding "same area".
  final double sameAreaSlackMeters;

  /// Used when a source does not report horizontal accuracy.
  final double defaultAccuracyMeters;
}

enum ProximityBand { sameArea, veryNear, nearby, far, away, unavailable }

class ProximityResult {
  const ProximityResult({
    required this.band,
    required this.label,
    required this.formattedDistance,
    this.distanceMeters,
    this.combinedAccuracyMeters,
    this.withinGpsUncertainty = false,
    this.liveComparison = false,
  });

  final ProximityBand band;
  final String label;
  final String formattedDistance;
  final double? distanceMeters;
  final double? combinedAccuracyMeters;
  final bool withinGpsUncertainty;
  final bool liveComparison;

  bool get isAvailable =>
      band != ProximityBand.unavailable && distanceMeters != null;

  static const unavailable = ProximityResult(
    band: ProximityBand.unavailable,
    label: 'Unavailable',
    formattedDistance: '—',
  );
}

class ProximityCalculator {
  ProximityCalculator({ProximityThresholds? thresholds})
      : thresholds = thresholds ?? ProximityThresholds.fromAppConfig();

  final ProximityThresholds thresholds;
  ProximityBand? _lastBand;

  /// Great-circle distance in meters.
  static double haversineMeters({
    required double lat1,
    required double lon1,
    required double lat2,
    required double lon2,
  }) {
    const earthRadius = 6371000.0;
    final dLat = _toRadians(lat2 - lat1);
    final dLon = _toRadians(lon2 - lon1);
    final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(_toRadians(lat1)) *
            math.cos(_toRadians(lat2)) *
            math.sin(dLon / 2) *
            math.sin(dLon / 2);
    final c = 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
    return earthRadius * c;
  }

  static double _toRadians(double degrees) => degrees * math.pi / 180.0;

  static String formatDistance(double meters) {
    if (meters < 1000) {
      return '${meters.round()} m';
    }
    final km = meters / 1000.0;
    if (km < 10) {
      return '${km.toStringAsFixed(2)} km';
    }
    return '${km.toStringAsFixed(1)} km';
  }

  double combinedAccuracyMeters({
    double? parentAccuracyMeters,
    double? childAccuracyMeters,
  }) {
    final p = (parentAccuracyMeters != null &&
            parentAccuracyMeters.isFinite &&
            parentAccuracyMeters > 0)
        ? parentAccuracyMeters
        : thresholds.defaultAccuracyMeters;
    final c = (childAccuracyMeters != null &&
            childAccuracyMeters.isFinite &&
            childAccuracyMeters > 0)
        ? childAccuracyMeters
        : thresholds.defaultAccuracyMeters;
    return p + c + thresholds.sameAreaSlackMeters;
  }

  /// Raw band without hysteresis (used for first fix / unavailable reset).
  ProximityBand bandForDistance(
    double meters, {
    double? uncertaintyMeters,
  }) {
    final limit = uncertaintyMeters ?? 0;
    if (limit > 0 && meters <= limit) return ProximityBand.sameArea;
    if (meters <= thresholds.veryNearMeters) return ProximityBand.veryNear;
    if (meters <= thresholds.nearbyMeters) return ProximityBand.nearby;
    if (meters <= thresholds.farMeters) return ProximityBand.far;
    return ProximityBand.away;
  }

  String labelFor(ProximityBand band, {bool live = true}) {
    final base = switch (band) {
      ProximityBand.sameArea => 'Same area — within GPS accuracy',
      ProximityBand.veryNear => 'Very Near',
      ProximityBand.nearby => 'Nearby',
      ProximityBand.far => 'Far',
      ProximityBand.away => 'Away',
      ProximityBand.unavailable => 'Unavailable',
    };
    if (!live && band != ProximityBand.unavailable) {
      return 'Last known · $base';
    }
    return base;
  }

  /// Apply hysteresis: require crossing threshold ± buffer before changing band.
  ProximityBand applyHysteresis(
    double meters,
    ProximityBand? previous, {
    double? uncertaintyMeters,
  }) {
    final raw = bandForDistance(meters, uncertaintyMeters: uncertaintyMeters);
    if (previous == null || previous == ProximityBand.unavailable) {
      return raw;
    }
    if (raw == previous) return previous;

    final h = thresholds.hysteresisMeters;
    final sameLimit = uncertaintyMeters ?? 0;
    switch (previous) {
      case ProximityBand.sameArea:
        if (sameLimit > 0 && meters > sameLimit + h) {
          return bandForDistance(meters, uncertaintyMeters: uncertaintyMeters);
        }
        return previous;
      case ProximityBand.veryNear:
        if (sameLimit > 0 && meters <= sameLimit) {
          return ProximityBand.sameArea;
        }
        if (meters > thresholds.veryNearMeters + h) {
          return bandForDistance(meters, uncertaintyMeters: uncertaintyMeters);
        }
        return previous;
      case ProximityBand.nearby:
        if (meters < thresholds.veryNearMeters - h) {
          return bandForDistance(meters, uncertaintyMeters: uncertaintyMeters);
        }
        if (meters > thresholds.nearbyMeters + h) {
          return bandForDistance(meters, uncertaintyMeters: uncertaintyMeters);
        }
        return previous;
      case ProximityBand.far:
        if (meters < thresholds.nearbyMeters - h) {
          return bandForDistance(meters, uncertaintyMeters: uncertaintyMeters);
        }
        if (meters > thresholds.farMeters + h) {
          return ProximityBand.away;
        }
        return previous;
      case ProximityBand.away:
        if (meters < thresholds.farMeters - h) {
          return bandForDistance(meters, uncertaintyMeters: uncertaintyMeters);
        }
        return previous;
      case ProximityBand.unavailable:
        return raw;
    }
  }

  /// Evaluate proximity between two independent GPS fixes.
  ///
  /// Distance uses Haversine on the raw decimal-degree coordinates (no
  /// pre-rounding). Accuracy only affects labeling / same-area detection —
  /// markers are never snapped together.
  ProximityResult evaluate({
    required double? parentLat,
    required double? parentLng,
    required double? childLat,
    required double? childLng,
    required bool parentFresh,
    required bool childFresh,
    bool requireFresh = false,
    double? parentAccuracyMeters,
    double? childAccuracyMeters,
  }) {
    if (parentLat == null ||
        parentLng == null ||
        childLat == null ||
        childLng == null) {
      _lastBand = ProximityBand.unavailable;
      return ProximityResult.unavailable;
    }

    if (requireFresh && (!parentFresh || !childFresh)) {
      _lastBand = ProximityBand.unavailable;
      return ProximityResult.unavailable;
    }

    final meters = haversineMeters(
      lat1: parentLat,
      lon1: parentLng,
      lat2: childLat,
      lon2: childLng,
    );
    final combined = combinedAccuracyMeters(
      parentAccuracyMeters: parentAccuracyMeters,
      childAccuracyMeters: childAccuracyMeters,
    );
    final live = parentFresh && childFresh;
    final band = applyHysteresis(
      meters,
      _lastBand,
      uncertaintyMeters: combined,
    );
    _lastBand = band;

    final lowAccuracy = combined >= 120 && meters > combined * 0.35;
    final label = !live
        ? labelFor(band, live: false)
        : lowAccuracy && band != ProximityBand.sameArea
            ? 'Accuracy low · ${labelFor(band)}'
            : labelFor(band);

    return ProximityResult(
      band: band,
      label: label,
      formattedDistance: formatDistance(meters),
      distanceMeters: meters,
      combinedAccuracyMeters: combined,
      withinGpsUncertainty: meters <= combined,
      liveComparison: live,
    );
  }

  void reset() => _lastBand = null;
}
