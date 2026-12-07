import 'dart:convert';

import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:http/http.dart' as http;

import '../config/app_config.dart';

/// Human-readable place + area for a lat/lng (reverse geocode).
class PlaceLabel {
  const PlaceLabel({
    required this.placeName,
    required this.area,
    required this.fullLabel,
  });

  /// Short landmark / road / building name when available.
  final String placeName;

  /// Broader area: barangay / district / city.
  final String area;

  /// Combined display string for HUDs.
  final String fullLabel;

  static const empty = PlaceLabel(placeName: '', area: '', fullLabel: '');

  bool get isEmpty => fullLabel.trim().isEmpty;
  bool get isNotEmpty => !isEmpty;
}

/// Resolves coordinates to a place name and area.
///
/// Tries Google Geocoding when the Maps key allows it, then falls back to
/// OpenStreetMap Nominatim (same free-stack approach as the OSRM road router).
class ReverseGeocodeService {
  ReverseGeocodeService({http.Client? client, String? apiKey})
      : _client = client ?? http.Client(),
        _apiKey = (apiKey ?? AppConfig.googleMapsApiKey).trim();

  final http.Client _client;
  final String _apiKey;

  final Map<String, PlaceLabel> _cache = {};
  String? _inflightKey;
  Future<PlaceLabel>? _inflight;

  static const Duration _timeout = Duration(seconds: 8);

  Future<PlaceLabel> lookup(LatLng? point) async {
    if (point == null) return PlaceLabel.empty;
    final key = _cacheKey(point);
    final cached = _cache[key];
    if (cached != null) return cached;

    if (_inflightKey == key && _inflight != null) {
      return _inflight!;
    }

    _inflightKey = key;
    _inflight = _resolve(point).then((label) {
      if (label.isNotEmpty) _cache[key] = label;
      return label;
    }).whenComplete(() {
      if (_inflightKey == key) {
        _inflightKey = null;
        _inflight = null;
      }
    });
    return _inflight!;
  }

  Future<PlaceLabel> _resolve(LatLng point) async {
    if (_apiKey.isNotEmpty) {
      final google = await _fromGoogle(point);
      if (google != null && google.isNotEmpty) return google;
    }
    final osm = await _fromNominatim(point);
    return osm ?? PlaceLabel.empty;
  }

  Future<PlaceLabel?> _fromGoogle(LatLng point) async {
    try {
      final uri = Uri.https(
        'maps.googleapis.com',
        '/maps/api/geocode/json',
        {
          'latlng':
              '${point.latitude.toStringAsFixed(6)},${point.longitude.toStringAsFixed(6)}',
          'key': _apiKey,
          'language': 'en',
        },
      );
      final res = await _client.get(uri).timeout(_timeout);
      if (res.statusCode != 200) return null;
      final body = jsonDecode(res.body);
      if (body is! Map) return null;
      if ((body['status'] ?? '').toString() != 'OK') return null;
      final results = body['results'];
      if (results is! List || results.isEmpty) return null;
      final first = results.first;
      if (first is! Map) return null;
      return _parseGoogleResult(Map<String, dynamic>.from(first));
    } catch (_) {
      return null;
    }
  }

