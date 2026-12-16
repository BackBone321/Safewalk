import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';

import '../auth/auth_service.dart';
import '../config/app_config.dart';
import '../login_dashboard/login_page.dart';
import '../main.dart' show themeController;
import '../models/guardian_contact.dart';
import '../services/parent_device_service.dart';
import '../services/relationship_service.dart';
import '../utils/proximity_calculator.dart';
import '../theme/app_theme.dart';
import 'live_tracking_panel.dart';
import 'location_history_page.dart';
import 'my_devices_page.dart';

class ParentDashboardPage extends StatefulWidget {
  const ParentDashboardPage({super.key});

  @override
  State<ParentDashboardPage> createState() => _ParentDashboardPageState();
}

class _ParentDashboardPageState extends State<ParentDashboardPage> {
  int _selectedNavIndex = 0;
  static const String _hf = 'CormorantGaramond';
  static const String _bf = 'JosefinSans';

  final AuthService _authService = AuthService();
  final FirebaseFirestore _firestore = FirebaseFirestore.instance;
  final RelationshipService _relationshipService = RelationshipService();
  final ParentDeviceService _parentDeviceService = ParentDeviceService();
  final Set<String> _autoPinnedLbsDeviceIds = <String>{};

  bool _isLoading = true;
  bool _isProfileSheetOpen = false;

  final TextEditingController _profileNameCtrl = TextEditingController();
  final TextEditingController _profilePhoneCtrl = TextEditingController();
  final TextEditingController _profileSecondaryPhoneCtrl =
      TextEditingController();
  final TextEditingController _inviteStudentUidCtrl = TextEditingController();
  final TextEditingController _inviteStudentPhoneCtrl = TextEditingController();
  bool _isSendingInvite = false;

  String _parentName = 'Parent';
  String _parentEmail = '';
  String _parentPhone = '';
  String _parentSecondaryPhone = '';
  String _parentUid = '';
  String _avatarMood = 'happy';
  List<_LinkedStudent> _linkedStudents = const [];

  String _childUid = '';
  String _childName = 'Student';
  String _childPhone = '';
  String _childRoute = AppConfig.defaultRouteLabel.isEmpty
      ? 'Not set'
      : AppConfig.defaultRouteLabel;
  bool _childSessionActive = false;
  double _childDistanceKm = 1.2;

  String _deviceId = 'Not linked';
  String _deviceName = 'No linked device';
  String _deviceLocation = 'Unknown';
  String _childLocationAgeLabel = '';
  String _deviceStatus = 'offline';
  DateTime? _deviceLastSeen;
  LatLng? _childDeviceCoordinates;
  DateTime? _childLastLocationUpdate;
  double? _childAccuracyMeters;
  bool _childLocationSharingEnabled = true;
  bool _childGpsAvailable = false;
  bool _liveTrackingEnabled = true;
  String _childLocationSource = 'none';
  /// Bumps when child lat/lng changes so the map marker is rebuilt (web).
  int _childLocationRevision = 0;
  /// Auto-clear frozen parent pin once per device so Child status can go live.
  String _autoClearedParentPinDeviceId = '';
  BitmapDescriptor? _sosMarkerIcon;
  BitmapDescriptor? _ackMarkerIcon;
  BitmapDescriptor? _unresolvedMarkerIcon;
  BitmapDescriptor? _respondedMarkerIcon;
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>?
  _childUserStreamSub;
  StreamSubscription<dynamic>? _childDeviceStreamSub;
  Map<String, dynamic> _latestChildDocData = const {};
  Map<String, dynamic> _latestDeviceDocData = const {};
  String _sosGpsRefreshForAlertId = '';
  /// Keeps the alert you just acknowledged at the top so DONE / NOT RESOLVED
  /// appear in the same place — no scroll chase.
  String _actionFocusAlertId = '';
  /// Prevents re-applying the same device button cancel signal.
  String _lastHandledDeviceCancelNonce = '';

  bool _alertsEnabled = true;
  bool _smsAlertsEnabled = true;
  bool _emailAlertsEnabled = true;
  final Set<String> _notifiedAlertIds = <String>{};
  bool _initialGuardianAlertsHandled = false;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>?
  _guardianAlertsNotifySub;

  final List<_NavItem> _navItems = const [
    _NavItem('Child', Icons.shield_outlined),
    _NavItem('Devices', Icons.videocam_outlined),
    _NavItem('History', Icons.route_outlined),
    _NavItem('Alerts', Icons.notifications_none_rounded),
    _NavItem('Profile', Icons.person_outline),
  ];

  // ─── Helpers ──────────────────────────────────────────────────

  String _normalizePhoneForLookup(String raw) {
    final cleaned = raw.trim().replaceAll(RegExp(r'\s+|-'), '');
    if (cleaned.startsWith('+')) return cleaned;
    if (cleaned.startsWith('09') && cleaned.length == 11) {
      return '+63${cleaned.substring(1)}';
    }
    if (cleaned.startsWith('639') && cleaned.length == 12) {
      return '+$cleaned';
    }
    return cleaned;
  }

