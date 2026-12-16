import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';

import '../config/app_config.dart';
import '../services/parent_location_service.dart';
import '../services/reverse_geocode_service.dart';
import '../services/road_route_service.dart';
import '../theme/app_colors_bridge.dart';
import '../utils/google_maps_web_guard.dart';
import '../utils/proximity_calculator.dart';

/// Angkas/Grab-inspired live map: independent parent + child markers,
/// polyline, distance/proximity HUD, and camera controls.
class LiveTrackingPanel extends StatefulWidget {
  const LiveTrackingPanel({
    super.key,
    required this.childName,
    required this.childPosition,
    required this.childLocationLabel,
    required this.childLastUpdate,
    required this.childOnline,
    required this.childGpsAvailable,
    required this.childLocationSharingEnabled,
    required this.deviceStatus,
    this.childLocationSource = 'none',
    this.childAccuracyMeters,
    this.childLocationRevision = 0,
    this.sosMarkers = const <Marker>{},
    this.sosCircles = const <Circle>{},
    this.trackingEnabled = true,
    this.mapHeight = 240,
    this.fullscreenMode = false,
    this.onRefreshChild,
    this.onPinDeviceToMyGps,
    this.onUseLiveDeviceGps,
    this.childIsParentPinned = false,
    this.overlayTopTrailing,
    this.webMapFallback,
  });

  final String childName;
  final LatLng? childPosition;
  final String childLocationLabel;
  final DateTime? childLastUpdate;
  final bool childOnline;
  final bool childGpsAvailable;
  final bool childLocationSharingEnabled;
  final String deviceStatus;

  /// Firestore/firmware source: fresh_gps, phone_gps, lbs_approximate, …
  final String childLocationSource;

  /// Horizontal accuracy from child phone / device when reported.
  final double? childAccuracyMeters;

  /// Monotonic revision when parent receives new child coordinates (map/web).
  final int childLocationRevision;
  final Set<Marker> sosMarkers;
  final Set<Circle> sosCircles;
  final bool trackingEnabled;
  final double mapHeight;

  /// When true, panel is shown as a fullscreen page (exit control, no nested expand).
  final bool fullscreenMode;
  final Future<void> Function()? onRefreshChild;

  /// Writes this phone's high-accuracy GPS onto the linked Safewalk device.
  final Future<void> Function()? onPinDeviceToMyGps;

  /// Clears parent `phone_gps_exact` and waits for firmware GPS.
  final Future<void> Function()? onUseLiveDeviceGps;
  final bool childIsParentPinned;
  final Widget? overlayTopTrailing;
  final Widget Function()? webMapFallback;

  /// Child fix older than this is shown as last-known / outdated.
  static Duration get childStaleAfter =>
      Duration(seconds: AppConfig.liveChildGpsStaleSeconds);

  @override
  State<LiveTrackingPanel> createState() => LiveTrackingPanelState();
}

class LiveTrackingPanelState extends State<LiveTrackingPanel> {
  static const String _bf = 'JosefinSans';
  static const String _hf = 'CormorantGaramond';
  static const LatLng _defaultCenter = LatLng(14.5995, 120.9842);
  static final Set<Factory<OneSequenceGestureRecognizer>> _gestures =
      <Factory<OneSequenceGestureRecognizer>>{
        Factory<OneSequenceGestureRecognizer>(() => EagerGestureRecognizer()),
      };

  final ParentLocationService _parentGps = ParentLocationService();
  final ProximityCalculator _proximity = ProximityCalculator();
  final RoadRouteService _roadRoute = RoadRouteService();
  final ReverseGeocodeService _geocoder = ReverseGeocodeService();

  GoogleMapController? _mapController;
  StreamSubscription<ParentLocationFix>? _parentSub;
  Timer? _routeDebounce;
  Timer? _geocodeDebounce;

  /// Keeps LIVE → STALE labels honest without waiting for the next GPS event.
  Timer? _freshnessTicker;

  /// Web browsers often stall Geolocator streams — poll as a backup.
  Timer? _webGpsPoll;

  ParentLocationFix? _parentFix;
  int _parentMarkerRevision = 0;
  ParentGpsPermissionState _permission = ParentGpsPermissionState.unknown;
  ProximityResult _proximityResult = ProximityResult.unavailable;
  DateTime? _lastSyncAt;
  bool _followMode = true;
  bool _starting = false;
  bool _permissionPromptShown = false;
  List<LatLng> _roadPoints = const [];
  int _routeRequestId = 0;
  bool _routeFollowsRoads = false;
  PlaceLabel _childPlace = PlaceLabel.empty;
  PlaceLabel _parentPlace = PlaceLabel.empty;
  int _geocodeRequestId = 0;

  /// User-dragged map height. Null = default compact size.
  double? _mapHeight;

  /// Grab/Angkas-style active route color.
  static const Color _routeRed = Color(0xFFE11D48);

  static const double _minMapHeight = 160;
  static const double _defaultMapHeight = 220;

  double _maxMapHeight(BuildContext context) {
    final media = MediaQuery.of(context);
    return (media.size.height - media.padding.top - media.padding.bottom - 110)
        .clamp(360.0, media.size.height);
  }

  double _resolvedMapHeight(BuildContext context) {
    if (widget.fullscreenMode) return widget.mapHeight;
    final maxH = _maxMapHeight(context);
    final h = _mapHeight ?? _defaultMapHeight;
    return h.clamp(_minMapHeight, maxH);
  }

  void _resizeMapBy(double deltaDy, BuildContext context) {
    final maxH = _maxMapHeight(context);
    final current = _resolvedMapHeight(context);
    setState(() {
      _mapHeight = (current + deltaDy).clamp(_minMapHeight, maxH);
    });
  }

