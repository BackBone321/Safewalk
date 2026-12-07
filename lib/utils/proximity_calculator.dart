import 'dart:math' as math;

/// Haversine distance + proximity bands with hysteresis near thresholds.
///
/// Bands (configurable via [ProximityThresholds]):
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
  });

  final double veryNearMeters;
  final double nearbyMeters;
  final double farMeters;

  /// Extra buffer applied when leaving a band so GPS jitter does not flicker.
  final double hysteresisMeters;
}

enum ProximityBand { veryNear, nearby, far, away, unavailable }

class ProximityResult {
  const ProximityResult({
    required this.band,
    required this.label,
    required this.formattedDistance,
    this.distanceMeters,
  });

  final ProximityBand band;
  final String label;
  final String formattedDistance;
  final double? distanceMeters;

  bool get isAvailable =>
      band != ProximityBand.unavailable && distanceMeters != null;

  static const unavailable = ProximityResult(
    band: ProximityBand.unavailable,
    label: 'Unavailable',
    formattedDistance: '—',
  );
}

class ProximityCalculator {
  ProximityCalculator({this.thresholds = const ProximityThresholds()});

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

  /// Raw band without hysteresis (used for first fix / unavailable reset).
  ProximityBand bandForDistance(double meters) {
    if (meters <= thresholds.veryNearMeters) return ProximityBand.veryNear;
    if (meters <= thresholds.nearbyMeters) return ProximityBand.nearby;
    if (meters <= thresholds.farMeters) return ProximityBand.far;
    return ProximityBand.away;
  }

  String labelFor(ProximityBand band) {
    switch (band) {
      case ProximityBand.veryNear:
        return 'Very Near';
      case ProximityBand.nearby:
        return 'Nearby';
      case ProximityBand.far:
        return 'Far';
      case ProximityBand.away:
        return 'Away';
      case ProximityBand.unavailable:
        return 'Unavailable';
    }
  }

  /// Apply hysteresis: require crossing threshold ± buffer before changing band.
  ProximityBand applyHysteresis(double meters, ProximityBand? previous) {
    final raw = bandForDistance(meters);
    if (previous == null || previous == ProximityBand.unavailable) {
      return raw;
    }
    if (raw == previous) return previous;

    final h = thresholds.hysteresisMeters;
    switch (previous) {
      case ProximityBand.veryNear:
        // Leave Very Near only after clearly past 100 + h
        if (meters > thresholds.veryNearMeters + h) {
          return bandForDistance(meters);
        }
        return previous;
      case ProximityBand.nearby:
        if (meters < thresholds.veryNearMeters - h) {
          return ProximityBand.veryNear;
        }
        if (meters > thresholds.nearbyMeters + h) {
          return bandForDistance(meters);
        }
        return previous;
      case ProximityBand.far:
        if (meters < thresholds.nearbyMeters - h) {
          return bandForDistance(meters);
        }
        if (meters > thresholds.farMeters + h) {
          return ProximityBand.away;
        }
        return previous;
      case ProximityBand.away:
        if (meters < thresholds.farMeters - h) {
          return bandForDistance(meters);
        }
        return previous;
      case ProximityBand.unavailable:
        return raw;
    }
  }

  /// Evaluate proximity. Returns unavailable when either fix is missing or stale.
  ProximityResult evaluate({
    required double? parentLat,
    required double? parentLng,
    required double? childLat,
    required double? childLng,
    required bool parentFresh,
    required bool childFresh,
  }) {
    if (!parentFresh ||
        !childFresh ||
        parentLat == null ||
        parentLng == null ||
        childLat == null ||
        childLng == null) {
      _lastBand = ProximityBand.unavailable;
      return ProximityResult.unavailable;
    }

    final meters = haversineMeters(
      lat1: parentLat,
      lon1: parentLng,
      lat2: childLat,
      lon2: childLng,
    );
    final band = applyHysteresis(meters, _lastBand);
    _lastBand = band;
    return ProximityResult(
      band: band,
      label: labelFor(band),
      formattedDistance: formatDistance(meters),
      distanceMeters: meters,
    );
  }

  void reset() => _lastBand = null;
}