  double? _toDouble(dynamic value) {
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value.trim());
    return null;
  }

  bool _isValidLatLng(double lat, double lng) {
    if (lat.abs() < 0.0001 && lng.abs() < 0.0001) return false;
    if (lat < -90 || lat > 90 || lng < -180 || lng > 180) return false;
    // Reject Manila demo seed and NMEA-misparse junk (e.g. 0.14, 1.39).
    if ((lat - 14.5995).abs() < 0.005 && (lng - 120.9842).abs() < 0.005) {
      return false;
    }
    if (lat < 4.0 || lat > 21.5 || lng < 116.0 || lng > 127.5) return false;
    return true;
  }

  LatLng? _coordinatesFromValues(dynamic latValue, dynamic lngValue) {
    final lat = _toDouble(latValue);
    final lng = _toDouble(lngValue);
    if (lat == null || lng == null) return null;
    if (!_isValidLatLng(lat, lng)) return null;
    return LatLng(lat, lng);
  }

  bool _isPlaceholderLocationText(String? raw) {
    final t = (raw ?? '').trim().toLowerCase();
    return t.isEmpty ||
        t == 'unknown' ||
        t == 'pending' ||
        t == 'location removed' ||
        t == 'location removed (issue fixed)' ||
        t == 'no sos location yet' ||
        t == '—' ||
        t == '-';
  }

  LatLng? _coordinatesFromText(String text) {
    if (_isPlaceholderLocationText(text)) return null;
    final match = RegExp(
      r'(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)',
    ).firstMatch(text);
    if (match == null) return null;
    final lat = double.tryParse(match.group(1) ?? '');
    final lng = double.tryParse(match.group(2) ?? '');
    if (lat == null || lng == null) return null;
    if (!_isValidLatLng(lat, lng)) return null;
    return LatLng(lat, lng);
  }

  /// Firestore doc id the ESP32 firmware PATCHes (`devices/{DEVICE_ID}`).
  String _firestoreDeviceListenDocId({
    required String logicalDeviceId,
    String? discoveredDocId,
    Map<String, dynamic>? deviceData,
  }) {
    final logical = (deviceData?['deviceId'] ?? logicalDeviceId)
        .toString()
        .trim();
    if (logical.startsWith('safewalk_device_')) return logical;
    if (discoveredDocId != null && discoveredDocId.trim().isNotEmpty) {
      return discoveredDocId.trim();
    }
    return logical;
  }

  bool _coordsEqual(LatLng? a, LatLng? b) {
    if (a == null && b == null) return true;
    if (a == null || b == null) return false;
  // ~0.1 m — map must refresh when Firestore/firmware moves a few meters.
  const eps = 1e-6;
    return (a.latitude - b.latitude).abs() < eps &&
        (a.longitude - b.longitude).abs() < eps;
  }

  LatLng? _extractDeviceCoordinates(Map<String, dynamic> data) {
    final candidates = <LatLng>[];

    // GeoPoint from firmware REST PATCH is authoritative when present.
    final coordinates = data['coordinates'];
    if (coordinates is GeoPoint) {
      if (_isValidLatLng(coordinates.latitude, coordinates.longitude)) {
        candidates.add(LatLng(coordinates.latitude, coordinates.longitude));
      }
    } else if (coordinates is Map) {
      final nested = _coordinatesFromValues(
        coordinates['latitude'] ?? coordinates['lat'],
        coordinates['longitude'] ?? coordinates['lng'] ?? coordinates['lon'],
      );
      if (nested != null) candidates.add(nested);
    }

    final direct = _coordinatesFromValues(
      data['latitude'] ?? data['lat'],
      data['longitude'] ?? data['lng'] ?? data['lon'],
    );
    if (direct != null) candidates.add(direct);

    final location = data['location'] ?? data['currentLocation'];
    if (location is GeoPoint) {
      if (_isValidLatLng(location.latitude, location.longitude)) {
        candidates.add(LatLng(location.latitude, location.longitude));
      }
    } else if (location is String) {
      final parsed = _coordinatesFromText(location);
      if (parsed != null) candidates.add(parsed);
    }

    final locationText = data['locationText'];
    if (locationText is String) {
      final parsedText = _coordinatesFromText(locationText);
      if (parsedText != null) candidates.add(parsedText);
    }

    if (candidates.isEmpty) return null;

    // When numeric lat/lng disagree with coordinates, trust the geopoint
    // (ESP32 writes both in one PATCH; stale duplicated fields break the pin).
      LatLng? geo;
    if (coordinates is GeoPoint &&
        _isValidLatLng(coordinates.latitude, coordinates.longitude)) {
      geo = LatLng(coordinates.latitude, coordinates.longitude);
    }
    if (geo != null && direct != null && !_isDefaultManila(geo) && !_isDefaultManila(direct)) {
      final d = ProximityCalculator.haversineMeters(
        lat1: geo.latitude,
        lon1: geo.longitude,
        lat2: direct.latitude,
        lon2: direct.longitude,
      );
      if (d > 25) return geo;
    }

    for (final c in candidates) {
      if (!_isDefaultManila(c)) return c;
    }
    return candidates.first;
  }

  /// SOS pin: alert coords first, then live/cached device coords.
  LatLng? _resolveSosMapPoint(Map<String, dynamic> alertData) {
    final fromAlert = _extractAlertCoordinates(alertData);
    if (fromAlert != null && !_isDefaultManila(fromAlert)) return fromAlert;

    final alertDeviceId = (alertData['deviceId'] ?? '').toString().trim();
    final activeDevice = _deviceId.trim();
    final deviceMatches = alertDeviceId.isEmpty ||
        activeDevice.isEmpty ||
        alertDeviceId == activeDevice ||
        alertDeviceId == (_latestDeviceDocData['deviceId'] ?? '').toString();

    if (deviceMatches) {
      final fromCache = _extractDeviceCoordinates(_latestDeviceDocData);
      if (fromCache != null && !_isDefaultManila(fromCache)) return fromCache;
      if (_childDeviceCoordinates != null &&
          !_isDefaultManila(_childDeviceCoordinates)) {
        return _childDeviceCoordinates;
      }
    }
    return fromAlert;
  }

  bool _isDefaultManila(LatLng? p) {
    if (p == null) return false;
    return (p.latitude - 14.5995).abs() < 0.005 &&
        (p.longitude - 120.9842).abs() < 0.005;
  }

  bool _isDeviceCancelledFalseAlarm(Map<String, dynamic> data) {
    final source =
        (data['cancellationSource'] ?? '').toString().toUpperCase().trim();
    return source == 'PHYSICAL_BUTTON_LONG_PRESS';
  }

  String _falseAlarmBannerLabel(Map<String, dynamic> data) {
    if (_isDeviceCancelledFalseAlarm(data)) {
      return 'FALSE ALARM — CANCELLED BY DEVICE';
    }
    return 'FALSE ALARM REPORTED (SAFE)';
  }

  String _falseAlarmBannerSnack(Map<String, dynamic> data) {
    if (_isDeviceCancelledFalseAlarm(data)) {
      final deviceId = (data['deviceId'] ?? '').toString().trim();
      return 'Device'
          '${deviceId.isEmpty ? '' : ' $deviceId'}'
          ': SOS button held 3+ seconds — this alert was cancelled as a false alarm.';
    }
    return 'Student reported this alert as a false alarm (miss-clicked device).';
  }

  LatLng? _extractAlertCoordinates(Map<String, dynamic> data) {
    // App-reported false alarms clear coords; device long-press cancel preserves them.
    if (data['locationCleared'] == true ||
        (data['status'] ?? '').toString().toLowerCase() == 'resolved') {
      return null;
    }

    final candidates = <LatLng>[];

    // Numeric fields first (string "pending" / "Location removed" are ignored).
    final direct = _coordinatesFromValues(
      data['latitude'] ?? data['lat'],
      data['longitude'] ?? data['lng'] ?? data['lon'],
    );
    if (direct != null) candidates.add(direct);

    final coordinates = data['coordinates'];
    if (coordinates is GeoPoint) {
      if (_isValidLatLng(coordinates.latitude, coordinates.longitude)) {
        candidates.add(LatLng(coordinates.latitude, coordinates.longitude));
      }
    } else if (coordinates is Map) {
      final nested = _coordinatesFromValues(
        coordinates['latitude'] ?? coordinates['lat'],
        coordinates['longitude'] ?? coordinates['lng'] ?? coordinates['lon'],
      );
      if (nested != null) candidates.add(nested);
    }

    final location = data['location'];
    if (location is GeoPoint) {
      if (_isValidLatLng(location.latitude, location.longitude)) {
        candidates.add(LatLng(location.latitude, location.longitude));
      }
    } else if (location is String) {
      final fromTxt = _coordinatesFromText(location);
      if (fromTxt != null) candidates.add(fromTxt);
    }

    LatLng? rawAlertPoint;
    for (final c in candidates) {
      if (!_isDefaultManila(c)) {
        rawAlertPoint = c;
        break;
      }
    }

    final locationSource =
        (data['locationSource'] ?? '').toString().toLowerCase();
    final triggeredBy = (data['triggeredBy'] ?? '').toString().toLowerCase();
    final alertStudentUid =
        (data['studentUid'] ?? data['uid'] ?? '').toString().trim();
    final alertDeviceId = (data['deviceId'] ?? '').toString().trim();
    final activeDevice = _deviceId.trim();
    final isThisChild = alertStudentUid.isEmpty ||
        alertStudentUid == _childUid ||
        (alertDeviceId.isNotEmpty &&
            activeDevice.isNotEmpty &&
            alertDeviceId == activeDevice);
    final phonePoint = isThisChild ? _childDeviceCoordinates : null;
    final phoneValid =
        phonePoint != null && !_isDefaultManila(phonePoint);

    // Firmware writes FRESH_GPS / LBS_APPROXIMATE; older docs use device_gps /
    // device_lbs. Treat real satellite fixes as authoritative device pins.
    final isFreshDeviceGps = locationSource == 'device_gps' ||
        locationSource == 'fresh_gps' ||
        locationSource == 'gps';
    final isApproximateDeviceFix = locationSource == 'device_lbs' ||
        locationSource == 'lbs_approximate' ||
        locationSource == 'last_known' ||
        locationSource == 'none';
    if (isApproximateDeviceFix && phoneValid) {
      return phonePoint;
    }
    if (locationSource.startsWith('phone_gps') && rawAlertPoint != null) {
      return rawAlertPoint;
    }
    if (rawAlertPoint != null &&
        (isFreshDeviceGps || triggeredBy == 'iot_device')) {
      return rawAlertPoint;
    }
    if (phoneValid) return phonePoint;
    if (rawAlertPoint != null) return rawAlertPoint;
    return candidates.isNotEmpty ? candidates.first : phonePoint;
  }

  Future<Uint8List> _buildSosMarkerBytes({
    int size = 96,
    Color color = const Color(0xFFE5192B),
  }) async {
    final markerSize = size.toDouble();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(
      recorder,
      Rect.fromLTWH(0, 0, markerSize, markerSize),
    );

    final center = Offset(markerSize / 2, markerSize * 0.36);
    final topRadius = markerSize * 0.28;
    final bodyColor = color;
    final shadowPaint = Paint()
      ..color = Colors.black.withValues(alpha: 0.22)
      ..style = PaintingStyle.fill;
    final pinPaint = Paint()
      ..color = bodyColor
      ..style = PaintingStyle.fill;
    final borderPaint = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = markerSize * 0.04;

    final shadowPath = Path()
      ..moveTo(center.dx, markerSize * 0.98)
      ..lineTo(center.dx - topRadius * 0.68, center.dy + topRadius * 0.60)
      ..lineTo(center.dx + topRadius * 0.68, center.dy + topRadius * 0.60)
      ..close();
    canvas.drawCircle(
      Offset(center.dx, center.dy + markerSize * 0.02),
      topRadius,
      shadowPaint,
    );
    canvas.drawPath(shadowPath, shadowPaint);

    final pinPath = Path()
      ..moveTo(center.dx, markerSize * 0.96)
      ..lineTo(center.dx - topRadius * 0.65, center.dy + topRadius * 0.55)
      ..lineTo(center.dx + topRadius * 0.65, center.dy + topRadius * 0.55)
      ..close();
    canvas.drawCircle(center, topRadius, pinPaint);
    canvas.drawPath(pinPath, pinPaint);
    canvas.drawCircle(center, topRadius, borderPaint);
    canvas.drawCircle(center, topRadius * 0.44, Paint()..color = Colors.white);

    final picture = recorder.endRecording();
    final image = await picture.toImage(size, size);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    if (bytes == null) {
      return Uint8List(0);
    }
    return bytes.buffer.asUint8List();
  }

  Future<void> _prepareMapMarkers() async {
    try {
      final red = await _buildSosMarkerBytes(color: const Color(0xFFE5192B));
      final orange = await _buildSosMarkerBytes(color: const Color(0xFFF97316));
      final violet = await _buildSosMarkerBytes(color: const Color(0xFF7C3AED));
      final dark = await _buildSosMarkerBytes(color: const Color(0xFF111827));
      if (!mounted) return;
      setState(() {
        if (red.isNotEmpty) {
          _sosMarkerIcon = BitmapDescriptor.bytes(red, width: 38, height: 38);
        }
        if (orange.isNotEmpty) {
          _ackMarkerIcon = BitmapDescriptor.bytes(orange, width: 38, height: 38);
        }
        if (violet.isNotEmpty) {
          _unresolvedMarkerIcon = BitmapDescriptor.bytes(
            violet,
            width: 38,
            height: 38,
          );
        }
        if (dark.isNotEmpty) {
          _respondedMarkerIcon = BitmapDescriptor.bytes(
            dark,
            width: 38,
            height: 38,
          );
        }
      });
    } catch (_) {}
  }

  bool _isOpenSosStatus(String status) {
    return status == 'active' ||
        status == 'verifying_speech' ||
        status == 'responded' ||
        status == 'acknowledged' ||
        status == 'not_resolved';
  }

  String _stableStudentKey(Map<String, dynamic> data) {
    final deviceId = (data['deviceId'] ?? '').toString().trim();
    if (deviceId.isNotEmpty && deviceId != 'Not linked') return deviceId;
    final uid = (data['studentUid'] ?? data['uid'] ?? '').toString().trim();
    return uid;
  }

  int _alertTimeMs(Map<String, dynamic> data) {
    final ts = data['timestamp'];
    if (ts is Timestamp) return ts.millisecondsSinceEpoch;
    final client = data['clientTimestamp'];
    if (client is Timestamp) return client.millisecondsSinceEpoch;
    return 0;
  }

  bool _alertIsSelectedChild(Map<String, dynamic> data) {
    final uid = (data['studentUid'] ?? data['uid'] ?? '').toString().trim();
    final deviceId = (data['deviceId'] ?? '').toString().trim();
    if (_childUid.isNotEmpty && uid == _childUid) return true;
    if (_deviceId.isNotEmpty &&
        _deviceId != 'Not linked' &&
        deviceId == _deviceId) {
      return true;
    }
    return false;
  }

  BitmapDescriptor _markerIconForStatus(String status) {
    if (status == 'responded') {
      return _respondedMarkerIcon ??
          BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueAzure);
    }
    if (status == 'acknowledged') {
      return _ackMarkerIcon ??
          BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueOrange);
    }
    if (status == 'not_resolved') {
      return _unresolvedMarkerIcon ??
          BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueViolet);
    }
    return _sosMarkerIcon ??
        BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueRed);
  }

  String _formatTimestamp(Timestamp? ts) {
    if (ts == null) return 'Unknown time';
    var dt = ts.toDate().toLocal();
    // Correct year 2070 or corrupted modem RTC default epoch (1970 mapped to 2070):
    if (dt.year >= 2070 || dt.year < 2024) {
      final now = DateTime.now();
      dt = DateTime(now.year, now.month, now.day, dt.hour, dt.minute);
    }
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final h = dt.hour.toString().padLeft(2, '0');
    final min = dt.minute.toString().padLeft(2, '0');
    return '$m/$d/${dt.year} $h:$min';
  }

  String _formatCoordinateValue(LatLng? value) {
    if (value == null) return 'No SOS location yet';
    return '${value.latitude.toStringAsFixed(6)}, ${value.longitude.toStringAsFixed(6)}';
  }

  Map<String, String> get _linkedStudentNamesByUid {
    final map = <String, String>{};
    for (final student in _linkedStudents) {
      final uid = student.uid.trim();
      if (uid.isEmpty) continue;
      map[uid] = student.name.trim().isEmpty ? 'Student' : student.name.trim();
    }
    return map;
  }

  bool _looksLikeDeviceLabel(String name) {
    final n = name.trim().toLowerCase();
    return n.isEmpty ||
        n.contains('lilygo') ||
        n.contains('tracker') ||
        n == 'safewalk_device_001' ||
        n.startsWith('emergency device');
  }

  String _resolveStudentNameFromAlert(
    Map<String, dynamic> data, {
    required Map<String, String> linkedNameByUid,
  }) {
    final explicit = (data['fullName'] ?? data['studentName'] ?? '')
        .toString()
        .trim();
    final uid = (data['uid'] ?? data['studentUid'] ?? '').toString().trim();
    final deviceId = (data['deviceId'] ?? '').toString().trim();

    // Prefer linked child name over firmware device labels like "LilyGo Tracker 001".
    for (final child in _linkedStudents) {
      if ((uid.isNotEmpty && child.uid == uid) ||
          (deviceId.isNotEmpty &&
              child.deviceId.isNotEmpty &&
              child.deviceId == deviceId) ||
          (uid.isNotEmpty &&
              child.deviceId.isNotEmpty &&
              child.deviceId == uid)) {
        if (child.name.trim().isNotEmpty) return child.name;
      }
    }
    if (uid.isNotEmpty &&
        linkedNameByUid[uid] != null &&
        linkedNameByUid[uid]!.trim().isNotEmpty) {
      return linkedNameByUid[uid]!;
    }
    if (explicit.isNotEmpty && !_looksLikeDeviceLabel(explicit)) {
      return explicit;
    }
    if (_childName.trim().isNotEmpty && !_looksLikeDeviceLabel(_childName)) {
      return _childName;
    }
    return explicit.isNotEmpty ? explicit : 'Student';
  }

  Future<void> _switchActiveChild(String childUid) async {
    final targetUid = childUid.trim();
    if (targetUid.isEmpty || targetUid == _childUid) return;
    try {
      await _loadChildData(targetUid);
      final uid = FirebaseAuth.instance.currentUser?.uid;
      if (uid != null) {
        await _firestore.collection('user_settings').doc(uid).set({
          'childUid': targetUid,
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      }
    } catch (e) {
      _showActionSnack('Failed to switch child: $e', isError: true);
    }
  }

  void _showActionSnack(String label, {bool isError = false}) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          label,
          style: const TextStyle(fontFamily: _bf, letterSpacing: 0.5),
        ),
        backgroundColor: isError ? Colors.red.shade700 : AppColors.green,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    );
  }

  /// High-accuracy phone GPS → linked device + open SOS alerts (exact “where I am”).
  Future<void> _pinDeviceToMyExactGps({bool quiet = false}) async {
    final deviceId = _deviceId.trim();
    if (deviceId.isEmpty ||
        deviceId == 'Not linked' ||
        deviceId.startsWith('Student Device')) {
      if (!quiet) {
        _showActionSnack('No Safewalk device selected.', isError: true);
      }
      return;
    }
    final parentUid = _parentUid.trim().isNotEmpty
        ? _parentUid.trim()
        : (FirebaseAuth.instance.currentUser?.uid ?? '');
    if (parentUid.isEmpty) {
      if (!quiet) {
        _showActionSnack('Not signed in as parent.', isError: true);
      }
      return;
    }

    if (!quiet) _showActionSnack('Getting your exact GPS…');
    try {
      final pin = await _parentDeviceService.pinExactPhoneGps(
        parentUid: parentUid,
        deviceId: deviceId,
      );
      final point = LatLng(pin.lat, pin.lng);
      final label =
          '${point.latitude.toStringAsFixed(6)}, ${point.longitude.toStringAsFixed(6)}';
      if (!mounted) return;
      setState(() {
        _childDeviceCoordinates = point;
        _childGpsAvailable = true;
        _deviceLocation = '$label · PHONE GPS';
        _childLocationSource = 'phone_gps_exact';
        _childLastLocationUpdate = DateTime.now();
        _childLocationRevision++;
        _childAccuracyMeters = pin.accuracyMeters;
        _deviceStatus = 'active';
        _latestDeviceDocData = {
          ..._latestDeviceDocData,
          'location': label,
          'latitude': point.latitude,
          'longitude': point.longitude,
          'coordinates': GeoPoint(point.latitude, point.longitude),
          'locationSource': 'phone_gps_exact',
          'accuracyMeters': pin.accuracyMeters,
          'locationCleared': false,
        };
      });
      _autoPinnedLbsDeviceIds.add(deviceId);
      _showActionSnack(
        quiet
            ? 'Replaced approximate LBS with your exact GPS (±${pin.accuracyMeters.round()}m).'
            : 'Device pinned to your exact GPS ($label, ±${pin.accuracyMeters.round()}m).',
      );
      if (_childUid.isNotEmpty) {
        unawaited(_loadChildData(_childUid));
      }
    } catch (e) {
      if (!quiet) {
        _showActionSnack(
          e.toString().replaceFirst('Bad state: ', ''),
          isError: true,
        );
      } else {
        debugPrint('Auto pin phone GPS skipped: $e');
      }
    }
  }

  /// Auto-pin disabled: parent GPS must never become the child's live pin.
  /// Keep method so call sites compile if reintroduced; manual pin still works.
  void _maybeAutoPinLbsWithPhoneGps(Map<String, dynamic>? deviceData) {
    return;
  }

  /// Clears `phone_gps_exact` so the map follows the Safewalk device again.
  Future<void> _useLiveSafewalkDeviceGps({bool quiet = false}) async {
    final deviceId = _deviceId.trim();
    if (deviceId.isEmpty ||
        deviceId == 'Not linked' ||
        deviceId.startsWith('Student Device')) {
      if (!quiet) {
        _showActionSnack('No Safewalk device selected.', isError: true);
      }
      return;
    }
    final parentUid = _parentUid.trim().isNotEmpty
        ? _parentUid.trim()
        : (FirebaseAuth.instance.currentUser?.uid ?? '');
    if (parentUid.isEmpty) {
      if (!quiet) {
        _showActionSnack('Not signed in as parent.', isError: true);
      }
      return;
    }
    try {
      await _parentDeviceService.clearPhoneGpsPinForLiveTracking(
        parentUid: parentUid,
        deviceId: deviceId,
      );
      if (!mounted) return;
      setState(() {
        _childLocationSource = 'awaiting_device_gps';
        _childLocationRevision++;
        _latestDeviceDocData = {
          ..._latestDeviceDocData,
          'locationSource': 'awaiting_device_gps',
        };
      });
      if (!quiet) {
        _showActionSnack(
          'Live tracker mode on — Aya\'s pin will move when the device sends GPS.',
        );
      }
      if (_childUid.isNotEmpty) {
        unawaited(_loadChildData(_childUid));
      }
    } catch (e) {
      if (!quiet) {
        _showActionSnack(
          e.toString().replaceFirst('Bad state: ', ''),
          isError: true,
        );
      } else {
        debugPrint('[LIVE TRACKING] Auto-clear parent pin failed: $e');
      }
    }
  }

  Future<void> _acknowledgeAlert(String alertId) async {
    final uid = FirebaseAuth.instance.currentUser?.uid ?? '';
    try {
      if (mounted) {
        setState(() => _actionFocusAlertId = alertId.trim());
      } else {
        _actionFocusAlertId = alertId.trim();
      }
      await _firestore.collection('emergency_alerts').doc(alertId).set({
        'status': 'acknowledged',
        'ackBy': uid,
        'ackAt': FieldValue.serverTimestamp(),
        'locationCleared': false,
      }, SetOptions(merge: true));
      _showActionSnack('Alert acknowledged. Marker is now orange.');
    } catch (e) {
      if (mounted && _actionFocusAlertId == alertId.trim()) {
        setState(() => _actionFocusAlertId = '');
      }
      _showActionSnack('Failed to acknowledge alert: $e', isError: true);
    }
  }

  Future<void> _markAlertNotResolved(String alertId) async {
    final uid = FirebaseAuth.instance.currentUser?.uid ?? '';
    try {
      if (mounted) {
        setState(() => _actionFocusAlertId = alertId.trim());
      } else {
        _actionFocusAlertId = alertId.trim();
      }
      await _firestore.collection('emergency_alerts').doc(alertId).set({
        'status': 'not_resolved',
        'notResolvedBy': uid,
        'notResolvedAt': FieldValue.serverTimestamp(),
        'locationCleared': false,
      }, SetOptions(merge: true));
      _showActionSnack('Student not found yet. Marker is now violet.');
    } catch (e) {
      _showActionSnack('Failed to update alert: $e', isError: true);
    }
  }

  Future<void> _resolveAlertDone(String alertId) async {
    final uid = FirebaseAuth.instance.currentUser?.uid ?? '';
    try {
      await _firestore.collection('emergency_alerts').doc(alertId).set({
        'status': 'resolved',
        'resolvedBy': uid,
        'resolvedAt': FieldValue.serverTimestamp(),
        'locationCleared': true,
        'location': 'Location removed',
        'coordinates': FieldValue.delete(),
        'latitude': FieldValue.delete(),
        'longitude': FieldValue.delete(),
        'lat': FieldValue.delete(),
        'lng': FieldValue.delete(),
        'lon': FieldValue.delete(),
      }, SetOptions(merge: true));
      if (mounted && _actionFocusAlertId == alertId.trim()) {
        setState(() => _actionFocusAlertId = '');
      } else if (_actionFocusAlertId == alertId.trim()) {
        _actionFocusAlertId = '';
      }
      _showActionSnack('Done. Location marker removed from the map.');
    } catch (e) {
      _showActionSnack('Failed to resolve alert: $e', isError: true);
    }
  }

  /// Lower = higher in the alert list. Focused card stays put after Acknowledge.
  int _alertActionSortRank(String status, String alertId) {
    final id = alertId.trim();
    if (_actionFocusAlertId.isNotEmpty && id == _actionFocusAlertId) return -1;
    final s = status.toLowerCase().trim();
    if (s == 'active' || s == 'verifying_speech') return 0;
    if (s == 'acknowledged' || s == 'not_resolved' || s == 'responded') {
      return 1;
    }
    return 2;
  }

  void _sortGuardianAlertDocs(
    List<QueryDocumentSnapshot<Map<String, dynamic>>> docs,
  ) {
    docs.sort((a, b) {
      final aData = a.data();
      final bData = b.data();
      final aRank = _alertActionSortRank(
        (aData['status'] ?? '').toString(),
        a.id,
      );
      final bRank = _alertActionSortRank(
        (bData['status'] ?? '').toString(),
        b.id,
      );
      if (aRank != bRank) return aRank.compareTo(bRank);
      final aTs = aData['timestamp'] as Timestamp?;
      final bTs = bData['timestamp'] as Timestamp?;
      return (bTs?.millisecondsSinceEpoch ?? 0).compareTo(
        aTs?.millisecondsSinceEpoch ?? 0,
      );
    });
  }

  Widget _buildAlertStatusActions(String alertId, String status) {
    final normalized = status.toLowerCase().trim();
    final isActive =
        normalized == 'active' || normalized == 'verifying_speech';

    // Same fixed bar height for every state so ACKNOWLEDGE does not push the
    // card down when it swaps to DONE + NOT RESOLVED.
    const barHeight = 40.0;

    if (isActive) {
      return SizedBox(
        width: double.infinity,
        height: barHeight,
        child: _buildFullWidthStatusButton(
          label: 'ACKNOWLEDGE',
          color: AppColors.green,
          onTap: () => _acknowledgeAlert(alertId),
        ),
      );
    }
    if (normalized == 'acknowledged') {
      return SizedBox(
        width: double.infinity,
        height: barHeight,
        child: Row(
          children: [
            Expanded(
              child: _buildFullWidthStatusButton(
                label: 'DONE',
                color: const Color(0xFFCB392B),
                onTap: () => _resolveAlertDone(alertId),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _buildFullWidthStatusButton(
                label: 'NOT RESOLVED',
                color: const Color(0xFF6D28D9),
                onTap: () => _markAlertNotResolved(alertId),
              ),
            ),
          ],
        ),
      );
    }
    if (normalized == 'not_resolved' || normalized == 'responded') {
      return SizedBox(
        width: double.infinity,
        height: barHeight,
        child: _buildFullWidthStatusButton(
          label: 'DONE',
          color: const Color(0xFFCB392B),
          onTap: () => _resolveAlertDone(alertId),
        ),
      );
    }
    return const SizedBox.shrink();
  }

  Widget _buildFullWidthStatusButton({
    required String label,
    required Color color,
    required VoidCallback onTap,
  }) {
    return Material(
      color: color,
      borderRadius: BorderRadius.circular(8),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: AppColors.gold.withValues(alpha: 0.4)),
          ),
          child: Center(
            child: Text(
              label,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontFamily: _bf,
                color: Colors.white,
                letterSpacing: 2,
                fontSize: 10,
                height: 1.0,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildWebMapFallback({required String contextLabel}) {
    return Container(
      color: const Color(0xFF830C0C),
      padding: const EdgeInsets.all(14),
      alignment: Alignment.centerLeft,
      child: Text(
        'Google Maps is not ready on Web.\n'
        'Set your API key in web/index.html and reload.\n'
        'Context: $contextLabel',
        style: const TextStyle(
          fontFamily: _bf,
          color: Color(0xFFFFF1B8),
          fontSize: 12,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  // ─── Data Loading ──────────────────────────────────────────────

  @override
  void initState() {
    super.initState();
    _prepareMapMarkers();
    _loadDashboard(); // starts alert notifications after linked students load
  }

  @override
  void dispose() {
    _childUserStreamSub?.cancel();
    _childDeviceStreamSub?.cancel();
    _guardianAlertsNotifySub?.cancel();
    _profileNameCtrl.dispose();
    _profilePhoneCtrl.dispose();
    _profileSecondaryPhoneCtrl.dispose();
    _inviteStudentUidCtrl.dispose();
    _inviteStudentPhoneCtrl.dispose();
    super.dispose();
  }

  void _subscribeToGuardianAlertNotifications() {
    _guardianAlertsNotifySub?.cancel();
    final parentUid = FirebaseAuth.instance.currentUser?.uid ?? '';
    _guardianAlertsNotifySub = _guardianAlertStream(parentUid, const [])
        ?.listen((snapshot) {
      if (!mounted) return;
      final matching = snapshot.docs.where((doc) {
        final data = doc.data();
        final type = (data['type'] ?? '').toString().toLowerCase();
        final status = (data['status'] ?? '').toString().toLowerCase();
        final isEmergency = type == 'sos' ||
            type == 'voice_help' ||
            type == 'emergency';
        final isOpen = status == 'active' || status == 'verifying_speech';
        return isEmergency && isOpen && _doesAlertMatchParent(data);
      }).toList();

      if (!_initialGuardianAlertsHandled) {
        _initialGuardianAlertsHandled = true;
        for (final doc in matching) {
          _notifiedAlertIds.add(doc.id);
        }
        if (_alertsEnabled && matching.isNotEmpty) {
          final data = matching.first.data();
          final msg =
              (data['message'] ?? 'Emergency SOS active!').toString();
          _showActionSnack('ACTIVE EMERGENCY ALERT: $msg', isError: true);
        }
        return;
      }

      for (final doc in matching) {
        if (_notifiedAlertIds.contains(doc.id)) continue;
        _notifiedAlertIds.add(doc.id);
        if (!_alertsEnabled) continue;
        final data = doc.data();
        final msg =
            (data['message'] ?? 'Emergency SOS triggered!').toString();
        _showActionSnack('NEW EMERGENCY ALERT: $msg', isError: true);
      }
    }, onError: (Object e) {
      debugPrint('Parent guardian alert notify stream error: $e');
    });
  }

  Future<void> _loadDashboard() async {
    final currentUser = FirebaseAuth.instance.currentUser;
    if (currentUser == null) {
      if (!mounted) return;
      setState(() => _isLoading = false);
      return;
    }
    try {
      final parentDoc = await _firestore
          .collection('users')
          .doc(currentUser.uid)
          .get();
      final settingsDoc = await _firestore
          .collection('user_settings')
          .doc(currentUser.uid)
          .get();
      final parentData = parentDoc.data() ?? <String, dynamic>{};
      final parentPhone = (parentData['phoneNumber'] ?? '').toString();
      final secondaryPhone =
          (parentData['secondaryPhoneNumber'] ?? '').toString();
      if (!mounted) return;
      setState(() {
        _parentUid = currentUser.uid;
        _parentName = (parentData['fullName'] ?? 'Parent').toString();
        _parentEmail = (parentData['email'] ?? '').toString();
        _parentPhone = parentPhone;
        _parentSecondaryPhone = secondaryPhone;
        _avatarMood = (parentData['avatarMood'] ?? 'happy').toString();
        _alertsEnabled =
            (settingsDoc.data()?['alertsEnabled'] as bool?) ?? true;
        _smsAlertsEnabled =
            (settingsDoc.data()?['smsAlertsEnabled'] as bool?) ?? true;
        _emailAlertsEnabled =
            (settingsDoc.data()?['emailAlertsEnabled'] as bool?) ?? true;
      });

      // Parent-only: children come ONLY from active device assignments.
      // Legacy student-account links (e.g. old "John") are ignored.
      final linkedStudents = await _fetchLinkedStudents(
        parentUid: currentUser.uid,
      );
      if (!mounted) return;
      setState(() => _linkedStudents = linkedStudents);

      String configuredChildUid = (settingsDoc.data()?['childUid'] ?? '')
          .toString()
          .trim();
      // Ignore saved student-account UIDs — only device: keys are valid now.
      final hasConfiguredChild = configuredChildUid.startsWith('device:') &&
          linkedStudents.any((child) => child.uid == configuredChildUid);
      if (!hasConfiguredChild) {
        configuredChildUid = linkedStudents.isNotEmpty
            ? linkedStudents.first.uid
            : '';
      }

      if (configuredChildUid.isNotEmpty) {
        await _loadChildData(configuredChildUid);
      } else if (mounted) {
        setState(() {
          _childUid = '';
          _childName = 'Child';
          _childPhone = '';
          _childRoute = AppConfig.defaultRouteLabel.isEmpty
              ? 'Not set'
              : AppConfig.defaultRouteLabel;
          _childSessionActive = false;
          _childDistanceKm = 0;
          _deviceId = 'Not linked';
          _deviceName = 'No linked device';
          _deviceLocation = 'Unknown';
          _deviceStatus = 'offline';
          _deviceLastSeen = null;
          _childDeviceCoordinates = null;
          _childLastLocationUpdate = null;
          _childAccuracyMeters = null;
          _childLocationSharingEnabled = true;
          _childGpsAvailable = false;
          _childLocationAgeLabel = '';
          _childLocationSource = 'none';
          _childLocationRevision = 0;
        });
      }

      // Start after links/parentUid are loaded so HELP/SOS alerts match.
      if (mounted) {
        _subscribeToGuardianAlertNotifications();
      }
    } catch (e) {
      _showActionSnack('Failed to load parent dashboard: $e', isError: true);
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  /// Children for this parent = active Safewalk devices only (`device:<id>`).
  /// Old student-account links are intentionally not loaded.
  Future<List<_LinkedStudent>> _fetchLinkedStudents({
    required String parentUid,
  }) async {
    if (parentUid.trim().isEmpty) return const [];

    final uniqueByDevice = <String, _LinkedStudent>{};

    final assignments = await _firestore
        .collection('parent_device_assignments')
        .where('parentUid', isEqualTo: parentUid)
        .limit(100)
        .get();
    for (final doc in assignments.docs) {
      final data = doc.data();
      final reg = (data['registrationStatus'] ?? '')
          .toString()
          .toLowerCase();
      if (data['isActive'] == false ||
          reg == 'unpaired' ||
          reg == 'deactivated' ||
          reg == 'rejected') {
        continue;
      }
      final active = data['isActive'] == true ||
          reg == 'active' ||
          reg == 'approved';
      if (!active) continue;
      final deviceId = (data['deviceId'] ?? '').toString().trim();
      if (deviceId.isEmpty) continue;
      final key = 'device:$deviceId';
      final name =
          (data['childName'] ?? data['studentName'] ?? data['deviceName'] ?? 'Child')
              .toString()
              .trim();
      uniqueByDevice[deviceId] = _LinkedStudent(
        uid: key,
        name: name.isEmpty ? 'Child' : name,
        phone: '',
        deviceId: deviceId,
      );
    }

    final result = uniqueByDevice.values.toList()
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return result;
  }

  Future<void> _sendStudentInvitation({required String studentUid}) async {
    final parentUid = FirebaseAuth.instance.currentUser?.uid;
    if (parentUid == null) {
      _showActionSnack('Please login again.', isError: true);
      return;
    }

    final targetUid = studentUid.trim();
    if (targetUid.isEmpty) {
      _showActionSnack('Enter a Student UID or phone number.', isError: true);
      return;
    }

    final studentDoc = await _firestore
        .collection('users')
        .doc(targetUid)
        .get();
    if (!studentDoc.exists) {
      _showActionSnack('Student account not found.', isError: true);
      return;
    }
    final role = (studentDoc.data()?['role'] ?? '').toString().toLowerCase();
    if (role != 'student') {
      _showActionSnack('That UID is not a student account.', isError: true);
      return;
    }

    final linkId = RelationshipService.linkDocId(parentUid, targetUid);
    final linkDoc = await _firestore
        .collection('parent_student_links')
        .doc(linkId)
        .get();
    final linkStatus = (linkDoc.data()?['status'] ?? 'accepted')
        .toString()
        .toLowerCase();
    if (linkDoc.exists && linkStatus == 'accepted') {
      _showActionSnack('Student is already linked to your account.');
      return;
    }

    final inviteDoc = await _firestore
        .collection('parent_student_invitations')
        .doc(linkId)
        .get();
    final inviteStatus =
        (inviteDoc.data()?['status'] ?? '').toString().toLowerCase();
    if (inviteDoc.exists && inviteStatus == 'pending') {
      _showActionSnack('Invitation already pending for this student.');
      return;
    }

    final studentData = studentDoc.data() ?? <String, dynamic>{};
    final studentName = (studentData['fullName'] ?? 'Student').toString();
    final studentPhone = (studentData['phoneNumber'] ?? '').toString();
    final parentPhone = _parentPhone.trim();

    await _firestore.collection('parent_student_invitations').doc(linkId).set({
      'parentUid': parentUid,
      'parentName': _parentName.trim(),
      'parentPhone': parentPhone,
      'parentPhoneNormalized': _normalizePhoneForLookup(parentPhone),
      'studentUid': targetUid,
      'studentName': studentName,
      'studentPhone': studentPhone,
      'studentPhoneNormalized': _normalizePhoneForLookup(studentPhone),
      'status': 'pending',
      'createdAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));

    _showActionSnack('Invitation sent to $studentName.');
  }

  Future<void> _handleSendInvitationInProfile() async {
    final enteredUid = _inviteStudentUidCtrl.text.trim();
    final enteredPhone = _inviteStudentPhoneCtrl.text.trim();
    if (enteredUid.isEmpty && enteredPhone.isEmpty) {
      _showActionSnack('Enter a valid student UID or phone number.', isError: true);
      return;
    }

    if (enteredPhone.isNotEmpty && !GuardianPhone.isValid(enteredPhone)) {
      _showActionSnack('Enter a valid student phone number.', isError: true);
      return;
    }
    setState(() => _isSendingInvite = true);
    try {
      String targetUid = enteredUid;
      if (targetUid.isEmpty && enteredPhone.isNotEmpty) {
        targetUid = await _resolveStudentUidFromPhone(enteredPhone);
      }

      if (targetUid.isEmpty) {
        _showActionSnack('Student account not found with that phone number.', isError: true);
        return;
      }

      await _sendStudentInvitation(studentUid: targetUid);
      _inviteStudentUidCtrl.clear();
      _inviteStudentPhoneCtrl.clear();
      await _loadDashboard();
    } finally {
      if (mounted) {
        setState(() => _isSendingInvite = false);
      }
    }
  }

  DateTime? _asLocalDateTime(dynamic value) {
    if (value is Timestamp) return value.toDate().toLocal();
    if (value is DateTime) return value.toLocal();
    if (value is String) {
      final parsed = DateTime.tryParse(value.trim());
      return parsed?.toLocal();
    }
    return null;
  }

  String _normalizeLocationSource(dynamic raw) {
    return (raw ?? '').toString().trim().toLowerCase();
  }

  /// True satellite / device GNSS only — never parent phone pins.
  bool _isSatelliteGpsSource(String source) {
    return source == 'fresh_gps' ||
        source == 'device_gps' ||
        source == 'gps';
  }

  /// Online from recent heartbeat (lastSeen), not from a stale status string.
  bool _isDeviceCommunicating([Map<String, dynamic>? deviceData]) {
    final data = deviceData ?? _latestDeviceDocData;
    final beat = _asLocalDateTime(
      data['lastSeen'] ?? data['updatedAt'] ?? _deviceLastSeen,
    );
    if (beat == null) return false;
    // Wrong modem years are not live presence (matches ManagedDevice).
    if (beat.toUtc().isBefore(DateTime.utc(2026, 1, 1))) return false;
    final age = DateTime.now().difference(beat);
    if (age.isNegative) return true;
    return age.inSeconds <= AppConfig.deviceOnlineTimeoutSeconds;
  }

  bool _isApproximateLbsSource(String source) {
    return source == 'lbs_approximate' ||
        source == 'device_lbs' ||
        source == 'lbs' ||
        source == 'cellular' ||
        source == 'cell';
  }

  double? _readAccuracyMeters(Map<String, dynamic>? data) {
    if (data == null) return null;
    final raw = data['accuracyMeters'] ??
        data['accuracy'] ??
        data['gpsAccuracy'] ??
        data['hdop'];
    if (raw is num && raw.toDouble().isFinite && raw.toDouble() > 0) {
      return raw.toDouble();
    }
    if (raw is String) {
      final parsed = double.tryParse(raw.trim());
      if (parsed != null && parsed.isFinite && parsed > 0) return parsed;
    }
    return null;
  }

  /// Pick the most accurate live child fix.
  ///
  /// Priority:
  /// 1. Fresh device satellite GPS — only when lastGps* stamps are fresh
  ///    (never lastSeen/heartbeat alone).
  /// 2. Fresh student phone GPS when sharing is on.
  /// 3. When both are fresh, prefer the newer stamp (person vs tracker).
  /// 4. Stale last-known device / phone / LBS — labeled, never as LIVE.
  /// Never prefer cellular LBS over a real GPS fix — LBS snaps to towers.
  ({
    LatLng? coords,
    String source,
    DateTime? updatedAt,
    bool fromStudentPhone,
    double? accuracyMeters,
  }) _resolveBestChildLocation({
    required Map<String, dynamic> childData,
    Map<String, dynamic>? deviceData,
  }) {
    final deviceCoords =
        deviceData == null ? null : _extractDeviceCoordinates(deviceData);
    final studentCoords = _extractDeviceCoordinates(childData);

    final deviceValid =
        deviceCoords != null && !_isDefaultManila(deviceCoords);
    final studentValid =
        studentCoords != null && !_isDefaultManila(studentCoords);

    final deviceSource = _normalizeLocationSource(
      deviceData?['locationSource'] ?? deviceData?['gpsSource'],
    );
    final studentSource = _normalizeLocationSource(
      childData['locationSource'] ?? childData['gpsSource'],
    );
    final sharingEnabled = childData['locationSharingEnabled'] != false;
    final deviceAccuracy = _readAccuracyMeters(deviceData);
    final studentAccuracy = _readAccuracyMeters(childData);

    // GPS freshness stamps only — NEVER lastSeen/updatedAt from heartbeats.
    // Heartbeats refresh presence without moving coordinates and caused the
    // parent/child "same place but far apart" LIVE mismatch.
    DateTime? deviceUpdated = _asLocalDateTime(
      deviceData?['lastGpsServerAt'] ??
          deviceData?['lastGpsUpdate'] ??
          deviceData?['lastLocationUpdate'] ??
          deviceData?['gpsTimestamp'],
    );
    if (deviceUpdated != null &&
        deviceUpdated.toUtc().isBefore(DateTime.utc(2026, 1, 1))) {
      deviceUpdated = null;
    }
    final studentUpdated = _asLocalDateTime(
      childData['lastGpsServerAt'] ??
          childData['lastGpsUpdate'] ??
          childData['lastLocationUpdate'],
    );

    bool isFresh(DateTime? ts, {Duration maxAge = const Duration(minutes: 3)}) {
      if (ts == null) return false;
      final age = DateTime.now().difference(ts);
      if (age.isNegative) return true;
      return age <= maxAge;
    }

    final deviceIsSatellite = deviceValid &&
        (_isSatelliteGpsSource(deviceSource) ||
            ((deviceSource.isEmpty || deviceSource == 'none') &&
                deviceUpdated != null));
    final deviceIsFreshSatellite = deviceIsSatellite &&
        !_isApproximateLbsSource(deviceSource) &&
        isFresh(deviceUpdated);
    final deviceIsLbs =
        deviceValid && _isApproximateLbsSource(deviceSource);
    final deviceIsParentPin =
        deviceValid && deviceSource == 'phone_gps_exact';
    final deviceNoGpsFix = deviceSource == 'no_gps_fix' ||
        deviceSource == 'awaiting_device_gps' ||
        _normalizeLocationSource(deviceData?['gpsFixStatus']) == 'no_fix';

    final studentIsPhone = studentValid &&
        sharingEnabled &&
        (studentSource.startsWith('phone_gps') ||
            studentSource.isEmpty ||
            studentSource == 'none');
    final studentIsFreshPhone =
        studentIsPhone && isFresh(studentUpdated);

    // Device online but no satellite lock — keep last coords as standby pin.
    // Do not treat lastSeen / old lastGpsUpdate as LIVE child GPS.
    if (deviceNoGpsFix) {
      return (
        coords: deviceValid ? deviceCoords : null,
        source: 'no_gps_fix',
        updatedAt: null,
        fromStudentPhone: false,
        accuracyMeters: null,
      );
    }

    // Linked Safewalk tracker: device GNSS always wins when fresh — student
    // phone is a separate stream and must not hide a moving ESP32/NEO-6M fix.
    if (deviceIsFreshSatellite && !deviceIsLbs) {
      return (
        coords: deviceCoords,
        source: deviceSource.isEmpty ? 'device_gps' : deviceSource,
        updatedAt: deviceUpdated ?? studentUpdated,
        fromStudentPhone: false,
        accuracyMeters: deviceAccuracy,
      );
    }

    // Firmware GPS newer than a manual parent pin — use live tracker fix.
    if (deviceIsParentPin && deviceValid && deviceData != null) {
      final pinAt = _asLocalDateTime(deviceData['exactGpsPinnedAt']);
      final gpsAt = _asLocalDateTime(
        deviceData['lastGpsServerAt'] ??
            deviceData['lastGpsUpdate'] ??
            deviceData['gpsTimestamp'],
      );
      if (gpsAt != null &&
          isFresh(gpsAt) &&
          (pinAt == null || !gpsAt.isBefore(pinAt))) {
        return (
          coords: deviceCoords,
          source: 'device_gps',
          updatedAt: gpsAt,
          fromStudentPhone: false,
          accuracyMeters: deviceAccuracy,
        );
      }
      final altSource = _normalizeLocationSource(
        deviceData['gpsSource'] ?? deviceData['lastGpsSource'],
      );
      if (_isSatelliteGpsSource(altSource) &&
          isFresh(deviceUpdated) &&
          deviceUpdated != null) {
        return (
          coords: deviceCoords,
          source: altSource,
          updatedAt: deviceUpdated,
          fromStudentPhone: false,
          accuracyMeters: deviceAccuracy,
        );
      }
    }

    if (studentIsFreshPhone) {
      return (
        coords: studentCoords,
        source: studentSource.startsWith('phone_gps')
            ? studentSource
            : 'phone_gps',
        updatedAt: studentUpdated ?? deviceUpdated,
        fromStudentPhone: true,
        accuracyMeters: studentAccuracy,
      );
    }

    if (deviceValid && !deviceIsLbs && !deviceIsParentPin) {
      return (
        coords: deviceCoords,
        source: deviceSource.isEmpty ? 'last_known' : deviceSource,
        updatedAt: deviceUpdated ?? studentUpdated,
        fromStudentPhone: false,
        accuracyMeters: deviceAccuracy,
      );
    }

    if (deviceIsParentPin) {
      final pinAt = _asLocalDateTime(deviceData?['exactGpsPinnedAt']) ??
          deviceUpdated;
      return (
        coords: deviceCoords,
        source: 'phone_gps_exact',
        updatedAt: pinAt ?? studentUpdated,
        fromStudentPhone: false,
        accuracyMeters: deviceAccuracy ?? studentAccuracy,
      );
    }

    if (studentValid && sharingEnabled) {
      return (
        coords: studentCoords,
        source: studentSource.isEmpty ? 'phone_gps' : studentSource,
        updatedAt: studentUpdated ?? deviceUpdated,
        fromStudentPhone: true,
        accuracyMeters: studentAccuracy,
      );
    }

    if (deviceValid) {
      return (
        coords: deviceCoords,
        source: deviceSource.isEmpty ? 'lbs_approximate' : deviceSource,
        updatedAt: deviceUpdated,
        fromStudentPhone: false,
        accuracyMeters: deviceAccuracy,
      );
    }

    if (studentValid) {
      return (
        coords: studentCoords,
        source: studentSource.isEmpty ? 'phone_gps' : studentSource,
        updatedAt: studentUpdated,
        fromStudentPhone: true,
        accuracyMeters: studentAccuracy,
      );
    }

    return (
      coords: null,
      source: 'none',
      updatedAt: null,
      fromStudentPhone: false,
      accuracyMeters: null,
    );
  }

  /// Device 3s hold writes cancelEmergencyAlertId on devices/{id}.
  /// Parent applies that to emergency_alerts/{id} so the ACTIVE card flips.
  Future<void> _maybeApplyDeviceFalseAlarmCancel({
    required Map<String, dynamic> deviceData,
    required String deviceDocId,
  }) async {
    var alertId =
        (deviceData['cancelEmergencyAlertId'] ?? '').toString().trim();
    if (alertId.isEmpty) return;

    final nonce = (deviceData['falseAlarmCancelNonce'] ??
            deviceData['falseAlarmCancelAt'] ??
            alertId)
        .toString();
    if (nonce.isNotEmpty && nonce == _lastHandledDeviceCancelNonce) return;
    _lastHandledDeviceCancelNonce = nonce;

    final deviceKey =
        (deviceData['deviceId'] ?? deviceDocId).toString().trim();

    try {
      // Firmware may send "LATEST" when it lost the exact doc id.
      if (alertId.toUpperCase() == 'LATEST') {
        // Scan recent alerts (avoids composite-index requirement).
        final recent = await _firestore
            .collection('emergency_alerts')
            .orderBy('timestamp', descending: true)
            .limit(50)
            .get();
        alertId = '';
        for (final doc in recent.docs) {
          final data = doc.data();
          final status =
              (data['status'] ?? '').toString().toLowerCase().trim();
          final docDevice = (data['deviceId'] ?? '').toString().trim();
          if (status == 'active' && docDevice == deviceKey) {
            alertId = doc.id;
            break;
          }
        }
        if (alertId.isEmpty) {
          debugPrint(
            '[ALERTS] No ACTIVE alert found to cancel for device $deviceKey',
          );
          await _firestore.collection('devices').doc(deviceDocId).set({
            'cancelEmergencyAlertId': FieldValue.delete(),
            'sosAlertActive': false,
            'updatedAt': FieldValue.serverTimestamp(),
          }, SetOptions(merge: true));
          return;
        }
      }

      await _firestore.collection('emergency_alerts').doc(alertId).set({
        'status': 'false_alarm',
        'falseAlarm': true,
        'cancellationSource': 'PHYSICAL_BUTTON_LONG_PRESS',
        'cancellationReason':
            'SOS button held ≥3s — ACTIVE alert cancelled as FALSE_ALARM',
        'falseAlarmAt': FieldValue.serverTimestamp(),
        'falseAlarmBy': deviceKey,
        'message':
            'SAFEWALK FALSE ALARM: Previous SOS cancelled by 3s button hold — no further emergency.',
        'smsSubmissionStatus': 'cancelled_false_alarm_hold',
      }, SetOptions(merge: true));

      // Clear the one-shot cancel signal so we don't loop.
      await _firestore.collection('devices').doc(deviceDocId).set({
        'cancelEmergencyAlertId': FieldValue.delete(),
        'sosAlertActive': false,
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));

      if (!mounted) return;
      _showActionSnack(
        'Device cancelled SOS — alert marked FALSE ALARM.',
      );
      debugPrint(
        '[ALERTS] Applied device FALSE_ALARM cancel for $alertId',
      );
    } catch (e) {
      debugPrint('[ALERTS] Device FALSE_ALARM cancel failed: $e');
      // Allow retry on next snapshot.
      _lastHandledDeviceCancelNonce = '';
    }
  }

  void _applyResolvedChildAndDeviceState({
    required String childUid,
    required Map<String, dynamic> childData,
    Map<String, dynamic>? deviceData,
    String? deviceDocId,
  }) {
    if (!mounted) return;
    final childName = (childData['fullName'] ?? 'Student').toString();
    final childPhone = (childData['phoneNumber'] ?? '').toString();
    final childDeviceId = (childData['linkedDeviceId'] ?? '').toString().trim();

    if (deviceData != null &&
        deviceDocId != null &&
        deviceDocId.trim().isNotEmpty) {
      unawaited(
        _maybeApplyDeviceFalseAlarmCancel(
          deviceData: deviceData,
          deviceDocId: deviceDocId.trim(),
        ),
      );
    }

    final resolved = _resolveBestChildLocation(
      childData: childData,
      deviceData: deviceData,
    );
    final bestCoords = resolved.coords;
    final useStudentSource = resolved.fromStudentPhone;
    final priorCoords = _childDeviceCoordinates;

    setState(() {
      _childUid = childUid;
      _childName = childName;
      _childPhone = childPhone;
      _childLocationSource = resolved.source;
      _childAccuracyMeters = resolved.accuracyMeters;

      if (deviceData != null) {
        _deviceId = (deviceData['deviceId'] ?? deviceDocId ?? childDeviceId)
            .toString();
        _deviceName = (deviceData['deviceName'] ?? 'Emergency Device')
            .toString();
        _deviceLastSeen = _asLocalDateTime(
          deviceData['lastSeen'] ?? deviceData['updatedAt'],
        );
        // Presence from heartbeat — never treat an old status string as online.
        _deviceStatus =
            _isDeviceCommunicating(deviceData) ? 'online' : 'offline';
      } else {
        _deviceId = childDeviceId.isNotEmpty
            ? childDeviceId
            : 'Student Device (Live)';
        _deviceName = childDeviceId.isNotEmpty
            ? 'Unknown Tracker'
            : '${childName.isNotEmpty ? childName : 'Student'}\'s Phone';
        _deviceLastSeen = null;
        // Phone-only child: online when student session reports active sharing.
        _deviceStatus = _childSessionActive && bestCoords != null
            ? 'online'
            : 'offline';
      }

      _childDeviceCoordinates = bestCoords;
      if (!_coordsEqual(priorCoords, bestCoords)) {
        _childLocationRevision++;
        final old = priorCoords;
        final neu = bestCoords;
        debugPrint(
          '[LIVE TRACKING] Marker position '
          'student=$childUid device=${deviceData?['deviceId'] ?? childDeviceId} '
          'old=${old == null ? "—" : _formatCoordinateValue(old)} '
          'new=${neu == null ? "—" : _formatCoordinateValue(neu)} '
          'source=${resolved.source} rev=$_childLocationRevision',
        );
      }
      _childGpsAvailable = bestCoords != null && !_isDefaultManila(bestCoords);
      if (bestCoords != null && !_isDefaultManila(bestCoords)) {
        final src = resolved.source.toUpperCase();
        _deviceLocation =
            '${_formatCoordinateValue(bestCoords)} · $src';
      } else if (useStudentSource || deviceData == null) {
        final userLocField =
            childData['location'] ?? childData['currentLocation'];
        if (userLocField is GeoPoint) {
          _deviceLocation =
              '${userLocField.latitude.toStringAsFixed(6)}, ${userLocField.longitude.toStringAsFixed(6)}';
        } else {
          final raw = (childData['locationText'] ?? userLocField ?? '')
              .toString();
          _deviceLocation =
              _isPlaceholderLocationText(raw) ? 'No GPS yet' : raw;
        }
      } else {
        final locationField = deviceData['location'];
        if (locationField is GeoPoint) {
          _deviceLocation =
              '${locationField.latitude.toStringAsFixed(6)}, ${locationField.longitude.toStringAsFixed(6)}';
        } else {
          final raw =
              (deviceData['locationText'] ?? locationField ?? '').toString();
          // Never surface "Location removed" as the live device place label.
          _deviceLocation =
              _isPlaceholderLocationText(raw) ? 'No GPS yet' : raw;
        }
      }

      // Timestamp must match the source we actually plotted.
      final lastUpdateDt = resolved.updatedAt;
      _childLastLocationUpdate = lastUpdateDt;

      // Do NOT auto-overwrite device coordinates with the parent's phone GPS.
      // That freezes the child marker on the parent's location and breaks live
      // tracking. Manual pin remains available via the map action.

      // Heal device docs stuck on "Location removed" once we have a real fix.
      if (bestCoords != null &&
          deviceDocId != null &&
          deviceDocId.trim().isNotEmpty &&
          deviceData != null &&
          (_isPlaceholderLocationText(
                (deviceData['location'] ?? '').toString(),
              ) ||
              deviceData['locationCleared'] == true)) {
        final id = deviceDocId.trim();
        unawaited(
          _firestore.collection('devices').doc(id).set({
            'location': _formatCoordinateValue(bestCoords),
            'locationText': _formatCoordinateValue(bestCoords),
            'latitude': bestCoords.latitude,
            'longitude': bestCoords.longitude,
            'coordinates': GeoPoint(
              bestCoords.latitude,
              bestCoords.longitude,
            ),
            'locationCleared': false,
            'updatedAt': FieldValue.serverTimestamp(),
          }, SetOptions(merge: true)),
        );
      }

      if (lastUpdateDt != null) {
        final ageSec = DateTime.now()
            .difference(lastUpdateDt)
            .inSeconds
            .clamp(0, 86400);
        _childLocationAgeLabel = ageSec < 60
            ? 'Updated ${ageSec}s ago'
            : 'Updated ${(ageSec / 60).floor()}m ago';
      } else {
        _childLocationAgeLabel = bestCoords == null ? 'No live fix yet' : '';
      }
      final sharing = childData['locationSharingEnabled'];
      _childLocationSharingEnabled = sharing != false;
      if (sharing == false && useStudentSource) {
        _childLocationAgeLabel = 'Location sharing off';
      }
      if (_isApproximateLbsSource(resolved.source)) {
        _childLocationAgeLabel = _childLocationAgeLabel.isEmpty
            ? 'Approximate (cell tower)'
            : '$_childLocationAgeLabel · approx';
      }
    });

    // Parent pin freezes Child status (STALE) while Parent GPS stays Live.
    // Clear it once so firmware GPS can drive Aya's pin and status.
    final logicalId = _deviceId.trim();
    if (resolved.source == 'phone_gps_exact' &&
        deviceData != null &&
        logicalId.isNotEmpty &&
        _autoClearedParentPinDeviceId != logicalId &&
        _isDeviceCommunicating(deviceData)) {
      _autoClearedParentPinDeviceId = logicalId;
      debugPrint(
        '[LIVE TRACKING] Auto-clearing phone_gps_exact on $logicalId '
        'so child status can follow live device GPS',
      );
      unawaited(_useLiveSafewalkDeviceGps(quiet: true));
    }
  }

  void _subscribeToChildRealtimeLocation({
    required String childUid,
    required String childDeviceId,
    required String rawPhone,
    String? directDeviceDocId,
  }) {
    _childUserStreamSub?.cancel();
    _childDeviceStreamSub?.cancel();

    // Parent-only device profiles have no users/{uid} document.
    if (!childUid.startsWith('device:')) {
      _childUserStreamSub = _firestore
          .collection('users')
          .doc(childUid)
          .snapshots()
          .listen((docSnap) {
            if (!docSnap.exists || docSnap.data() == null) return;
            _latestChildDocData = docSnap.data()!;
            final updatedDevId = (_latestChildDocData['linkedDeviceId'] ?? '')
                .toString()
                .trim();
            _applyResolvedChildAndDeviceState(
              childUid: childUid,
              childData: _latestChildDocData,
              deviceData: _latestDeviceDocData.isEmpty
                  ? null
                  : _latestDeviceDocData,
            );
            if (updatedDevId.isNotEmpty && updatedDevId != childDeviceId) {
              _subscribeToChildRealtimeLocation(
                childUid: childUid,
                childDeviceId: updatedDevId,
                rawPhone: rawPhone,
              );
            }
          }, onError: (e) {
            debugPrint('Parent child user stream error: $e');
          });
    }

    _listenForDeviceByField(
      childUid: childUid,
      childDeviceId: childDeviceId,
      rawPhone: rawPhone,
      preferredDocId: directDeviceDocId,
    );
  }

  void _listenDeviceDoc({
    required String childUid,
    required String childDeviceId,
    required String rawPhone,
    required String listenDocId,
  }) {
    if (listenDocId.isEmpty) return;
    _childDeviceStreamSub?.cancel();
    debugPrint(
      '[LIVE TRACKING] Subscribing devices/$listenDocId '
      '(logical=$childDeviceId student=$childUid)',
    );
    _childDeviceStreamSub = _firestore
        .collection('devices')
        .doc(listenDocId)
        .snapshots()
        .listen((docSnap) {
          if (!docSnap.exists || docSnap.data() == null) {
            debugPrint(
              '[LIVE TRACKING] devices/$listenDocId missing — '
              'retry field lookup',
            );
            _listenForDeviceByField(
              childUid: childUid,
              childDeviceId: childDeviceId,
              rawPhone: rawPhone,
            );
            return;
          }
          final data = docSnap.data()!;
          final lat = data['latitude'] ?? data['lat'];
          final lng = data['longitude'] ?? data['lng'] ?? data['lon'];
          debugPrint(
            '[LIVE TRACKING] Snapshot devices/${docSnap.id} '
            'fromCache=${docSnap.metadata.isFromCache} '
            'lat=$lat lng=$lng '
            'source=${data['locationSource']}',
          );
          _latestDeviceDocData = data;
          _applyResolvedChildAndDeviceState(
            childUid: childUid,
            childData: _latestChildDocData,
            deviceData: _latestDeviceDocData,
            deviceDocId: docSnap.id,
          );
        }, onError: (e) {
          debugPrint('Parent child device doc stream error: $e');
          _listenForDeviceByField(
            childUid: childUid,
            childDeviceId: childDeviceId,
            rawPhone: rawPhone,
          );
        });
  }

  void _listenForDeviceByField({
    required String childUid,
    required String childDeviceId,
    required String rawPhone,
    String? preferredDocId,
  }) {
    _childDeviceStreamSub?.cancel();
    final logical = childDeviceId.trim();
    if (logical.startsWith('safewalk_device_')) {
      _listenDeviceDoc(
        childUid: childUid,
        childDeviceId: childDeviceId,
        rawPhone: rawPhone,
        listenDocId: logical,
      );
      return;
    }
    final Query<Map<String, dynamic>> devQuery;
    if (childDeviceId.isNotEmpty) {
      devQuery = _firestore
          .collection('devices')
          .where('deviceId', isEqualTo: childDeviceId)
          .limit(1);
    } else if (childUid.isNotEmpty) {
      devQuery = _firestore
          .collection('devices')
          .where('studentUid', isEqualTo: childUid)
          .limit(1);
    } else if (rawPhone.isNotEmpty) {
      devQuery = _firestore
          .collection('devices')
          .where('phoneNumber', isEqualTo: rawPhone)
          .limit(1);
    } else if (_parentUid.isNotEmpty) {
      devQuery = _firestore
          .collection('devices')
          .where('parentUid', isEqualTo: _parentUid)
          .limit(1);
    } else {
      return;
    }

    _childDeviceStreamSub = devQuery.snapshots().listen((snap) {
      if (snap.docs.isEmpty) return;
      final doc = snap.docs.first;
      _latestDeviceDocData = doc.data();
      final listenId = _firestoreDeviceListenDocId(
        logicalDeviceId: childDeviceId,
        discoveredDocId: preferredDocId ?? doc.id,
        deviceData: _latestDeviceDocData,
      );
      if (listenId != doc.id) {
        _listenDeviceDoc(
          childUid: childUid,
          childDeviceId: childDeviceId,
          rawPhone: rawPhone,
          listenDocId: listenId,
        );
        return;
      }
      _applyResolvedChildAndDeviceState(
        childUid: childUid,
        childData: _latestChildDocData,
        deviceData: _latestDeviceDocData,
        deviceDocId: doc.id,
      );
    }, onError: (e) {
      debugPrint('Parent child device stream error: $e');
    });
  }

  Future<({String id, Map<String, dynamic> data})?> _findChildDevice({
    required String childUid,
    required String childDeviceId,
    required String rawPhone,
  }) async {
    Future<({String id, Map<String, dynamic> data})?> firstOf(
      Query<Map<String, dynamic>> query,
    ) async {
      final snap = await query.limit(1).get();
      if (snap.docs.isEmpty) return null;
      return (id: snap.docs.first.id, data: snap.docs.first.data());
    }

    bool isInactive(Map<String, dynamic>? data) {
      if (data == null) return false;
      final status = (data['status'] ?? 'active').toString().toLowerCase();
      return status == 'inactive' ||
          status == 'deleted' ||
          data['isActive'] == false;
    }

    if (childDeviceId.isNotEmpty) {
      final byField = await firstOf(
        _firestore
            .collection('devices')
            .where('deviceId', isEqualTo: childDeviceId),
      );
      if (byField != null && !isInactive(byField.data)) {
        return byField;
      }
      final direct = await _firestore
          .collection('devices')
          .doc(childDeviceId)
          .get();
      if (direct.exists &&
          direct.data() != null &&
          !isInactive(direct.data())) {
        return (id: direct.id, data: direct.data()!);
      }
    }

    if (childUid.isNotEmpty) {
      final byStudent = await firstOf(
        _firestore
            .collection('devices')
            .where('studentUid', isEqualTo: childUid),
      );
      if (byStudent != null && !isInactive(byStudent.data)) {
        return byStudent;
      }
    }

    final normalizedPhone = _normalizePhoneForLookup(rawPhone);
    if (rawPhone.isNotEmpty) {
      final byPhone = await firstOf(
        _firestore
            .collection('devices')
            .where('phoneNumber', isEqualTo: rawPhone),
      );
      if (byPhone != null) return byPhone;
    }
    if (normalizedPhone.isNotEmpty && normalizedPhone != rawPhone) {
      final byNorm = await firstOf(
        _firestore
            .collection('devices')
            .where('phoneNumber', isEqualTo: normalizedPhone),
      );
      if (byNorm != null) return byNorm;
    }

    // Do not match by parentUid alone or the shared LilyGo tracker — that
    // attaches one device's (often LBS) coordinates to the wrong child.
    return null;
  }

  Future<void> _loadChildData(String childUid) async {
    // Parent-only mode: `device:<deviceId>` profiles have no student login.
    if (childUid.startsWith('device:')) {
      final deviceId = childUid.substring('device:'.length).trim();
      final assignmentId = '${_parentUid}_$deviceId';
      final assignment =
          await _firestore.collection('parent_device_assignments').doc(assignmentId).get();
      final assignData = assignment.data() ?? <String, dynamic>{};
      final childName =
          (assignData['childName'] ?? assignData['studentName'] ?? 'Child')
              .toString();
      final resolvedDevice = await _findChildDevice(
        childUid: '',
        childDeviceId: deviceId,
        rawPhone: '',
      );
      Map<String, dynamic>? resolvedDeviceData;
      String? resolvedDeviceDocId;
      if (resolvedDevice != null) {
        resolvedDeviceData = resolvedDevice.data;
        resolvedDeviceDocId = resolvedDevice.id;
        _latestDeviceDocData = resolvedDeviceData;
      } else {
        _latestDeviceDocData = const {};
      }
      _latestChildDocData = {
        'fullName': childName,
        'linkedDeviceId': deviceId,
        'locationSharingEnabled': true,
      };
      if (!mounted) return;
      setState(() {
        _childSessionActive = false;
      });
      _applyResolvedChildAndDeviceState(
        childUid: childUid,
        childData: _latestChildDocData,
        deviceData: resolvedDeviceData,
        deviceDocId: resolvedDeviceDocId,
      );
      _subscribeToChildRealtimeLocation(
        childUid: childUid,
        childDeviceId: deviceId,
        rawPhone: '',
        directDeviceDocId: resolvedDeviceDocId,
      );
      return;
    }

    final childDoc = await _firestore.collection('users').doc(childUid).get();
    final childData = childDoc.data() ?? <String, dynamic>{};
    _latestChildDocData = childData;
    _latestDeviceDocData = const {};
    final childPhone = (childData['phoneNumber'] ?? '').toString();
    final rawPhone = childPhone.trim();
    final childDeviceId = (childData['linkedDeviceId'] ?? '').toString().trim();
    final resolvedDevice = await _findChildDevice(
      childUid: childUid,
      childDeviceId: childDeviceId,
      rawPhone: rawPhone,
    );

    Map<String, dynamic>? resolvedDeviceData;
    String? resolvedDeviceDocId;
    if (resolvedDevice != null) {
      resolvedDeviceData = resolvedDevice.data;
      resolvedDeviceDocId = resolvedDevice.id;
      _latestDeviceDocData = resolvedDeviceData;
    }

    final walkQuery = await _firestore
        .collection('walk_sessions')
        .where('uid', isEqualTo: childUid)
        .where('status', isEqualTo: 'active')
        .limit(1)
        .get();

    if (!mounted) return;
    setState(() {
      if (walkQuery.docs.isNotEmpty) {
        final walkData = walkQuery.docs.first.data();
        _childSessionActive = true;
        _childRoute = (walkData['route'] ?? _childRoute).toString();
        _childDistanceKm =
            (walkData['distanceKm'] as num?)?.toDouble() ?? _childDistanceKm;
      } else {
        _childSessionActive = false;
      }
    });

    _applyResolvedChildAndDeviceState(
      childUid: childUid,
      childData: childData,
      deviceData: resolvedDeviceData,
      deviceDocId: resolvedDeviceDocId,
    );

    final trackedDeviceId = childDeviceId.isNotEmpty
        ? childDeviceId
        : (resolvedDeviceData?['deviceId'] ?? '').toString();
    _subscribeToChildRealtimeLocation(
      childUid: childUid,
      childDeviceId: trackedDeviceId,
      rawPhone: rawPhone,
      directDeviceDocId: resolvedDeviceDocId,
    );
  }

  Future<String> _resolveStudentUidFromPhone(String inputPhone) async {
    final rawPhone = inputPhone.trim();
    if (rawPhone.isEmpty) return '';
    final normalizedPhone = _normalizePhoneForLookup(rawPhone);

    var query = await _firestore
        .collection('users')
        .where('role', isEqualTo: 'student')
        .where('phoneNumber', isEqualTo: rawPhone)
        .limit(1)
        .get();

    if (query.docs.isEmpty && normalizedPhone != rawPhone) {
      query = await _firestore
          .collection('users')
          .where('role', isEqualTo: 'student')
          .where('phoneNumber', isEqualTo: normalizedPhone)
          .limit(1)
          .get();
    }

    if (query.docs.isEmpty) return '';
    return query.docs.first.id;
  }

  // ─── Save Methods ──────────────────────────────────────────────

  Future<void> _saveProfile(
    String fullName,
    String phoneNumber,
    String secondaryPhoneNumber,
    String avatarMood,
  ) async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) {
      _showActionSnack('Please login again.', isError: true);
      return;
    }
    if (!GuardianPhone.isValid(phoneNumber)) {
      _showActionSnack('Enter a valid primary phone number.', isError: true);
      return;
    }
    final secondaryRaw = secondaryPhoneNumber.trim();
    if (secondaryRaw.isNotEmpty && !GuardianPhone.isValid(secondaryRaw)) {
      _showActionSnack(
        'Enter a valid secondary phone number, or leave it blank.',
        isError: true,
      );
      return;
    }
    try {
      final normalized = GuardianPhone.normalize(phoneNumber.trim());
      final normalizedSecondary = secondaryRaw.isEmpty
          ? ''
          : GuardianPhone.normalize(secondaryRaw);
      if (normalizedSecondary.isNotEmpty &&
          normalizedSecondary == normalized) {
        _showActionSnack(
          'Secondary phone must differ from the primary number.',
          isError: true,
        );
        return;
      }
      await _firestore.collection('users').doc(uid).set({
        'fullName': fullName.trim(),
        'phoneNumber': normalized,
        'secondaryPhoneNumber': normalizedSecondary,
        'avatarMood': avatarMood,
      }, SetOptions(merge: true));
      if (!mounted) return;
      setState(() {
        _parentName = fullName.trim();
        _parentPhone = normalized;
        _parentSecondaryPhone = normalizedSecondary;
        _avatarMood = avatarMood;
      });
      _showActionSnack('Profile updated.');
    } catch (e) {
      _showActionSnack('Failed to update profile: $e', isError: true);
    }
  }

  Future<void> _unlinkStudent(String studentUid) async {
    final parentUid = FirebaseAuth.instance.currentUser?.uid;
    if (parentUid == null) {
      _showActionSnack('Please login again.', isError: true);
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Unlink Student'),
        content: const Text(
          'Remove this parent–student link? You will stop receiving their alerts until you invite again.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Unlink'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      await _relationshipService.unlinkParentStudent(
        parentUid: parentUid,
        studentUid: studentUid,
      );
      await _loadDashboard();
      _showActionSnack('Student unlinked.');
    } catch (e) {
      _showActionSnack('Failed to unlink: $e', isError: true);
    }
  }

  Future<void> _saveSettings({
    required bool alertsEnabled,
    required bool smsAlertsEnabled,
    required bool emailAlertsEnabled,
    required String childUid,
    String childPhoneNumber = '',
  }) async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) {
      _showActionSnack('Please login again.', isError: true);
      return;
    }
    try {
      await _firestore.collection('user_settings').doc(uid).set({
        'alertsEnabled': alertsEnabled,
        'smsAlertsEnabled': smsAlertsEnabled,
        'emailAlertsEnabled': emailAlertsEnabled,
        'childUid': childUid.trim(),
        'childPhoneNumber': childPhoneNumber.trim(),
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
      if (!mounted) return;
      setState(() {
        _alertsEnabled = alertsEnabled;
        _smsAlertsEnabled = smsAlertsEnabled;
        _emailAlertsEnabled = emailAlertsEnabled;
      });
      final resolvedChildUid = childUid.trim();
      if (resolvedChildUid.isNotEmpty && resolvedChildUid != _childUid) {
        await _loadChildData(resolvedChildUid);
      } else if (resolvedChildUid.isEmpty) {
        setState(() {
          _childUid = '';
          _childName = 'Student';
          _childPhone = '';
          _childSessionActive = false;
          _childDistanceKm = 0;
          _deviceId = 'Not linked';
          _deviceName = 'No linked device';
          _deviceLocation = 'Unknown';
          _deviceStatus = 'offline';
          _deviceLastSeen = null;
          _childDeviceCoordinates = null;
          _childLastLocationUpdate = null;
          _childAccuracyMeters = null;
          _childLocationSharingEnabled = true;
          _childGpsAvailable = false;
          _childLocationAgeLabel = '';
          _childLocationSource = 'none';
          _childLocationRevision = 0;
        });
      }
      _showActionSnack('Settings saved.');
    } catch (e) {
      _showActionSnack('Failed to save settings: $e', isError: true);
    }
  }

  // ─── LUXURY SHEETS ─────────────────────────────────────────────

  Future<void> _showChildStatusDialog() async {
    if (_linkedStudents.isEmpty) {
      _showActionSnack('No linked student account found.', isError: true);
      return;
    }

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return DraggableScrollableSheet(
          initialChildSize: 0.82,
          minChildSize: 0.55,
          maxChildSize: 0.95,
          expand: false,
          builder: (ctx2, scrollController) {
            return Container(
              decoration: BoxDecoration(
                color: AppColors.offWhite,
                borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
              ),
              child: Column(
                children: [
                  Container(
                    height: 1,
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        colors: [
                          Colors.transparent,
                          AppColors.gold,
                          Colors.transparent,
                        ],
                      ),
                    ),
                  ),
                  SizedBox(height: 14),
                  Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: AppColors.border,
                      borderRadius: BorderRadius.circular(99),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: Row(
                      children: [
                        Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: AppColors.green,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: AppColors.gold,
                              width: 0.8,
                            ),
                          ),
                          child: const Icon(
                            Icons.my_location_rounded,
                            color: AppColors.gold,
                            size: 20,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'ALL LINKED CHILDREN | STATUS',
                              style: TextStyle(
                                fontFamily: _bf,
                                fontSize: 9,
                                letterSpacing: 4,
                                color: AppColors.gold,
                                fontWeight: FontWeight.w300,
                              ),
                            ),
                            const Text(
                              'Child Status',
                              style: TextStyle(
                                fontFamily: _hf,
                                fontSize: 26,
                                height: 1,
                                color: AppColors.green,
                                fontWeight: FontWeight.w300,
                                fontStyle: FontStyle.italic,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: Container(
                      height: 1,
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          colors: [AppColors.gold, Colors.transparent],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Expanded(
                    child: ListView.separated(
                      controller: scrollController,
                      padding: const EdgeInsets.fromLTRB(20, 6, 20, 32),
                      itemCount: _linkedStudents.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 10),
                      itemBuilder: (context, i) {
                        final student = _linkedStudents[i];
                        return Column(
                          children: [
                            _StudentStatusCard(
                              student: student,
                              isSelected: student.uid == _childUid,
                              onTap: () {
                                Navigator.pop(ctx);
                                _switchActiveChild(student.uid);
                              },
                            ),
                            Align(
                              alignment: Alignment.centerRight,
                              child: TextButton.icon(
                                onPressed: () async {
                                  Navigator.pop(ctx);
                                  await _unlinkStudent(student.uid);
                                },
                                icon: const Icon(Icons.link_off, size: 16),
                                label: const Text(
                                  'Unlink',
                                  style: TextStyle(fontFamily: _bf),
                                ),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Future<void> _showDeviceDialog() async {
    await _showLuxuryInfoSheet(
      title: 'Device Connection',
      subtitle: 'LINKED DEVICE',
      icon: Icons.smartphone_rounded,
      rows: [
        _InfoRow('Device Name', _deviceName),
        _InfoRow('Device ID', _deviceId),
        _InfoRow('Location', _deviceLocation),
        if (_childLocationAgeLabel.isNotEmpty)
          _InfoRow('Live GPS', _childLocationAgeLabel),
        _InfoRow('Status', _deviceStatus.toUpperCase()),
      ],
      actionLabel: 'REFRESH',
      onAction: () async {
        if (_childUid.isNotEmpty) await _loadChildData(_childUid);
        _showActionSnack('Device status refreshed.');
      },
    );
  }

  Future<void> _showLuxuryInfoSheet({
    required String title,
    required String subtitle,
    required IconData icon,
    required List<_InfoRow> rows,
    String? actionLabel,
    Future<void> Function()? onAction,
  }) async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) {
        return Container(
          decoration: BoxDecoration(
            color: AppColors.offWhite,
            borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                height: 1,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      Colors.transparent,
                      AppColors.gold,
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
              SizedBox(height: 14),
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: AppColors.border,
                  borderRadius: BorderRadius.circular(99),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 20, 24, 32),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 46,
                          height: 46,
                          decoration: BoxDecoration(
                            color: AppColors.green,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: AppColors.gold, width: 1),
                          ),
                          child: Icon(icon, color: AppColors.gold, size: 22),
                        ),
                        const SizedBox(width: 14),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              subtitle,
                              style: TextStyle(
                                fontFamily: _bf,
                                fontSize: 9,
                                letterSpacing: 4,
                                color: AppColors.gold,
                                fontWeight: FontWeight.w300,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              title,
                              style: const TextStyle(
                                fontFamily: _hf,
                                fontSize: 28,
                                height: 1,
                                color: AppColors.green,
                                fontWeight: FontWeight.w300,
                                fontStyle: FontStyle.italic,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                    const SizedBox(height: 20),
                    Container(
                      height: 1,
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          colors: [AppColors.gold, Colors.transparent],
                        ),
                      ),
                    ),
                    SizedBox(height: 16),
                    ...rows.map(
                      (row) => Padding(
                        padding: const EdgeInsets.only(bottom: 10),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 12,
                          ),
                          decoration: BoxDecoration(
                            color: AppColors.white,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: AppColors.border),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                row.label,
                                style: const TextStyle(
                                  fontFamily: _bf,
                                  fontSize: 10,
                                  letterSpacing: 2,
                                  color: AppColors.gold,
                                  fontWeight: FontWeight.w400,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  row.value,
                                  textAlign: TextAlign.right,
                                  style: const TextStyle(
                                    fontFamily: _bf,
                                    fontSize: 13,
                                    letterSpacing: 0.5,
                                    color: AppColors.green,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                    SizedBox(height: 8),
                    if (actionLabel != null && onAction != null)
                      SizedBox(
                        width: double.infinity,
                        child: Material(
                          color: AppColors.green,
                          child: InkWell(
                            onTap: () async {
                              Navigator.pop(ctx);
                              await onAction();
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(vertical: 16),
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                border: Border.all(
                                  color: AppColors.gold.withValues(alpha: 0.65),
                                ),
                              ),
                              child: Text(
                                actionLabel,
                                style: TextStyle(
                                  fontFamily: _bf,
                                  color: AppColors.white,
                                  letterSpacing: 4,
                                  fontSize: 11,
                                  fontWeight: FontWeight.w400,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    SizedBox(height: 12),
                    Center(
                      child: GestureDetector(
                        onTap: () => Navigator.pop(ctx),
                        child: Text(
                          'CLOSE',
                          style: TextStyle(
                            fontFamily: _bf,
                            fontSize: 9,
                            letterSpacing: 3,
                            color: AppColors.textSub,
                            fontWeight: FontWeight.w300,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Stream<QuerySnapshot<Map<String, dynamic>>>? _guardianAlertStream(
    String parentUid,
    List<String> deviceIds,
  ) {
    if (parentUid.trim().isEmpty &&
        _linkedStudents.isEmpty &&
        deviceIds.every((id) => id.trim().isEmpty)) {
      return null;
    }
    // Same read the student and admin dashboards use. Filtering happens
    // afterwards so a tracker alert still shows when parentUid was not
    // written on the document.
    return _firestore
        .collection('emergency_alerts')
        .orderBy('timestamp', descending: true)
        .limit(200)
        .snapshots();
  }

  bool _doesAlertMatchParent(Map<String, dynamic> data) {
    final parentUid = _parentUid.trim().isNotEmpty
        ? _parentUid.trim()
        : (FirebaseAuth.instance.currentUser?.uid ?? '');
    final docUid = (data['uid'] ?? '').toString().trim();
    final docStudentUid = (data['studentUid'] ?? '').toString().trim();
    final docDeviceId = (data['deviceId'] ?? '').toString().trim();
    final docParentUid = (data['parentUid'] ?? '').toString().trim();

    final linkedUids = <String>{
      for (final student in _linkedStudents)
        if (student.uid.trim().isNotEmpty) student.uid.trim(),
      if (_childUid.trim().isNotEmpty) _childUid.trim(),
    };
    final linkedDevices = <String>{
      for (final student in _linkedStudents)
        if (student.deviceId.trim().isNotEmpty &&
            !RelationshipService.isDemoOrPlaceholderDevice(student.deviceId))
          student.deviceId.trim(),
    };
    final activeDevice = _deviceId.trim();
    if (!RelationshipService.isDemoOrPlaceholderDevice(activeDevice)) {
      linkedDevices.add(activeDevice);
    }

    // Match only accepted linked children / their devices / this parent as
    // recipient — never fan shared demo / IoT alerts to every parent.
    if (parentUid.isNotEmpty &&
        (docParentUid == parentUid ||
            _recipientUidsOf(data).contains(parentUid))) {
      return true;
    }
    if (docUid.isNotEmpty && linkedUids.contains(docUid)) {
      return true;
    }
    if (docStudentUid.isNotEmpty && linkedUids.contains(docStudentUid)) {
      return true;
    }
    if (docDeviceId.isNotEmpty && linkedDevices.contains(docDeviceId)) {
      return true;
    }
    return false;
  }

  Set<String> _recipientUidsOf(Map<String, dynamic> data) {
    final raw = data['recipientUids'];
    if (raw is! Iterable) return const <String>{};
    return raw.map((value) => value.toString()).toSet();
  }

  Future<void> _showAlertHistorySheet() async {
    if (_linkedStudents.isEmpty) {
      _showActionSnack(
        'No devices yet. Add a Safewalk device in the Devices tab.',
        isError: true,
      );
      return;
    }
    final parentUidForAlerts = _parentUid.isEmpty
        ? FirebaseAuth.instance.currentUser?.uid ?? ''
        : _parentUid;
    final linkedNameByUid = _linkedStudentNamesByUid;
    final linkedDeviceIds = _linkedStudents
        .map((s) => s.deviceId.trim())
        .where((id) => id.isNotEmpty && id != 'Not linked')
        .toList();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return DraggableScrollableSheet(
          initialChildSize: 0.82,
          minChildSize: 0.55,
          maxChildSize: 0.95,
          expand: false,
          builder: (ctx2, scrollController) {
            return Container(
              decoration: BoxDecoration(
                color: AppColors.offWhite,
                borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
              ),
              child: Column(
                children: [
                  Container(
                    height: 1,
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        colors: [
                          Colors.transparent,
                          AppColors.gold,
                          Colors.transparent,
                        ],
                      ),
                    ),
                  ),
                  SizedBox(height: 14),
                  Container(
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: AppColors.border,
                      borderRadius: BorderRadius.circular(99),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: Row(
                      children: [
                        Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: AppColors.green,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                              color: AppColors.gold,
                              width: 0.8,
                            ),
                          ),
                          child: const Icon(
                            Icons.history,
                            color: AppColors.gold,
                            size: 20,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'ALL LINKED CHILDREN | ALERTS',
                              style: TextStyle(
                                fontFamily: _bf,
                                fontSize: 9,
                                letterSpacing: 4,
                                color: AppColors.gold,
                                fontWeight: FontWeight.w300,
                              ),
                            ),
                            const Text(
                              'Alert History',
                              style: TextStyle(
                                fontFamily: _hf,
                                fontSize: 26,
                                height: 1,
                                color: AppColors.green,
                                fontWeight: FontWeight.w300,
                                fontStyle: FontStyle.italic,
                              ),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: Container(
                      height: 1,
                      decoration: const BoxDecoration(
                        gradient: LinearGradient(
                          colors: [AppColors.gold, Colors.transparent],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 10),
                  Expanded(
                    child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                      stream: _guardianAlertStream(
                        parentUidForAlerts,
                        linkedDeviceIds,
                      ),
                      builder: (context, snapshot) {
                        if (snapshot.hasError) {
                          return Center(
                            child: Text(
                              'Failed to load alerts: ${snapshot.error}',
                              style: const TextStyle(fontFamily: _bf),
                            ),
                          );
                        }
                        if (!snapshot.hasData) {
                          return const Center(
                            child: CircularProgressIndicator(
                              color: AppColors.gold,
                            ),
                          );
                        }
                        final docs =
                            snapshot.data!.docs
                                .where(
                                  (doc) => _doesAlertMatchParent(doc.data()),
                                )
                                .toList();
                        _sortGuardianAlertDocs(docs);
                        if (docs.isEmpty) {
                          return Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.check_circle_outline,
                                  size: 48,
                                  color: AppColors.gold.withValues(alpha: 0.4),
                                ),
                                SizedBox(height: 10),
                                Text(
                                  'No alerts found.',
                                  style: TextStyle(
                                    fontFamily: _bf,
                                    color: AppColors.textSub,
                                    fontSize: 13,
                                    letterSpacing: 2,
                                  ),
                                ),
                              ],
                            ),
                          );
                        }
                        return ListView.separated(
                          controller: scrollController,
                          padding: const EdgeInsets.fromLTRB(20, 6, 20, 32),
                          itemCount: docs.length,
                          separatorBuilder: (_, __) =>
                              SizedBox(height: 10),
                          itemBuilder: (context, i) {
                            final data = docs[i].data();
                            final status = (data['status'] ?? 'unknown')
                                .toString();
                            final message = (data['message'] ?? 'No details')
                                .toString();
                            final timestamp = data['timestamp'] as Timestamp?;
                            final isActive = status == 'active' ||
                                status == 'verifying_speech';
                            final childName = _resolveStudentNameFromAlert(
                              data,
                              linkedNameByUid: linkedNameByUid,
                            );
                            final alertCoordinate = _extractAlertCoordinates(
                              data,
                            );
                            final locationText = alertCoordinate != null
                                ? _formatCoordinateValue(alertCoordinate)
                                : (data['location'] ?? '').toString().trim();
                            return Container(
                              padding: const EdgeInsets.all(14),
                              decoration: BoxDecoration(
                                color: AppColors.white,
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(
                                  color: isActive
                                      ? const Color(
                                          0xFFCB392B,
                                        ).withValues(alpha: 0.35)
                                      : AppColors.border,
                                ),
                                boxShadow: [
                                  BoxShadow(
                                    color: Colors.black.withValues(alpha: 0.04),
                                    blurRadius: 8,
                                    offset: const Offset(0, 3),
                                  ),
                                ],
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Container(
                                        width: 32,
                                        height: 32,
                                        decoration: BoxDecoration(
                                          color: isActive
                                              ? const Color(0xFFFFEEEC)
                                              : AppColors.cream,
                                          borderRadius: BorderRadius.circular(
                                            10,
                                          ),
                                        ),
                                        child: Icon(
                                          Icons.warning_amber_rounded,
                                          size: 17,
                                          color: isActive
                                              ? const Color(0xFFCB392B)
                                              : AppColors.textSub,
                                        ),
                                      ),
                                      const SizedBox(width: 10),
                                      Expanded(
                                        child: Text(
                                          message,
                                          style: TextStyle(
                                            fontFamily: _bf,
                                            fontWeight: FontWeight.w600,
                                            fontSize: 13,
                                            color: AppColors.green,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  SizedBox(height: 8),
                                  Text(
                                    'Child: $childName',
                                    style: TextStyle(
                                      fontFamily: _bf,
                                      fontSize: 10,
                                      letterSpacing: 1.2,
                                      color: AppColors.textSub,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                  if (locationText.isNotEmpty) ...[
                                    SizedBox(height: 4),
                                    Text(
                                      status.toLowerCase() == 'resolved'
                                          ? 'SOS Location: Removed'
                                          : 'SOS Location: $locationText',
                                      style: TextStyle(
                                        fontFamily: _bf,
                                        fontSize: 10,
                                        letterSpacing: 1.2,
                                        color: AppColors.textSub,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                  ],
                                  const SizedBox(height: 10),
                                  Row(
                                    children: [
                                      _AlertBadge(
                                        label: status.toUpperCase(),
                                        isActive: isActive,
                                      ),
                                      Spacer(),
                                      Text(
                                        _formatTimestamp(timestamp),
                                        style: TextStyle(
                                          fontFamily: _bf,
                                          fontSize: 10,
                                          letterSpacing: 1,
                                          color: AppColors.textSub,
                                        ),
                                      ),
                                    ],
                                  ),
                                  if (isActive ||
                                      status.toLowerCase() == 'acknowledged' ||
                                      status.toLowerCase() == 'not_resolved' ||
                                      status.toLowerCase() == 'responded') ...[
                                    const SizedBox(height: 10),
                                    _buildAlertStatusActions(docs[i].id, status),
                                  ],
                                  if (status.toLowerCase() == 'false_alarm' ||
                                      status.toLowerCase() ==
                                          'cancelled_false_trigger') ...[
                                    const SizedBox(height: 10),
                                    SizedBox(
                                      width: double.infinity,
                                      child: Material(
                                        color: const Color(0xFFFEF3C7),
                                        borderRadius: BorderRadius.circular(8),
                                        child: InkWell(
                                          borderRadius:
                                              BorderRadius.circular(8),
                                          onTap: () {
                                            _showActionSnack(
                                              _falseAlarmBannerSnack(
                                                docs[i].data(),
                                              ),
                                            );
                                          },
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              vertical: 10,
                                            ),
                                            alignment: Alignment.center,
                                            decoration: BoxDecoration(
                                              borderRadius:
                                                  BorderRadius.circular(8),
                                              border: Border.all(
                                                color: const Color(0xFFF59E0B)
                                                    .withValues(alpha: 0.5),
                                              ),
                                            ),
                                            child: Row(
                                              mainAxisAlignment:
                                                  MainAxisAlignment.center,
                                              children: [
                                                const Icon(
                                                  Icons.check_circle_outline,
                                                  size: 14,
                                                  color: Color(0xFFB45309),
                                                ),
                                                const SizedBox(width: 6),
                                                Flexible(
                                                  child: Text(
                                                    _falseAlarmBannerLabel(
                                                      docs[i].data(),
                                                    ),
                                                    textAlign: TextAlign.center,
                                                    style: TextStyle(
                                                      fontFamily: _bf,
                                                      color: const Color(0xFFB45309),
                                                      letterSpacing: 1.5,
                                                      fontSize: 10,
                                                      fontWeight: FontWeight.w600,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                  if (status.toLowerCase() == 'resolved') ...[
                                    const SizedBox(height: 10),
                                    SizedBox(
                                      width: double.infinity,
                                      child: Material(
                                        color: AppColors.green.withValues(alpha: 0.12),
                                        borderRadius: BorderRadius.circular(8),
                                        child: InkWell(
                                          borderRadius: BorderRadius.circular(8),
                                          onTap: () {
                                            _showActionSnack("The issue is already been fixed.");
                                          },
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              vertical: 10,
                                            ),
                                            alignment: Alignment.center,
                                            decoration: BoxDecoration(
                                              borderRadius:
                                                  BorderRadius.circular(8),
                                              border: Border.all(
                                                color: AppColors.green
                                                    .withValues(alpha: 0.4),
                                              ),
                                            ),
                                            child: Row(
                                              mainAxisAlignment: MainAxisAlignment.center,
                                              children: [
                                                const Icon(
                                                  Icons.check_circle,
                                                  size: 14,
                                                  color: AppColors.green,
                                                ),
                                                const SizedBox(width: 6),
                                                Text(
                                                  'DONE (FIXED)',
                                                  style: TextStyle(
                                                    fontFamily: _bf,
                                                    color: AppColors.green,
                                                    letterSpacing: 2,
                                                    fontSize: 10,
                                                    fontWeight: FontWeight.w600,
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            );
                          },
                        );
                      },
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  // ─── LUXURY PROFILE SHEET ──────────────────────────────────────

  Future<void> _showProfileDialog() async {
    if (_isProfileSheetOpen || !mounted) return;
    _isProfileSheetOpen = true;
    _profileNameCtrl
      ..text = _parentName
      ..selection = TextSelection.collapsed(offset: _parentName.length);
    _profilePhoneCtrl
      ..text = _parentPhone
      ..selection = TextSelection.collapsed(offset: _parentPhone.length);
    _profileSecondaryPhoneCtrl
      ..text = _parentSecondaryPhone
      ..selection =
          TextSelection.collapsed(offset: _parentSecondaryPhone.length);

    try {
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        backgroundColor: Colors.transparent,
        builder: (sheetCtx) {
          bool isSaving = false;
          String localMood = _avatarMood;
          return StatefulBuilder(
            builder: (context, setSheet) {
              return Padding(
                padding: EdgeInsets.only(
                  bottom: MediaQuery.of(context).viewInsets.bottom,
                ),
                child: Container(
                  decoration: BoxDecoration(
                    color: AppColors.offWhite,
                    borderRadius: BorderRadius.vertical(
                      top: Radius.circular(28),
                    ),
                  ),
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          height: 1,
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              colors: [
                                Colors.transparent,
                                AppColors.gold,
                                Colors.transparent,
                              ],
                            ),
                          ),
                        ),
                        SizedBox(height: 14),
                        Container(
                          width: 36,
                          height: 4,
                          decoration: BoxDecoration(
                            color: AppColors.border,
                            borderRadius: BorderRadius.circular(99),
                          ),
                        ),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(24, 20, 24, 36),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'EDIT PROFILE',
                                style: TextStyle(
                                  fontFamily: _bf,
                                  fontSize: 9,
                                  letterSpacing: 4,
                                  color: AppColors.gold,
                                  fontWeight: FontWeight.w300,
                                ),
                              ),
                              const SizedBox(height: 6),
                              RichText(
                                text: const TextSpan(
                                  style: TextStyle(
                                    fontFamily: _hf,
                                    fontSize: 34,
                                    height: 1.05,
                                    color: AppColors.green,
                                    fontWeight: FontWeight.w300,
                                  ),
                                  children: [
                                    TextSpan(text: 'Parent\n'),
                                    TextSpan(
                                      text: 'Information',
                                      style: TextStyle(
                                        fontStyle: FontStyle.italic,
                                        color: AppColors.goldDark,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 24),

                              Center(
                                child: _RobotAvatar(mood: localMood, size: 84),
                              ),
                              SizedBox(height: 16),
                              Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: ['happy', 'angry', 'heart_eyes'].map((
                                  m,
                                ) {
                                  return IconButton(
                                    onPressed: () =>
                                        setSheet(() => localMood = m),
                                    icon: Icon(
                                      Icons.circle,
                                      color: localMood == m
                                          ? AppColors.gold
                                          : AppColors.border,
                                      size: 16,
                                    ),
                                  );
                                }).toList(),
                              ),
                              SizedBox(height: 8),
                              Center(
                                child: Text(
                                  'PARENT / GUARDIAN',
                                  style: TextStyle(
                                    fontFamily: _bf,
                                    fontSize: 9,
                                    letterSpacing: 4,
                                    color: AppColors.textSub,
                                    fontWeight: FontWeight.w300,
                                  ),
                                ),
                              ),
                              SizedBox(height: 28),
                              Container(
                                height: 1,
                                decoration: BoxDecoration(
                                  gradient: LinearGradient(
                                    colors: [
                                      AppColors.gold,
                                      Colors.transparent,
                                    ],
                                  ),
                                ),
                              ),
                              SizedBox(height: 24),

                              // Email read-only
                              Container(
                                width: double.infinity,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 12,
                                ),
                                decoration: BoxDecoration(
                                  color: AppColors.cream,
                                  borderRadius: BorderRadius.circular(2),
                                  border: Border.all(
                                    color: AppColors.border.withValues(
                                      alpha: 0.5,
                                    ),
                                  ),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      'EMAIL ADDRESS',
                                      style: TextStyle(
                                        fontFamily: _bf,
                                        fontSize: 9,
                                        letterSpacing: 4,
                                        color: AppColors.gold.withValues(
                                          alpha: 0.8,
                                        ),
                                        fontWeight: FontWeight.w300,
                                      ),
                                    ),
                                    SizedBox(height: 5),
                                    Text(
                                      _parentEmail.isEmpty
                                          ? 'Not set'
                                          : _parentEmail,
                                      style: TextStyle(
                                        fontFamily: _bf,
                                        fontSize: 14,
                                        letterSpacing: 0.5,
                                        color: AppColors.textSub,
                                        fontWeight: FontWeight.w300,
                                      ),
                                    ),
                                    SizedBox(height: 2),
                                    Text(
                                      'Read-only · Contact admin to change',
                                      style: TextStyle(
                                        fontFamily: _bf,
                                        fontSize: 9,
                                        letterSpacing: 1,
                                        color: AppColors.textSub.withValues(
                                          alpha: 0.6,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 20),

                              _DashLuxuryField(
                                label: 'GUARDIAN / PARENT NAME',
                                hint: 'Enter your full name',
                                controller: _profileNameCtrl,
                              ),
                              const SizedBox(height: 20),

                              _DashLuxuryField(
                                label: 'PRIMARY MOBILE (SOS SMS)',
                                hint: 'e.g. 09XXXXXXXXX',
                                controller: _profilePhoneCtrl,
                                keyboardType: TextInputType.phone,
                              ),
                              const SizedBox(height: 20),

                              _DashLuxuryField(
                                label: 'SECONDARY MOBILE (OPTIONAL SOS)',
                                hint: 'Optional · 09XXXXXXXXX',
                                controller: _profileSecondaryPhoneCtrl,
                                keyboardType: TextInputType.phone,
                              ),
                              const SizedBox(height: 32),

                              // Save button
                              SizedBox(
                                width: double.infinity,
                                child: Material(
                                  color: AppColors.green,
                                  child: InkWell(
                                    onTap: isSaving
                                        ? null
                                        : () async {
                                            setSheet(() => isSaving = true);
                                            await _saveProfile(
                                              _profileNameCtrl.text,
                                              _profilePhoneCtrl.text,
                                              _profileSecondaryPhoneCtrl.text,
                                              localMood,
                                            );
                                            if (sheetCtx.mounted) {
                                              Navigator.pop(sheetCtx);
                                            }
                                          },
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 16,
                                      ),
                                      alignment: Alignment.center,
                                      decoration: BoxDecoration(
                                        border: Border.all(
                                          color: AppColors.gold.withValues(
                                            alpha: 0.65,
                                          ),
                                        ),
                                      ),
                                      child: isSaving
                                          ? SizedBox(
                                              width: 18,
                                              height: 18,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                                color: AppColors.gold,
                                              ),
                                            )
                                          : Text(
                                              'SAVE CHANGES',
                                              style: TextStyle(
                                                fontFamily: _bf,
                                                color: AppColors.white,
                                                letterSpacing: 4,
                                                fontSize: 11,
                                                fontWeight: FontWeight.w400,
                                              ),
                                            ),
                                    ),
                                  ),
                                ),
                              ),
                              SizedBox(height: 14),
                              Center(
                                child: GestureDetector(
                                  onTap: () => Navigator.pop(sheetCtx),
                                  child: Text(
                                    'CANCEL',
                                    style: TextStyle(
                                      fontFamily: _bf,
                                      fontSize: 9,
                                      letterSpacing: 3,
                                      color: AppColors.textSub,
                                      fontWeight: FontWeight.w300,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          );
        },
      );
    } finally {
      _isProfileSheetOpen = false;
    }
  }



  Future<void> _onBottomNavTap(int index) async {
    final previous = _selectedNavIndex;
    setState(() => _selectedNavIndex = index);
    // After adding/removing devices, refresh the device-only child list.
    if (index == 0 && previous == 1) {
      await _loadDashboard();
    }
  }

  Future<void> _confirmLogout() async {
    final shouldLogout = await showDialog<bool>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text('Logout'),
          content: const Text('Do you want to log out?'),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text('Yes'),
            ),
          ],
        );
      },
    );

    if (shouldLogout != true) return;
    await _logout();
  }

  Future<void> _logout() async {
    try {
      await _authService.signOut();
    } catch (_) {}
    if (!mounted) return;
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (_) => const LoginPage()),
      (route) => false,
    );
  }

  Future<void> _changeRoleToStudent() async {
    _showActionSnack(
      'Student accounts are discontinued. Manage children from the Devices tab.',
      isError: true,
    );
  }

  // ─── BUILD ─────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: themeController,
      builder: (context, _) {
        AppColors.syncFromController(themeController);
        if (_isLoading) {
          return Scaffold(
            backgroundColor: AppColors.offWhite,
            body: Center(
              child: CircularProgressIndicator(color: AppColors.gold),
            ),
          );
        }
        return Scaffold(
      backgroundColor: AppColors.offWhite,
      body: Stack(
        children: [
          // Background blobs
          Positioned(
            top: -60,
            left: -40,
            child: Container(
              width: 220,
              height: 220,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: AppColors.gold.withValues(alpha: 0.07),
              ),
            ),
          ),
          Positioned(
            bottom: 100,
            right: -80,
            child: Container(
              width: 250,
              height: 250,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: AppColors.green.withValues(alpha: 0.05),
              ),
            ),
          ),
          // Top accent bar
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: Container(
              height: 3,
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  colors: [AppColors.green, AppColors.bright, AppColors.gold],
                ),
              ),
            ),
          ),
          // Must be Positioned.fill — a bare SafeArea in Stack shrink-wraps
          // and History/Devices collapse to 0 height (blank page).
          Positioned.fill(
            child: SafeArea(
              child: _selectedNavIndex == 1
                  ? _buildDevicesTab()
                  : _selectedNavIndex == 2
                      ? _buildHistoryTab()
                      : SingleChildScrollView(
                          padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
                          child: _buildCurrentTabContent(),
                        ),
            ),
          ),
          Positioned(
            top: 8,
            right: 8,
            child: SafeArea(
              child: ThemeToggleButton(controller: themeController),
            ),
          ),
        ],
      ),
      bottomNavigationBar: _buildBottomNav(),
    );
      },
    );
  }

  Widget _buildHistoryTab() {
    return LocationHistoryPage(
      embedded: true,
      parentUid: _parentUid.isEmpty
          ? (FirebaseAuth.instance.currentUser?.uid ?? '')
          : _parentUid,
    );
  }

  Widget _buildCurrentTabContent() {
    switch (_selectedNavIndex) {
      case 3:
        return _buildAlertsTab();
      case 4:
        return _buildProfileTab();
      case 0:
      default:
        return _buildChildTab();
    }
  }

  Widget _buildDevicesTab() {
    return MyDevicesPage(
      embedded: true,
      parentUid: _parentUid.isEmpty
          ? (FirebaseAuth.instance.currentUser?.uid ?? '')
          : _parentUid,
      parentName: _parentName,
      parentPhone: _parentPhone,
      parentSecondaryPhone: _parentSecondaryPhone,
      parentEmail: _parentEmail,
      linkedStudents: _linkedStudents
          .map(
            (s) => LinkedChildOption(
              uid: s.uid,
              name: s.name,
              phone: s.phone,
            ),
          )
          .toList(),
      onTrackChild: (studentUid) async {
        await _switchActiveChild(studentUid);
        if (!mounted) return;
        setState(() => _selectedNavIndex = 0);
      },
      onTrackDevice: (device) async {
        final key = device.studentUid.trim().isNotEmpty
            ? device.studentUid.trim()
            : 'device:${device.deviceId}';
        final exists = _linkedStudents.any((s) => s.uid == key);
        if (!exists) {
          setState(() {
            _linkedStudents = [
              ..._linkedStudents,
              _LinkedStudent(
                uid: key,
                name: device.studentName,
                phone: '',
                deviceId: device.deviceId,
              ),
            ];
          });
        }
        await _switchActiveChild(key);
        if (!mounted) return;
        setState(() => _selectedNavIndex = 0);
      },
      onOpenHistory: (device) async {
        if (!mounted) return;
        await Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => LocationHistoryPage(
              parentUid: _parentUid.isEmpty
                  ? (FirebaseAuth.instance.currentUser?.uid ?? '')
                  : _parentUid,
              initialDevice: device,
            ),
          ),
        );
      },
    );
  }

  Widget _buildChildTab() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildHeroCard(),
        SizedBox(height: 18),
        _buildSectionLabel('LIVE TRACKING'),
        if (_linkedStudents.length > 1) ...[
          SizedBox(height: 10),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: _linkedStudents.map((student) {
                final selected = student.uid == _childUid;
                final shortId = student.deviceId.length > 8
                    ? student.deviceId.substring(0, 8)
                    : student.deviceId;
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: ChoiceChip(
                    label: Text(
                      '${student.name} · $shortId',
                      style: TextStyle(
                        fontFamily: _bf,
                        fontSize: 10,
                        color: selected ? AppColors.white : AppColors.green,
                      ),
                    ),
                    selected: selected,
                    onSelected: (v) {
                      if (!v) return;
                      _switchActiveChild(student.uid);
                    },
                    selectedColor: AppColors.green,
                    backgroundColor: AppColors.white,
                    side: BorderSide(
                      color: selected
                          ? AppColors.gold.withValues(alpha: 0.6)
                          : AppColors.border,
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
        ],
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: Text(
                _liveTrackingEnabled
                    ? 'Parent GPS + child GPS · live distance'
                    : 'Live tracking paused',
                style: TextStyle(
                  fontFamily: _bf,
                  fontSize: 11,
                  color: AppColors.textSub,
                ),
              ),
            ),
            Switch.adaptive(
              value: _liveTrackingEnabled,
              activeThumbColor: AppColors.gold,
              activeTrackColor: AppColors.greenMid,
              onChanged: (value) {
                setState(() => _liveTrackingEnabled = value);
              },
            ),
          ],
        ),
        const SizedBox(height: 8),
        _buildChildMapCard(),
      ],
    );
  }

  Widget _buildAlertsTab() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildHeroCard(),
        const SizedBox(height: 18),
        _buildSectionLabel('ALERTS'),
        const SizedBox(height: 10),
        _buildInlineAlertHistory(),
      ],
    );
  }

  Widget _buildInlineAlertHistory() {
    if (_linkedStudents.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 30),
          child: Text(
            'No devices yet. Add a Safewalk device in the Devices tab.',
            style: const TextStyle(fontFamily: _bf),
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    final parentUidForAlerts = _parentUid.isEmpty
        ? FirebaseAuth.instance.currentUser?.uid ?? ''
        : _parentUid;
    final linkedNameByUid = _linkedStudentNamesByUid;
    final linkedDeviceIds = _linkedStudents
        .map((s) => s.deviceId.trim())
        .where((id) => id.isNotEmpty && id != 'Not linked')
        .toList();

    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: _guardianAlertStream(parentUidForAlerts, linkedDeviceIds),
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 20),
              child: Text(
                'Failed to load alerts: ${snapshot.error}',
                style: const TextStyle(fontFamily: _bf),
              ),
            ),
          );
        }
        if (!snapshot.hasData) {
          return const Center(
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: 20),
              child: CircularProgressIndicator(color: AppColors.gold),
            ),
          );
        }
        final docs =
            snapshot.data!.docs
                .where((doc) => _doesAlertMatchParent(doc.data()))
                .toList();
        _sortGuardianAlertDocs(docs);
        if (docs.isEmpty) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 30),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.check_circle_outline,
                    size: 48,
                    color: AppColors.gold.withValues(alpha: 0.4),
                  ),
                  SizedBox(height: 10),
                  Text(
                    'No alerts found.',
                    style: TextStyle(
                      fontFamily: _bf,
                      color: AppColors.textSub,
                      fontSize: 13,
                      letterSpacing: 2,
                    ),
                  ),
                ],
              ),
            ),
          );
        }
        return ListView.separated(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(0, 6, 0, 20),
          itemCount: docs.length,
          separatorBuilder: (_, __) => SizedBox(height: 10),
          itemBuilder: (context, i) {
            final data = docs[i].data();
            final status = (data['status'] ?? 'unknown').toString();
            final message = (data['message'] ?? 'No details').toString();
            final timestamp = data['timestamp'] as Timestamp?;
            final isActive = status == 'active' ||
                status == 'verifying_speech';
            final childName = _resolveStudentNameFromAlert(
              data,
              linkedNameByUid: linkedNameByUid,
            );
            final alertCoordinate = _extractAlertCoordinates(data);
            final locationText = alertCoordinate != null
                ? _formatCoordinateValue(alertCoordinate)
                : (data['location'] ?? '').toString().trim();
            return Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: AppColors.white,
                borderRadius: BorderRadius.circular(16),
                border: Border.all(
                  color: isActive
                      ? const Color(0xFFCB392B).withValues(alpha: 0.35)
                      : AppColors.border,
                ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.04),
                    blurRadius: 8,
                    offset: const Offset(0, 3),
                  ),
                ],
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 32,
                        height: 32,
                        decoration: BoxDecoration(
                          color: isActive
                              ? const Color(0xFFFFEEEC)
                              : AppColors.cream,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Icon(
                          Icons.warning_amber_rounded,
                          size: 17,
                          color: isActive
                              ? const Color(0xFFCB392B)
                              : AppColors.textSub,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          message,
                          style: TextStyle(
                            fontFamily: _bf,
                            fontWeight: FontWeight.w600,
                            fontSize: 13,
                            color: AppColors.green,
                          ),
                        ),
                      ),
                    ],
                  ),
                  SizedBox(height: 8),
                  Text(
                    'Child: $childName',
                    style: TextStyle(
                      fontFamily: _bf,
                      fontSize: 10,
                      letterSpacing: 1.2,
                      color: AppColors.textSub,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  if (locationText.isNotEmpty) ...[
                    SizedBox(height: 4),
                    Text(
                      status.toLowerCase() == 'resolved'
                          ? 'SOS Location: Removed'
                          : 'SOS Location: $locationText',
                      style: TextStyle(
                        fontFamily: _bf,
                        fontSize: 10,
                        letterSpacing: 1.2,
                        color: AppColors.textSub,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      _AlertBadge(
                        label: status.toUpperCase(),
                        isActive: isActive,
                      ),
                      Spacer(),
                      Text(
                        _formatTimestamp(timestamp),
                        style: TextStyle(
                          fontFamily: _bf,
                          fontSize: 10,
                          letterSpacing: 1,
                          color: AppColors.textSub,
                        ),
                      ),
                    ],
                  ),
                  if (isActive ||
                      status.toLowerCase() == 'acknowledged' ||
                      status.toLowerCase() == 'not_resolved' ||
                      status.toLowerCase() == 'responded') ...[
                    const SizedBox(height: 10),
                    _buildAlertStatusActions(docs[i].id, status),
                  ],
                  if (status.toLowerCase() == 'false_alarm' ||
                      status.toLowerCase() == 'cancelled_false_trigger') ...[
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: Material(
                        color: const Color(0xFFFEF3C7),
                        borderRadius: BorderRadius.circular(8),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () {
                            _showActionSnack(
                              _falseAlarmBannerSnack(docs[i].data()),
                            );
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: const Color(0xFFF59E0B)
                                    .withValues(alpha: 0.5),
                              ),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                const Icon(
                                  Icons.check_circle_outline,
                                  size: 14,
                                  color: Color(0xFFB45309),
                                ),
                                const SizedBox(width: 6),
                                Flexible(
                                  child: Text(
                                    _falseAlarmBannerLabel(docs[i].data()),
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontFamily: _bf,
                                      color: const Color(0xFFB45309),
                                      letterSpacing: 1.5,
                                      fontSize: 10,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                  if (status.toLowerCase() == 'resolved') ...[
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: Material(
                        color: AppColors.green.withValues(alpha: 0.12),
                        borderRadius: BorderRadius.circular(8),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () {
                            _showActionSnack("The issue is already been fixed.");
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(vertical: 10),
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: AppColors.green.withValues(alpha: 0.4),
                              ),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                const Icon(
                                  Icons.check_circle,
                                  size: 14,
                                  color: AppColors.green,
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  'DONE (FIXED)',
                                  style: TextStyle(
                                    fontFamily: _bf,
                                    color: AppColors.green,
                                    letterSpacing: 2,
                                    fontSize: 10,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildChildMapCard() {
    final parentUidForAlerts = _parentUid.isEmpty
        ? FirebaseAuth.instance.currentUser?.uid ?? ''
        : _parentUid;
    final linkedNameByUid = _linkedStudentNamesByUid;
    final linkedDeviceIds = _linkedStudents
        .map((s) => s.deviceId.trim())
        .where((id) => id.isNotEmpty && id != 'Not linked')
        .toList();
    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: _guardianAlertStream(parentUidForAlerts, linkedDeviceIds),
      builder: (context, snapshot) {
        final sosDocs = <QueryDocumentSnapshot<Map<String, dynamic>>>[];
        if (snapshot.hasData && snapshot.data!.docs.isNotEmpty) {
          sosDocs.addAll(
            snapshot.data!.docs.where((doc) {
              final data = doc.data();
              final alertType = (data['type'] ?? '').toString().toLowerCase();
              final status = (data['status'] ?? '').toString().toLowerCase();
              final isEmergency =
                  alertType == 'sos' ||
                  alertType == 'voice_help' ||
                  alertType == 'emergency' ||
                  alertType == 'sos_update' ||
                  alertType == 'voice_help_update';
              final isOpen =
                  _isOpenSosStatus(status) && data['locationCleared'] != true;
              return isEmergency && isOpen && _doesAlertMatchParent(data);
            }),
          );
          _sortGuardianAlertDocs(sosDocs);
        }

        final latestSosData = sosDocs.isNotEmpty ? sosDocs.first.data() : null;
        final latestSosAlertId = sosDocs.isNotEmpty ? sosDocs.first.id : '';
        final latestSosPoint = latestSosData == null
            ? null
            : _resolveSosMapPoint(latestSosData);
        final latestSosSender = latestSosData == null
            ? _childName
            : _resolveStudentNameFromAlert(
                latestSosData,
                linkedNameByUid: linkedNameByUid,
              );
        final latestSosLabel = latestSosData == null
            ? ''
            : _formatTimestamp(latestSosData['timestamp'] as Timestamp?);
        final latestSosStatus = (latestSosData?['status'] ?? '')
            .toString()
            .toLowerCase();
        final rawSosLoc =
            (latestSosData?['location'] ?? '').toString().trim();
        final latestSosLocationText = latestSosPoint != null
            ? _formatCoordinateValue(latestSosPoint)
            : _isPlaceholderLocationText(rawSosLoc)
                ? 'No SOS location yet'
                : rawSosLoc;

        final latestByChild =
            <String, QueryDocumentSnapshot<Map<String, dynamic>>>{};
        for (final doc in sosDocs) {
          final data = doc.data();
          final childKey = _stableStudentKey(data);
          if (childKey.isEmpty) continue;
          final current = latestByChild[childKey];
          if (current == null ||
              _alertTimeMs(data) >= _alertTimeMs(current.data())) {
            latestByChild[childKey] = doc;
          }
        }

        final markers = <Marker>{};
        final circles = <Circle>{};
        var sosMarkersWithPoint = 0;
        latestByChild.forEach((childKey, doc) {
          final data = doc.data();
          // Alert coords first; if SOS arrived without GPS, fall back to device.
          final point = _resolveSosMapPoint(data);
          if (point == null) return;
          final sender = _resolveStudentNameFromAlert(
            data,
            linkedNameByUid: linkedNameByUid,
          );
          final alertStatus = (data['status'] ?? '').toString().toLowerCase();
          final pointLabel = _formatCoordinateValue(point);
          final statusLabel = alertStatus == 'responded'
              ? 'Admin responded'
              : alertStatus == 'acknowledged'
              ? 'Acknowledged'
              : alertStatus == 'not_resolved'
              ? 'Not resolved'
              : 'Active alert';
          final circleFill = alertStatus == 'responded'
              ? const Color(0x55111827)
              : alertStatus == 'acknowledged'
              ? const Color(0x55F97316)
              : alertStatus == 'not_resolved'
              ? const Color(0x557C3AED)
              : const Color(0x55CB392B);
          final circleStroke = alertStatus == 'responded'
              ? const Color(0xFF111827)
              : alertStatus == 'acknowledged'
              ? const Color(0xFFEA580C)
              : alertStatus == 'not_resolved'
              ? const Color(0xFF6D28D9)
              : const Color(0xFFCB392B);
          // Distinct from live child/parent marker ids in LiveTrackingPanel.
          final markerId = _alertIsSelectedChild(data)
              ? 'sos-selected'
              : 'sos-$childKey';

          markers.add(
            Marker(
              markerId: MarkerId(markerId),
              position: point,
              anchor: const Offset(0.5, 0.98),
              icon: _markerIconForStatus(alertStatus),
              infoWindow: InfoWindow(
                title: '$sender - $statusLabel',
                snippet: pointLabel,
              ),
            ),
          );

          circles.add(
            Circle(
              circleId: CircleId('sos-radius-$markerId'),
              center: point,
              radius: 90,
              fillColor: circleFill,
              strokeColor: circleStroke,
              strokeWidth: 2,
            ),
          );
          sosMarkersWithPoint += 1;
        });

        final hasSosPoints = sosMarkersWithPoint > 0;
        // Heartbeat-based presence (lastSeen), independent of GPS fix quality.
        final childOnline = _isDeviceCommunicating() ||
            (_deviceId.startsWith('Student Device') && _childSessionActive);

        Widget mapActionChip({
          required String label,
          required Color color,
          required VoidCallback onTap,
        }) {
          return Material(
            color: Colors.transparent,
            child: InkWell(
              borderRadius: BorderRadius.circular(999),
              onTap: onTap,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 13,
                  vertical: 6,
                ),
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.6),
                    width: 1,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.4),
                      blurRadius: 8,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.check_circle_outline,
                      color: Colors.white,
                      size: 14,
                    ),
                    const SizedBox(width: 5),
                    Text(
                      label,
                      style: const TextStyle(
                        fontFamily: _bf,
                        color: Colors.white,
                        fontSize: 10,
                        letterSpacing: 1.2,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        }

        Widget? sosActions;
        if (hasSosPoints && latestSosAlertId.isNotEmpty) {
          final isMapActive = latestSosStatus == 'active' ||
              latestSosStatus == 'verifying_speech';
          final isMapAck = latestSosStatus == 'acknowledged';
          final isMapDoneable = isMapAck ||
              latestSosStatus == 'not_resolved' ||
              latestSosStatus == 'responded';
          sosActions = Column(
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              if (isMapActive)
                mapActionChip(
                  label: 'ACKNOWLEDGE',
                  color: const Color(0xFFCB392B),
                  onTap: () => _acknowledgeAlert(latestSosAlertId),
                )
              else if (isMapAck)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    mapActionChip(
                      label: 'DONE',
                      color: const Color(0xFFEA580C),
                      onTap: () => _resolveAlertDone(latestSosAlertId),
                    ),
                    const SizedBox(width: 6),
                    mapActionChip(
                      label: 'NOT RESOLVED',
                      color: const Color(0xFF6D28D9),
                      onTap: () => _markAlertNotResolved(latestSosAlertId),
                    ),
                  ],
                )
              else if (isMapDoneable)
                mapActionChip(
                  label: 'DONE',
                  color: latestSosStatus == 'responded'
                      ? const Color(0xFF111827)
                      : const Color(0xFF6D28D9),
                  onTap: () => _resolveAlertDone(latestSosAlertId),
                ),
              if (hasSosPoints) ...[
                const SizedBox(height: 6),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFF7E1F14),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    sosMarkersWithPoint > 1
                        ? '$sosMarkersWithPoint SOS'
                        : 'SOS · $latestSosSender',
                    style: const TextStyle(
                      fontFamily: _bf,
                      color: AppColors.gold,
                      fontSize: 9,
                      letterSpacing: 1.2,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                if (latestSosLocationText.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      latestSosLabel.isEmpty
                          ? latestSosLocationText
                          : '$latestSosLocationText · $latestSosLabel',
                      style: TextStyle(
                        fontFamily: _bf,
                        color: Colors.white.withValues(alpha: 0.9),
                        fontSize: 9,
                      ),
                    ),
                  ),
              ],
            ],
          );
        }

        // Pull a fresh device doc once per SOS if we still have no map point.
        if (latestSosAlertId.isNotEmpty &&
            latestSosPoint == null &&
            _childUid.isNotEmpty &&
            _sosGpsRefreshForAlertId != latestSosAlertId) {
          _sosGpsRefreshForAlertId = latestSosAlertId;
          unawaited(_loadChildData(_childUid));
        }

        // Live child marker must follow realtime device/student GPS.
        // SOS keeps its own markers/circles — do not freeze the live pin on
        // the SOS snapshot while the device continues to move.
        final liveDevicePoint = _childDeviceCoordinates != null &&
                !_isDefaultManila(_childDeviceCoordinates)
            ? _childDeviceCoordinates
            : null;
        final trackingPoint = liveDevicePoint ?? latestSosPoint;
        final trackingGpsAvailable = trackingPoint != null &&
            !_isDefaultManila(trackingPoint);
        final trackingLabel = trackingPoint != null
            ? _formatCoordinateValue(trackingPoint)
            : (_isPlaceholderLocationText(_deviceLocation)
                ? 'No GPS yet'
                : _deviceLocation);
        final trackingSource = liveDevicePoint != null
            ? _childLocationSource
            : ((latestSosData?['locationSource'] ?? _childLocationSource)
                .toString());
        final trackingLastUpdate = liveDevicePoint != null
            ? _childLastLocationUpdate
            : (_asLocalDateTime(latestSosData?['timestamp']) ??
                _childLastLocationUpdate);

        // Heal alert docs that still say "pending" once we have a map point.
        if (latestSosData != null &&
            latestSosAlertId.isNotEmpty &&
            latestSosPoint != null &&
            _isPlaceholderLocationText(
              (latestSosData['location'] ?? '').toString(),
            )) {
          unawaited(
            _firestore.collection('emergency_alerts').doc(latestSosAlertId).set({
              'location': _formatCoordinateValue(latestSosPoint),
              'latitude': latestSosPoint.latitude,
              'longitude': latestSosPoint.longitude,
              'coordinates': GeoPoint(
                latestSosPoint.latitude,
                latestSosPoint.longitude,
              ),
              'locationSource': 'device_fallback',
              'locationBackfilledAt': FieldValue.serverTimestamp(),
            }, SetOptions(merge: true)),
          );
        }

        return LiveTrackingPanel(
          key: ValueKey('live-tracking-$_childUid-$_deviceId'),
          childName: _childName,
          childPosition: trackingPoint,
          childLocationLabel: trackingLabel,
          childLastUpdate: trackingLastUpdate,
          childOnline: childOnline,
          childGpsAvailable: trackingGpsAvailable || _childGpsAvailable,
          childLocationSharingEnabled: _childLocationSharingEnabled,
          deviceStatus: _deviceStatus,
          childLocationSource: trackingSource,
          childAccuracyMeters: liveDevicePoint != null
              ? _childAccuracyMeters
              : null,
          childLocationRevision: _childLocationRevision,
          sosMarkers: markers,
          sosCircles: circles,
          trackingEnabled: _liveTrackingEnabled,
          mapHeight: 240,
          onRefreshChild: () async {
            if (_childUid.isNotEmpty) await _loadChildData(_childUid);
          },
          onPinDeviceToMyGps: _pinDeviceToMyExactGps,
          onUseLiveDeviceGps: _useLiveSafewalkDeviceGps,
          childIsParentPinned:
              trackingSource.trim().toLowerCase() == 'phone_gps_exact',
          overlayTopTrailing: sosActions,
          webMapFallback: () => _buildWebMapFallback(
            contextLabel: 'Parent Live Tracking',
          ),
        );
      },
    );
  }

  Widget _buildProfileTab() {
    final linkedPreview = _linkedStudents.isEmpty
        ? 'None'
        : _linkedStudents.take(3).map((student) => student.name).join(', ') +
              (_linkedStudents.length > 3
                  ? ' +${_linkedStudents.length - 3} more'
                  : '');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _buildHeroCard(),
        const SizedBox(height: 18),
        _buildSectionLabel('PARENT PROFILE'),
        const SizedBox(height: 10),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 20),
          decoration: BoxDecoration(
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF05412B), Color(0xFF042D1F)],
            ),
            borderRadius: BorderRadius.circular(22),
            border: Border.all(color: AppColors.gold.withValues(alpha: 0.25)),
            boxShadow: [
              BoxShadow(
                color: AppColors.green.withValues(alpha: 0.2),
                blurRadius: 20,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: Column(
            children: [
              _RobotAvatar(mood: _avatarMood, size: 72),
              SizedBox(height: 14),
              Text(
                _parentName,
                style: TextStyle(
                  fontFamily: _hf,
                  color: AppColors.white,
                  fontSize: 26,
                  height: 1,
                  fontWeight: FontWeight.w300,
                  fontStyle: FontStyle.italic,
                ),
              ),
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: AppColors.gold.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: AppColors.gold.withValues(alpha: 0.4),
                  ),
                ),
                child: Text(
                  'PARENT / GUARDIAN',
                  style: TextStyle(
                    fontFamily: _bf,
                    color: AppColors.goldLt,
                    fontSize: 10,
                    letterSpacing: 3,
                    fontWeight: FontWeight.w400,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: AppColors.gold.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: AppColors.gold.withValues(alpha: 0.2),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.people_outline,
                      color: AppColors.gold,
                      size: 16,
                    ),
                    const SizedBox(width: 8),
                    Text(
                      '${_linkedStudents.length} Device${_linkedStudents.length == 1 ? '' : 's'} Paired',
                      style: TextStyle(
                        fontFamily: _bf,
                        color: AppColors.goldLt,
                        fontSize: 11,
                        letterSpacing: 0.5,
                        fontWeight: FontWeight.w400,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        _buildDashboardPanel(
          title: _parentName,
          subtitle: 'ACCOUNT DETAILS',
          children: [
            _buildDashboardRow(
              'Email',
              _parentEmail.isEmpty ? '-' : _parentEmail,
            ),
            const SizedBox(height: 8),
            _buildDashboardRow(
              'Primary phone',
              _parentPhone.isEmpty ? '-' : _parentPhone,
            ),
            const SizedBox(height: 8),
            _buildDashboardRow(
              'Secondary phone',
              _parentSecondaryPhone.isEmpty ? '-' : _parentSecondaryPhone,
            ),
            const SizedBox(height: 8),
            _buildDashboardRow(
              'Children',
              _linkedStudents.isEmpty ? 'None yet — use Devices tab' : linkedPreview,
            ),
            const SizedBox(height: 14),
            _buildPanelAction(label: 'EDIT PROFILE', onTap: _showProfileDialog),
          ],
        ),
        const SizedBox(height: 20),
        _buildSectionLabel('DANGER ZONE'),
        const SizedBox(height: 10),
        _buildSessionSecuritySection(),
      ],
    );
  }

  Widget _buildSessionSecuritySection() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF8F8),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(
          color: const Color(0xFFCB392B).withValues(alpha: 0.25),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'ACCOUNT',
            style: TextStyle(
              fontFamily: _bf,
              color: const Color(0xFFCB392B).withValues(alpha: 0.7),
              fontSize: 9,
              letterSpacing: 3,
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Session & Security',
            style: TextStyle(
              fontFamily: _hf,
              color: const Color(0xFF7E1F14),
              fontSize: 26,
              height: 1,
              fontWeight: FontWeight.w300,
              fontStyle: FontStyle.italic,
            ),
          ),
          const SizedBox(height: 12),
          Container(
            height: 1,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  const Color(0xFFCB392B).withValues(alpha: 0.3),
                  Colors.transparent,
                ],
              ),
            ),
          ),
          SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: Material(
              color: const Color(0xFFCB392B),
              borderRadius: BorderRadius.circular(10),
              child: InkWell(
                onTap: _confirmLogout,
                borderRadius: BorderRadius.circular(10),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 14,
                  ),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: const Color(0xFFCB392B).withValues(alpha: 0.5),
                    ),
                  ),
                  child: Text(
                    'LOG OUT',
                    style: TextStyle(
                      fontFamily: _bf,
                      color: AppColors.white,
                      fontSize: 11,
                      letterSpacing: 3,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDashboardPanel({
    required String title,
    required String subtitle,
    required List<Widget> children,
  }) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
      decoration: BoxDecoration(
        color: AppColors.white,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: AppColors.border),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 14,
            offset: const Offset(0, 5),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            subtitle,
            style: TextStyle(
              fontFamily: _bf,
              color: AppColors.goldDark,
              fontSize: 9,
              letterSpacing: 3,
              fontWeight: FontWeight.w500,
            ),
          ),
          SizedBox(height: 6),
          Text(
            title,
            style: TextStyle(
              fontFamily: _hf,
              color: AppColors.green,
              fontSize: 30,
              height: 1,
              fontWeight: FontWeight.w300,
              fontStyle: FontStyle.italic,
            ),
          ),
          SizedBox(height: 12),
          Container(
            height: 1,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [AppColors.border, Colors.transparent],
              ),
            ),
          ),
          SizedBox(height: 14),
          ...children,
        ],
      ),
    );
  }

  Widget _buildDashboardRow(String label, String value) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: AppColors.offWhite,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: AppColors.border),
      ),
      child: Row(
        children: [
          Text(
            label,
            style: TextStyle(
              fontFamily: _bf,
              color: AppColors.textSub,
              fontSize: 10,
              letterSpacing: 1.2,
              fontWeight: FontWeight.w500,
            ),
          ),
          SizedBox(width: 10),
          Expanded(
            child: Text(
              value,
              textAlign: TextAlign.right,
              style: TextStyle(
                fontFamily: _bf,
                color: AppColors.green,
                fontSize: 11,
                letterSpacing: 0.3,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPanelAction({
    required String label,
    required dynamic Function() onTap,
    bool isPrimary = true,
  }) {
    return Material(
      color: isPrimary ? AppColors.green : AppColors.white,
      borderRadius: BorderRadius.circular(10),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(10),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: Border.all(
              color: isPrimary
                  ? AppColors.gold.withValues(alpha: 0.45)
                  : AppColors.border,
            ),
          ),
          child: Text(
            label,
            style: TextStyle(
              fontFamily: _bf,
              color: isPrimary ? AppColors.white : AppColors.green,
              fontSize: 10,
              letterSpacing: 2.2,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      ),
    );
  }

  String _getDynamicGreeting() {
    final hour = DateTime.now().hour;
    if (hour < 12) return 'Good morning,';
    if (hour < 17) return 'Good afternoon,';
    return 'Good evening,';
  }

  Widget _buildHeroCard() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF05412B), Color(0xFF042D1F)],
        ),
        borderRadius: BorderRadius.circular(26),
        border: Border.all(
          color: AppColors.gold.withValues(alpha: 0.25),
          width: 1,
        ),
        boxShadow: [
          BoxShadow(
            color: AppColors.green.withValues(alpha: 0.25),
            blurRadius: 24,
            offset: const Offset(0, 10),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              _RobotAvatar(mood: _avatarMood, size: 40),
              SizedBox(width: 10),
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'SafeWalk',
                    style: TextStyle(
                      fontFamily: _hf,
                      color: AppColors.white,
                      fontSize: 22,
                      height: 1,
                      fontWeight: FontWeight.w300,
                    ),
                  ),
                  Text(
                    'PARENT / GUARDIAN',
                    style: TextStyle(
                      fontFamily: _bf,
                      color: AppColors.gold.withValues(alpha: 0.7),
                      fontSize: 9,
                      letterSpacing: 3,
                      fontWeight: FontWeight.w300,
                    ),
                  ),
                ],
              ),
              const Spacer(),
              _RobotAvatar(mood: _avatarMood, size: 42),
            ],
          ),
          SizedBox(height: 20),
          Text(
            _getDynamicGreeting(),
            style: TextStyle(
              fontFamily: _bf,
              color: AppColors.white.withValues(alpha: 0.7),
              fontSize: 13,
              letterSpacing: 1,
              fontWeight: FontWeight.w300,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            _parentName,
            style: TextStyle(
              fontFamily: _hf,
              color: AppColors.gold,
              fontSize: 44,
              height: 1,
              fontWeight: FontWeight.w300,
              fontStyle: FontStyle.italic,
            ),
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _StatusPill(
                label: () {
                  final hasDevice = _deviceId != 'Not linked' &&
                      !_deviceId.startsWith('Student Device');
                  if (hasDevice) {
                    return _isDeviceCommunicating()
                        ? 'Device Online'
                        : 'Device Offline';
                  }
                  return _childSessionActive
                      ? 'Student Online'
                      : 'Student Offline';
                }(),
                dotColor: () {
                  final hasDevice = _deviceId != 'Not linked' &&
                      !_deviceId.startsWith('Student Device');
                  final online = hasDevice
                      ? _isDeviceCommunicating()
                      : _childSessionActive;
                  return online
                      ? const Color(0xFF4ADE80)
                      : const Color(0xFFFF7F7F);
                }(),
              ),
              _StatusPill(
                label: _deviceId == 'Not linked'
                    ? 'Device Unlinked'
                    : 'Device Linked',
                dotColor: _deviceId == 'Not linked'
                    ? const Color(0xFFFF7F7F)
                    : AppColors.goldLt,
              ),
              _StatusPill(
                label: _alertsEnabled ? 'Alerts Enabled' : 'Alerts Paused',
                dotColor: _alertsEnabled
                    ? const Color(0xFF4ADE80)
                    : const Color(0xFFFF7F7F),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _RobotAvatar({required String mood, required double size}) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(size * 0.35),
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFF1A5E3D), Color(0xFF0B2C1E)],
        ),
        border: Border.all(color: AppColors.gold, width: size > 50 ? 2 : 1.4),
        boxShadow: [
          BoxShadow(
            color: AppColors.gold.withValues(alpha: 0.2),
            blurRadius: size > 50 ? 14 : 10,
          ),
        ],
      ),
      child: Stack(
        alignment: Alignment.center,
        children: [
          Container(
            width: size * 0.75,
            height: size * 0.55,
            decoration: BoxDecoration(
              color: const Color(0xFF041C12),
              borderRadius: BorderRadius.circular(size * 0.15),
              border: Border.all(
                color: AppColors.green.withValues(alpha: 0.5),
                width: 1,
              ),
            ),
            child: Stack(
              children: [
                Positioned(
                  top: size * 0.1,
                  left: size * 0.1,
                  right: size * 0.1,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceAround,
                    children: [
                      _buildRobotEye(mood, size),
                      _buildRobotEye(mood, size),
                    ],
                  ),
                ),
                Positioned(
                  bottom: size * 0.1,
                  left: 0,
                  right: 0,
                  child: Center(child: _buildRobotMouth(mood, size)),
                ),
                if (mood == 'angry')
                  Positioned(
                    top: size * 0.05,
                    left: 0,
                    right: 0,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceAround,
                      children: [
                        Transform.rotate(
                          angle: 0.3,
                          child: Container(
                            width: size * 0.2,
                            height: size * 0.04,
                            color: const Color(0xFFCB392B),
                          ),
                        ),
                        Transform.rotate(
                          angle: -0.3,
                          child: Container(
                            width: size * 0.2,
                            height: size * 0.04,
                            color: const Color(0xFFCB392B),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRobotEye(String mood, double size) {
    if (mood == 'heart_eyes') {
      return Icon(
        Icons.favorite,
        color: const Color(0xFFFF4B4B),
        size: size * 0.25,
      );
    }
    final color = mood == 'angry' ? const Color(0xFFCB392B) : AppColors.gold;
    return Container(
      width: size * 0.15,
      height: size * 0.15,
      decoration: BoxDecoration(
        color: color,
        shape: BoxShape.circle,
        boxShadow: [
          BoxShadow(
            color: color.withValues(alpha: 0.8),
            blurRadius: 4,
            spreadRadius: 1,
          ),
        ],
      ),
    );
  }

  Widget _buildRobotMouth(String mood, double size) {
    final width = size * 0.3;
    final height = size * 0.12;
    if (mood == 'angry') {
      return Container(
        width: width,
        height: size * 0.04,
        color: const Color(0xFFCB392B),
      );
    }
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: AppColors.gold, width: size * 0.03),
        ),
        borderRadius: BorderRadius.vertical(
          bottom: Radius.circular(size * 0.3),
        ),
      ),
    );
  }

  Widget _buildSectionLabel(String title) {
    return Row(
      children: [
        Text(
          title,
          style: TextStyle(
            fontFamily: _bf,
            color: AppColors.textSub,
            fontSize: 9,
            letterSpacing: 4,
            fontWeight: FontWeight.w400,
          ),
        ),
        SizedBox(width: 12),
        Expanded(
          child: Container(
            height: 1,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  AppColors.gold.withValues(alpha: 0.3),
                  Colors.transparent,
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildBottomNav() {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.white,
        border: Border(top: BorderSide(color: AppColors.border)),
        boxShadow: [
          BoxShadow(
            color: AppColors.gold.withValues(alpha: 0.06),
            blurRadius: 20,
            offset: const Offset(0, -4),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Gold gradient accent top line
          Container(
            height: 2,
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                colors: [
                  Colors.transparent,
                  AppColors.gold,
                  Colors.transparent,
                ],
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
            child: SafeArea(
              top: false,
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceAround,
                children: List.generate(_navItems.length, (index) {
                  final item = _navItems[index];
                  final selected = index == _selectedNavIndex;
                  return Expanded(
                    child: InkWell(
                      onTap: () => _onBottomNavTap(index),
                      borderRadius: BorderRadius.circular(14),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            AnimatedContainer(
                              duration: const Duration(milliseconds: 200),
                              width: 36,
                              height: 36,
                              decoration: BoxDecoration(
                                color: selected
                                    ? AppColors.green.withValues(alpha: 0.1)
                                    : Colors.transparent,
                                shape: BoxShape.circle,
                                border: selected
                                    ? Border.all(
                                        color: AppColors.gold.withValues(
                                          alpha: 0.3,
                                        ),
                                        width: 0.5,
                                      )
                                    : null,
                              ),
                              child: Icon(
                                item.icon,
                                size: 20,
                                color: selected
                                    ? AppColors.green
                                    : const Color(0xFFA6A49D),
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              item.label,
                              style: TextStyle(
                                fontFamily: _bf,
                                color: selected
                                    ? AppColors.green
                                    : const Color(0xFFA6A49D),
                                fontSize: 9,
                                letterSpacing: 1,
                                fontWeight: selected
                                    ? FontWeight.w600
                                    : FontWeight.w300,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────
//  Data models
// ─────────────────────────────────────────────────────────────────

class _LinkedStudent {
  final String uid;
  final String name;
  final String phone;
  final String deviceId;

  const _LinkedStudent({
    required this.uid,
    required this.name,
    required this.phone,
    required this.deviceId,
  });
}

class _InfoRow {
  final String label;
  final String value;
  const _InfoRow(this.label, this.value);
}

class _NavItem {
  final String label;
  final IconData icon;
  const _NavItem(this.label, this.icon);
}

// ─────────────────────────────────────────────────────────────────
//  Reusable Widgets
// ─────────────────────────────────────────────────────────────────

class _StatusPill extends StatelessWidget {
  final String label;
  final Color dotColor;
  const _StatusPill({required this.label, required this.dotColor});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xFF164837),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(
          color: AppColors.gold.withValues(alpha: 0.25),
          width: 0.8,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.circle, color: dotColor, size: 6),
          SizedBox(width: 6),
          Text(
            label,
            style: TextStyle(
              fontFamily: 'JosefinSans',
              color: Color(0xFFEAF2ED),
              fontSize: 10,
              letterSpacing: 1,
              fontWeight: FontWeight.w400,
            ),
          ),
        ],
      ),
    );
  }
}

class _AlertBadge extends StatelessWidget {
  final String label;
  final bool isActive;
  _AlertBadge({required this.label, required this.isActive});

  @override
  Widget build(BuildContext context) {
    final upper = label.toUpperCase();
    final isFalse = upper.contains('FALSE');
    final isResolved = upper.contains('RESOLVED');

    Color bg = AppColors.cream;
    Color border = AppColors.border;
    Color text = AppColors.textSub;

    if (isActive) {
      bg = const Color(0xFFCB392B).withValues(alpha: 0.1);
      border = const Color(0xFFCB392B).withValues(alpha: 0.3);
      text = const Color(0xFFCB392B);
    } else if (isFalse) {
      bg = const Color(0xFFFEF3C7);
      border = const Color(0xFFF59E0B).withValues(alpha: 0.5);
      text = const Color(0xFFB45309);
    } else if (isResolved) {
      bg = AppColors.green.withValues(alpha: 0.1);
      border = AppColors.green.withValues(alpha: 0.3);
      text = AppColors.green;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: border),
      ),
      child: Text(
        label.replaceAll('_', ' '),
        style: TextStyle(
          fontFamily: 'JosefinSans',
          fontSize: 9,
          letterSpacing: 2,
          color: text,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────
//  Luxury Input Field (matches login page style)
// ─────────────────────────────────────────────────────────────────

class _DashLuxuryField extends StatefulWidget {
  final String label;
  final String hint;
  final TextEditingController controller;
  final TextInputType keyboardType;

  const _DashLuxuryField({
    required this.label,
    required this.hint,
    required this.controller,
    this.keyboardType = TextInputType.text,
  });

  @override
  State<_DashLuxuryField> createState() => _DashLuxuryFieldState();
}

class _DashLuxuryFieldState extends State<_DashLuxuryField>
    with SingleTickerProviderStateMixin {
  late AnimationController _lineAnim;
  late Animation<double> _lineWidth;

  @override
  void initState() {
    super.initState();
    _lineAnim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 380),
    );
    _lineWidth = Tween<double>(
      begin: 0,
      end: 1,
    ).animate(CurvedAnimation(parent: _lineAnim, curve: Curves.easeOutCubic));
  }

  @override
  void dispose() {
    _lineAnim.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      onFocusChange: (hasFocus) =>
          hasFocus ? _lineAnim.forward() : _lineAnim.reverse(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.label,
            style: TextStyle(
              fontFamily: 'JosefinSans',
              fontSize: 9,
              letterSpacing: 4,
              color: AppColors.gold,
              fontWeight: FontWeight.w300,
            ),
          ),
          SizedBox(height: 8),
          Stack(
            children: [
              Container(
                decoration: BoxDecoration(
                  color: AppColors.white,
                  borderRadius: BorderRadius.circular(2),
                  border: Border.all(
                    color: AppColors.border.withValues(alpha: 0.6),
                    width: 1,
                  ),
                ),
                child: TextField(
                  controller: widget.controller,
                  keyboardType: widget.keyboardType,
                  obscureText: false,
                  style: TextStyle(
                    fontFamily: 'JosefinSans',
                    fontSize: 14,
                    letterSpacing: 1,
                    color: AppColors.textMain,
                    fontWeight: FontWeight.w300,
                  ),
                  cursorColor: AppColors.gold,
                  decoration: InputDecoration(
                    hintText: widget.hint,
                    hintStyle: TextStyle(
                      fontFamily: 'JosefinSans',
                      color: AppColors.textSub.withValues(alpha: 0.45),
                      fontSize: 13,
                      letterSpacing: 1,
                    ),
                    border: InputBorder.none,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 14,
                    ),
                    isDense: true,
                  ),
                ),
              ),
              Positioned(
                bottom: 0,
                left: 0,
                right: 0,
                child: AnimatedBuilder(
                  animation: _lineWidth,
                  builder: (_, __) => Align(
                    alignment: Alignment.centerLeft,
                    child: FractionallySizedBox(
                      widthFactor: _lineWidth.value,
                      child: Container(height: 1.2, color: AppColors.gold),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}



class _StudentStatusCard extends StatelessWidget {
  final _LinkedStudent student;
  final bool isSelected;
  final VoidCallback? onTap;

  const _StudentStatusCard({
    required this.student,
    this.isSelected = false,
    this.onTap,
  });

  String _normalizePhoneForLookup(String raw) {
    final cleaned = raw.trim().replaceAll(RegExp(r'\s+|-'), '');
    if (cleaned.startsWith('+')) return cleaned;
    if (cleaned.startsWith('09') && cleaned.length == 11) {
      return '+63${cleaned.substring(1)}';
    }
    if (cleaned.startsWith('639') && cleaned.length == 12) {
      return '+$cleaned';
    }
    return cleaned;
  }

  @override
  Widget build(BuildContext context) {
    final firestore = FirebaseFirestore.instance;
    final rawPhone = student.phone.trim();
    final normalizedPhone = _normalizePhoneForLookup(rawPhone);

    return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
      stream: firestore.collection('devices').limit(50).snapshots(),
      builder: (context, deviceSnapshot) {
        return StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
          stream: firestore
              .collection('walk_sessions')
              .where('uid', isEqualTo: student.uid)
              .where('status', isEqualTo: 'active')
              .limit(1)
              .snapshots(),
          builder: (context, walkSnapshot) {
            Map<String, dynamic>? deviceData;
            if (deviceSnapshot.hasData) {
              final docs = deviceSnapshot.data!.docs;
              QueryDocumentSnapshot<Map<String, dynamic>>? matched;
              for (final doc in docs) {
                final data = doc.data();
                final devId = (data['deviceId'] ?? doc.id).toString().trim();
                final ownerUid = (data['studentUid'] ?? '').toString().trim();
                if (student.deviceId.trim().isNotEmpty &&
                    (devId == student.deviceId.trim() ||
                        doc.id == student.deviceId.trim())) {
                  matched = doc;
                  break;
                }
                if (ownerUid.isNotEmpty && ownerUid == student.uid) {
                  matched = doc;
                  break;
                }
              }
              if (matched == null && rawPhone.isNotEmpty) {
                for (final doc in docs) {
                  final phone = (doc.data()['phoneNumber'] ?? '')
                      .toString()
                      .trim();
                  if (phone.isEmpty) continue;
                  if (phone == rawPhone ||
                      _normalizePhoneForLookup(phone) == normalizedPhone) {
                    matched = doc;
                    break;
                  }
                }
              }
              // Never attach the shared LilyGo demo tracker to every child.
              deviceData = matched?.data();
            }

            final hasWalk =
                walkSnapshot.hasData && walkSnapshot.data!.docs.isNotEmpty;
            final walkData = hasWalk
                ? walkSnapshot.data!.docs.first.data()
                : null;

            final deviceStatus = (deviceData?['status'] ?? 'offline')
                .toString()
                .toLowerCase();
            final isOnline =
                deviceStatus == 'active' || deviceStatus == 'online';

            final activeRoute = hasWalk
                ? (walkData?['route'] ?? 'Active Route').toString()
                : 'No active route';
            final distanceKm = hasWalk
                ? (walkData?['distanceKm'] as num?)?.toDouble() ?? 0.0
                : 0.0;

            final locationField = deviceData?['location'];
            final coordinates = deviceData?['coordinates'];
            final latitude = deviceData?['latitude'];
            final longitude = deviceData?['longitude'];
            String locationStr = 'Unknown';
            if (coordinates is GeoPoint) {
              locationStr =
                  '${coordinates.latitude.toStringAsFixed(6)}, ${coordinates.longitude.toStringAsFixed(6)}';
            } else if (latitude is num &&
                longitude is num &&
                (latitude.abs() > 0.0001 || longitude.abs() > 0.0001)) {
              locationStr =
                  '${latitude.toDouble().toStringAsFixed(6)}, ${longitude.toDouble().toStringAsFixed(6)}';
            } else if (locationField is GeoPoint) {
              locationStr =
                  '${locationField.latitude.toStringAsFixed(6)}, ${locationField.longitude.toStringAsFixed(6)}';
            } else if (deviceData?['locationText'] != null &&
                deviceData!['locationText'].toString().trim().isNotEmpty) {
              locationStr = deviceData['locationText'].toString();
            } else if (locationField != null &&
                locationField.toString().trim().isNotEmpty) {
              locationStr = locationField.toString();
            }

            return GestureDetector(
              onTap: onTap,
              child: Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: AppColors.white,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(
                    color: isSelected
                        ? AppColors.gold
                        : (isOnline
                              ? AppColors.green.withValues(alpha: 0.35)
                              : AppColors.border),
                    width: isSelected ? 1.5 : 1.0,
                  ),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.04),
                      blurRadius: 8,
                      offset: const Offset(0, 3),
                    ),
                  ],
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 32,
                          height: 32,
                          decoration: BoxDecoration(
                            color: isOnline
                                ? const Color(0xFFE8F5E9)
                                : AppColors.cream,
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Icon(
                            Icons.person,
                            size: 17,
                            color: isOnline
                                ? AppColors.green
                                : AppColors.textSub,
                          ),
                        ),
                        SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                student.name.toUpperCase(),
                                style: TextStyle(
                                  fontFamily: 'JosefinSans',
                                  fontSize: 13,
                                  fontWeight: FontWeight.bold,
                                  color: AppColors.green,
                                  letterSpacing: 1.5,
                                ),
                              ),
                              Text(
                                isOnline ? 'ONLINE' : 'OFFLINE',
                                style: TextStyle(
                                  fontFamily: 'JosefinSans',
                                  fontSize: 9,
                                  fontWeight: FontWeight.w600,
                                  color: isOnline
                                      ? AppColors.green
                                      : AppColors.textSub,
                                  letterSpacing: 1,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    SizedBox(height: 12),
                    Divider(color: AppColors.border, height: 1),
                    const SizedBox(height: 10),
                    _buildDetailRow('Route', activeRoute),
                    const SizedBox(height: 6),
                    _buildDetailRow('Location', locationStr),
                    if (hasWalk) ...[
                      SizedBox(height: 6),
                      _buildDetailRow(
                        'Distance',
                        '${distanceKm.toStringAsFixed(1)} km',
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildDetailRow(String label, String value) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 80,
          child: Text(
            label,
            style: TextStyle(
              fontFamily: 'JosefinSans',
              fontSize: 11,
              fontWeight: FontWeight.w500,
              color: AppColors.textSub,
            ),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: TextStyle(
              fontFamily: 'JosefinSans',
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: AppColors.textMain,
            ),
          ),
        ),
      ],
    );
  }
}
