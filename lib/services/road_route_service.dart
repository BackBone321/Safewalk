import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:http/http.dart' as http;

import '../config/app_config.dart';

/// Fetches a driving route that follows roads.
///
/// Tries Google Directions first (when the key allows it), then falls back to
/// the public OSRM router so road-following still works without enabling the
/// Directions API on the Maps key.
class RoadRouteService {
  RoadRouteService({http.Client? client, String? apiKey})
      : _client = client ?? http.Client(),
        _apiKey = (apiKey ?? AppConfig.googleMapsApiKey).trim();

  final http.Client _client;
  final String _apiKey;

  String? _cacheKey;
  List<LatLng>? _cachePoints;
  DateTime? _cacheAt;
  String _lastProvider = 'none';

  static const Duration _cacheTtl = Duration(seconds: 25);
  static const double _moveThresholdMeters = 18;

  bool get hasApiKey => _apiKey.isNotEmpty;
  String get lastProvider => _lastProvider;
  bool get isRoadFollowing =>
      _lastProvider == 'google' || _lastProvider == 'osrm';

  /// Returns road-following points from [origin] to [destination].
  Future<List<LatLng>> routeAlongRoads({
    required LatLng origin,
    required LatLng destination,
  }) async {
    final key = _keyFor(origin, destination);
    if (_cacheKey == key &&
        _cachePoints != null &&
        _cacheAt != null &&
        DateTime.now().difference(_cacheAt!) <= _cacheTtl) {
      return List<LatLng>.from(_cachePoints!);
    }

    if (_cachePoints != null &&
        _cacheAt != null &&
        DateTime.now().difference(_cacheAt!) <= _cacheTtl &&
        _cacheKey != null) {
      final prev = _parseKey(_cacheKey!);
      if (prev != null &&
          _meters(prev.$1, origin) < _moveThresholdMeters &&
          _meters(prev.$2, destination) < _moveThresholdMeters) {
        return List<LatLng>.from(_cachePoints!);
      }
    }

    // 1) Google Directions (only when the project key authorizes it).
    if (hasApiKey) {
      final google = await _fetchGoogleDirections(origin, destination);
      if (google != null && google.length >= 2) {
        return _store(key, google, 'google');
      }
    }

    // 2) OSRM public router — road geometry without a Google Directions quota.
    final osrm = await _fetchOsrm(origin, destination);
    if (osrm != null && osrm.length >= 2) {
      return _store(key, osrm, 'osrm');
    }

    _lastProvider = 'straight';
    return _straight(origin, destination);
  }

  void clearCache() {
    _cacheKey = null;
    _cachePoints = null;
    _cacheAt = null;
    _lastProvider = 'none';
  }

  List<LatLng> _store(String key, List<LatLng> points, String provider) {
    _cacheKey = key;
    _cachePoints = points;
    _cacheAt = DateTime.now();
    _lastProvider = provider;
    return List<LatLng>.from(points);
  }

  Future<List<LatLng>?> _fetchGoogleDirections(
    LatLng origin,
    LatLng destination,
  ) async {
    try {
      final uri = Uri.https(
        'maps.googleapis.com',
        '/maps/api/directions/json',
        <String, String>{
          'origin': '${origin.latitude},${origin.longitude}',
          'destination':
              '${destination.latitude},${destination.longitude}',
          'mode': 'driving',
          'units': 'metric',
          'key': _apiKey,
        },
      );
      final response = await _client.get(uri).timeout(
            const Duration(seconds: 10),
          );
      if (response.statusCode != 200) {
        debugPrint('Directions HTTP ${response.statusCode}');
        return null;
      }
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      final status = (body['status'] ?? '').toString();
      if (status != 'OK') {
        debugPrint('Directions status: $status');
        return null;
      }
      final routes = body['routes'] as List<dynamic>?;
      if (routes == null || routes.isEmpty) return null;
      final overview = routes.first['overview_polyline'];
      final encoded = overview is Map ? overview['points']?.toString() : null;
      if (encoded == null || encoded.isEmpty) return null;
      final points = decodePolyline(encoded);
      return points.length >= 2 ? points : null;
    } catch (e) {
      debugPrint('Google Directions error: $e');
      return null;
    }
  }