  PlaceLabel _parseGoogleResult(Map<String, dynamic> result) {
    final formatted = (result['formatted_address'] ?? '').toString().trim();
    final components = result['address_components'];
    String place = '';
    String neighborhood = '';
    String barangay = '';
    String city = '';
    String admin = '';

    if (components is List) {
      for (final raw in components) {
        if (raw is! Map) continue;
        final longName = (raw['long_name'] ?? '').toString().trim();
        final types = raw['types'];
        if (longName.isEmpty || types is! List) continue;
        final typeSet = types.map((t) => t.toString()).toSet();
        if (place.isEmpty &&
            (typeSet.contains('premise') ||
                typeSet.contains('point_of_interest') ||
                typeSet.contains('establishment') ||
                typeSet.contains('route'))) {
          place = longName;
        }
        if (neighborhood.isEmpty &&
            (typeSet.contains('neighborhood') ||
                typeSet.contains('sublocality') ||
                typeSet.contains('sublocality_level_1'))) {
          neighborhood = longName;
        }
        if (barangay.isEmpty && typeSet.contains('administrative_area_level_3')) {
          barangay = longName;
        }
        if (city.isEmpty &&
            (typeSet.contains('locality') ||
                typeSet.contains('administrative_area_level_2'))) {
          city = longName;
        }
        if (admin.isEmpty && typeSet.contains('administrative_area_level_1')) {
          admin = longName;
        }
      }
    }

    final areaParts = <String>[
      if (neighborhood.isNotEmpty) neighborhood,
      if (barangay.isNotEmpty && barangay != neighborhood) barangay,
      if (city.isNotEmpty) city,
      if (admin.isNotEmpty && admin != city) admin,
    ];
    final area = areaParts.join(', ');
    final placeName = place.isNotEmpty
        ? place
        : (areaParts.isNotEmpty ? areaParts.first : '');
    final full = placeName.isNotEmpty && area.isNotEmpty && placeName != area
        ? '$placeName · $area'
        : (area.isNotEmpty
            ? area
            : (formatted.isNotEmpty ? formatted : placeName));
    return PlaceLabel(placeName: placeName, area: area, fullLabel: full);
  }

  Future<PlaceLabel?> _fromNominatim(LatLng point) async {
    try {
      final uri = Uri.https(
        'nominatim.openstreetmap.org',
        '/reverse',
        {
          'lat': point.latitude.toStringAsFixed(6),
          'lon': point.longitude.toStringAsFixed(6),
          'format': 'json',
          'addressdetails': '1',
          'zoom': '18',
        },
      );
      final res = await _client
          .get(
            uri,
            headers: const {
              // Nominatim requires a valid identifying User-Agent.
              'User-Agent': 'SafewalkParentApp/1.0 (parent live tracking)',
              'Accept-Language': 'en',
            },
          )
          .timeout(_timeout);
      if (res.statusCode != 200) return null;
      final body = jsonDecode(res.body);
      if (body is! Map) return null;
      return _parseNominatim(Map<String, dynamic>.from(body));
    } catch (_) {
      return null;
    }
  }

  PlaceLabel _parseNominatim(Map<String, dynamic> body) {
    final display = (body['display_name'] ?? '').toString().trim();
    final named = (body['name'] ?? '').toString().trim();
    final address = body['address'];
    String road = '';
    String amenity = '';
    String suburb = '';
    String village = '';
    String city = '';
    String state = '';

    if (address is Map) {
      final a = Map<String, dynamic>.from(address);
      road = (a['road'] ?? a['pedestrian'] ?? a['path'] ?? '').toString().trim();
      amenity = (a['amenity'] ??
              a['building'] ??
              a['shop'] ??
              a['tourism'] ??
              a['leisure'] ??
              '')
          .toString()
          .trim();
      suburb = (a['suburb'] ??
              a['neighbourhood'] ??
              a['quarter'] ??
              a['residential'] ??
              '')
          .toString()
          .trim();
      village = (a['village'] ??
              a['barangay'] ??
              a['city_district'] ??
              a['borough'] ??
              '')
          .toString()
          .trim();
      city = (a['city'] ?? a['town'] ?? a['municipality'] ?? a['county'] ?? '')
          .toString()
          .trim();
      state = (a['state'] ?? a['region'] ?? '').toString().trim();
    }

    final placeName = named.isNotEmpty
        ? named
        : (amenity.isNotEmpty ? amenity : road);
    final areaParts = <String>[
      if (suburb.isNotEmpty) suburb,
      if (village.isNotEmpty && village != suburb) village,
      if (city.isNotEmpty) city,
      if (state.isNotEmpty && state != city) state,
    ];
    final area = areaParts.join(', ');
    final full = placeName.isNotEmpty && area.isNotEmpty
        ? '$placeName · $area'
        : (area.isNotEmpty
            ? area
            : (display.isNotEmpty
                ? display.split(',').take(3).map((s) => s.trim()).join(', ')
                : placeName));
    return PlaceLabel(placeName: placeName, area: area, fullLabel: full);
  }

  /// ~110 m grid so small GPS jitter reuses the same label.
  String _cacheKey(LatLng point) {
    final lat = (point.latitude * 1000).round() / 1000;
    final lng = (point.longitude * 1000).round() / 1000;
    return '$lat,$lng';
  }
}
