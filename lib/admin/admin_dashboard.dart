import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'add_device_page.dart';
import 'admin_device_requests_panel.dart';
import 'movement_history_page.dart';
import '../auth/auth_service.dart';
import '../login_dashboard/login_page.dart';
import '../main.dart' show themeController;
import '../theme/app_theme.dart';
import '../utils/google_maps_web_guard.dart';
import '../services/guardian_service.dart';
import '../services/notification_service.dart';
import '../services/parent_device_service.dart';
import '../services/print_service.dart';
import '../services/relationship_service.dart';
import '../services/report_document_service.dart';
import '../services/system_admin_service.dart';
import '../services/system_settings_service.dart';
import '../config/app_config.dart';
import '../utils/manila_time.dart';

class AdminDashboardPage extends StatefulWidget {
  const AdminDashboardPage({super.key});

  @override
  State<AdminDashboardPage> createState() => _AdminDashboardPageState();
}

class _AdminDashboardPageState extends State<AdminDashboardPage> {
  final AuthService _authService = AuthService();
  final SystemAdminService _systemAdminService = SystemAdminService();
  final NotificationService _notificationService = NotificationService();
  final RelationshipService _relationshipService = RelationshipService();


  String _selectedFilter = 'all';
  String _searchText = '';
  int _selectedMenuIndex = 0;

  GoogleMapController? _adminMapController;
  LatLng? _lastFocusedAdminPoint;
  BitmapDescriptor? _sosMarkerIcon;
  BitmapDescriptor? _respondedMarkerIcon;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _devicesStreamSub;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _usersStreamSub;
  final Map<String, Map<String, dynamic>> _devicesById =
      <String, Map<String, dynamic>>{};
  final Map<String, Map<String, dynamic>> _devicesByPhone =
      <String, Map<String, dynamic>>{};
  final Map<String, Map<String, dynamic>> _usersByUid =
      <String, Map<String, dynamic>>{};
  final Set<String> _backfilledAdminAlertIds = <String>{};
  final Set<String> _clearedAdminAlertIds = <String>{};

  static const LatLng _defaultMapCenter = LatLng(14.5995, 120.9842);
  static final Set<Factory<OneSequenceGestureRecognizer>>
  _mapGestureRecognizers = <Factory<OneSequenceGestureRecognizer>>{
    Factory<OneSequenceGestureRecognizer>(() => EagerGestureRecognizer()),
  };

  final List<_AdminMenuItem> _menuItems = const [
    _AdminMenuItem('User Management', Icons.people_alt_outlined),
    _AdminMenuItem('Device Management', Icons.memory_outlined),
    _AdminMenuItem('Parent Devices', Icons.devices_other_outlined),
    _AdminMenuItem('Emergency Alerts', Icons.warning_amber_rounded),
    _AdminMenuItem('Login Activity', Icons.login_outlined),
    _AdminMenuItem('Reports', Icons.assessment_outlined),
    _AdminMenuItem('Movement History Reports', Icons.timeline_outlined),
    _AdminMenuItem('Emergency Settings', Icons.tune_outlined),
    _AdminMenuItem('Logout', Icons.logout_rounded),
  ];

  @override
  void initState() {
    super.initState();
    _prepareMapMarkers();
    _startLocationFallbackStreams();
  }

  @override
  void dispose() {
    _devicesStreamSub?.cancel();
    _usersStreamSub?.cancel();
    _adminMapController?.dispose();
    super.dispose();
  }