  Future<List<LatLng>?> _fetchOsrm(LatLng origin, LatLng destination) async {
    try {
      // OSRM expects lon,lat (not lat,lon).
      final path =
          '${origin.longitude},${origin.latitude};'
          '${destination.longitude},${destination.latitude}';
      final uri = Uri.https(
        'router.project-osrm.org',
        '/route/v1/driving/$path',
        const <String, String>{
          'overview': 'full',
          'geometries': 'geojson',
        },
      );
      final response = await _client.get(uri).timeout(
            const Duration(seconds: 12),
          );
      if (response.statusCode != 200) {
        debugPrint('OSRM HTTP ${response.statusCode}');
        return null;
      }
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      final code = (body['code'] ?? '').toString();
      if (code.toLowerCase() != 'ok') {
        debugPrint('OSRM code: $code');
        return null;
      }
      final routes = body['routes'] as List<dynamic>?;
      if (routes == null || routes.isEmpty) return null;
      final geometry = routes.first['geometry'];
      final coords = geometry is Map ? geometry['coordinates'] : null;
      if (coords is! List || coords.length < 2) return null;

      final points = <LatLng>[];
      for (final c in coords) {
        if (c is! List || c.length < 2) continue;
        final lon = (c[0] as num).toDouble();
        final lat = (c[1] as num).toDouble();
        points.add(LatLng(lat, lon));
      }
      return points.length >= 2 ? points : null;
    } catch (e) {
      debugPrint('OSRM route error: $e');
      return null;
    }
  }

  List<LatLng> _straight(LatLng a, LatLng b) => [a, b];

  String _keyFor(LatLng a, LatLng b) {
    String r(double v) => v.toStringAsFixed(4);
    return '${r(a.latitude)},${r(a.longitude)}|${r(b.latitude)},${r(b.longitude)}';
  }

  (LatLng, LatLng)? _parseKey(String key) {
    final parts = key.split('|');
    if (parts.length != 2) return null;
    LatLng? parse(String s) {
      final xy = s.split(',');
      if (xy.length != 2) return null;
      final lat = double.tryParse(xy[0]);
      final lng = double.tryParse(xy[1]);
      if (lat == null || lng == null) return null;
      return LatLng(lat, lng);
    }

    final a = parse(parts[0]);
    final b = parse(parts[1]);
    if (a == null || b == null) return null;
    return (a, b);
  }

  double _meters(LatLng a, LatLng b) {
    const earth = 6371000.0;
    final dLat = _rad(b.latitude - a.latitude);
    final dLon = _rad(b.longitude - a.longitude);
    final lat1 = _rad(a.latitude);
    final lat2 = _rad(b.latitude);
    final h = math.sin(dLat / 2) * math.sin(dLat / 2) +
        math.cos(lat1) *
            math.cos(lat2) *
            math.sin(dLon / 2) *
            math.sin(dLon / 2);
    return 2 * earth * math.asin(math.sqrt(h));
  }

  double _rad(double d) => d * math.pi / 180.0;

  /// Google encoded polyline decoder.
  static List<LatLng> decodePolyline(String encoded) {
    final points = <LatLng>[];
    var index = 0;
    var lat = 0;
    var lng = 0;

    while (index < encoded.length) {
      var shift = 0;
      var result = 0;
      int b;
      do {
        b = encoded.codeUnitAt(index++) - 63;
        result |= (b & 0x1f) << shift;
        shift += 5;
      } while (b >= 0x20);
      final dlat = (result & 1) != 0 ? ~(result >> 1) : (result >> 1);
      lat += dlat;

      shift = 0;
      result = 0;
      do {
        b = encoded.codeUnitAt(index++) - 63;
        result |= (b & 0x1f) << shift;
        shift += 5;
      } while (b >= 0x20);
      final dlng = (result & 1) != 0 ? ~(result >> 1) : (result >> 1);
      lng += dlng;

      points.add(LatLng(lat / 1e5, lng / 1e5));
    }
    return points;
  }
}
