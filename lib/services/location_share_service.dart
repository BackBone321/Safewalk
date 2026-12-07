import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

/// Tokenized short-lived GPS share links for emergency contacts (#12).
///
/// Collection: `location_shares/{token}`
class LocationShareService {
  LocationShareService({FirebaseFirestore? firestore})
      : _firestore = firestore ?? FirebaseFirestore.instance;

  final FirebaseFirestore _firestore;
  static final _rng = Random.secure();

  CollectionReference<Map<String, dynamic>> get _col =>
      _firestore.collection('location_shares');

  static String generateToken({int length = 24}) {
    const alphabet =
        'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
    return List.generate(
      length,
      (_) => alphabet[_rng.nextInt(alphabet.length)],
    ).join();
  }

  /// Absolute URL suitable for SMS (web demo uses hash/query routing).
  static String buildShareUrl(String token) {
    final t = token.trim();
    if (kIsWeb) {
      final origin = Uri.base.origin;
      return '$origin/#/shared-location?token=$t';
    }
    return 'https://safewalk.app/#/shared-location?token=$t';
  }

  Future<LocationShareResult> createShare({
    required String studentUid,
    required String createdByUid,
    String studentName = '',
    String? alertId,
    Duration ttl = const Duration(hours: 24),
  }) async {
    final uid = studentUid.trim();
    final creator = createdByUid.trim();
    if (uid.isEmpty || creator.isEmpty) {
      throw StateError('Student and creator are required for location sharing.');
    }

    final userDoc = await _firestore.collection('users').doc(uid).get();
    final data = userDoc.data() ?? <String, dynamic>{};
    final lat = _asDouble(data['latitude'] ?? data['lat']);
    final lng = _asDouble(data['longitude'] ?? data['lng'] ?? data['lon']);
    GeoPoint? geo;
    final loc = data['location'] ?? data['currentLocation'];
    if (loc is GeoPoint) geo = loc;
    final latitude = lat ?? geo?.latitude;
    final longitude = lng ?? geo?.longitude;

    final token = generateToken();
    final expiresAt = DateTime.now().toUtc().add(ttl);
    final payload = <String, dynamic>{
      'token': token,
      'studentUid': uid,
      'studentName': studentName.trim().isNotEmpty
          ? studentName.trim()
          : (data['fullName'] ?? 'Student').toString(),
      'createdByUid': creator,
      'alertId': (alertId ?? '').trim(),
      'revoked': false,
      'createdAt': FieldValue.serverTimestamp(),
      'expiresAt': Timestamp.fromDate(expiresAt),
      'expiresAtIso': expiresAt.toIso8601String(),
      if (latitude != null) 'latitude': latitude,
      if (longitude != null) 'longitude': longitude,
      if (latitude != null && longitude != null)
        'coordinates': GeoPoint(latitude, longitude),
      'lastLocationUpdate': data['lastLocationUpdate'],
      'locationText': (data['locationText'] ?? '').toString(),
    };

    await _col.doc(token).set(payload);
    final url = buildShareUrl(token);
    return LocationShareResult(
      token: token,
      url: url,
      expiresAt: expiresAt,
      latitude: latitude,
      longitude: longitude,
    );
  }

  Future<void> revokeShare(String token) async {
    final t = token.trim();
    if (t.isEmpty) return;
    await _col.doc(t).set({
      'revoked': true,
      'revokedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  Stream<SharedLocationView?> watchShare(String token) {
    final t = token.trim();
    if (t.isEmpty) {
      return Stream<SharedLocationView?>.value(null);
    }
    return _col.doc(t).snapshots().asyncMap((snap) async {
      if (!snap.exists || snap.data() == null) return null;
      final share = snap.data()!;
      if (share['revoked'] == true) {
        return SharedLocationView.revoked();
      }
      final expires = share['expiresAt'];
      if (expires is Timestamp &&
          expires.toDate().toUtc().isBefore(DateTime.now().toUtc())) {
        return SharedLocationView.expired();
      }

      final studentUid = (share['studentUid'] ?? '').toString().trim();
      Map<String, dynamic> live = {};
      if (studentUid.isNotEmpty) {
        final userSnap =
            await _firestore.collection('users').doc(studentUid).get();
        live = userSnap.data() ?? {};
      }

      final lat = _asDouble(
            live['latitude'] ?? live['lat'] ?? share['latitude'],
          ) ??
          (live['location'] is GeoPoint
              ? (live['location'] as GeoPoint).latitude
              : null);
      final lng = _asDouble(
            live['longitude'] ?? live['lng'] ?? share['longitude'],
          ) ??
          (live['location'] is GeoPoint
              ? (live['location'] as GeoPoint).longitude
              : null);

      DateTime? updatedAt;
      final last = live['lastLocationUpdate'] ?? share['lastLocationUpdate'];
      if (last is Timestamp) updatedAt = last.toDate().toLocal();

      return SharedLocationView(
        studentName: (share['studentName'] ?? 'Student').toString(),
        latitude: lat,
        longitude: lng,
        updatedAt: updatedAt,
        locationText: (live['locationText'] ?? share['locationText'] ?? '')
            .toString(),
        expiresAt: expires is Timestamp ? expires.toDate().toLocal() : null,
        mapsUrl: (lat != null && lng != null)
            ? 'https://maps.google.com/?q=${lat.toStringAsFixed(6)},${lng.toStringAsFixed(6)}'
            : null,
      );
    });
  }

  static double? _asDouble(dynamic value) {
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value.trim());
    return null;
  }
}

class LocationShareResult {
  const LocationShareResult({
    required this.token,
    required this.url,
    required this.expiresAt,
    this.latitude,
    this.longitude,
  });

  final String token;
  final String url;
  final DateTime expiresAt;
  final double? latitude;
  final double? longitude;
}

class SharedLocationView {
  const SharedLocationView({
    required this.studentName,
    this.latitude,
    this.longitude,
    this.updatedAt,
    this.locationText = '',
    this.expiresAt,
    this.mapsUrl,
    this.invalidReason,
  });

  final String studentName;
  final double? latitude;
  final double? longitude;
  final DateTime? updatedAt;
  final String locationText;
  final DateTime? expiresAt;
  final String? mapsUrl;
  final String? invalidReason;

  bool get isValid => invalidReason == null;
  bool get hasCoordinates => latitude != null && longitude != null;

  factory SharedLocationView.expired() => const SharedLocationView(
        studentName: '',
        invalidReason: 'This shared location link has expired.',
      );

  factory SharedLocationView.revoked() => const SharedLocationView(
        studentName: '',
        invalidReason: 'This shared location link was revoked.',
      );
}