  void _snapMapFullOrCompact(BuildContext context) {
    if (widget.fullscreenMode) {
      Navigator.of(context).maybePop();
      return;
    }
    final maxH = _maxMapHeight(context);
    final current = _resolvedMapHeight(context);
    final nearFull = current >= maxH - 24;
    setState(() {
      _mapHeight = nearFull ? _defaultMapHeight : maxH;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_fitOrFollow());
    });
  }

  BitmapDescriptor? _childIcon;
  BitmapDescriptor? _parentIcon;
  BitmapDescriptor? _staleChildIcon;

  @override
  void initState() {
    super.initState();
    _prepareMarkerIcons();
    if (widget.trackingEnabled) {
      unawaited(_bootstrapParentTracking());
    }
    _schedulePlaceLookup();
    _freshnessTicker = Timer.periodic(const Duration(seconds: 15), (_) {
      if (!mounted) return;
      _recomputeProximity();
      setState(() {});
    });
  }

  @override
  void didUpdateWidget(covariant LiveTrackingPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.trackingEnabled && !oldWidget.trackingEnabled) {
      unawaited(_bootstrapParentTracking());
    } else if (!widget.trackingEnabled && oldWidget.trackingEnabled) {
      unawaited(_stopParentTracking());
    }
    _recomputeProximity();
    _scheduleRoadRouteRefresh();
    final posChanged =
        oldWidget.childLocationRevision != widget.childLocationRevision ||
        oldWidget.childPosition?.latitude != widget.childPosition?.latitude ||
        oldWidget.childPosition?.longitude != widget.childPosition?.longitude;
    if (posChanged) {
      setState(() {}); // google_maps_flutter_web may ignore marker moves.
      _schedulePlaceLookup();
      _recomputeProximity();
      debugPrint(
        '[LIVE TRACKING] Child pin revision=${widget.childLocationRevision} '
        'pos=${widget.childPosition?.latitude},'
        '${widget.childPosition?.longitude} source=${widget.childLocationSource}',
      );
    }
    if (_followMode && posChanged) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_fitOrFollow());
      });
    }
  }

  @override
  void dispose() {
    _freshnessTicker?.cancel();
    _webGpsPoll?.cancel();
    _routeDebounce?.cancel();
    _geocodeDebounce?.cancel();
    unawaited(_stopParentTracking());
    unawaited(_parentGps.dispose());
    super.dispose();
  }

  bool _parentPositionChanged(ParentLocationFix? prev, ParentLocationFix next) {
    if (prev == null || !prev.isValid) return true;
    const eps = 1e-6; // ~0.1 m — web must refresh markers on small moves.
    return (prev.latitude - next.latitude).abs() > eps ||
        (prev.longitude - next.longitude).abs() > eps;
  }

  void _applyParentFix(ParentLocationFix fix) {
    if (!mounted) return;
    final moved = _parentPositionChanged(_parentFix, fix);
    setState(() {
      _parentFix = fix;
      _lastSyncAt = DateTime.now();
      if (moved) _parentMarkerRevision++;
    });
    if (moved) {
      debugPrint(
        '[LIVE TRACKING] Parent pin rev=$_parentMarkerRevision '
        'lat=${fix.latitude} lng=${fix.longitude} '
        '±${fix.accuracyMeters.round()}m',
      );
    }
    _recomputeProximity();
    _scheduleRoadRouteRefresh();
    _schedulePlaceLookup();
    if (_followMode && moved) unawaited(_fitOrFollow());
  }

  bool get _childSourceIsDeviceGps {
    final s = widget.childLocationSource.trim().toLowerCase();
    return s == 'fresh_gps' ||
        s == 'device_gps' ||
        s == 'gps' ||
        s == 'last_known';
  }

  bool get _childSourceIsPhoneGps {
    final s = widget.childLocationSource.trim().toLowerCase();
    // Parent-pinned phone_gps_exact is not the student's phone stream.
    if (s == 'phone_gps_exact') return false;
    return s.startsWith('phone_gps');
  }

  bool get _childSourceIsParentPin {
    return widget.childLocationSource.trim().toLowerCase() ==
            'phone_gps_exact' ||
        widget.childIsParentPinned;
  }

  bool get _childAwaitingDeviceGps {
    final s = widget.childLocationSource.trim().toLowerCase();
    return s == 'awaiting_device_gps' || s == 'no_gps_fix' || s == 'no gps fix';
  }

  bool get _childSourceIsApproximate {
    final s = widget.childLocationSource.trim().toLowerCase();
    return s == 'lbs_approximate' ||
        s == 'device_lbs' ||
        s == 'lbs' ||
        s == 'cellular' ||
        s == 'cell';
  }

  bool get _deviceAppearsOnline {
    final status = widget.deviceStatus.toLowerCase().trim();
    return widget.childOnline ||
        status == 'active' ||
        status == 'online' ||
        status == 'live';
  }

  bool get _childFresh {
    if (!widget.childGpsAvailable || widget.childPosition == null) return false;
    // Approximate / parent-pin / sharing-off are never LIVE satellite.
    if (_childSourceIsApproximate ||
        _childSourceIsParentPin ||
        _childAwaitingDeviceGps) {
      return false;
    }
    if (_childSourceIsPhoneGps && !widget.childLocationSharingEnabled) {
      return false;
    }
    if (!_childSourceIsDeviceGps &&
        !_childSourceIsPhoneGps &&
        !widget.childLocationSharingEnabled &&
        widget.childLocationSource.trim().isNotEmpty &&
        widget.childLocationSource != 'none') {
      return false;
    }
    final updated = widget.childLastUpdate;
    if (updated == null) return false;
    final age = DateTime.now().difference(updated);
    if (age.isNegative) return true;
    return age <= LiveTrackingPanel.childStaleAfter;
  }

  bool get _childHasLastKnown =>
      widget.childPosition != null && widget.childGpsAvailable;

  bool get _childStale => _childHasLastKnown && !_childFresh;

  /// Distinct tracking states for the HUD.
  String get _childTrackingStateLabel {
    if (!_deviceAppearsOnline && !_childHasLastKnown) return 'OFFLINE';
    if (_childSourceIsParentPin) return 'PINNED (not live)';
    // Online tracker without satellite lock — standby (parent may still move).
    if (_childAwaitingDeviceGps) {
      return _deviceAppearsOnline ? 'STANDBY' : 'LAST KNOWN';
    }
    if (_deviceAppearsOnline && !_childHasLastKnown) return 'NO GPS FIX';
    if (_childFresh) return 'LIVE';
    if (!_deviceAppearsOnline && _childHasLastKnown) return 'LAST KNOWN';
    if (_childStale) return 'STALE';
    return 'LAST KNOWN';
  }

  String _ageLabel(DateTime? updated) {
    if (updated == null) return '—';
    final age = DateTime.now().difference(updated);
    final sec = age.isNegative ? 0 : age.inSeconds;
    if (sec < 60) return '${sec}s ago';
    if (sec < 3600) return '${(sec / 60).floor()}m ago';
    return '${(sec / 3600).floor()}h ago';
  }

  bool get _parentFresh => _parentGps.isFresh(_parentFix);

  String get _permissionLabel {
    switch (_permission) {
      case ParentGpsPermissionState.granted:
        return 'Granted';
      case ParentGpsPermissionState.denied:
        return 'Denied';
      case ParentGpsPermissionState.deniedForever:
        return 'Denied (settings)';
      case ParentGpsPermissionState.serviceDisabled:
        return 'Location services off';
      case ParentGpsPermissionState.unknown:
        return 'Unknown';
    }
  }

  String get _childUpdateLabel {
    if (_childSourceIsPhoneGps && !widget.childLocationSharingEnabled) {
      return 'Location sharing off';
    }
    if (_childSourceIsApproximate) {
      return 'Approximate cell location (not GPS)';
    }
    if (_childSourceIsParentPin || widget.childIsParentPinned) {
      final where = kIsWeb ? 'web browser' : 'this phone';
      return 'Parent snapshot ($where) — does not move when you walk';
    }
    if (_childAwaitingDeviceGps) {
      return 'Child standby — no satellite lock (last pin held)';
    }
    final updated = widget.childLastUpdate;
    if (updated == null) {
      return _childHasLastKnown ? 'Last known (time unknown)' : 'No GPS yet';
    }
    final age = DateTime.now().difference(updated);
    if (age.isNegative || age.inSeconds < 60) {
      return 'Updated ${age.isNegative ? 0 : age.inSeconds}s ago';
    }
    if (age.inMinutes < 60) return 'Updated ${age.inMinutes}m ago';
    return 'Updated ${age.inHours}h ago';
  }

  String get _trackingConnectionLabel {
    if (!widget.trackingEnabled) return 'Tracking paused';
    if (!_parentGps.isTracking && widget.trackingEnabled) {
      return 'Parent GPS inactive';
    }
    final childState = _childTrackingStateLabel;
    if (_parentFresh && childState == 'LIVE') return 'Both live';
    if (_parentFresh && childState == 'STANDBY') {
      return 'Parent moving · Child standby';
    }
    if (_parentFresh && childState == 'PINNED (not live)') {
      return 'Parent live · Child pinned';
    }
    if (_parentFresh && _childHasLastKnown) {
      return 'Parent live · Child $childState';
    }
    if (_childFresh) return 'Waiting for parent GPS';
    if (_childHasLastKnown) return childState;
    return _deviceAppearsOnline ? 'NO GPS FIX' : 'OFFLINE';
  }

  String get _distanceHudLabel {
    if (!_proximityResult.isAvailable) {
      if (_childHasLastKnown && !_parentFresh) return 'Waiting for parent GPS';
      if (!_childHasLastKnown) return 'Child location unavailable';
      return 'Distance unavailable';
    }
    final base = _proximityResult.withinGpsUncertainty
        ? 'Same area · ${_proximityResult.formattedDistance}'
        : '${_proximityResult.formattedDistance} · ${_proximityResult.label}';
    final liveTag = _proximityResult.liveComparison ? '' : ' · not live';
    final roadTag = _routeFollowsRoads ? ' · roads' : '';
    return '$base$liveTag$roadTag';
  }

  Future<void> _prepareMarkerIcons() async {
    try {
      final child = await _buildPinBytes(
        fill: const Color(0xFF0B2C1E),
        ring: const Color(0xFFC9A551),
        glyph: Icons.child_care_rounded,
      );
      final parent = await _buildPinBytes(
        fill: const Color(0xFF1D4ED8),
        ring: const Color(0xFF93C5FD),
        glyph: Icons.person_pin_circle_rounded,
      );
      final stale = await _buildPinBytes(
        fill: const Color(0xFF6B7280),
        ring: const Color(0xFFD1D5DB),
        glyph: Icons.child_care_rounded,
      );
      if (!mounted) return;
      setState(() {
        _childIcon = BitmapDescriptor.bytes(child, width: 44, height: 44);
        _parentIcon = BitmapDescriptor.bytes(parent, width: 44, height: 44);
        _staleChildIcon = BitmapDescriptor.bytes(stale, width: 44, height: 44);
      });
    } catch (e) {
      debugPrint('LiveTrackingPanel marker icons: $e');
    }
  }

  Future<Uint8List> _buildPinBytes({
    required Color fill,
    required Color ring,
    required IconData glyph,
  }) async {
    const size = 96.0;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final center = const Offset(size / 2, size / 2 - 6);

    final shadow = Paint()
      ..color = Colors.black.withValues(alpha: 0.28)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4);
    canvas.drawCircle(center.translate(0, 3), 28, shadow);

    final fillPaint = Paint()..color = fill;
    canvas.drawCircle(center, 28, fillPaint);
    final ringPaint = Paint()
      ..color = ring
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5;
    canvas.drawCircle(center, 28, ringPaint);

    // Tip
    final tip = Path()
      ..moveTo(center.dx - 14, center.dy + 18)
      ..lineTo(center.dx, center.dy + 40)
      ..lineTo(center.dx + 14, center.dy + 18)
      ..close();
    canvas.drawPath(tip, fillPaint);

    final tp = TextPainter(textDirection: TextDirection.ltr)
      ..text = TextSpan(
        text: String.fromCharCode(glyph.codePoint),
        style: TextStyle(
          fontSize: 30,
          fontFamily: glyph.fontFamily,
          package: glyph.fontPackage,
          color: Colors.white,
        ),
      )
      ..layout();
    tp.paint(
      canvas,
      Offset(center.dx - tp.width / 2, center.dy - tp.height / 2),
    );

    final image = await recorder.endRecording().toImage(
      size.toInt(),
      size.toInt(),
    );
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    return bytes!.buffer.asUint8List();
  }

  Future<void> _bootstrapParentTracking() async {
    if (_starting || !mounted) return;
    _starting = true;
    try {
      _permission = await _parentGps.checkPermission();
      if (_permission != ParentGpsPermissionState.granted &&
          !_permissionPromptShown) {
        _permissionPromptShown = true;
        if (mounted) await _showPermissionRationale();
      }
      final started = await _parentGps.start();
      _permission = _parentGps.permission;
      _parentSub?.cancel();
      _parentSub = _parentGps.fixes.listen((fix) {
        _applyParentFix(fix);
      });
      if (kIsWeb) {
        _webGpsPoll?.cancel();
        _webGpsPoll = Timer.periodic(const Duration(seconds: 2), (_) {
          unawaited(_pollParentGpsWeb());
        });
        unawaited(_pollParentGpsWeb());
      }
      if (!started && mounted) {
        setState(() {});
      } else if (_parentGps.latest != null && mounted) {
        _applyParentFix(_parentGps.latest!);
      }
    } finally {
      _starting = false;
    }
  }

  Future<void> _pollParentGpsWeb() async {
    if (!widget.trackingEnabled || !mounted) return;
    final fix = await _parentGps.getCurrentFix(
      timeLimit: const Duration(seconds: 4),
    );
    if (fix != null) _applyParentFix(fix);
  }

  Future<void> _stopParentTracking() async {
    _webGpsPoll?.cancel();
    _webGpsPoll = null;
    await _parentSub?.cancel();
    _parentSub = null;
    await _parentGps.stop();
    if (mounted) {
      setState(() {});
      _recomputeProximity();
    }
  }

  Future<void> _showPermissionRationale() async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        return AlertDialog(
          backgroundColor: AppColors.white,
          title: const Text(
            'Share your location?',
            style: TextStyle(fontFamily: _hf, color: AppColors.green),
          ),
          content: const Text(
            'SafeWalk needs your phone GPS to show your position on the map '
            'and calculate how far you are from your child. '
            'Your location is used only while live tracking is on and is not '
            'written as the child\'s device location.',
            style: TextStyle(fontFamily: _bf, fontSize: 13, height: 1.4),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Not now'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(backgroundColor: AppColors.green),
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Continue'),
            ),
          ],
        );
      },
    );
  }

  void _recomputeProximity() {
    final parent = _parentFix;
    final child = widget.childPosition;
    // Independent parent phone GPS + child assigned GPS only.
    // Never invent / snap coordinates — Haversine on raw decimal degrees.
    final parentUsable = parent != null && parent.isValid;
    final childUsable = child != null && widget.childGpsAvailable;
    final result = _proximity.evaluate(
      parentLat: parentUsable ? parent.latitude : null,
      parentLng: parentUsable ? parent.longitude : null,
      childLat: childUsable ? child.latitude : null,
      childLng: childUsable ? child.longitude : null,
      parentFresh: _parentFresh,
      childFresh: _childFresh,
      requireFresh: false,
      parentAccuracyMeters: parentUsable ? parent.accuracyMeters : null,
      childAccuracyMeters: widget.childAccuracyMeters,
    );
    if (!mounted) {
      _proximityResult = result;
      return;
    }
    if (result.band != _proximityResult.band ||
        result.formattedDistance != _proximityResult.formattedDistance ||
        result.label != _proximityResult.label ||
        result.withinGpsUncertainty != _proximityResult.withinGpsUncertainty) {
      setState(() => _proximityResult = result);
    } else {
      _proximityResult = result;
    }
  }

  void _schedulePlaceLookup() {
    _geocodeDebounce?.cancel();
    _geocodeDebounce = Timer(const Duration(milliseconds: 450), () {
      unawaited(_refreshPlaceLabels());
    });
  }

  Future<void> _refreshPlaceLabels() async {
    final requestId = ++_geocodeRequestId;
    final childPoint = widget.childPosition;
    final parentFix = _parentFix;
    final parentPoint = parentFix == null
        ? null
        : LatLng(parentFix.latitude, parentFix.longitude);

    final childLabel = await _geocoder.lookup(childPoint);
    if (!mounted || requestId != _geocodeRequestId) return;
    final parentLabel = await _geocoder.lookup(parentPoint);
    if (!mounted || requestId != _geocodeRequestId) return;

    if (childLabel.fullLabel == _childPlace.fullLabel &&
        parentLabel.fullLabel == _parentPlace.fullLabel) {
      return;
    }
    setState(() {
      _childPlace = childLabel;
      _parentPlace = parentLabel;
    });
  }

  String get _childLocationDisplay {
    if (_childPlace.isNotEmpty) return _childPlace.fullLabel;
    return widget.childLocationLabel;
  }

  String get _parentLocationDisplay {
    final parent = _parentFix;
    if (parent == null) return 'Waiting for phone GPS…';
    final coords =
        '${parent.latitude.toStringAsFixed(6)}, ${parent.longitude.toStringAsFixed(6)}';
    if (_parentPlace.isNotEmpty) return _parentPlace.fullLabel;
    return coords;
  }

  Future<void> _centerOnChild() async {
    final child = widget.childPosition;
    final controller = _mapController;
    if (child == null || controller == null) return;
    setState(() => _followMode = false);
    await controller.animateCamera(
      CameraUpdate.newCameraPosition(CameraPosition(target: child, zoom: 17)),
    );
  }

  Future<void> _centerOnParent() async {
    final parent = _parentFix;
    final controller = _mapController;
    if (parent == null || controller == null) return;
    setState(() => _followMode = false);
    await controller.animateCamera(
      CameraUpdate.newCameraPosition(
        CameraPosition(
          target: LatLng(parent.latitude, parent.longitude),
          zoom: 17,
        ),
      ),
    );
  }

  Future<void> _fitOrFollow() async {
    final controller = _mapController;
    if (controller == null || !_followMode) return;
    final child = widget.childPosition;
    final parent = _parentFix;

    if (child != null && parent != null && parent.isValid) {
      final samples = <LatLng>[
        LatLng(parent.latitude, parent.longitude),
        child,
        if (_roadPoints.length >= 2) ..._roadPoints,
      ];
      var minLat = samples.first.latitude;
      var maxLat = samples.first.latitude;
      var minLng = samples.first.longitude;
      var maxLng = samples.first.longitude;
      for (final p in samples) {
        if (p.latitude < minLat) minLat = p.latitude;
        if (p.latitude > maxLat) maxLat = p.latitude;
        if (p.longitude < minLng) minLng = p.longitude;
        if (p.longitude > maxLng) maxLng = p.longitude;
      }
      // Avoid zero-size bounds when parent/child are nearly identical.
      if ((maxLat - minLat).abs() < 0.0002) {
        minLat -= 0.001;
        maxLat += 0.001;
      }
      if ((maxLng - minLng).abs() < 0.0002) {
        minLng -= 0.001;
        maxLng += 0.001;
      }
      final bounds = LatLngBounds(
        southwest: LatLng(minLat, minLng),
        northeast: LatLng(maxLat, maxLng),
      );
      try {
        await controller.animateCamera(
          CameraUpdate.newLatLngBounds(bounds, 72),
        );
      } catch (_) {
        await controller.animateCamera(
          CameraUpdate.newCameraPosition(
            CameraPosition(target: child, zoom: 15),
          ),
        );
      }
      return;
    }
    if (child != null) {
      await controller.animateCamera(
        CameraUpdate.newCameraPosition(CameraPosition(target: child, zoom: 16)),
      );
    } else if (parent != null) {
      await controller.animateCamera(
        CameraUpdate.newCameraPosition(
          CameraPosition(
            target: LatLng(parent.latitude, parent.longitude),
            zoom: 16,
          ),
        ),
      );
    }
  }

  Future<void> _zoomBy(double delta) async {
    final controller = _mapController;
    if (controller == null) return;
    setState(() => _followMode = false);
    await controller.animateCamera(CameraUpdate.zoomBy(delta));
  }

  Set<Marker> _buildMarkers() {
    final markers = <Marker>{...widget.sosMarkers};

    // Visual only: child-face icon on the moving phone pin; blue icon on
    // the device standby pin. GPS sources are unchanged.
    final child = widget.childPosition;
    if (child != null) {
      final live = _childFresh;
      final childAcc = widget.childAccuracyMeters;
      markers.add(
        Marker(
          markerId: MarkerId('live-child-${widget.childLocationRevision}'),
          position: child,
          anchor: const Offset(0.5, 0.92),
          zIndexInt: 2,
          icon:
              _parentIcon ??
              BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueAzure),
          infoWindow: InfoWindow(
            title: live ? widget.childName : '${widget.childName} (standby)',
            snippet: [
              widget.childLocationLabel,
              if (childAcc != null) '±${childAcc.round()} m',
              widget.childLocationSource,
              _childUpdateLabel,
            ].where((s) => s.trim().isNotEmpty).join(' · '),
          ),
        ),
      );
    }

    final parent = _parentFix;
    if (parent != null && parent.isValid) {
      markers.add(
        Marker(
          markerId: MarkerId('live-parent-$_parentMarkerRevision'),
          position: LatLng(parent.latitude, parent.longitude),
          anchor: const Offset(0.5, 0.92),
          zIndexInt: 3,
          icon: _parentFresh
              ? (_childIcon ??
                    BitmapDescriptor.defaultMarkerWithHue(
                      BitmapDescriptor.hueGreen,
                    ))
              : (_staleChildIcon ??
                    BitmapDescriptor.defaultMarkerWithHue(
                      BitmapDescriptor.hueOrange,
                    )),
          infoWindow: InfoWindow(
            title: 'You (Parent)',
            snippet: _parentFresh
                ? 'Phone GPS · ±${parent.accuracyMeters.round()} m'
                : 'Parent fix outdated',
          ),
        ),
      );
    }

    return markers;
  }

  Set<Circle> _buildAccuracyCircles() {
    final circles = <Circle>{...widget.sosCircles};
    final parent = _parentFix;
    // Circles match swapped pin colors (phone = green ring, device = blue).
    if (parent != null && parent.isValid && parent.accuracyMeters.isFinite) {
      final r = parent.accuracyMeters.clamp(8, 250).toDouble();
      circles.add(
        Circle(
          circleId: CircleId('parent-accuracy-$_parentMarkerRevision'),
          center: LatLng(parent.latitude, parent.longitude),
          radius: r,
          fillColor: const Color(0x330B2C1E),
          strokeColor: const Color(0x880B2C1E),
          strokeWidth: 1,
          zIndex: 1,
        ),
      );
    }
    final child = widget.childPosition;
    final childAcc = widget.childAccuracyMeters;
    if (child != null &&
        childAcc != null &&
        childAcc.isFinite &&
        childAcc > 0) {
      final r = childAcc.clamp(8, 250).toDouble();
      circles.add(
        Circle(
          circleId: CircleId('child-accuracy-${widget.childLocationRevision}'),
          center: child,
          radius: r,
          fillColor: const Color(0x331D4ED8),
          strokeColor: const Color(0x881D4ED8),
          strokeWidth: 1,
          zIndex: 1,
        ),
      );
    }
    return circles;
  }

  void _scheduleRoadRouteRefresh() {
    _routeDebounce?.cancel();
    _routeDebounce = Timer(const Duration(milliseconds: 450), () {
      unawaited(_refreshRoadRoute());
    });
  }

  Future<void> _refreshRoadRoute() async {
    final child = widget.childPosition;
    final parent = _parentFix;
    if (child == null || parent == null || !parent.isValid) {
      if ((_roadPoints.isNotEmpty || _routeFollowsRoads) && mounted) {
        setState(() {
          _roadPoints = const [];
          _routeFollowsRoads = false;
        });
      }
      return;
    }

    // Same-area / stale: keep a short straight connector — road routing
    // exaggerates separation when GPS uncertainty already overlaps.
    final straightMeters = ProximityCalculator.haversineMeters(
      lat1: parent.latitude,
      lon1: parent.longitude,
      lat2: child.latitude,
      lon2: child.longitude,
    );
    final combined = _proximity.combinedAccuracyMeters(
      parentAccuracyMeters: parent.accuracyMeters,
      childAccuracyMeters: widget.childAccuracyMeters,
    );
    if (!_childFresh || !_parentFresh || straightMeters <= combined) {
      if (mounted) {
        setState(() {
          _roadPoints = [LatLng(parent.latitude, parent.longitude), child];
          _routeFollowsRoads = false;
        });
      }
      return;
    }

    final origin = LatLng(parent.latitude, parent.longitude);
    final requestId = ++_routeRequestId;
    final points = await _roadRoute.routeAlongRoads(
      origin: origin,
      destination: child,
    );
    if (!mounted || requestId != _routeRequestId) return;
    setState(() {
      _roadPoints = points;
      _routeFollowsRoads = _roadRoute.isRoadFollowing && points.length > 2;
    });
    if (_followMode) unawaited(_fitOrFollow());
  }

  Set<Polyline> _buildPolylines() {
    final child = widget.childPosition;
    final parent = _parentFix;
    if (child == null || parent == null || !parent.isValid) {
      return const <Polyline>{};
    }

    final bothFresh = _childFresh && _parentFresh;
    final points = _roadPoints.length >= 2
        ? _roadPoints
        : <LatLng>[LatLng(parent.latitude, parent.longitude), child];

    // Red road route (Grab/Angkas style). Slightly muted when either fix is stale.
    return {
      Polyline(
        polylineId: const PolylineId('parent-child-road-route'),
        points: points,
        color: bothFresh ? _routeRed : _routeRed.withValues(alpha: 0.55),
        width: bothFresh ? 7 : 5,
        geodesic: false,
        startCap: Cap.roundCap,
        endCap: Cap.roundCap,
        jointType: JointType.round,
      ),
    };
  }

  LatLng get _initialTarget {
    if (widget.childPosition != null) return widget.childPosition!;
    if (_parentFix != null) {
      return LatLng(_parentFix!.latitude, _parentFix!.longitude);
    }
    return _defaultCenter;
  }

  @override
  Widget build(BuildContext context) {
    final markers = _buildMarkers();
    final polylines = _buildPolylines();
    final circles = _buildAccuracyCircles();
    final maxH = _maxMapHeight(context);
    final mapHeight = _resolvedMapHeight(context);
    final nearFull = mapHeight >= maxH - 24;
    const mapRadius = 22.0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          height: mapHeight,
          width: double.infinity,
          decoration: BoxDecoration(
            color: AppColors.white,
            borderRadius: BorderRadius.circular(mapRadius),
            border: Border.all(color: AppColors.border),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.08),
                blurRadius: 16,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(mapRadius),
            child: Stack(
              children: [
                Positioned.fill(
                  child: kIsWeb && !isGoogleMapsJsLoaded()
                      ? (widget.webMapFallback?.call() ??
                            const ColoredBox(
                              color: Color(0xFFE5E7EB),
                              child: Center(child: Text('Map unavailable')),
                            ))
                      : GoogleMap(
                          key: const ValueKey('live-tracking-map'),
                          initialCameraPosition: CameraPosition(
                            target: _initialTarget,
                            zoom: 15,
                          ),
                          markers: markers,
                          circles: circles,
                          polylines: polylines,
                          myLocationEnabled: false,
                          myLocationButtonEnabled: false,
                          zoomControlsEnabled: false,
                          mapToolbarEnabled: false,
                          compassEnabled: false,
                          gestureRecognizers: _gestures,
                          onCameraMoveStarted: () {
                            // User interaction pauses auto-follow.
                            if (_followMode) {
                              setState(() => _followMode = false);
                            }
                          },
                          onMapCreated: (controller) {
                            _mapController = controller;
                            unawaited(_fitOrFollow());
                          },
                        ),
                ),
                Positioned(
                  top: 12,
                  left: 12,
                  right: 12,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Flexible(
                        child: _pill(
                          color: _proximityResult.isAvailable
                              ? _routeRed
                              : const Color(0xFF374151),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.route_rounded,
                                size: 14,
                                color: Colors.white,
                              ),
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  _distanceHudLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontFamily: _bf,
                                    color: Colors.white,
                                    fontSize: 11,
                                    fontWeight: FontWeight.w600,
                                    letterSpacing: 0.4,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const Spacer(),
                      if (widget.overlayTopTrailing != null)
                        widget.overlayTopTrailing!,
                    ],
                  ),
                ),
                if ((widget.childIsParentPinned || _childSourceIsParentPin) &&
                    widget.onUseLiveDeviceGps != null)
                  Positioned(
                    top: 52,
                    left: 12,
                    right: 12,
                    child: Material(
                      elevation: 4,
                      borderRadius: BorderRadius.circular(12),
                      color: const Color(0xFFFFF7ED),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 10,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Aya is on a parent GPS snapshot (outdated for walking). '
                              'Your ${kIsWeb ? 'blue web' : 'blue'} pin is where you are now; '
                              'the child pin stays at the old pinned spot until the tracker sends GPS.',
                              style: const TextStyle(
                                fontFamily: _bf,
                                fontSize: 11,
                                height: 1.35,
                                color: Color(0xFF9A3412),
                              ),
                            ),
                            const SizedBox(height: 8),
                            SizedBox(
                              width: double.infinity,
                              child: FilledButton.tonal(
                                onPressed: () async {
                                  await widget.onUseLiveDeviceGps!();
                                  if (_followMode && mounted) {
                                    unawaited(_fitOrFollow());
                                  }
                                },
                                child: const Text(
                                  'Use live Safewalk device GPS',
                                  style: TextStyle(fontFamily: _bf),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                Positioned(
                  right: 12,
                  bottom: 100,
                  child: Column(
                    children: [
                      _mapFab(
                        icon: nearFull
                            ? Icons.close_fullscreen_rounded
                            : Icons.fullscreen_rounded,
                        onTap: () => _snapMapFullOrCompact(context),
                        tooltip: nearFull ? 'Reduce map size' : 'Full-size map',
                        accent: true,
                      ),
                      const SizedBox(height: 8),
                      _mapFab(
                        icon: Icons.add,
                        onTap: () => _zoomBy(1),
                        tooltip: 'Zoom in',
                      ),
                      const SizedBox(height: 8),
                      _mapFab(
                        icon: Icons.remove,
                        onTap: () => _zoomBy(-1),
                        tooltip: 'Zoom out',
                      ),
                      const SizedBox(height: 8),
                      _mapFab(
                        icon: Icons.child_care_rounded,
                        onTap: _centerOnChild,
                        tooltip: 'Center on child',
                      ),
                      const SizedBox(height: 8),
                      _mapFab(
                        icon: Icons.person_pin_circle_rounded,
                        onTap: _centerOnParent,
                        tooltip: 'Center on you',
                      ),
                      const SizedBox(height: 8),
                      _mapFab(
                        icon: _followMode
                            ? Icons.gps_fixed_rounded
                            : Icons.gps_not_fixed_rounded,
                        onTap: () {
                          setState(() => _followMode = !_followMode);
                          if (_followMode) unawaited(_fitOrFollow());
                        },
                        tooltip: 'Auto-follow',
                      ),
                    ],
                  ),
                ),
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Drag this bar up/down to resize the Google Map area.
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onVerticalDragUpdate: (details) {
                          _resizeMapBy(details.delta.dy, context);
                        },
                        onDoubleTap: () => _snapMapFullOrCompact(context),
                        child: Container(
                          width: double.infinity,
                          padding: const EdgeInsets.only(top: 6, bottom: 4),
                          color: Colors.black.withValues(alpha: 0.35),
                          child: Column(
                            children: [
                              Container(
                                width: 42,
                                height: 4,
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.85),
                                  borderRadius: BorderRadius.circular(99),
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                'Drag to resize map',
                                style: TextStyle(
                                  fontFamily: _bf,
                                  color: Colors.white.withValues(alpha: 0.8),
                                  fontSize: 9,
                                  letterSpacing: 0.6,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.fromLTRB(14, 8, 14, 12),
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.black.withValues(alpha: 0.45),
                              Colors.black.withValues(alpha: 0.82),
                            ],
                          ),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    _parentFresh && _childAwaitingDeviceGps
                                        ? 'CHILD ICON = PHONE (MOVING) · BLUE = ${widget.childName.toUpperCase()} STANDBY'
                                        : '${_childTrackingStateLabel} · ${widget.childName.toUpperCase()}',
                                    style: TextStyle(
                                      fontFamily: _bf,
                                      color: _childFresh
                                          ? const Color(0xFF86EFAC)
                                          : (_childAwaitingDeviceGps ||
                                                _deviceAppearsOnline)
                                          ? const Color(0xFFFCD34D)
                                          : const Color(0xFFFCA5A5),
                                      fontSize: 9,
                                      letterSpacing: 1.2,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    _childLocationDisplay,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontFamily: _bf,
                                      color: Colors.white,
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  if (_childPlace.area.isNotEmpty &&
                                      _childPlace.placeName.isNotEmpty) ...[
                                    const SizedBox(height: 2),
                                    Text(
                                      _childPlace.area,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontFamily: _bf,
                                        color: Colors.white.withValues(
                                          alpha: 0.75,
                                        ),
                                        fontSize: 10,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            if (widget.onRefreshChild != null)
                              IconButton(
                                onPressed: () => widget.onRefreshChild?.call(),
                                icon: const Icon(
                                  Icons.refresh_rounded,
                                  color: Color(0xFFE8D08A),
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
          ),
        ),
        if (!nearFull) ...[const SizedBox(height: 12), _statusCard()],
      ],
    );
  }

  Widget _statusCard() {
    final parent = _parentFix;
    final childArea = _childPlace.area.isNotEmpty
        ? _childPlace.area
        : (_childPlace.isNotEmpty ? _childPlace.fullLabel : '—');
    final parentArea = _parentPlace.area.isNotEmpty
        ? _parentPlace.area
        : (_parentPlace.isNotEmpty ? _parentPlace.fullLabel : '—');

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'TRACKING STATUS',
            style: TextStyle(
              fontFamily: _bf,
              fontSize: 10,
              letterSpacing: 2,
              color: AppColors.gold,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 10),
          //PARENTTTTTTTTTTT
          _statusGroup('Parent', [
            // _kv('Name', widget.childName),
            _kv(
              'Place',
              _childPlace.placeName.isNotEmpty
                  ? _childPlace.placeName
                  : _childLocationDisplay,
            ),
            _kv('Area', childArea),
            _kv('Coordinates', widget.childLocationLabel),
            _kv('Last update', _ageLabel(widget.childLastUpdate)),
            _kv('Note', _childUpdateLabel),
            _kv('Status', _childTrackingStateLabel),
            _kv(
              'GPS',
              _childSourceIsApproximate
                  ? 'Approximate (LBS)'
                  : _childSourceIsParentPin
                  ? 'Parent pin (not live)'
                  : _childAwaitingDeviceGps
                  ? 'Standby (no_gps_fix)'
                  : _childSourceIsPhoneGps &&
                        !widget.childLocationSharingEnabled
                  ? 'Sharing off'
                  : _childFresh
                  ? 'Live (${widget.childLocationSource})'
                  : _childHasLastKnown
                  ? 'Last known (${widget.childLocationSource})'
                  : _deviceAppearsOnline
                  ? 'NO GPS FIX'
                  : 'Unavailable',
            ),
            _kv(
              'Device',
              _deviceAppearsOnline
                  ? 'Online (${widget.deviceStatus})'
                  : 'Offline (${widget.deviceStatus})',
            ),
            _kv('Source', widget.childLocationSource),
          ]),
          const SizedBox(height: 12),
          _statusGroup('Child', [
            _kv('Place', _parentLocationDisplay),
            _kv('Area', parentArea),
            _kv('GPS permission', _permissionLabel),
            _kv(
              'GPS status',
              _parentFresh
                  ? (_parentGps.isTracking ? 'Live (moving)' : 'Live')
                  : parent == null
                  ? 'Unavailable'
                  : 'Stale',
            ),
            _kv(
              'Accuracy',
              parent == null ? '—' : '±${parent.accuracyMeters.round()} m',
            ),
            _kv(
              'Last update',
              parent == null
                  ? '—'
                  : '${DateTime.now().difference(parent.receivedAt).inSeconds}s ago',
            ),
          ]),
          const SizedBox(height: 12),
          _statusGroup('Tracking', [
            _kv(
              'Distance',
              _proximityResult.isAvailable
                  ? (_proximityResult.liveComparison
                        ? _proximityResult.formattedDistance
                        : '${_proximityResult.formattedDistance} (last known)')
                  : 'Unavailable',
            ),
            _kv('Proximity', _proximityResult.label),
            _kv(
              'GPS uncertainty',
              _proximityResult.combinedAccuracyMeters == null
                  ? '—'
                  : '±${_proximityResult.combinedAccuracyMeters!.round()} m combined',
            ),
            _kv(
              'Child accuracy',
              widget.childAccuracyMeters == null
                  ? '—'
                  : '±${widget.childAccuracyMeters!.round()} m',
            ),
            _kv(
              'Last sync',
              _lastSyncAt == null
                  ? '—'
                  : '${DateTime.now().difference(_lastSyncAt!).inSeconds}s ago',
            ),
            _kv('Connection', _trackingConnectionLabel),
          ]),
          if (_permission != ParentGpsPermissionState.granted) ...[
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: () async {
                  await _showPermissionRationale();
                  await _bootstrapParentTracking();
                },
                icon: const Icon(Icons.my_location_rounded, size: 18),
                label: const Text(
                  'Enable parent location',
                  style: TextStyle(fontFamily: _bf),
                ),
              ),
            ),
          ],
          if (widget.onUseLiveDeviceGps != null &&
              (widget.childIsParentPinned || _childSourceIsParentPin)) ...[
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF0B2C1E),
                  foregroundColor: AppColors.goldLt,
                ),
                onPressed: () async {
                  await widget.onUseLiveDeviceGps!();
                  if (_followMode) unawaited(_fitOrFollow());
                },
                icon: const Icon(Icons.satellite_alt_rounded, size: 18),
                label: const Text(
                  'Use live Safewalk device GPS',
                  style: TextStyle(
                    fontFamily: _bf,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ),
          ],
          if (widget.onPinDeviceToMyGps != null) ...[
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: () async {
                  await widget.onPinDeviceToMyGps!();
                  if (_followMode) unawaited(_fitOrFollow());
                },
                icon: const Icon(Icons.gps_fixed_rounded, size: 18),
                label: const Text(
                  'Pin device to my GPS (snapshot)',
                  style: TextStyle(
                    fontFamily: _bf,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'One-time snapshot for SOS when the tracker has no fix. '
              'It does not follow you while walking — use live device GPS above.',
              style: TextStyle(
                fontFamily: _bf,
                fontSize: 11,
                color: AppColors.textSub,
                height: 1.35,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _statusGroup(String title, List<Widget> rows) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(
            fontFamily: _hf,
            fontSize: 16,
            color: AppColors.green,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 6),
        ...rows,
      ],
    );
  }

  Widget _kv(String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 110,
            child: Text(
              label,
              style: TextStyle(
                fontFamily: _bf,
                fontSize: 11,
                color: AppColors.textSub,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(
                fontFamily: _bf,
                fontSize: 12,
                color: AppColors.textMain,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _pill({required Color color, required Widget child}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: AppColors.gold.withValues(alpha: 0.35)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.25),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: child,
    );
  }

  Widget _mapFab({
    required IconData icon,
    required VoidCallback onTap,
    String? tooltip,
    bool accent = false,
  }) {
    return Material(
      color: Colors.transparent,
      child: Tooltip(
        message: tooltip ?? '',
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(14),
          child: Container(
            width: 42,
            height: 42,
            decoration: BoxDecoration(
              color: accent ? AppColors.green : AppColors.white,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: accent
                    ? AppColors.gold.withValues(alpha: 0.7)
                    : AppColors.border,
              ),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.12),
                  blurRadius: 8,
                  offset: const Offset(0, 3),
                ),
              ],
            ),
            child: Icon(
              icon,
              size: 20,
              color: accent ? AppColors.goldLt : AppColors.green,
            ),
          ),
        ),
      ),
    );
  }
}