  void _startLocationFallbackStreams() {
    _devicesStreamSub = FirebaseFirestore.instance
        .collection('devices')
        .snapshots()
        .listen((snapshot) {
          _devicesById.clear();
          _devicesByPhone.clear();
          for (final doc in snapshot.docs) {
            final data = doc.data();
            _devicesById[doc.id] = data;
            final devId = (data['deviceId'] ?? '').toString().trim();
            if (devId.isNotEmpty) {
              _devicesById[devId] = data;
            }
            final phone = (data['phoneNumber'] ?? '').toString().trim();
            if (phone.isNotEmpty) {
              _devicesByPhone[phone] = data;
            }
          }
          if (mounted) setState(() {});
        }, onError: (_) {});

    _usersStreamSub = FirebaseFirestore.instance
        .collection('users')
        .snapshots()
        .listen((snapshot) {
          _usersByUid.clear();
          for (final doc in snapshot.docs) {
            _usersByUid[doc.id] = doc.data();
          }
          if (mounted) setState(() {});
        }, onError: (_) {});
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
      ..color = Colors.black.withOpacity(0.22)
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
      final dark = await _buildSosMarkerBytes(color: const Color(0xFF111827));
      if (!mounted) return;
      setState(() {
        if (red.isNotEmpty) {
          _sosMarkerIcon = BitmapDescriptor.bytes(red, width: 38, height: 38);
        }
        if (dark.isNotEmpty) {
          _respondedMarkerIcon =
              BitmapDescriptor.bytes(dark, width: 38, height: 38);
        }
      });
    } catch (_) {}
  }

  BitmapDescriptor _markerIconForStatus(String status) {
    if (status == 'responded') {
      return _respondedMarkerIcon ??
          BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueAzure);
    }
    if (status == 'acknowledged') {
      return BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueOrange);
    }
    if (status == 'not_resolved') {
      return BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueViolet);
    }
    return _sosMarkerIcon ??
        BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueRed);
  }

  bool _isSamePoint(LatLng a, LatLng b) {
    const tolerance = 0.00001;
    return (a.latitude - b.latitude).abs() <= tolerance &&
        (a.longitude - b.longitude).abs() <= tolerance;
  }

  void _focusAdminMapOnPoint(
    LatLng point, {
    double zoom = 16,
    bool force = false,
  }) {
    final controller = _adminMapController;
    if (controller == null) return;
    if (!force &&
        _lastFocusedAdminPoint != null &&
        _isSamePoint(_lastFocusedAdminPoint!, point)) {
      return;
    }
    _lastFocusedAdminPoint = point;
    try {
      controller
          .animateCamera(
            CameraUpdate.newCameraPosition(
              CameraPosition(target: point, zoom: zoom),
            ),
          )
          .catchError((_) {});
    } catch (_) {}
  }

  void _showMessage(String message, {bool isError = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: isError ? Colors.red.shade700 : AppColors.green,
      ),
    );
  }

  Map<String, dynamic> _clearedLocationPatch() => {
        'locationCleared': true,
        'location': 'Location removed',
        'locationText': 'Location removed',
        'currentLocation': FieldValue.delete(),
        'coordinates': FieldValue.delete(),
        'latitude': FieldValue.delete(),
        'longitude': FieldValue.delete(),
        'lat': FieldValue.delete(),
        'lng': FieldValue.delete(),
        'lon': FieldValue.delete(),
      };

  void _applyLocalLocationClear({
    required String senderUid,
    required Set<String> deviceIds,
  }) {
    void clearMap(Map<String, dynamic> data) {
      data['locationCleared'] = true;
      data['location'] = 'Location removed';
      data['locationText'] = 'Location removed';
      data.remove('currentLocation');
      data.remove('coordinates');
      data.remove('latitude');
      data.remove('longitude');
      data.remove('lat');
      data.remove('lng');
      data.remove('lon');
    }

    if (senderUid.isNotEmpty) {
      final user = _usersByUid[senderUid];
      if (user != null) clearMap(user);
    }
    for (final id in deviceIds) {
      final device = _devicesById[id];
      if (device != null) clearMap(device);
    }
    if (mounted) setState(() {});
  }

  bool _isFalseAlarmStatus(Map<String, dynamic> data) {
    final status = (data['status'] ?? '').toString().toLowerCase().trim();
    return data['falseAlarm'] == true ||
        status == 'false_alarm' ||
        status == 'cancelled_false_trigger';
  }

  Future<void> _collectDeviceDocIds(
    Set<String> ids,
    String lookupId,
  ) async {
    final trimmed = lookupId.trim();
    if (trimmed.isEmpty || trimmed == 'Not linked') return;
    final db = FirebaseFirestore.instance;
    final direct = await db.collection('devices').doc(trimmed).get();
    if (direct.exists) ids.add(direct.id);
    final byField = await db
        .collection('devices')
        .where('deviceId', isEqualTo: trimmed)
        .get();
    for (final doc in byField.docs) {
      ids.add(doc.id);
    }
  }

  Future<void> _collectAlerts(
    Map<String, DocumentReference<Map<String, dynamic>>> refs,
    Set<String> markedIds,
    String field,
    String value,
  ) async {
    final trimmed = value.trim();
    if (trimmed.isEmpty) return;
    final snap = await FirebaseFirestore.instance
        .collection('emergency_alerts')
        .where(field, isEqualTo: trimmed)
        .get();
    for (final doc in snap.docs) {
      if (_isFalseAlarmStatus(doc.data())) continue;
      refs[doc.id] = doc.reference;
      markedIds.add(doc.id);
      _clearedAdminAlertIds.add(doc.id);
    }
  }

  Future<void> _removeLocationAndAlerts(String alertId) async {
    if (alertId.isEmpty || _clearedAdminAlertIds.contains(alertId)) return;
    final markedIds = <String>{alertId};
    _clearedAdminAlertIds.add(alertId);
    if (mounted) setState(() {});
    try {
      final db = FirebaseFirestore.instance;
      final alertRef = db.collection('emergency_alerts').doc(alertId);
      final snap = await alertRef.get();
      if (!snap.exists) {
        _showMessage('Done. Location and alerts removed.');
        return;
      }
      final data = snap.data() ?? <String, dynamic>{};
      if (_isFalseAlarmStatus(data)) {
        _clearedAdminAlertIds.remove(alertId);
        _showMessage(
          "Student reported this alert as a false alarm (miss-clicked device).",
        );
        return;
      }

      final senderUid =
          (data['uid'] ?? data['studentUid'] ?? '').toString().trim();
      final deviceId = (data['deviceId'] ?? '').toString().trim();
      final phone = (data['phoneNumber'] ?? '').toString().trim();
      final linkedDeviceId = senderUid.isEmpty
          ? ''
          : (_usersByUid[senderUid]?['linkedDeviceId'] ?? '').toString().trim();

      final alertRefs = <String, DocumentReference<Map<String, dynamic>>>{
        alertId: alertRef,
      };
      await _collectAlerts(alertRefs, markedIds, 'uid', senderUid);
      await _collectAlerts(alertRefs, markedIds, 'studentUid', senderUid);
      await _collectAlerts(alertRefs, markedIds, 'deviceId', deviceId);
      await _collectAlerts(alertRefs, markedIds, 'deviceId', linkedDeviceId);
      await _collectAlerts(alertRefs, markedIds, 'phoneNumber', phone);

      final deviceIds = <String>{};
      await _collectDeviceDocIds(deviceIds, deviceId);
      await _collectDeviceDocIds(deviceIds, linkedDeviceId);
      if (senderUid.isNotEmpty) {
        final byStudent = await db
            .collection('devices')
            .where('studentUid', isEqualTo: senderUid)
            .get();
        for (final doc in byStudent.docs) {
          deviceIds.add(doc.id);
        }
      }
      if (phone.isNotEmpty) {
        final byPhone = await db
            .collection('devices')
            .where('phoneNumber', isEqualTo: phone)
            .get();
        for (final doc in byPhone.docs) {
          deviceIds.add(doc.id);
        }
      }

      _applyLocalLocationClear(senderUid: senderUid, deviceIds: deviceIds);

      final writes = <void Function(WriteBatch batch)>[];
      if (senderUid.isNotEmpty) {
        final userRef = db.collection('users').doc(senderUid);
        writes.add(
          (batch) => batch.set(
            userRef,
            _clearedLocationPatch(),
            SetOptions(merge: true),
          ),
        );
      }
      for (final id in deviceIds) {
        final deviceRef = db.collection('devices').doc(id);
        writes.add(
          (batch) => batch.set(
            deviceRef,
            _clearedLocationPatch(),
            SetOptions(merge: true),
          ),
        );
      }
      for (final ref in alertRefs.values) {
        writes.add((batch) => batch.delete(ref));
      }

      var start = 0;
      while (start < writes.length) {
        final batch = db.batch();
        final end = start + 400 > writes.length ? writes.length : start + 400;
        for (var i = start; i < end; i++) {
          writes[i](batch);
        }
        await batch.commit();
        start = end;
      }

      _showMessage('Done. Location and alerts removed.');
    } catch (e) {
      _clearedAdminAlertIds.removeAll(markedIds);
      if (mounted) setState(() {});
      _showMessage('Failed to remove alert: $e', isError: true);
    }
  }

  Future<void> _handleAlertAction(String alertId, String currentStatus) async {
    final status = currentStatus.toLowerCase().trim();
    if (status == 'false_alarm' || status == 'cancelled_false_trigger') {
      _showMessage("Student reported this alert as a false alarm (miss-clicked device).");
      return;
    }
    if (status == 'resolved' ||
        status == 'responded' ||
        status == 'acknowledged' ||
        status == 'not_resolved') {
      await _removeLocationAndAlerts(alertId);
      return;
    }

    try {
      await FirebaseFirestore.instance
          .collection('emergency_alerts')
          .doc(alertId)
          .set({
        'status': 'responded',
        'respondedAt': FieldValue.serverTimestamp(),
        'respondedBy': FirebaseAuth.instance.currentUser?.uid ?? 'admin',
        'locationCleared': false,
      }, SetOptions(merge: true));
      _showMessage('Issue responded. Marker is now dark.');
    } catch (e) {
      _showMessage('Failed to respond to alert: $e', isError: true);
    }
  }

  Widget _buildAdminMapActionChip({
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
          padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 6),
          decoration: BoxDecoration(
            color: color,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: Colors.white.withOpacity(0.6)),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.35),
                blurRadius: 8,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 10,
              letterSpacing: 1.2,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ),
    );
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

  LatLng? _coordinatesFromText(String text) {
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

  bool _isDefaultManila(LatLng? p) {
    if (p == null) return false;
    return (p.latitude - 14.5995).abs() < 0.005 &&
        (p.longitude - 120.9842).abs() < 0.005;
  }

  String _formatLocationField(dynamic loc) {
    if (loc == null) return '-';
    if (loc is GeoPoint) {
      if (!_isValidLatLng(loc.latitude, loc.longitude)) return 'Pending GPS Fix';
      return '${loc.latitude.toStringAsFixed(6)}, ${loc.longitude.toStringAsFixed(6)}';
    }
    final text = loc.toString().trim();
    if (text.isEmpty) return '-';
    return text;
  }

  LatLng? _extractDirectCoordinatesFromMap(Map<String, dynamic> data) {
    final candidates = <LatLng>[];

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

    final location = data['location'];
    if (location is GeoPoint) {
      if (_isValidLatLng(location.latitude, location.longitude)) {
        candidates.add(LatLng(location.latitude, location.longitude));
      }
    } else if (location is String) {
      final fromTxt = _coordinatesFromText(location);
      if (fromTxt != null) candidates.add(fromTxt);
    }

    final locationText = data['locationText'];
    if (locationText is String) {
      final fromTxt = _coordinatesFromText(locationText);
      if (fromTxt != null) candidates.add(fromTxt);
    }

    if (candidates.isEmpty) return null;
    for (final c in candidates) {
      if (!_isDefaultManila(c)) return c;
    }
    return candidates.first;
  }

  LatLng? _extractAlertCoordinates(
    Map<String, dynamic> data, {
    String? alertId,
  }) {
    final status = (data['status'] ?? '').toString().toLowerCase();
    if ((alertId != null && _clearedAdminAlertIds.contains(alertId)) ||
        data['locationCleared'] == true ||
        data['falseAlarm'] == true ||
        status == 'false_alarm' ||
        status == 'cancelled_false_trigger' ||
        status == 'resolved') {
      return null;
    }

    final directAlertPoint = _extractDirectCoordinatesFromMap(data);

    final senderUid =
        (data['uid'] ?? data['studentUid'] ?? '').toString().trim();
    final studentData = senderUid.isNotEmpty ? _usersByUid[senderUid] : null;
    final alertDeviceId = (data['deviceId'] ?? '').toString().trim();
    final linkedDeviceId = alertDeviceId.isNotEmpty
        ? alertDeviceId
        : (studentData?['linkedDeviceId'] ?? '').toString().trim();
    final alertPhone = (data['phoneNumber'] ??
            studentData?['phoneNumber'] ??
            '')
        .toString()
        .trim();

    Map<String, dynamic>? deviceData;
    if (linkedDeviceId.isNotEmpty) {
      deviceData = _devicesById[linkedDeviceId];
    }
    if (deviceData == null && alertPhone.isNotEmpty) {
      deviceData = _devicesByPhone[alertPhone];
    }
    if (deviceData == null && senderUid.isNotEmpty) {
      for (final dev in _devicesById.values) {
        if ((dev['studentUid'] ?? '').toString().trim() == senderUid) {
          deviceData = dev;
          break;
        }
      }
    }

    final devicePoint = deviceData != null
        ? _extractDirectCoordinatesFromMap(deviceData)
        : null;
    final studentPoint = studentData != null
        ? _extractDirectCoordinatesFromMap(studentData)
        : null;

    LatLng? bestFallback;
    final deviceValid = devicePoint != null && !_isDefaultManila(devicePoint);
    final studentValid =
        studentPoint != null && !_isDefaultManila(studentPoint);
    final alertValid =
        directAlertPoint != null && !_isDefaultManila(directAlertPoint);

    if (studentValid) {
      bestFallback = studentPoint;
    } else if (deviceValid) {
      bestFallback = devicePoint;
    } else {
      bestFallback = studentPoint ?? devicePoint;
    }

    final locationSource =
        (data['locationSource'] ?? '').toString().toLowerCase();
    final triggeredBy = (data['triggeredBy'] ?? '').toString().toLowerCase();
    final preferPhoneAlert = locationSource.startsWith('phone_gps') ||
        triggeredBy == 'student_dashboard';
    final preferDeviceAlert = locationSource == 'device_gps' ||
        locationSource == 'fresh_gps' ||
        locationSource == 'gps' ||
        locationSource == 'lbs_approximate' ||
        locationSource == 'device_lbs' ||
        triggeredBy == 'iot_device';

    // Phone SOS must keep the alert's phone GPS. Only IoT/device alerts follow
    // the tracker pin. Never steal coordinates from an unrelated device.
    final LatLng? resolved;
    if (preferPhoneAlert && alertValid) {
      resolved = directAlertPoint;
    } else if (preferDeviceAlert && deviceValid) {
      resolved = devicePoint;
    } else if (alertValid) {
      resolved = directAlertPoint;
    } else if (preferDeviceAlert && studentValid) {
      resolved = studentPoint;
    } else {
      resolved = bestFallback ?? directAlertPoint;
    }

    // Only backfill empty/invalid alert coords — never overwrite a phone GPS pin
    // with a tracker or student profile coordinate.
    if (alertId != null &&
        alertId.isNotEmpty &&
        !_clearedAdminAlertIds.contains(alertId) &&
        resolved != null &&
        !_isDefaultManila(resolved) &&
        !alertValid &&
        !_backfilledAdminAlertIds.contains(alertId)) {
      _backfilledAdminAlertIds.add(alertId);
      final label = _formatCoordinateValue(resolved);
      FirebaseFirestore.instance
          .collection('emergency_alerts')
          .doc(alertId)
          .set({
            'coordinates': GeoPoint(resolved.latitude, resolved.longitude),
            'location': label,
            'latitude': resolved.latitude,
            'longitude': resolved.longitude,
          }, SetOptions(merge: true))
          .catchError((_) {});
    }

    return resolved;
  }

  String _formatCoordinateValue(LatLng? value) {
    if (value == null) return 'Unknown';
    return '${value.latitude.toStringAsFixed(6)}, ${value.longitude.toStringAsFixed(6)}';
  }

  String _resolveAlertSenderName(Map<String, dynamic> data) {
    final fullName = (data['fullName'] ?? '').toString().trim();
    if (fullName.isNotEmpty) return fullName;
    final studentName = (data['studentName'] ?? '').toString().trim();
    if (studentName.isNotEmpty) return studentName;
    final userName = (data['userName'] ?? '').toString().trim();
    if (userName.isNotEmpty) return userName;
    final email = (data['email'] ?? '').toString().trim();
    if (email.isNotEmpty) return email;
    return 'Unknown sender';
  }

  String _formatTimestamp(dynamic raw) {
    var dt = ManilaTime.tryParse(raw)?.toLocal();
    if (dt == null) return 'Unknown time';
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
          color: Color(0xFFFFF1B8),
          fontSize: 12,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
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
              child: Text('Cancel'),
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

  Future<void> _changePasswordDialog(
    String uid,
    String userName,
    String email,
  ) async {
    final newPassCtrl = TextEditingController();
    final confirmPassCtrl = TextEditingController();
    bool isLoading = false;
    bool obscureNew = true;
    bool obscureConfirm = true;

    await showDialog(
      context: context,
      barrierDismissible: false,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          backgroundColor: AppColors.white,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(4),
            side: BorderSide(color: AppColors.border.withOpacity(0.5)),
          ),
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'CHANGE PASSWORD',
                style: TextStyle(
                  fontSize: 10,
                  letterSpacing: 4,
                  color: AppColors.gold.withOpacity(0.9),
                  fontWeight: FontWeight.w300,
                ),
              ),
              SizedBox(height: 6),
              Text(
                userName,
                style: TextStyle(
                  fontFamily: 'CormorantGaramond',
                  fontSize: 22,
                  fontWeight: FontWeight.w300,
                  color: AppColors.green,
                ),
              ),
              Text(
                email,
                style: TextStyle(
                  fontSize: 12,
                  color: AppColors.textSub,
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: newPassCtrl,
                  obscureText: obscureNew,
                  decoration: InputDecoration(
                    labelText: 'New Password',
                    hintText: 'Minimum 6 characters',
                    border: OutlineInputBorder(
                      borderSide: BorderSide(color: AppColors.border.withOpacity(0.6)),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderSide: BorderSide(color: AppColors.border.withOpacity(0.6)),
                    ),
                    focusedBorder: const OutlineInputBorder(
                      borderSide: BorderSide(color: AppColors.green),
                    ),
                    isDense: true,
                    filled: true,
                    fillColor: AppColors.offWhite,
                    suffixIcon: IconButton(
                      icon: Icon(
                        obscureNew ? Icons.visibility_off_outlined : Icons.visibility_outlined,
                        color: AppColors.textSub,
                        size: 20,
                      ),
                      onPressed: () => setDialogState(() => obscureNew = !obscureNew),
                    ),
                  ),
                ),
                SizedBox(height: 14),
                TextField(
                  controller: confirmPassCtrl,
                  obscureText: obscureConfirm,
                  decoration: InputDecoration(
                    labelText: 'Confirm Password',
                    border: OutlineInputBorder(
                      borderSide: BorderSide(color: AppColors.border.withOpacity(0.6)),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderSide: BorderSide(color: AppColors.border.withOpacity(0.6)),
                    ),
                    focusedBorder: const OutlineInputBorder(
                      borderSide: BorderSide(color: AppColors.green),
                    ),
                    isDense: true,
                    filled: true,
                    fillColor: AppColors.offWhite,
                    suffixIcon: IconButton(
                      icon: Icon(
                        obscureConfirm ? Icons.visibility_off_outlined : Icons.visibility_outlined,
                        color: AppColors.textSub,
                        size: 20,
                      ),
                      onPressed: () => setDialogState(() => obscureConfirm = !obscureConfirm),
                    ),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: isLoading ? null : () => Navigator.pop(context),
              child: Text(
                'Cancel',
                style: TextStyle(color: AppColors.textSub),
              ),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: AppColors.green,
                foregroundColor: AppColors.goldLt,
                elevation: 0,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(2)),
              ),
              onPressed: isLoading
                  ? null
                  : () async {
                      final newPass = newPassCtrl.text.trim();
                      final confirmPass = confirmPassCtrl.text.trim();

                      if (newPass.length < 6) {
                        _showMessage('Password must be at least 6 characters.', isError: true);
                        return;
                      }
                      if (newPass != confirmPass) {
                        _showMessage('Passwords do not match.', isError: true);
                        return;
                      }

                      setDialogState(() => isLoading = true);
                      try {
                        final callable = FirebaseFunctions.instance
                            .httpsCallable('updateUserPassword');
                        await callable.call({
                          'uid': uid,
                          'newPassword': newPass,
                        });
                        if (mounted) Navigator.pop(context);
                        _showMessage('Password updated for $userName.');
                      } on FirebaseFunctionsException catch (e) {
                        _showMessage(
                          e.message ?? 'Failed to update password.',
                          isError: true,
                        );
                      } catch (e) {
                        _showMessage('Error: $e', isError: true);
                      } finally {
                        setDialogState(() => isLoading = false);
                      }
                    },
              child: isLoading
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: AppColors.goldLt,
                      ),
                    )
                  : Text('Update Password'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _logout() async {
    await _authService.signOut();
    if (!mounted) return;
    Navigator.pushAndRemoveUntil(
      context,
      MaterialPageRoute(builder: (_) => const LoginPage()),
      (route) => false,
    );
  }



  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: themeController,
      builder: (context, _) {
        AppColors.syncFromController(themeController);
        return Scaffold(
      backgroundColor: AppColors.offWhite,
      body: Stack(
        children: [
          const Positioned.fill(child: _AdminBackground()),
          // Top gradient accent bar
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
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                children: [
                  _buildTopBar(),
                  const SizedBox(height: 20),
                  Expanded(
                    child: Column(
                      children: [
                        _buildSummaryRow(),
                        const SizedBox(height: 16),
                        Expanded(
                          child: Row(
                            children: [
                              _buildMenuPanel(),
                              const SizedBox(width: 16),
                              Expanded(
                                flex: 3,
                                child: _buildContentArea(),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
      // Parents register devices in the Parent App. Admin FAB is optional
      // provisioning only (e.g. pre-create unused IDs) — not the primary path.
      floatingActionButton:
          _menuItems[_selectedMenuIndex].title == 'Device Management'
          ? FloatingActionButton.extended(
              backgroundColor: AppColors.green,
              foregroundColor: AppColors.goldLt,
              onPressed: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const AddDevicePage()),
                );
              },
              icon: const Icon(Icons.add),
              label: const Text(
                'PROVISION ID',
                style: TextStyle(letterSpacing: 2),
              ),
            )
          : null,
    );
      },
    );
  }

  String _getAdminGreeting() {
    final hour = DateTime.now().hour;
    if (hour < 12) return 'Good morning';
    if (hour < 17) return 'Good afternoon';
    return 'Good evening';
  }

  Widget _buildTopBar() {
    return Row(
      children: [
        Container(
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: AppColors.green,
            border: Border.all(color: AppColors.gold, width: 1.4),
            boxShadow: [
              BoxShadow(
                color: AppColors.green.withOpacity(0.18),
                blurRadius: 16,
              ),
            ],
          ),
          child: const Center(
            child: Text(
              'SW',
              style: TextStyle(
                fontFamily: 'CormorantGaramond',
                fontSize: 16,
                fontWeight: FontWeight.w300,
                color: AppColors.gold,
                letterSpacing: 1.5,
              ),
            ),
          ),
        ),
        const SizedBox(width: 14),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'SAFEWALK ADMIN',
              style: TextStyle(
                fontSize: 10,
                letterSpacing: 4,
                color: AppColors.goldDark,
                fontWeight: FontWeight.w400,
              ),
            ),
            Text(
              _getAdminGreeting(),
              style: const TextStyle(
                fontFamily: 'CormorantGaramond',
                fontSize: 18,
                fontWeight: FontWeight.w300,
                color: AppColors.green,
                fontStyle: FontStyle.italic,
              ),
            ),
          ],
        ),
        const Spacer(),
        ThemeToggleButton(controller: themeController),
      ],
    );
  }




  Widget _buildSummaryRow() {
    return Row(
      children: [
        _LuxurySummaryCard(
          title: 'USERS',
          icon: Icons.people_outline,
          stream: FirebaseFirestore.instance.collection('users').snapshots(),
        ),
        SizedBox(width: 12),
        _LuxurySummaryCard(
          title: 'DEVICES',
          icon: Icons.memory_outlined,
          stream: FirebaseFirestore.instance.collection('devices').snapshots(),
        ),
        SizedBox(width: 12),
        _LuxurySummaryCard(
          title: 'ALERTS',
          icon: Icons.warning_amber_rounded,
          stream: FirebaseFirestore.instance
              .collection('emergency_alerts')
              .snapshots(),
        ),
        SizedBox(width: 12),
        _LuxurySummaryCard(
          title: 'LOGINS',
          icon: Icons.login_outlined,
          stream: FirebaseFirestore.instance
              .collection('login_logs')
              .snapshots(),
        ),
      ],
    );
  }

  Widget _buildMenuPanel() {
    return Container(
      width: 290,
      decoration: BoxDecoration(
        color: AppColors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.border),
        boxShadow: [
          BoxShadow(
            color: AppColors.shadow,
            blurRadius: 24,
            offset: Offset(0, 10),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Column(
          children: [
            // Sidebar header with green gradient
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(18, 20, 18, 16),
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xFF05412B), Color(0xFF0B2C1E)],
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'NAVIGATION',
                    style: TextStyle(
                      fontSize: 9,
                      letterSpacing: 4,
                      color: AppColors.gold.withOpacity(0.8),
                      fontWeight: FontWeight.w300,
                    ),
                  ),
                  const SizedBox(height: 4),
                  const Text(
                    'Admin Panel',
                    style: TextStyle(
                      fontFamily: 'CormorantGaramond',
                      fontSize: 22,
                      fontWeight: FontWeight.w300,
                      color: AppColors.goldLt,
                      fontStyle: FontStyle.italic,
                    ),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView.separated(
                padding: const EdgeInsets.all(14),
                itemCount: _menuItems.length,
                separatorBuilder: (_, __) => const SizedBox(height: 8),
                itemBuilder: (context, index) {
                  final item = _menuItems[index];
                  final isSelected = _selectedMenuIndex == index;
                  final isLogout = item.title == 'Logout';

                  return InkWell(
                    onTap: () {
                      if (isLogout) {
                        _confirmLogout();
                      } else {
                        setState(() {
                          _selectedMenuIndex = index;
                        });
                      }
                    },
                    borderRadius: BorderRadius.circular(12),
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 200),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 13,
                      ),
                      decoration: BoxDecoration(
                        color: isSelected
                            ? AppColors.green.withOpacity(0.07)
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(12),
                        border: Border(
                          left: BorderSide(
                            color: isSelected
                                ? AppColors.gold
                                : Colors.transparent,
                            width: 3,
                          ),
                        ),
                      ),
                      child: Row(
                        children: [
                          Icon(
                            item.icon,
                            color: isLogout
                                ? const Color(0xFFCB392B)
                                : isSelected
                                ? AppColors.green
                                : AppColors.textSub,
                            size: 20,
                          ),
                          SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              item.title,
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: isSelected
                                    ? FontWeight.w600
                                    : FontWeight.w400,
                                color: isLogout
                                    ? const Color(0xFFCB392B)
                                    : isSelected
                                    ? AppColors.green
                                    : AppColors.textMain,
                              ),
                            ),
                          ),
                          if (isSelected && !isLogout)
                            Container(
                              width: 6,
                              height: 6,
                              decoration: const BoxDecoration(
                                shape: BoxShape.circle,
                                color: AppColors.gold,
                              ),
                            ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildContentArea() {
    final title = _menuItems[_selectedMenuIndex].title;
    switch (title) {
      case 'User Management':
        return _buildUserManagement();
      case 'Device Management':
        return _buildDeviceManagement();
      case 'Parent Devices':
        return _LuxuryPanel(
          title: 'PARENT DEVICE MONITOR',
          child: const AdminDeviceRequestsPanel(),
        );
      case 'Emergency Alerts':
        return _buildEmergencyAlerts();
      case 'Login Activity':
        return _buildLoginActivity();
      case 'Reports':
        return _buildReportsPanel();
      case 'Movement History Reports':
        return MovementHistoryReportsPage(
          systemAdminService: _systemAdminService,
        );
      case 'Emergency Settings':
        return const _EmergencySettingsPanel();
      default:
        return _buildUserManagement();
    }
  }

  Widget _buildReportsPanel() {
    return _LuxuryPanel(
      title: 'SYSTEM & MOVEMENT REPORTS',
      child: _AdminReportsBody(
        systemAdminService: _systemAdminService,
      ),
    );
  }

  Widget _buildUserManagement() {
    return _LuxuryPanel(
      title: 'REGISTERED USERS',
      child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
        stream: FirebaseFirestore.instance.collection('users').snapshots(),
        builder: (context, snapshot) {
          if (!snapshot.hasData) {
            return Center(child: CircularProgressIndicator());
          }

          final docs = snapshot.data!.docs;

          if (docs.isEmpty) {
            return Center(
              child: Text(
                'No registered users found.',
                style: TextStyle(color: AppColors.textSub),
              ),
            );
          }

          return ListView.separated(
            padding: const EdgeInsets.all(16),
            itemCount: docs.length,
            separatorBuilder: (_, __) => SizedBox(height: 12),
            itemBuilder: (context, index) {
              final data = docs[index].data();

              final fullName = (data['fullName'] ?? 'No Name').toString();
              final initial = fullName.isNotEmpty ? fullName[0].toUpperCase() : '?';
              final role = (data['role'] ?? 'unknown').toString();
              final roleColor = role == 'admin'
                  ? const Color(0xFF7E1F14)
                  : role == 'parent'
                  ? const Color(0xFF1A4D8F)
                  : AppColors.green;

              return Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: AppColors.white,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: AppColors.border),
                  boxShadow: [
                    BoxShadow(
                      color: AppColors.shadow,
                      blurRadius: 12,
                      offset: Offset(0, 5),
                    ),
                  ],
                ),
                child: Row(
                  children: [
                    // Initials Avatar
                    Container(
                      width: 46,
                      height: 46,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: AppColors.green,
                        border: Border.all(color: AppColors.gold, width: 1.2),
                        boxShadow: [
                          BoxShadow(
                            color: AppColors.green.withOpacity(0.18),
                            blurRadius: 10,
                          ),
                        ],
                      ),
                      child: Center(
                        child: Text(
                          initial,
                          style: TextStyle(
                            fontFamily: 'CormorantGaramond',
                            fontSize: 20,
                            color: AppColors.gold,
                            fontWeight: FontWeight.w300,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            fullName,
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: AppColors.green,
                            ),
                          ),
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            children: [
                              // Role badge
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 4,
                                ),
                                decoration: BoxDecoration(
                                  color: roleColor.withOpacity(0.08),
                                  borderRadius: BorderRadius.circular(6),
                                  border: Border.all(
                                    color: roleColor.withOpacity(0.35),
                                  ),
                                ),
                                child: Text(
                                  role.toUpperCase(),
                                  style: TextStyle(
                                    fontSize: 9,
                                    letterSpacing: 2,
                                    color: roleColor,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ),
                              _MiniTag(
                                label: data['email'] ?? 'No Email',
                              ),
                            ],
                          ),
                          SizedBox(height: 8),
                          Text(
                            (data['phoneNumber'] ?? 'No phone number').toString(),
                            style: TextStyle(
                              fontSize: 12,
                              color: AppColors.textSub,
                              letterSpacing: 0.3,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Tooltip(
                          message: ((data['accountStatus'] ?? 'active')
                                          .toString()
                                          .toLowerCase() ==
                                      'inactive')
                              ? 'Activate account'
                              : 'Deactivate account',
                          child: Container(
                            decoration: BoxDecoration(
                              color: AppColors.offWhite,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: AppColors.border),
                            ),
                            child: IconButton(
                              icon: Icon(
                                ((data['accountStatus'] ?? 'active')
                                            .toString()
                                            .toLowerCase() ==
                                        'inactive')
                                    ? Icons.person_add_alt_1_outlined
                                    : Icons.person_off_outlined,
                                color: ((data['accountStatus'] ?? 'active')
                                            .toString()
                                            .toLowerCase() ==
                                        'inactive')
                                    ? AppColors.bright
                                    : Colors.redAccent,
                                size: 20,
                              ),
                              onPressed: () => _toggleAccountStatus(
                                docs[index].id,
                                fullName,
                                (data['accountStatus'] ?? 'active').toString(),
                              ),
                            ),
                          ),
                        ),
                        SizedBox(width: 8),
                        Tooltip(
                          message: 'Change Password',
                          child: Container(
                            decoration: BoxDecoration(
                              color: AppColors.offWhite,
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: AppColors.border),
                            ),
                            child: IconButton(
                              icon: const Icon(
                                Icons.lock_reset_rounded,
                                color: AppColors.goldDark,
                                size: 20,
                              ),
                              onPressed: () => _changePasswordDialog(
                                docs[index].id,
                                fullName,
                                (data['email'] ?? '').toString(),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }

  Future<void> _toggleAccountStatus(
    String uid,
    String fullName,
    String currentStatus,
  ) async {
    final inactive = currentStatus.toLowerCase().trim() == 'inactive';
    final next = inactive ? 'active' : 'inactive';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(inactive ? 'Activate account?' : 'Deactivate account?'),
        content: Text(
          inactive
              ? 'Allow $fullName to sign in again?'
              : 'Prevent $fullName from signing in? Existing sessions should sign out on next launch.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(inactive ? 'Activate' : 'Deactivate'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await FirebaseFirestore.instance.collection('users').doc(uid).set({
      'accountStatus': next,
      'accountStatusUpdatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
    if (!mounted) return;
    _showMessage(
      inactive ? '$fullName activated.' : '$fullName deactivated.',
    );
  }

  Widget _buildDeviceManagement() {
    return _LuxuryPanel(
      title: 'REGISTERED DEVICES',
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Parent-registered devices appear here automatically. '
                  'Use this view to monitor ownership, status, and alerts. '
                  'Ordinary registration happens in the Parent App.',
                  style: TextStyle(
                    fontFamily: 'JosefinSans',
                    fontSize: 12,
                    color: AppColors.textSub,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  onChanged: (v) => setState(() => _searchText = v.trim()),
                  decoration: InputDecoration(
                    hintText: 'Search by Device ID, child, or parent',
                    prefixIcon: const Icon(Icons.search),
                    filled: true,
                    fillColor: AppColors.white,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(color: AppColors.border),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
              // No server orderBy(createdAt) — older docs without createdAt would vanish.
              stream: FirebaseFirestore.instance.collection('devices').snapshots(),
              builder: (context, snapshot) {
                if (snapshot.hasError) {
                  return Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        'Devices failed to load:\n${snapshot.error}',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.red.shade700),
                      ),
                    ),
                  );
                }
                if (!snapshot.hasData) {
                  return const Center(child: CircularProgressIndicator());
                }

                try {
                final q = _searchText.toLowerCase();
                final docs = snapshot.data!.docs.where((doc) {
                  if (q.isEmpty) return true;
                  final data = doc.data();
                  final id = (data['deviceId'] ?? doc.id).toString().toLowerCase();
                  final name = (data['deviceName'] ?? '').toString().toLowerCase();
                  final student =
                      (data['studentName'] ?? data['childName'] ?? '')
                          .toString()
                          .toLowerCase();
                  final parent =
                      (data['parentUid'] ?? '').toString().toLowerCase();
                  final parentName =
                      (data['parentName'] ?? '').toString().toLowerCase();
                  return id.contains(q) ||
                      name.contains(q) ||
                      student.contains(q) ||
                      parent.contains(q) ||
                      parentName.contains(q);
                }).toList();
                // createdAt/lastSeen may be Timestamp OR ISO strings (ESP32 REST).
                docs.sort((a, b) {
                  try {
                    final bMs = ManilaTime.millisOf(
                      b.data()['createdAt'] ?? b.data()['updatedAt'],
                    );
                    final aMs = ManilaTime.millisOf(
                      a.data()['createdAt'] ?? a.data()['updatedAt'],
                    );
                    return bMs.compareTo(aMs);
                  } catch (_) {
                    return 0;
                  }
                });

                if (docs.isEmpty) {
                  return Center(
                    child: Text(
                      'No devices found.',
                      style: TextStyle(color: AppColors.textSub),
                    ),
                  );
                }

                return ListView.separated(
                  padding: const EdgeInsets.all(16),
                  itemCount: docs.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 12),
                  itemBuilder: (context, index) {
                    final data = docs[index].data();
                    final status =
                        (data['status'] ?? '').toString().toLowerCase();
                    final inactive = status == 'inactive' ||
                        status == 'deleted' ||
                        data['isActive'] == false;
                    final isOnline = !inactive && _deviceIsOnline(data);
                    final deviceName =
                        (data['deviceName'] ?? 'No Name').toString();
                    final lastSeenLabel = ManilaTime.formatAny(
                      data['lastSeen'] ?? data['updatedAt'],
                      fallback: 'Never',
                    );

                    return Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: AppColors.white,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: AppColors.border),
                        boxShadow: [
                          BoxShadow(
                            color: AppColors.shadow,
                            blurRadius: 12,
                            offset: const Offset(0, 5),
                          ),
                        ],
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Container(
                                width: 42,
                                height: 42,
                                decoration: BoxDecoration(
                                  color: AppColors.green,
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(
                                    color: AppColors.gold,
                                    width: 1,
                                  ),
                                ),
                                child: const Icon(
                                  Icons.memory_rounded,
                                  color: AppColors.gold,
                                  size: 20,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Text(
                                  deviceName,
                                  style: const TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600,
                                    color: AppColors.green,
                                  ),
                                ),
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 5,
                                ),
                                decoration: BoxDecoration(
                                  color: inactive
                                      ? AppColors.cream
                                      : isOnline
                                          ? const Color(0xFFEAF7F0)
                                          : AppColors.cream,
                                  borderRadius: BorderRadius.circular(999),
                                ),
                                child: Text(
                                  inactive
                                      ? 'Inactive'
                                      : (isOnline ? 'Online' : 'Offline'),
                                  style: TextStyle(
                                    fontSize: 10,
                                    letterSpacing: 0.5,
                                    fontWeight: FontWeight.w600,
                                    color: inactive
                                        ? Colors.red.shade700
                                        : isOnline
                                            ? const Color(0xFF0E5B3C)
                                            : AppColors.textSub,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          _AdminInfoRow(
                            'Device ID',
                            (data['deviceId'] ?? '-').toString(),
                          ),
                          const SizedBox(height: 6),
                          _AdminInfoRow(
                            'Phone',
                            (data['phoneNumber'] ?? '-').toString(),
                          ),
                          const SizedBox(height: 6),
                          _AdminInfoRow('Last communication', lastSeenLabel),
                          const SizedBox(height: 6),
                          _AdminInfoRow(
                            'Location',
                            _formatLocationField(
                              data['location'] ?? data['coordinates'],
                            ),
                          ),
                          const SizedBox(height: 6),
                          _AdminInfoRow(
                            'Assigned child',
                            () {
                              final parentUid =
                                  (data['parentUid'] ?? '').toString().trim();
                              // Unpaired / no parent → do not show stale student names
                              // (e.g. removed "john" account leftovers).
                              if (parentUid.isEmpty) return 'Not assigned';
                              final child = (data['childName'] ??
                                      data['studentName'] ??
                                      '')
                                  .toString()
                                  .trim();
                              return child.isEmpty ? 'Not assigned' : child;
                            }(),
                          ),
                          const SizedBox(height: 6),
                          _AdminInfoRow(
                            'Parent name',
                            () {
                              final n = (data['parentName'] ?? '')
                                  .toString()
                                  .trim();
                              return n.isEmpty ? '—' : n;
                            }(),
                          ),
                          const SizedBox(height: 6),
                          _AdminInfoRow(
                            'Parent owner',
                            (data['parentUid'] ?? '').toString().trim().isEmpty
                                ? 'Unpaired / available'
                                : (data['parentUid']).toString(),
                          ),
                          const SizedBox(height: 6),
                          _AdminInfoRow(
                            'Registered by',
                            (data['registrationSource'] ??
                                    data['registeredByParentUid'] ??
                                    '—')
                                .toString(),
                          ),
                          const SizedBox(height: 12),
                          Wrap(
                            alignment: WrapAlignment.end,
                            spacing: 0,
                            runSpacing: 0,
                            children: [
                              TextButton.icon(
                                onPressed: () => _showDeviceDetailsSheet(
                                  context,
                                  docs[index].id,
                                  data,
                                ),
                                icon: const Icon(
                                  Icons.info_outline,
                                  size: 16,
                                  color: AppColors.green,
                                ),
                                label: const Text(
                                  'Details',
                                  style: TextStyle(
                                    color: AppColors.green,
                                    fontSize: 13,
                                    fontFamily: 'JosefinSans',
                                  ),
                                ),
                              ),
                              TextButton.icon(
                                onPressed: () => _assignParentDialog(
                                  context,
                                  docs[index].id,
                                  data,
                                ),
                                icon: const Icon(
                                  Icons.person_add_alt_1_outlined,
                                  size: 16,
                                  color: AppColors.green,
                                ),
                                label: const Text(
                                  'Assign Parent',
                                  style: TextStyle(
                                    color: AppColors.green,
                                    fontSize: 13,
                                    fontFamily: 'JosefinSans',
                                  ),
                                ),
                              ),
                              TextButton.icon(
                                onPressed: () => _editDeviceDialog(
                                  context,
                                  docs[index].id,
                                  data,
                                ),
                                icon: const Icon(
                                  Icons.edit,
                                  size: 16,
                                  color: AppColors.green,
                                ),
                                label: const Text(
                                  'Edit',
                                  style: TextStyle(
                                    color: AppColors.green,
                                    fontSize: 13,
                                    fontFamily: 'JosefinSans',
                                  ),
                                ),
                              ),
                              if (inactive)
                                TextButton.icon(
                                  onPressed: () => _activateDevice(
                                    docs[index].id,
                                    deviceName,
                                  ),
                                  icon: const Icon(
                                    Icons.power_settings_new,
                                    size: 16,
                                    color: AppColors.green,
                                  ),
                                  label: const Text(
                                    'Activate',
                                    style: TextStyle(
                                      color: AppColors.green,
                                      fontSize: 13,
                                      fontFamily: 'JosefinSans',
                                    ),
                                  ),
                                )
                              else
                                TextButton.icon(
                                  onPressed: () => _deleteDeviceConfirm(
                                    context,
                                    docs[index].id,
                                    deviceName,
                                  ),
                                  icon: const Icon(
                                    Icons.power_off_outlined,
                                    size: 16,
                                    color: Colors.red,
                                  ),
                                  label: const Text(
                                    'Deactivate',
                                    style: TextStyle(
                                      color: Colors.red,
                                      fontSize: 13,
                                      fontFamily: 'JosefinSans',
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    );
                  },
                );
                } catch (e, st) {
                  debugPrint('Device list build failed: $e\n$st');
                  return Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        'Device list error:\n$e',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: Colors.red.shade700),
                      ),
                    ),
                  );
                }
              },
            ),
          ),
        ],
      ),
    );
  }

  void _editDeviceDialog(BuildContext context, String docId, Map<String, dynamic> data) {
    // Device ID is locked to the Firestore document id to prevent doc/field drift.
    final lockedDeviceId = docId.trim();
    final deviceIdCtrl = TextEditingController(text: lockedDeviceId);
    final deviceNameCtrl = TextEditingController(text: (data['deviceName'] ?? '').toString());
    final phoneCtrl = TextEditingController(text: (data['phoneNumber'] ?? '').toString());
    final initialLoc = _formatLocationField(data['location'] ?? data['coordinates']);
    final locationCtrl = TextEditingController(text: initialLoc == '-' ? '' : initialLoc);
    final studentUidCtrl = TextEditingController(text: (data['studentUid'] ?? '').toString());
    bool saving = false;
    bool detectingLocation = false;

    showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              backgroundColor: AppColors.offWhite,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
              title: const Text(
                'Edit Device Details',
                style: TextStyle(
                  fontFamily: 'CormorantGaramond',
                  color: AppColors.green,
                  fontWeight: FontWeight.bold,
                ),
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    TextField(
                      controller: deviceIdCtrl,
                      readOnly: true,
                      enabled: false,
                      decoration: const InputDecoration(
                        labelText: 'Device ID (locked — matches registry document)',
                        labelStyle: TextStyle(color: AppColors.green, fontFamily: 'JosefinSans'),
                        focusedBorder: UnderlineInputBorder(borderSide: BorderSide(color: AppColors.gold)),
                        helperText: 'To use a new ID, register a new device instead.',
                      ),
                      style: const TextStyle(fontFamily: 'JosefinSans'),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: deviceNameCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Device Name',
                        labelStyle: TextStyle(color: AppColors.green, fontFamily: 'JosefinSans'),
                        focusedBorder: UnderlineInputBorder(borderSide: BorderSide(color: AppColors.gold)),
                      ),
                      style: const TextStyle(fontFamily: 'JosefinSans'),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: phoneCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Phone Number',
                        labelStyle: TextStyle(color: AppColors.green, fontFamily: 'JosefinSans'),
                        focusedBorder: UnderlineInputBorder(borderSide: BorderSide(color: AppColors.gold)),
                      ),
                      style: const TextStyle(fontFamily: 'JosefinSans'),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: locationCtrl,
                      decoration: InputDecoration(
                        labelText: 'Location (Coordinates or Address)',
                        labelStyle: const TextStyle(color: AppColors.green, fontFamily: 'JosefinSans'),
                        focusedBorder: const UnderlineInputBorder(borderSide: BorderSide(color: AppColors.gold)),
                        suffixIcon: IconButton(
                          icon: detectingLocation
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(strokeWidth: 2, color: AppColors.green),
                                )
                              : const Icon(Icons.my_location_rounded, color: AppColors.green, size: 20),
                          tooltip: 'Detect Exact Device Location',
                          onPressed: detectingLocation
                              ? null
                              : () async {
                                  setDialogState(() => detectingLocation = true);
                                  try {
                                    LocationPermission perm = await Geolocator.checkPermission();
                                    if (perm == LocationPermission.denied) {
                                      perm = await Geolocator.requestPermission();
                                    }
                                    if (perm != LocationPermission.denied &&
                                        perm != LocationPermission.deniedForever) {
                                      final pos = await Geolocator.getCurrentPosition(
                                        desiredAccuracy: LocationAccuracy.high,
                                        timeLimit: const Duration(seconds: 12),
                                      );
                                      locationCtrl.text =
                                          '${pos.latitude.toStringAsFixed(6)}, ${pos.longitude.toStringAsFixed(6)}';
                                    }
                                  } catch (e) {
                                    debugPrint('Detect location error: $e');
                                  } finally {
                                    setDialogState(() => detectingLocation = false);
                                  }
                                },
                        ),
                      ),
                      style: TextStyle(fontFamily: 'JosefinSans'),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: studentUidCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Assigned Student UID (Optional)',
                        labelStyle: TextStyle(color: AppColors.green, fontFamily: 'JosefinSans'),
                        focusedBorder: UnderlineInputBorder(borderSide: BorderSide(color: AppColors.gold)),
                      ),
                      style: TextStyle(fontFamily: 'JosefinSans'),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: saving ? null : () => Navigator.pop(ctx),
                  child: Text(
                    'CANCEL',
                    style: TextStyle(color: AppColors.textSub, fontFamily: 'JosefinSans'),
                  ),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.green,
                    foregroundColor: AppColors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                  onPressed: saving
                      ? null
                      : () async {
                          final newId = lockedDeviceId;
                          final newName = deviceNameCtrl.text.trim();
                          final newPhone = phoneCtrl.text.trim();
                          final newLoc = locationCtrl.text.trim();
                          final newStudentUid = studentUidCtrl.text.trim();

                          if (newName.isEmpty) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('Device Name cannot be empty.')),
                            );
                            return;
                          }

                          setDialogState(() => saving = true);
                          try {
                            String? resolvedStudentName;
                            String? resolvedParentPhone;
                            String? resolvedParentUid;
                            if (newStudentUid.isNotEmpty) {
                              final studentDoc = await FirebaseFirestore.instance
                                  .collection('users')
                                  .doc(newStudentUid)
                                  .get();
                              if (!studentDoc.exists) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('Student UID not found.')),
                                );
                                setDialogState(() => saving = false);
                                return;
                              }
                              final sData = studentDoc.data();
                              resolvedStudentName = (sData?['fullName'] ?? 'Student').toString();

                              // Newest accepted link = primary parent (same rule as student UI).
                              final primary = await _relationshipService
                                  .resolvePrimaryParent(newStudentUid);
                              if (primary != null) {
                                resolvedParentPhone = primary.parentPhone;
                                resolvedParentUid = primary.parentUid;
                              }
                            }

                            final parts = newLoc.split(',');
                            double? lat;
                            double? lng;
                            if (parts.length == 2) {
                              lat = double.tryParse(parts[0].trim());
                              lng = double.tryParse(parts[1].trim());
                            }

                            final oldStudentUid = (data['studentUid'] ?? '').toString().trim();
                            final updateData = <String, dynamic>{
                              // Always keep field deviceId == Firestore doc id.
                              'deviceId': lockedDeviceId,
                              'deviceName': newName,
                              'phoneNumber': newPhone,
                              'location': newLoc,
                              'pairingQrPayload':
                                  'SAFEWALK:DEVICE:$lockedDeviceId',
                              'updatedAt': FieldValue.serverTimestamp(),
                            };
                            if (lat != null &&
                                lng != null &&
                                _isValidLatLng(lat, lng)) {
                              updateData['latitude'] = lat;
                              updateData['longitude'] = lng;
                              updateData['coordinates'] = GeoPoint(lat, lng);
                              updateData['locationText'] = newLoc;
                            }

                            if (newStudentUid.isNotEmpty) {
                              // Exclusive 1:1 Student↔Device assignment.
                              await _relationshipService.assignDeviceToStudent(
                                deviceDocId: docId,
                                deviceId: newId,
                                studentUid: newStudentUid,
                                studentName: resolvedStudentName ?? '',
                                parentUid: resolvedParentUid ?? '',
                                parentPhone: resolvedParentPhone ?? '',
                                deviceName: newName,
                                phoneNumber: newPhone,
                                extraDeviceFields: updateData,
                              );
                              await GuardianService().syncRecipients(newStudentUid);
                              if (oldStudentUid.isNotEmpty &&
                                  oldStudentUid != newStudentUid) {
                                // Old student may still point at a different id; clear leftovers.
                                final oldUser = await FirebaseFirestore.instance
                                    .collection('users')
                                    .doc(oldStudentUid)
                                    .get();
                                final oldLinked = (oldUser.data()?['linkedDeviceId'] ?? '')
                                    .toString()
                                    .trim();
                                if (oldLinked == newId || oldLinked.isEmpty) {
                                  await FirebaseFirestore.instance
                                      .collection('users')
                                      .doc(oldStudentUid)
                                      .set({
                                        'linkedDeviceId': FieldValue.delete(),
                                      }, SetOptions(merge: true));
                                }
                              }
                            } else {
                              updateData['studentUid'] = FieldValue.delete();
                              updateData['studentName'] = FieldValue.delete();
                              updateData['parentPhoneNumber'] = FieldValue.delete();
                              updateData['parentUid'] = FieldValue.delete();
                              updateData['guardianPhonesCsv'] = '';

                              await FirebaseFirestore.instance
                                  .collection('devices')
                                  .doc(docId)
                                  .update(updateData);
                              if (oldStudentUid.isNotEmpty) {
                                await _relationshipService
                                    .unassignStudentDevice(oldStudentUid);
                              }
                            }

                            if (lat != null &&
                                lng != null &&
                                _isValidLatLng(lat, lng)) {
                              final geo = GeoPoint(lat, lng);
                              if (newStudentUid.isNotEmpty) {
                                await FirebaseFirestore.instance
                                    .collection('users')
                                    .doc(newStudentUid)
                                    .set({
                                      'coordinates': geo,
                                      'location': geo,
                                      'latitude': lat,
                                      'longitude': lng,
                                      'locationText': newLoc,
                                      'lastLocationUpdate':
                                          FieldValue.serverTimestamp(),
                                    }, SetOptions(merge: true));
                              }
                              final activeAlerts = await FirebaseFirestore
                                  .instance
                                  .collection('emergency_alerts')
                                  .where('status', isEqualTo: 'active')
                                  .limit(30)
                                  .get();
                              for (final alertDoc in activeAlerts.docs) {
                                final aData = alertDoc.data();
                                final aUid = (aData['uid'] ??
                                        aData['studentUid'] ??
                                        '')
                                    .toString()
                                    .trim();
                                final aDev =
                                    (aData['deviceId'] ?? '').toString().trim();
                                if ((newStudentUid.isNotEmpty &&
                                        aUid == newStudentUid) ||
                                    (newId.isNotEmpty && aDev == newId)) {
                                  await alertDoc.reference.set({
                                    'coordinates': geo,
                                    'location': newLoc,
                                    'latitude': lat,
                                    'longitude': lng,
                                  }, SetOptions(merge: true));
                                }
                              }
                            }

                            if (ctx.mounted) {
                              Navigator.pop(ctx);
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(content: Text('Device updated successfully.')),
                              );
                            }
                          } catch (e) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('Failed to update: $e')),
                            );
                          } finally {
                            setDialogState(() => saving = false);
                          }
                        },
                  child: saving
                      ? SizedBox(
                          height: 16,
                          width: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: AppColors.white,
                          ),
                        )
                      : Text(
                          'SAVE',
                          style: TextStyle(
                            fontFamily: 'JosefinSans',
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _writeDeviceAudit({
    required String action,
    required String deviceDocId,
    required String deviceId,
    required String details,
  }) async {
    final actor = FirebaseAuth.instance.currentUser?.uid ?? '';
    await FirebaseFirestore.instance.collection('device_assignment_audit').add({
      'action': action,
      'deviceDocId': deviceDocId,
      'deviceId': deviceId,
      'details': details,
      'actorUid': actor,
      'createdAt': FieldValue.serverTimestamp(),
    });
  }

  bool _deviceIsOnline(Map<String, dynamic> data) {
    final beat = ManilaTime.tryParse(data['lastSeen'] ?? data['updatedAt']);
    if (beat == null) return false;
    // Bad modem years (2024/2025) look ancient — treat as offline until repaired.
    if (beat.toUtc().isBefore(DateTime.utc(2026, 1, 1))) return false;
    final age = DateTime.now().difference(beat);
    if (age.isNegative) return true;
    return age.inSeconds <= AppConfig.deviceOnlineTimeoutSeconds;
  }

  void _deleteDeviceConfirm(BuildContext context, String docId, String deviceName) {
    showDialog<void>(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          backgroundColor: AppColors.offWhite,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
          title: const Text(
            'Deactivate Device?',
            style: TextStyle(
              fontFamily: 'CormorantGaramond',
              color: Colors.red,
              fontWeight: FontWeight.bold,
            ),
          ),
          content: Text(
            'Deactivate "$deviceName"? The device identity and historical '
            'emergency/GPS records are preserved. Parents cannot pair it while inactive.',
            style: const TextStyle(fontFamily: 'JosefinSans', color: AppColors.green),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(
                'CANCEL',
                style: TextStyle(color: AppColors.textSub, fontFamily: 'JosefinSans'),
              ),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: Colors.red,
                foregroundColor: AppColors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              ),
              onPressed: () async {
                try {
                  await _deactivateDeviceCascade(
                    docId: docId,
                    deviceName: deviceName,
                  );
                  if (ctx.mounted) {
                    Navigator.pop(ctx);
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text(
                          'Device deactivated; parent assignments cleared.',
                        ),
                      ),
                    );
                  }
                } catch (e) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('Failed to deactivate: $e')),
                  );
                }
              },
              child: const Text(
                'DEACTIVATE',
                style: TextStyle(
                  fontFamily: 'JosefinSans',
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Future<void> _activateDevice(String docId, String deviceName) async {
    final ref = FirebaseFirestore.instance.collection('devices').doc(docId);
    final snap = await ref.get();
    final deviceId = (snap.data()?['deviceId'] ?? docId).toString();
    await ref.set({
      'status': 'active',
      'isActive': true,
      'deviceId': deviceId,
      'reactivatedAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
    await _writeDeviceAudit(
      action: 'admin_activate',
      deviceDocId: docId,
      deviceId: deviceId,
      details: 'Admin reactivated device "$deviceName"',
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('"$deviceName" activated.')),
    );
  }

  /// Soft-deactivate device and cascade: clear parent assignments + student link.
  Future<void> _deactivateDeviceCascade({
    required String docId,
    required String deviceName,
  }) async {
    final ref = FirebaseFirestore.instance.collection('devices').doc(docId);
    final snap = await ref.get();
    final data = snap.data() ?? <String, dynamic>{};
    final deviceId = (data['deviceId'] ?? docId).toString().trim();
    final studentUid = (data['studentUid'] ?? '').toString().trim();
    final parentUid = (data['parentUid'] ?? '').toString().trim();

    await ref.set({
      'status': 'inactive',
      'isActive': false,
      'deviceId': deviceId,
      'parentUid': FieldValue.delete(),
      'parentPhoneNumber': FieldValue.delete(),
      'studentUid': FieldValue.delete(),
      'studentName': FieldValue.delete(),
      'childName': FieldValue.delete(),
      'guardianPhonesCsv': '',
      'deactivatedAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));

    // Cascade parent_device_assignments for this deviceId.
    final assignments = await FirebaseFirestore.instance
        .collection('parent_device_assignments')
        .where('deviceId', isEqualTo: deviceId)
        .limit(50)
        .get();
    for (final doc in assignments.docs) {
      await doc.reference.set({
        'isActive': false,
        'registrationStatus': 'deactivated',
        'deactivatedAt': FieldValue.serverTimestamp(),
        'updatedAt': FieldValue.serverTimestamp(),
        'deactivatedBy': 'admin',
      }, SetOptions(merge: true));
    }

    if (studentUid.isNotEmpty) {
      final userSnap = await FirebaseFirestore.instance
          .collection('users')
          .doc(studentUid)
          .get();
      final linked =
          (userSnap.data()?['linkedDeviceId'] ?? '').toString().trim();
      if (linked == deviceId || linked == docId) {
        await FirebaseFirestore.instance.collection('users').doc(studentUid).set({
          'linkedDeviceId': FieldValue.delete(),
        }, SetOptions(merge: true));
      }
    }

    await _writeDeviceAudit(
      action: 'admin_deactivate',
      deviceDocId: docId,
      deviceId: deviceId,
      details:
          'Admin soft-deactivated "$deviceName"; cleared parent=$parentUid student=$studentUid assignments=${assignments.docs.length}',
    );
  }

  void _assignParentDialog(
    BuildContext context,
    String docId,
    Map<String, dynamic> data,
  ) {
    final deviceId = (data['deviceId'] ?? docId).toString().trim();
    final parentUidCtrl = TextEditingController(
      text: (data['parentUid'] ?? '').toString(),
    );
    final parentPhoneCtrl = TextEditingController(
      text: (data['parentPhoneNumber'] ?? '').toString(),
    );
    final childNameCtrl = TextEditingController(
      text: (data['childName'] ?? data['studentName'] ?? '').toString(),
    );
    bool saving = false;

    showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (context, setDialogState) {
            return AlertDialog(
              backgroundColor: AppColors.offWhite,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(22),
              ),
              title: const Text(
                'Assign Parent',
                style: TextStyle(
                  fontFamily: 'CormorantGaramond',
                  color: AppColors.green,
                  fontWeight: FontWeight.bold,
                ),
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Device: $deviceId',
                      style: TextStyle(
                        fontFamily: 'JosefinSans',
                        color: AppColors.textSub,
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: parentUidCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Parent UID (Firebase Auth uid)',
                        labelStyle: TextStyle(
                          color: AppColors.green,
                          fontFamily: 'JosefinSans',
                        ),
                        focusedBorder: UnderlineInputBorder(
                          borderSide: BorderSide(color: AppColors.gold),
                        ),
                      ),
                      style: const TextStyle(fontFamily: 'JosefinSans'),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: parentPhoneCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Parent phone (SMS recipient)',
                        labelStyle: TextStyle(
                          color: AppColors.green,
                          fontFamily: 'JosefinSans',
                        ),
                        focusedBorder: UnderlineInputBorder(
                          borderSide: BorderSide(color: AppColors.gold),
                        ),
                      ),
                      style: const TextStyle(fontFamily: 'JosefinSans'),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: childNameCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Child display name',
                        labelStyle: TextStyle(
                          color: AppColors.green,
                          fontFamily: 'JosefinSans',
                        ),
                        focusedBorder: UnderlineInputBorder(
                          borderSide: BorderSide(color: AppColors.gold),
                        ),
                      ),
                      style: const TextStyle(fontFamily: 'JosefinSans'),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: saving ? null : () => Navigator.pop(ctx),
                  child: Text(
                    'CANCEL',
                    style: TextStyle(
                      color: AppColors.textSub,
                      fontFamily: 'JosefinSans',
                    ),
                  ),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: AppColors.green,
                    foregroundColor: AppColors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                  onPressed: saving
                      ? null
                      : () async {
                          final parentUid = parentUidCtrl.text.trim();
                          final parentPhone = parentPhoneCtrl.text.trim();
                          final childName = childNameCtrl.text.trim();
                          if (parentUid.isEmpty) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('Parent UID is required.'),
                              ),
                            );
                            return;
                          }
                          setDialogState(() => saving = true);
                          try {
                            final parentDoc = await FirebaseFirestore.instance
                                .collection('users')
                                .doc(parentUid)
                                .get();
                            if (!parentDoc.exists) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('Parent UID not found in users.'),
                                ),
                              );
                              setDialogState(() => saving = false);
                              return;
                            }
                            final pData = parentDoc.data() ?? {};
                            final role =
                                (pData['role'] ?? '').toString().toLowerCase();
                            if (role.isNotEmpty &&
                                role != 'parent' &&
                                role != 'admin') {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    'User role is "$role", expected parent.',
                                  ),
                                ),
                              );
                              setDialogState(() => saving = false);
                              return;
                            }
                            final resolvedPhone = parentPhone.isNotEmpty
                                ? parentPhone
                                : (pData['phoneNumber'] ??
                                        pData['phone'] ??
                                        '')
                                    .toString()
                                    .trim();
                            final resolvedName = childName.isNotEmpty
                                ? childName
                                : 'Child';

                            await FirebaseFirestore.instance
                                .collection('devices')
                                .doc(docId)
                                .set({
                              'deviceId': deviceId,
                              'parentUid': parentUid,
                              'parentPhoneNumber': resolvedPhone,
                              'childName': resolvedName,
                              'studentName': resolvedName,
                              'status': 'active',
                              'isActive': true,
                              'updatedAt': FieldValue.serverTimestamp(),
                            }, SetOptions(merge: true));

                            final assignmentId =
                                ParentDeviceService.assignmentDocId(
                              parentUid,
                              deviceId,
                            );
                            await FirebaseFirestore.instance
                                .collection('parent_device_assignments')
                                .doc(assignmentId)
                                .set({
                              'parentUid': parentUid,
                              'deviceId': deviceId,
                              'deviceDocId': docId,
                              'childName': resolvedName,
                              'studentName': resolvedName,
                              'parentPhoneNumber': resolvedPhone,
                              'registrationStatus': 'active',
                              'isActive': true,
                              'assignedBy': 'admin',
                              'updatedAt': FieldValue.serverTimestamp(),
                              'createdAt': FieldValue.serverTimestamp(),
                            }, SetOptions(merge: true));

                            await _writeDeviceAudit(
                              action: 'admin_assign_parent',
                              deviceDocId: docId,
                              deviceId: deviceId,
                              details:
                                  'Assigned parent $parentUid to device $deviceId',
                            );

                            if (ctx.mounted) {
                              Navigator.pop(ctx);
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('Parent assigned to device.'),
                                ),
                              );
                            }
                          } catch (e) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('Assign failed: $e')),
                            );
                          } finally {
                            setDialogState(() => saving = false);
                          }
                        },
                  child: saving
                      ? SizedBox(
                          height: 16,
                          width: 16,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: AppColors.white,
                          ),
                        )
                      : const Text(
                          'ASSIGN',
                          style: TextStyle(
                            fontFamily: 'JosefinSans',
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  void _showDeviceDetailsSheet(
    BuildContext context,
    String docId,
    Map<String, dynamic> data,
  ) {
    final deviceId = (data['deviceId'] ?? docId).toString().trim();
    final deviceName = (data['deviceName'] ?? 'Device').toString();

    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.offWhite,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
      ),
      builder: (ctx) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.72,
          minChildSize: 0.4,
          maxChildSize: 0.95,
          builder: (context, scrollController) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
              child: ListView(
                controller: scrollController,
                children: [
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      decoration: BoxDecoration(
                        color: AppColors.cream,
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    deviceName,
                    style: const TextStyle(
                      fontFamily: 'CormorantGaramond',
                      fontSize: 24,
                      fontWeight: FontWeight.bold,
                      color: AppColors.green,
                    ),
                  ),
                  const SizedBox(height: 8),
                  _AdminInfoRow('Device ID', deviceId),
                  const SizedBox(height: 6),
                  _AdminInfoRow('Doc ID', docId),
                  const SizedBox(height: 6),
                  _AdminInfoRow(
                    'Status',
                    (data['status'] ?? 'active').toString(),
                  ),
                  const SizedBox(height: 6),
                  _AdminInfoRow(
                    'Phone',
                    (data['phoneNumber'] ?? '-').toString(),
                  ),
                  const SizedBox(height: 6),
                  _AdminInfoRow(
                    'Parent UID',
                    (data['parentUid'] ?? 'Unpaired').toString(),
                  ),
                  const SizedBox(height: 6),
                  _AdminInfoRow(
                    'Parent phone',
                    (data['parentPhoneNumber'] ?? '-').toString(),
                  ),
                  const SizedBox(height: 6),
                  _AdminInfoRow(
                    'Child',
                    (data['childName'] ?? data['studentName'] ?? 'Not assigned')
                        .toString(),
                  ),
                  const SizedBox(height: 6),
                  _AdminInfoRow(
                    'Location',
                    _formatLocationField(
                      data['location'] ?? data['coordinates'],
                    ),
                  ),
                  const SizedBox(height: 20),
                  const Text(
                    'Alert History',
                    style: TextStyle(
                      fontFamily: 'JosefinSans',
                      fontWeight: FontWeight.w700,
                      fontSize: 16,
                      color: AppColors.green,
                    ),
                  ),
                  const SizedBox(height: 8),
                  StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
                    stream: FirebaseFirestore.instance
                        .collection('emergency_alerts')
                        .where('deviceId', isEqualTo: deviceId)
                        .limit(40)
                        .snapshots(),
                    builder: (context, snap) {
                      if (snap.hasError) {
                        return Text(
                          'Could not load alerts: ${snap.error}',
                          style: const TextStyle(
                            fontFamily: 'JosefinSans',
                            color: Colors.red,
                          ),
                        );
                      }
                      if (!snap.hasData) {
                        return const Padding(
                          padding: EdgeInsets.all(16),
                          child: Center(child: CircularProgressIndicator()),
                        );
                      }
                      final docs = snap.data!.docs.toList()
                        ..sort((a, b) {
                          return ManilaTime.millisOf(b.data()['timestamp'])
                              .compareTo(
                            ManilaTime.millisOf(a.data()['timestamp']),
                          );
                        });
                      if (docs.isEmpty) {
                        return Padding(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          child: Text(
                            'No alerts linked to this device yet.',
                            style: TextStyle(
                              fontFamily: 'JosefinSans',
                              color: AppColors.textSub,
                            ),
                          ),
                        );
                      }
                      return Column(
                        children: docs.take(25).map((doc) {
                          final a = doc.data();
                          final type = (a['type'] ?? 'alert').toString();
                          final status = (a['status'] ?? '-').toString();
                          final when = ManilaTime.formatAny(
                            a['timestamp'],
                            fallback: '-',
                          );
                          final loc = (a['location'] ?? '').toString();
                          return Container(
                            width: double.infinity,
                            margin: const EdgeInsets.only(bottom: 8),
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: AppColors.white,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: AppColors.cream),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '$type · $status',
                                  style: TextStyle(
                                    fontFamily: 'JosefinSans',
                                    fontWeight: FontWeight.w600,
                                    color: AppColors.green,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  when,
                                  style: TextStyle(
                                    fontFamily: 'JosefinSans',
                                    fontSize: 12,
                                    color: AppColors.textSub,
                                  ),
                                ),
                                if (loc.isNotEmpty) ...[
                                  const SizedBox(height: 4),
                                  Text(
                                    loc,
                                    style: const TextStyle(
                                      fontFamily: 'JosefinSans',
                                      fontSize: 12,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          );
                        }).toList(),
                      );
                    },
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildEmergencySosMap(
    List<QueryDocumentSnapshot<Map<String, dynamic>>> docs,
  ) {
    final sosDocs =
        docs.where((doc) {
          final data = doc.data();
          final type = (data['type'] ?? '').toString().toLowerCase();
          final status = (data['status'] ?? '').toString().toLowerCase();
          if (_clearedAdminAlertIds.contains(doc.id)) return false;
          final isEmergency =
              type == 'sos' || type == 'voice_help' || type == 'emergency';
          final isActiveEmergency =
              (status == 'active' ||
                  status == 'verifying_speech' ||
                  status == 'responded' ||
                  status == 'acknowledged' ||
                  status == 'not_resolved') &&
              data['locationCleared'] != true;
          return isEmergency && isActiveEmergency;
        }).toList()..sort((a, b) {
          final aData = a.data();
          final bData = b.data();
          final aStatus = (aData['status'] ?? '').toString().toLowerCase();
          final bStatus = (bData['status'] ?? '').toString().toLowerCase();
          final aIsActive = aStatus == 'active' || aStatus == 'verifying_speech';
          final bIsActive = bStatus == 'active' || bStatus == 'verifying_speech';
          if (aIsActive != bIsActive) {
            return aIsActive ? -1 : 1;
          }
          return ManilaTime.millisOf(bData['timestamp']).compareTo(
            ManilaTime.millisOf(aData['timestamp']),
          );
        });

    final latestBySender =
        <String, QueryDocumentSnapshot<Map<String, dynamic>>>{};
    for (final doc in sosDocs) {
      final data = doc.data();
      final deviceId = (data['deviceId'] ?? '').toString().trim();
      final senderUid = (data['uid'] ?? data['studentUid'] ?? '').toString().trim();
      final key = deviceId.isNotEmpty
          ? deviceId
          : (senderUid.isNotEmpty ? senderUid : doc.id);
      final current = latestBySender[key];
      if (current == null) {
        latestBySender[key] = doc;
        continue;
      }
      final currentMs = ManilaTime.millisOf(current.data()['timestamp']);
      final nextMs = ManilaTime.millisOf(data['timestamp']);
      if (nextMs >= currentMs) {
        latestBySender[key] = doc;
      }
    }

    final markers = <Marker>{};
    final circles = <Circle>{};
    LatLng? firstPoint;
    for (final entry in latestBySender.entries) {
      final data = entry.value.data();
      final point = _extractAlertCoordinates(data, alertId: entry.value.id);
      if (point == null) continue;
      firstPoint ??= point;
      final sender = _resolveAlertSenderName(data);
      final alertStatus = (data['status'] ?? '').toString().toLowerCase();
      final isActive =
          alertStatus == 'active' || alertStatus == 'verifying_speech';
      final pointLabel = _formatCoordinateValue(point);
      final statusTitle = alertStatus == 'responded'
          ? 'Responded'
          : alertStatus == 'acknowledged'
          ? 'Acknowledged'
          : alertStatus == 'not_resolved'
          ? 'Not resolved'
          : 'SOS';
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
      markers.add(
        Marker(
          markerId: MarkerId('admin-sos-${entry.key}'),
          position: point,
          anchor: const Offset(0.5, 0.98),
          draggable: true,
          onDragEnd: (newPoint) async {
            final geo = GeoPoint(newPoint.latitude, newPoint.longitude);
            final label = _formatCoordinateValue(newPoint);
            await entry.value.reference.set({
              'coordinates': geo,
              'location': label,
              'latitude': newPoint.latitude,
              'longitude': newPoint.longitude,
            }, SetOptions(merge: true));
            final senderUid =
                (data['uid'] ?? data['studentUid'] ?? '').toString().trim();
            if (senderUid.isNotEmpty) {
              await FirebaseFirestore.instance
                  .collection('users')
                  .doc(senderUid)
                  .set({
                    'coordinates': geo,
                    'location': geo,
                    'latitude': newPoint.latitude,
                    'longitude': newPoint.longitude,
                    'locationText': label,
                    'lastLocationUpdate': FieldValue.serverTimestamp(),
                  }, SetOptions(merge: true));
            }
            final devId = (data['deviceId'] ??
                    _usersByUid[senderUid]?['linkedDeviceId'] ??
                    '')
                .toString()
                .trim();
            if (devId.isNotEmpty) {
              await FirebaseFirestore.instance
                  .collection('devices')
                  .doc(devId)
                  .set({
                    'coordinates': geo,
                    'location': label,
                    'latitude': newPoint.latitude,
                    'longitude': newPoint.longitude,
                    'locationText': label,
                    'updatedAt': FieldValue.serverTimestamp(),
                  }, SetOptions(merge: true));
            }
            _focusAdminMapOnPoint(newPoint, zoom: 18, force: true);
          },
          icon: _markerIconForStatus(alertStatus),
          infoWindow: InfoWindow(
            title: '$sender - $statusTitle ($pointLabel)',
            snippet: pointLabel,
            onTap: () => _handleAlertAction(entry.value.id, data['status'] ?? 'active'),
          ),
        ),
      );
      circles.add(
        Circle(
          circleId: CircleId('admin-sos-circle-${entry.key}'),
          center: point,
          radius: isActive ? 90 : 60,
          fillColor: circleFill,
          strokeColor: circleStroke,
          strokeWidth: 2,
        ),
      );
    }

    if (markers.isEmpty) {
      final seenDevices = <String>{};
      for (final dev in _devicesById.values) {
        final devId = (dev['deviceId'] ?? '').toString().trim();
        final dedupKey = devId.isEmpty ? dev.hashCode.toString() : devId;
        if (seenDevices.contains(dedupKey)) continue;
        seenDevices.add(dedupKey);
        if (dev['locationCleared'] == true) continue;

        final point = _extractDirectCoordinatesFromMap(dev);
        if (point == null || _isDefaultManila(point)) continue;
        firstPoint ??= point;
        final devName = (dev['deviceName'] ?? 'Tracker').toString();
        final parentUid = (dev['parentUid'] ?? '').toString().trim();
        final childName = parentUid.isEmpty
            ? ''
            : (dev['childName'] ?? dev['studentName'] ?? '')
                .toString()
                .trim();
        final studentUid = (dev['studentUid'] ?? '').toString().trim();
        final title =
            childName.isNotEmpty ? '$childName ($devName)' : devName;
        final pointLabel = _formatCoordinateValue(point);
        markers.add(
          Marker(
            markerId: MarkerId('admin-dev-$dedupKey'),
            position: point,
            anchor: _sosMarkerIcon != null
                ? const Offset(0.5, 0.98)
                : const Offset(0.5, 1.0),
            draggable: true,
            onDragEnd: (newPoint) async {
              final geo = GeoPoint(newPoint.latitude, newPoint.longitude);
              final label = _formatCoordinateValue(newPoint);
              if (devId.isNotEmpty) {
                await FirebaseFirestore.instance
                    .collection('devices')
                    .doc(devId)
                    .set({
                      'coordinates': geo,
                      'location': label,
                      'latitude': newPoint.latitude,
                      'longitude': newPoint.longitude,
                      'locationText': label,
                      'updatedAt': FieldValue.serverTimestamp(),
                    }, SetOptions(merge: true));
              }
              // Legacy student user docs only — parent-only profiles have no UID.
              if (studentUid.isNotEmpty && !studentUid.startsWith('device:')) {
                await FirebaseFirestore.instance
                    .collection('users')
                    .doc(studentUid)
                    .set({
                      'coordinates': geo,
                      'location': geo,
                      'latitude': newPoint.latitude,
                      'longitude': newPoint.longitude,
                      'locationText': label,
                      'lastLocationUpdate': FieldValue.serverTimestamp(),
                    }, SetOptions(merge: true));
              }
              _focusAdminMapOnPoint(newPoint, zoom: 18, force: true);
            },
            icon: _sosMarkerIcon ??
                BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueRed),
            infoWindow: InfoWindow(
              title: title,
              snippet: pointLabel,
            ),
          ),
        );
        circles.add(
          Circle(
            circleId: CircleId('admin-dev-circle-$dedupKey'),
            center: point,
            radius: 60,
            fillColor: const Color(0x44CB392B),
            strokeColor: const Color(0xFFCB392B),
            strokeWidth: 2,
          ),
        );
      }
    }

    final markerCount = markers.length;
    final latestData = sosDocs.isNotEmpty ? sosDocs.first.data() : null;
    final latestSender = latestData == null
        ? 'Active Device'
        : _resolveAlertSenderName(latestData);
    final latestLabel = latestData == null
        ? ''
        : _formatTimestamp(latestData['timestamp']);
    final latestPoint = latestData == null
        ? firstPoint
        : _extractAlertCoordinates(latestData, alertId: sosDocs.first.id);
    final center = firstPoint ?? latestPoint ?? _defaultMapCenter;
    final hasPoint = markerCount > 0;
    if (hasPoint) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _focusAdminMapOnPoint(center, zoom: 18);
      });
    }
    final footerTitle = sosDocs.isNotEmpty && hasPoint
        ? 'LATEST SOS: $latestSender${latestLabel.isEmpty ? '' : ' | $latestLabel'}'
        : hasPoint
        ? 'TRACKED DEVICE LOCATION'
        : 'NO SOS LOCATION YET';
    final footerLocation = hasPoint
        ? _formatCoordinateValue(latestPoint ?? firstPoint)
        : 'Waiting for SOS coordinates';
    QueryDocumentSnapshot<Map<String, dynamic>>? actionDoc;
    var actionMs = -1;
    for (final doc in sosDocs) {
      final ms = ManilaTime.millisOf(doc.data()['timestamp']);
      if (actionDoc == null || ms >= actionMs) {
        actionDoc = doc;
        actionMs = ms;
      }
    }
    final actionStatus =
        (actionDoc?.data()['status'] ?? '').toString().toLowerCase();
    final actionAlertId = actionDoc?.id ?? '';
    final mapTagColor = actionStatus == 'responded'
        ? const Color(0xFF111827)
        : actionStatus == 'acknowledged'
        ? const Color(0xFFEA580C)
        : actionStatus == 'not_resolved'
        ? const Color(0xFF6D28D9)
        : const Color(0xFF7E1F14);
    final mapTagLabel = markerCount == 0
        ? 'NO SOS MARKERS'
        : actionStatus == 'responded'
        ? 'RESPONDED'
        : actionStatus == 'acknowledged'
        ? 'ACKNOWLEDGED'
        : actionStatus == 'not_resolved'
        ? 'NOT RESOLVED'
        : markerCount > 1
        ? '$markerCount SOS MARKERS'
        : 'ACTIVE ALERT';

    return Container(
      height: 240,
      decoration: BoxDecoration(
        color: AppColors.white,
        border: Border.all(color: AppColors.border.withOpacity(0.5)),
      ),
      child: Stack(
        children: [
          Positioned.fill(
            child: ClipRRect(
              child: kIsWeb && !isGoogleMapsJsLoaded()
                  ? _buildWebMapFallback(contextLabel: 'Admin SOS Map')
                  : GoogleMap(
                      key: const ValueKey('admin-sos-map-main'),
                      initialCameraPosition: CameraPosition(
                        target: center,
                        zoom: hasPoint ? 18 : 12,
                      ),
                      mapType: MapType.normal,
                      gestureRecognizers: _mapGestureRecognizers,
                      zoomGesturesEnabled: true,
                      scrollGesturesEnabled: true,
                      markers: markers,
                      circles: circles,
                      myLocationEnabled: false,
                      myLocationButtonEnabled: false,
                      zoomControlsEnabled: false,
                      mapToolbarEnabled: false,
                      compassEnabled: false,
                      rotateGesturesEnabled: false,
                      tiltGesturesEnabled: false,
                      onMapCreated: (controller) {
                        _adminMapController = controller;
                        if (hasPoint) {
                          _focusAdminMapOnPoint(
                            center,
                            zoom: 18,
                            force: true,
                          );
                        }
                      },
                    ),
            ),
          ),
          Positioned(
            top: 14,
            left: 14,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: mapTagColor,
                border: Border.all(color: AppColors.gold.withOpacity(0.3)),
              ),
              child: Text(
                mapTagLabel,
                style: const TextStyle(
                  color: AppColors.gold,
                  fontSize: 9,
                  letterSpacing: 1.8,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          if (markerCount > 0 && actionAlertId.isNotEmpty)
            Positioned(
              top: 14,
              right: 14,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (actionStatus == 'active' ||
                      actionStatus == 'verifying_speech') ...[
                    _buildAdminMapActionChip(
                      label: 'RESPOND',
                      color: const Color(0xFF111827),
                      onTap: () =>
                          _handleAlertAction(actionAlertId, actionStatus),
                    ),
                    const SizedBox(width: 8),
                  ],
                  _buildAdminMapActionChip(
                    label: 'DONE',
                    color: const Color(0xFF0E5B3C),
                    onTap: () => _removeLocationAndAlerts(actionAlertId),
                  ),
                ],
              ),
            ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            child: Container(
              padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    Colors.black.withOpacity(0.02),
                    Colors.black.withOpacity(0.72),
                  ],
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    footerTitle,
                    style: const TextStyle(
                      color: AppColors.gold,
                      fontSize: 9,
                      letterSpacing: 2.2,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    footerLocation,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildEmergencyAlerts() {
    return _LuxuryPanel(
      title: 'EMERGENCY ALERTS',
      child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
        stream: FirebaseFirestore.instance
            .collection('emergency_alerts')
            .orderBy('timestamp', descending: true)
            .snapshots(),
        builder: (context, snapshot) {
          if (!snapshot.hasData) {
            return const Center(child: CircularProgressIndicator());
          }

          final docs = snapshot.data!.docs
              .where((doc) => !_clearedAdminAlertIds.contains(doc.id))
              .toList()
            ..sort((a, b) {
              final aData = a.data();
              final bData = b.data();
              final aStatus = (aData['status'] ?? '').toString().toLowerCase();
              final bStatus = (bData['status'] ?? '').toString().toLowerCase();
              final aIsActive = aStatus == 'active' || aStatus == 'verifying_speech';
              final bIsActive = bStatus == 'active' || bStatus == 'verifying_speech';
              if (aIsActive != bIsActive) {
                return aIsActive ? -1 : 1;
              }
              return ManilaTime.millisOf(bData['timestamp']).compareTo(
                ManilaTime.millisOf(aData['timestamp']),
              );
            });

          return Column(
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
                child: _buildEmergencySosMap(docs),
              ),
              Expanded(
                child: docs.isEmpty
                    ? Center(
                        child: Text(
                          'No emergency alerts found.',
                          style: TextStyle(color: AppColors.textSub),
                        ),
                      )
                    : ListView.separated(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                  itemCount: docs.length,
                  separatorBuilder: (_, __) => SizedBox(height: 12),
                  itemBuilder: (context, index) {
                    final data = docs[index].data();
                    final sender = _resolveAlertSenderName(data);
                    final resolvedAlertPoint = _extractAlertCoordinates(
                      data,
                      alertId: docs[index].id,
                    );
                    final rawLocText = _formatLocationField(data['location']);
                    final locationText =
                        (rawLocText.startsWith('0.0000') || rawLocText == '-') &&
                            resolvedAlertPoint != null
                        ? _formatCoordinateValue(resolvedAlertPoint)
                        : rawLocText;
                    final status = (data['status'] ?? 'unknown')
                        .toString()
                        .toUpperCase();
                    final timestamp = _formatTimestamp(data['timestamp']);

                    final isActive = (data['status'] ?? '').toString().toLowerCase() == 'active';
                    final senderInitial = sender.isNotEmpty ? sender[0].toUpperCase() : '!';

                    return Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: isActive
                            ? const Color(0xFFFFEEEC)
                            : AppColors.white,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: isActive
                              ? const Color(0xFFCB392B).withOpacity(0.35)
                              : AppColors.border,
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: AppColors.shadow,
                            blurRadius: 10,
                            offset: Offset(0, 4),
                          ),
                        ],
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          // Sender initials avatar
                          Container(
                            width: 46,
                            height: 46,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: isActive
                                  ? const Color(0xFFCB392B)
                                  : AppColors.green,
                              border: Border.all(
                                color: isActive
                                    ? const Color(0xFFCB392B).withOpacity(0.4)
                                    : AppColors.gold,
                                width: 1.2,
                              ),
                            ),
                            child: Center(
                              child: Text(
                                senderInitial,
                                style: TextStyle(
                                  fontFamily: 'CormorantGaramond',
                                  fontSize: 20,
                                  color: AppColors.goldLt,
                                  fontWeight: FontWeight.w300,
                                ),
                              ),
                            ),
                          ),
                          SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        (data['message'] ?? 'Emergency Alert').toString(),
                                        style: TextStyle(
                                          fontSize: 14,
                                          fontWeight: FontWeight.w700,
                                          color: isActive
                                              ? const Color(0xFF7E1F14)
                                              : AppColors.green,
                                        ),
                                      ),
                                    ),
                                    // Status badge
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 4,
                                      ),
                                      decoration: BoxDecoration(
                                        color: isActive
                                            ? const Color(0xFFCB392B).withOpacity(0.12)
                                            : status.toLowerCase() == 'false_alarm'
                                            ? const Color(0xFFFEF3C7)
                                            : AppColors.cream,
                                        borderRadius: BorderRadius.circular(6),
                                        border: Border.all(
                                          color: isActive
                                              ? const Color(0xFFCB392B).withOpacity(0.35)
                                              : status.toLowerCase() == 'false_alarm'
                                              ? const Color(0xFFF59E0B).withOpacity(0.5)
                                              : AppColors.border,
                                        ),
                                      ),
                                      child: Text(
                                        status.toUpperCase().replaceAll('_', ' '),
                                        style: TextStyle(
                                          fontSize: 9,
                                          letterSpacing: 2,
                                          fontWeight: FontWeight.w600,
                                          color: isActive
                                              ? const Color(0xFFCB392B)
                                              : status.toLowerCase() == 'false_alarm'
                                              ? const Color(0xFFB45309)
                                              : AppColors.textSub,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 10),
                                _AdminInfoRow('Sender', sender),
                                const SizedBox(height: 4),
                                _AdminInfoRow(
                                  'Location',
                                  status.toLowerCase() == 'resolved'
                                      ? 'Removed'
                                      : locationText,
                                ),
                                const SizedBox(height: 4),
                                _AdminInfoRow('Time', timestamp),
                                if (isActive ||
                                    status.toLowerCase() == 'verifying_speech') ...[
                                  const SizedBox(height: 10),
                                  Align(
                                    alignment: Alignment.centerRight,
                                    child: Wrap(
                                      spacing: 8,
                                      runSpacing: 8,
                                      alignment: WrapAlignment.end,
                                      children: [
                                        TextButton.icon(
                                          onPressed: () => _handleAlertAction(
                                            docs[index].id,
                                            data['status']?.toString() ?? 'active',
                                          ),
                                          icon: const Icon(
                                            Icons.reply_outlined,
                                            size: 14,
                                            color: Color(0xFF111827),
                                          ),
                                          label: const Text(
                                            'RESPOND',
                                            style: TextStyle(
                                              fontSize: 10,
                                              fontWeight: FontWeight.bold,
                                              color: Color(0xFF111827),
                                              letterSpacing: 1,
                                            ),
                                          ),
                                          style: TextButton.styleFrom(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 12,
                                              vertical: 6,
                                            ),
                                            backgroundColor: const Color(0xFF111827)
                                                .withOpacity(0.08),
                                            shape: RoundedRectangleBorder(
                                              borderRadius: BorderRadius.circular(6),
                                            ),
                                          ),
                                        ),
                                        TextButton.icon(
                                          onPressed: () => _removeLocationAndAlerts(
                                            docs[index].id,
                                          ),
                                          icon: const Icon(
                                            Icons.check_circle_outline,
                                            size: 14,
                                            color: Color(0xFF0E5B3C),
                                          ),
                                          label: const Text(
                                            'DONE',
                                            style: TextStyle(
                                              fontSize: 10,
                                              fontWeight: FontWeight.bold,
                                              color: Color(0xFF0E5B3C),
                                              letterSpacing: 1,
                                            ),
                                          ),
                                          style: TextButton.styleFrom(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 12,
                                              vertical: 6,
                                            ),
                                            backgroundColor: const Color(0xFF0E5B3C)
                                                .withOpacity(0.08),
                                            shape: RoundedRectangleBorder(
                                              borderRadius: BorderRadius.circular(6),
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                                if (status.toLowerCase() == 'responded' ||
                                    status.toLowerCase() == 'acknowledged' ||
                                    status.toLowerCase() == 'not_resolved') ...[
                                  const SizedBox(height: 10),
                                  Align(
                                    alignment: Alignment.centerRight,
                                    child: TextButton.icon(
                                      onPressed: () => _removeLocationAndAlerts(
                                        docs[index].id,
                                      ),
                                      icon: const Icon(
                                        Icons.check_circle_outline,
                                        size: 14,
                                        color: Color(0xFF0E5B3C),
                                      ),
                                      label: const Text(
                                        'DONE',
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.bold,
                                          color: Color(0xFF0E5B3C),
                                          letterSpacing: 1,
                                        ),
                                      ),
                                      style: TextButton.styleFrom(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 12,
                                          vertical: 6,
                                        ),
                                        backgroundColor:
                                            const Color(0xFF0E5B3C).withOpacity(0.08),
                                        shape: RoundedRectangleBorder(
                                          borderRadius: BorderRadius.circular(6),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                                if (status.toLowerCase() == 'false_alarm') ...[
                                  const SizedBox(height: 10),
                                  Align(
                                    alignment: Alignment.centerRight,
                                    child: TextButton.icon(
                                      onPressed: () {
                                        _showMessage(
                                          "Student reported this alert as a false alarm (miss-clicked device).",
                                        );
                                      },
                                      icon: const Icon(
                                        Icons.check_circle_outline,
                                        size: 14,
                                        color: Color(0xFFB45309),
                                      ),
                                      label: const Text(
                                        'FALSE ALARM (STUDENT SAFE)',
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.bold,
                                          color: Color(0xFFB45309),
                                          letterSpacing: 1,
                                        ),
                                      ),
                                      style: TextButton.styleFrom(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 12,
                                          vertical: 6,
                                        ),
                                        backgroundColor: const Color(0xFFFEF3C7),
                                        shape: RoundedRectangleBorder(
                                          borderRadius:
                                              BorderRadius.circular(6),
                                          side: BorderSide(
                                            color: const Color(0xFFF59E0B)
                                                .withOpacity(0.5),
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                                if (status.toLowerCase() == 'resolved') ...[
                                  const SizedBox(height: 10),
                                  Align(
                                    alignment: Alignment.centerRight,
                                    child: TextButton.icon(
                                      onPressed: () => _removeLocationAndAlerts(
                                        docs[index].id,
                                      ),
                                      icon: const Icon(
                                        Icons.check_circle,
                                        size: 14,
                                        color: AppColors.green,
                                      ),
                                      label: const Text(
                                        'DONE',
                                        style: TextStyle(
                                          fontSize: 10,
                                          fontWeight: FontWeight.bold,
                                          color: AppColors.green,
                                          letterSpacing: 1,
                                        ),
                                      ),
                                      style: TextButton.styleFrom(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 12,
                                          vertical: 6,
                                        ),
                                        backgroundColor: AppColors.green.withOpacity(0.08),
                                        shape: RoundedRectangleBorder(
                                          borderRadius: BorderRadius.circular(6),
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildLoginActivity() {
    Query<Map<String, dynamic>> query = FirebaseFirestore.instance
        .collection('login_logs')
        .orderBy('timestamp', descending: true);

    if (_selectedFilter != 'all') {
      query = query.where('status', isEqualTo: _selectedFilter);
    }

    return Column(
      children: [
        _buildFilterBar(),
        const SizedBox(height: 16),
        Expanded(
          child: _LuxuryPanel(
            title: 'LOGIN RECORDS',
            child: StreamBuilder<QuerySnapshot<Map<String, dynamic>>>(
              stream: query.snapshots(),
              builder: (context, snapshot) {
                if (!snapshot.hasData) {
                  return Center(child: CircularProgressIndicator());
                }

                final docs = snapshot.data!.docs.where((doc) {
                  final email = (doc.data()['email'] ?? '')
                      .toString()
                      .toLowerCase();
                  return email.contains(_searchText.toLowerCase());
                }).toList();

                if (docs.isEmpty) {
                  return Center(
                    child: Text(
                      'No login records found.',
                      style: TextStyle(color: AppColors.textSub),
                    ),
                  );
                }

                return ListView.separated(
                  padding: const EdgeInsets.all(16),
                  itemCount: docs.length,
                  separatorBuilder: (_, __) => SizedBox(height: 12),
                  itemBuilder: (context, index) {
                    final data = docs[index].data();
                    final status = (data['status'] ?? '').toString();
                    final isSuccess = status == 'success';

                    return Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: isSuccess ? AppColors.white : const Color(0xFFFFEEEC),
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(
                          color: isSuccess
                              ? AppColors.border
                              : const Color(0xFFCB392B).withOpacity(0.3),
                        ),
                        boxShadow: [
                          BoxShadow(
                            color: AppColors.shadow,
                            blurRadius: 10,
                            offset: Offset(0, 4),
                          ),
                        ],
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Container(
                            width: 46,
                            height: 46,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: isSuccess ? AppColors.green : const Color(0xFFCB392B),
                              border: Border.all(
                                color: isSuccess ? AppColors.gold : const Color(0xFFCB392B).withOpacity(0.4),
                                width: 1.2,
                              ),
                            ),
                            child: Icon(
                              isSuccess ? Icons.check_rounded : Icons.close_rounded,
                              color: AppColors.goldLt,
                              size: 22,
                            ),
                          ),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        data['email'] ?? 'No Email',
                                        style: const TextStyle(
                                          fontSize: 14,
                                          fontWeight: FontWeight.w600,
                                          color: AppColors.green,
                                        ),
                                      ),
                                    ),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8, vertical: 4,
                                      ),
                                      decoration: BoxDecoration(
                                        color: isSuccess
                                            ? const Color(0xFFEAF7F0)
                                            : const Color(0xFFCB392B).withOpacity(0.1),
                                        borderRadius: BorderRadius.circular(6),
                                        border: Border.all(
                                          color: isSuccess
                                              ? const Color(0xFF2CA86E).withOpacity(0.4)
                                              : const Color(0xFFCB392B).withOpacity(0.35),
                                        ),
                                      ),
                                      child: Text(
                                        status.toUpperCase(),
                                        style: TextStyle(
                                          fontSize: 9,
                                          letterSpacing: 2,
                                          fontWeight: FontWeight.w600,
                                          color: isSuccess
                                              ? const Color(0xFF0E5B3C)
                                              : const Color(0xFFCB392B),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 6,
                                  children: [
                                    _MiniTag(
                                      label: 'Role: ${data['role'] ?? 'unknown'}',
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 8),
                                _AdminInfoRow('Location', (data['location'] ?? 'Unknown').toString()),
                                const SizedBox(height: 4),
                                _AdminInfoRow('Device', (data['deviceId'] ?? 'Unknown').toString()),
                                if ((data['error'] ?? '').toString().isNotEmpty) ...[
                                  const SizedBox(height: 8),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10, vertical: 6,
                                    ),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFFFEEEC),
                                      borderRadius: BorderRadius.circular(8),
                                      border: Border.all(
                                        color: const Color(0xFFCB392B).withOpacity(0.3),
                                      ),
                                    ),
                                    child: Text(
                                      'Error: ${data['error']}',
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: Color(0xFF7E1F14),
                                        letterSpacing: 0.3,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ),
      ],
    );
  }



  Widget _buildFilterBar() {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: AppColors.white,
        border: Border.all(color: AppColors.border),
        boxShadow: [
          BoxShadow(
            color: AppColors.shadow,
            blurRadius: 20,
            offset: Offset(0, 8),
          ),
        ],
      ),
      child: Row(
        children: [
          Expanded(
            child: _AdminSearchField(
              hint: 'Search email address',
              onChanged: (value) {
                setState(() => _searchText = value);
              },
            ),
          ),
          SizedBox(width: 14),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: AppColors.offWhite,
              border: Border.all(color: AppColors.border.withOpacity(0.5)),
            ),
            child: DropdownButton<String>(
              value: _selectedFilter,
              underline: SizedBox(),
              dropdownColor: AppColors.white,
              items: const [
                DropdownMenuItem(value: 'all', child: Text('All')),
                DropdownMenuItem(value: 'success', child: Text('Success')),
                DropdownMenuItem(value: 'failed', child: Text('Failed')),
              ],
              onChanged: (value) {
                if (value != null) {
                  setState(() => _selectedFilter = value);
                }
              },
            ),
          ),
        ],
      ),
    );
  }


}

class _AdminMenuItem {
  final String title;
  final IconData icon;

  const _AdminMenuItem(this.title, this.icon);
}

class _AdminReportsBody extends StatefulWidget {
  _AdminReportsBody({required this.systemAdminService});

  final SystemAdminService systemAdminService;

  @override
  State<_AdminReportsBody> createState() => _AdminReportsBodyState();
}

class _AdminReportsBodyState extends State<_AdminReportsBody> {
  final ReportDocumentService _docs = ReportDocumentService();
  final ParentDeviceService _parentDevices = ParentDeviceService();
  bool _busy = false;

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Text(
          'Generate system summaries as structured PDF or DOCX. '
          'Exports include every device registered by a parent account. '
          'For student GPS trails, open Movement History Reports.',
          style: TextStyle(fontFamily: 'JosefinSans', color: AppColors.textSub),
        ),
        const SizedBox(height: 16),
        ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.green,
            foregroundColor: AppColors.goldLt,
          ),
          onPressed: _busy
              ? null
              : () => _run(() async {
                    await widget.systemAdminService.assertCallerIsAdmin();
                    final report =
                        await widget.systemAdminService.generateSystemReport();
                    await widget.systemAdminService.saveGeneratedReport(report);
                    final admin =
                        FirebaseAuth.instance.currentUser?.email ?? 'Admin';
                    final bytes = await _docs.buildSystemReportPdf(
                      report: report,
                      generatedBy: admin,
                    );
                    await _docs.shareOrPrintPdf(
                      bytes: bytes,
                      filename: 'SafeWalk_System_Report.pdf',
                    );
                    if (!mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('System PDF report generated.'),
                      ),
                    );
                  }),
          icon: const Icon(Icons.picture_as_pdf_outlined),
          label: Text(_busy ? 'Working…' : 'Export System Report (PDF)'),
        ),
        const SizedBox(height: 12),
        ElevatedButton.icon(
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.gold,
            foregroundColor: AppColors.green,
          ),
          onPressed: _busy
              ? null
              : () => _run(() async {
                    await widget.systemAdminService.assertCallerIsAdmin();
                    final report =
                        await widget.systemAdminService.generateSystemReport();
                    await widget.systemAdminService.saveGeneratedReport(report);
                    final admin =
                        FirebaseAuth.instance.currentUser?.email ?? 'Admin';
                    final bytes = await _docs.buildSystemReportDocx(
                      report: report,
                      generatedBy: admin,
                    );
                    await _docs.shareOrPrintPdf(
                      bytes: bytes,
                      filename: 'SafeWalk_System_Report.docx',
                    );
                    if (!mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('System DOCX report generated.'),
                      ),
                    );
                  }),
          icon: const Icon(Icons.description_outlined),
          label: const Text('Export System Report (DOCX)'),
        ),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          onPressed: _busy
              ? null
              : () => _run(() async {
                    final report =
                        await widget.systemAdminService.generateSystemReport();
                    await widget.systemAdminService.saveGeneratedReport(report);
                    final html = SystemAdminService.formatReportAsHtml(report);
                    await printReportHtml(
                      title: 'SafeWalk System Report',
                      content: html,
                    );
                  }),
          icon: const Icon(Icons.print_outlined),
          label: const Text('Print-friendly HTML'),
        ),
        const SizedBox(height: 24),
        Text(
          'Devices registered by parent accounts',
          style: TextStyle(
            fontFamily: 'JosefinSans',
            fontWeight: FontWeight.w700,
            fontSize: 15,
            color: AppColors.green,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          'Live list from parent registrations (same roster included in PDF/DOCX exports).',
          style: TextStyle(
            fontFamily: 'JosefinSans',
            fontSize: 12,
            color: AppColors.textSub,
          ),
        ),
        const SizedBox(height: 12),
        StreamBuilder<List<QueryDocumentSnapshot<Map<String, dynamic>>>>(
          stream: _parentDevices.watchAdminConnectedDevices(),
          builder: (context, snap) {
            if (snap.hasError) {
              return Text(
                'Could not load parent devices: ${snap.error}',
                style: TextStyle(
                  fontFamily: 'JosefinSans',
                  color: Colors.red.shade700,
                ),
              );
            }
            if (!snap.hasData) {
              return const Padding(
                padding: EdgeInsets.symmetric(vertical: 24),
                child: Center(child: CircularProgressIndicator()),
              );
            }
            final docs = snap.data!;
            if (docs.isEmpty) {
              return Container(
                width: double.infinity,
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: AppColors.white,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: AppColors.border),
                ),
                child: Text(
                  'No parent-registered devices yet.',
                  style: TextStyle(
                    fontFamily: 'JosefinSans',
                    color: AppColors.textSub,
                  ),
                ),
              );
            }
            return Column(
              children: [
                for (final doc in docs)
                  _ParentRegisteredDeviceReportTile(data: doc.data()),
              ],
            );
          },
        ),
        const SizedBox(height: 20),
        Text(
          'Tip: use the Movement History Reports menu for filtered GPS trails, map view, and PDF/DOCX movement exports.',
          style: TextStyle(
            fontFamily: 'JosefinSans',
            fontSize: 12,
            color: AppColors.textSub,
          ),
        ),
      ],
    );
  }
}

class _ParentRegisteredDeviceReportTile extends StatelessWidget {
  const _ParentRegisteredDeviceReportTile({required this.data});

  final Map<String, dynamic> data;

  @override
  Widget build(BuildContext context) {
    final deviceId = (data['deviceId'] ?? '—').toString();
    final deviceName = (data['deviceName'] ?? 'Safewalk Device').toString();
    final parentName = (data['parentName'] ?? 'Parent').toString();
    final parentEmail = (data['parentEmail'] ?? '').toString();
    final childName =
        (data['childName'] ?? data['studentName'] ?? '—').toString();
    final status =
        (data['registrationStatus'] ?? 'active').toString().toUpperCase();
    final source = (data['registrationSource'] ?? 'parent_app').toString();

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  deviceName,
                  style: TextStyle(
                    fontFamily: 'JosefinSans',
                    fontWeight: FontWeight.w700,
                    color: AppColors.green,
                  ),
                ),
              ),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: AppColors.cream,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  status,
                  style: TextStyle(
                    fontFamily: 'JosefinSans',
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                    color: AppColors.green,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'Device ID: $deviceId',
            style: TextStyle(
              fontFamily: 'JosefinSans',
              fontSize: 12,
              color: AppColors.textSub,
            ),
          ),
          Text(
            'Parent: $parentName'
            '${parentEmail.isEmpty ? '' : ' · $parentEmail'}',
            style: TextStyle(
              fontFamily: 'JosefinSans',
              fontSize: 12,
              color: AppColors.textSub,
            ),
          ),
          Text(
            'Child: $childName · Source: $source',
            style: TextStyle(
              fontFamily: 'JosefinSans',
              fontSize: 12,
              color: AppColors.textSub,
            ),
          ),
        ],
      ),
    );
  }
}

/// A compact label-value row used inside admin cards.
class _AdminInfoRow extends StatelessWidget {
  final String label;
  final String value;

  _AdminInfoRow(this.label, this.value, {super.key});

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '$label: ',
          style: TextStyle(
            fontSize: 11,
            color: AppColors.textSub,
            fontWeight: FontWeight.w500,
            letterSpacing: 0.3,
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: TextStyle(
              fontSize: 11,
              color: AppColors.textMain,
              letterSpacing: 0.3,
            ),
          ),
        ),
      ],
    );
  }
}



class _LuxurySummaryCard extends StatelessWidget {
  final String title;
  final IconData icon;
  final Stream<QuerySnapshot> stream;

  _LuxurySummaryCard({
    required this.title,
    required this.icon,
    required this.stream,
  });

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Container(
        decoration: BoxDecoration(
          color: AppColors.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: AppColors.border),
          boxShadow: [
            BoxShadow(
              color: AppColors.shadow,
              blurRadius: 20,
              offset: Offset(0, 8),
            ),
          ],
        ),
        child: StreamBuilder<QuerySnapshot>(
          stream: stream,
          builder: (context, snapshot) {
            final count = snapshot.data?.docs.length ?? 0;

            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Gold top accent line
                Container(
                  height: 3,
                  decoration: const BoxDecoration(
                    borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
                    gradient: LinearGradient(
                      colors: [AppColors.green, AppColors.gold],
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 16, 18, 18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Container(
                        width: 34,
                        height: 34,
                        decoration: BoxDecoration(
                          color: AppColors.green.withOpacity(0.08),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: AppColors.gold.withOpacity(0.3),
                          ),
                        ),
                        child: Icon(icon, color: AppColors.green, size: 18),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        title,
                        style: TextStyle(
                          fontSize: 9,
                          letterSpacing: 4,
                          color: AppColors.gold.withOpacity(0.9),
                          fontWeight: FontWeight.w300,
                        ),
                      ),
                      SizedBox(height: 6),
                      Text(
                        '$count',
                        style: TextStyle(
                          fontFamily: 'CormorantGaramond',
                          fontSize: 34,
                          fontWeight: FontWeight.w300,
                          color: AppColors.green,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _LuxuryPanel extends StatelessWidget {
  final String title;
  final Widget child;

  _LuxuryPanel({required this.title, required this.child});

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AppColors.border),
        boxShadow: [
          BoxShadow(
            color: AppColors.shadow,
            blurRadius: 24,
            offset: Offset(0, 10),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Column(
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(20, 16, 20, 14),
              decoration: BoxDecoration(
                border: Border(
                  bottom: BorderSide(color: AppColors.border.withOpacity(0.5)),
                ),
              ),
              child: Row(
                children: [
                  Container(
                    width: 4,
                    height: 16,
                    decoration: BoxDecoration(
                      color: AppColors.gold,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                  SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      title,
                      style: TextStyle(
                        fontSize: 9,
                        letterSpacing: 4,
                        color: AppColors.gold.withOpacity(0.9),
                        fontWeight: FontWeight.w400,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            Expanded(child: child),
          ],
        ),
      ),
    );
  }
}

class _AdminSearchField extends StatelessWidget {
  final String hint;
  final ValueChanged<String> onChanged;

  _AdminSearchField({required this.hint, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: AppColors.offWhite,
        border: Border.all(color: AppColors.border.withOpacity(0.5)),
      ),
      child: TextField(
        onChanged: onChanged,
        decoration: InputDecoration(
          hintText: hint,
          hintStyle: TextStyle(color: AppColors.textSub),
          border: InputBorder.none,
          prefixIcon: Icon(Icons.search, color: AppColors.green),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 14,
            vertical: 14,
          ),
        ),
      ),
    );
  }
}

class _MiniTag extends StatelessWidget {
  final String label;

  _MiniTag({required this.label});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: AppColors.offWhite,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: AppColors.border),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10,
          color: AppColors.textSub,
          letterSpacing: 0.3,
        ),
      ),
    );
  }
}



class _AdminBackground extends StatelessWidget {
  const _AdminBackground();

  @override
  Widget build(BuildContext context) {
    return CustomPaint(
      painter: _AdminVinesPainter(),
      child: const SizedBox.expand(),
    );
  }
}

class _AdminVinesPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;

    final vine = Paint()
      ..color = AppColors.green.withOpacity(0.10)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;

    final leaf = Paint()
      ..color = AppColors.gold.withOpacity(0.08)
      ..style = PaintingStyle.fill;

    final left = Path()
      ..moveTo(w * 0.03, h)
      ..cubicTo(w * 0.03, h * 0.80, w * 0.01, h * 0.65, w * 0.05, h * 0.48)
      ..cubicTo(w * 0.08, h * 0.34, w * 0.01, h * 0.18, w * 0.06, 0);

    final right = Path()
      ..moveTo(w * 0.97, h)
      ..cubicTo(w * 0.97, h * 0.82, w * 0.99, h * 0.68, w * 0.94, h * 0.50)
      ..cubicTo(w * 0.90, h * 0.34, w * 0.98, h * 0.18, w * 0.93, 0);

    canvas.drawPath(left, vine);
    canvas.drawPath(right, vine);

    void drawLeaf(Offset center, double rx, double ry) {
      canvas.drawOval(
        Rect.fromCenter(center: center, width: rx, height: ry),
        leaf,
      );
    }

    drawLeaf(Offset(w * 0.035, h * 0.78), 14, 8);
    drawLeaf(Offset(w * 0.055, h * 0.58), 12, 7);
    drawLeaf(Offset(w * 0.028, h * 0.36), 13, 8);
    drawLeaf(Offset(w * 0.95, h * 0.74), 14, 8);
    drawLeaf(Offset(w * 0.93, h * 0.52), 12, 7);
    drawLeaf(Offset(w * 0.965, h * 0.30), 13, 8);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class _EmergencySettingsPanel extends StatefulWidget {
  const _EmergencySettingsPanel();

  @override
  State<_EmergencySettingsPanel> createState() => _EmergencySettingsPanelState();
}

class _EmergencySettingsPanelState extends State<_EmergencySettingsPanel> {
  final _settings = SystemSettingsService();
  final _institutionCtrl = TextEditingController();
  final _cooldownCtrl = TextEditingController();
  final _voiceCtrl = TextEditingController();
  final _shareTtlCtrl = TextEditingController();
  bool _requireGuardian = true;
  bool _autoShare = true;
  bool _loading = true;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _institutionCtrl.dispose();
    _cooldownCtrl.dispose();
    _voiceCtrl.dispose();
    _shareTtlCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final data = await _settings.getEmergencySettings();
    if (!mounted) return;
    setState(() {
      _institutionCtrl.text = (data['institutionName'] ?? '').toString();
      _cooldownCtrl.text = '${data['sosCooldownSeconds'] ?? 20}';
      _voiceCtrl.text = '${data['voiceConfirmWindowMs'] ?? 3500}';
      _shareTtlCtrl.text = '${data['locationShareTtlHours'] ?? 24}';
      _requireGuardian = data['requireGuardianBeforeSos'] == true;
      _autoShare = data['autoCreateLocationShareOnSos'] != false;
      _loading = false;
    });
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      await _settings.saveEmergencySettings({
        'institutionName': _institutionCtrl.text.trim(),
        'sosCooldownSeconds': int.tryParse(_cooldownCtrl.text.trim()) ?? 20,
        'voiceConfirmWindowMs': int.tryParse(_voiceCtrl.text.trim()) ?? 3500,
        'locationShareTtlHours': int.tryParse(_shareTtlCtrl.text.trim()) ?? 24,
        'requireGuardianBeforeSos': _requireGuardian,
        'autoCreateLocationShareOnSos': _autoShare,
      });
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Emergency settings saved.')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Save failed: $e')),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    return _LuxuryPanel(
      title: 'EMERGENCY SETTINGS',
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            controller: _institutionCtrl,
            decoration: const InputDecoration(labelText: 'Institution / system name'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _cooldownCtrl,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(labelText: 'SOS cooldown (seconds)'),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _voiceCtrl,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              labelText: 'Voice confirm window (ms)',
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _shareTtlCtrl,
            keyboardType: TextInputType.number,
            decoration: const InputDecoration(
              labelText: 'Location share link TTL (hours)',
            ),
          ),
          SwitchListTile(
            title: const Text('Require guardian before SOS'),
            value: _requireGuardian,
            onChanged: (v) => setState(() => _requireGuardian = v),
          ),
          SwitchListTile(
            title: const Text('Auto-create location share on SOS'),
            value: _autoShare,
            onChanged: (v) => setState(() => _autoShare = v),
          ),
          const SizedBox(height: 12),
          ElevatedButton(
            onPressed: _saving ? null : _save,
            child: Text(_saving ? 'Saving…' : 'Save settings'),
          ),
        ],
      ),
    );
  }
}

