import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:geolocator/geolocator.dart';

import '../config/app_config.dart';
import '../utils/proximity_calculator.dart';

/// Independent parent-phone GPS stream (never uses child/device coordinates).
///
/// Foreground tracking only. Call [stop] when live tracking is disabled or
/// the parent leaves the tracking screen.
class ParentLocationFix {
  const ParentLocationFix({
    required this.latitude,
    required this.longitude,
    required this.accuracyMeters,
    required this.timestamp,
    required this.receivedAt,
  });

  final double latitude;
  final double longitude;
  final double accuracyMeters;

  /// Platform GPS timestamp (may be stale for last-known).
  final DateTime timestamp;

  /// Wall-clock time when this app accepted the fix (used for freshness).
  final DateTime receivedAt;

  bool get isValid =>
      latitude.abs() <= 90 &&
      longitude.abs() <= 180 &&
      !(latitude.abs() < 0.0001 && longitude.abs() < 0.0001);
}

enum ParentGpsPermissionState {
  unknown,
  serviceDisabled,
  denied,
  deniedForever,
  granted,
}

class ParentLocationService {
  StreamSubscription<Position>? _subscription;
  final _controller = StreamController<ParentLocationFix>.broadcast();

  ParentLocationFix? _latest;
  ParentGpsPermissionState _permission = ParentGpsPermissionState.unknown;
  bool _tracking = false;
  String? _lastError;

  Stream<ParentLocationFix> get fixes => _controller.stream;
  ParentLocationFix? get latest => _latest;
  ParentGpsPermissionState get permission => _permission;
  bool get isTracking => _tracking;
  String? get lastError => _lastError;

  /// Max age before a parent fix is considered stale for proximity.
  static const Duration staleAfter = Duration(seconds: 90);

  /// Reject stream fixes worse than this accuracy (meters).
  static const double maxAccuracyMeters = 250;

  /// Do not seed the map from a last-known older than this.
  static const Duration maxLastKnownAge = Duration(minutes: 2);

  bool isFresh([ParentLocationFix? fix]) {
    final f = fix ?? _latest;
    if (f == null || !f.isValid) return false;
    return DateTime.now().difference(f.receivedAt) <= staleAfter;
  }

  Future<ParentGpsPermissionState> checkPermission() async {
    try {
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        _permission = ParentGpsPermissionState.serviceDisabled;
        return _permission;
      }
      var permission = await Geolocator.checkPermission();
      _permission = _mapPermission(permission);
      return _permission;
    } catch (e) {
      _lastError = e.toString();
      _permission = ParentGpsPermissionState.unknown;
      return _permission;
    }
  }

  /// Request when-in-use permission. Does not silently start tracking.
  Future<ParentGpsPermissionState> requestPermission() async {
    try {
      final serviceEnabled = await Geolocator.isLocationServiceEnabled();
      if (!serviceEnabled) {
        _permission = ParentGpsPermissionState.serviceDisabled;
        return _permission;
      }

      var permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      _permission = _mapPermission(permission);
      return _permission;
    } catch (e) {
      _lastError = e.toString();
      debugPrint('ParentLocationService.requestPermission: $e');
      _permission = ParentGpsPermissionState.unknown;
      return _permission;
    }
  }

  Future<ParentLocationFix?> getCurrentFix({
    Duration timeLimit = const Duration(seconds: 15),
  }) async {
    final state = await requestPermission();
    if (state != ParentGpsPermissionState.granted) return null;

    try {
      Position? position;
      try {
        position = await Geolocator.getCurrentPosition(
          desiredAccuracy: kIsWeb
              ? LocationAccuracy.high
              : LocationAccuracy.bestForNavigation,
          timeLimit: timeLimit,
        );
      } catch (e) {
        debugPrint('ParentLocationService current fix timeout/fail: $e');
        // Only fall back to last-known if it is recent — otherwise the parent
        // pin jumps to an old cached city and looks "incorrect".
        final lastKnown = await Geolocator.getLastKnownPosition();
        if (lastKnown != null && _isRecentPlatformFix(lastKnown)) {
          position = lastKnown;
        }
      }
      if (position == null) return null;
      return _accept(position, allowCoarse: true, requireRecentPlatform: false);
    } catch (e) {
      _lastError = e.toString();
      debugPrint('ParentLocationService.getCurrentFix: $e');
      return null;
    }
  }

  /// Start continuous parent GPS updates. Safe to call repeatedly.
  Future<bool> start({
    int? distanceFilterMeters,
  }) async {
    final filter = distanceFilterMeters ?? (kIsWeb ? 0 : 3);
    final state = await requestPermission();
    if (state != ParentGpsPermissionState.granted) {
      _tracking = false;
      return false;
    }

    await stop();
    _tracking = true;
    _lastError = null;

    // Seed with a one-shot fix so the parent marker appears immediately.
    unawaited(getCurrentFix().then((fix) {
      if (fix != null && !_controller.isClosed) {
        _publish(fix);
      }
    }));

    try {
      final settings = kIsWeb
          ? LocationSettings(
              accuracy: LocationAccuracy.high,
              distanceFilter: filter,
            )
          : AndroidSettings(
              accuracy: LocationAccuracy.bestForNavigation,
              distanceFilter: filter,
              intervalDuration: const Duration(seconds: 2),
              forceLocationManager: false,
            );

      _subscription = Geolocator.getPositionStream(
        locationSettings: settings,
      ).listen(
        (position) {
          final fix = _accept(position);
          if (fix == null) return;
          _publish(fix);
        },
        onError: (Object e) {
          _lastError = e.toString();
          debugPrint('ParentLocationService stream error: $e');
        },
        cancelOnError: false,
      );
      return true;
    } catch (e) {
      // AndroidSettings may be unavailable on some platforms — fall back.
      try {
        _subscription = Geolocator.getPositionStream(
          locationSettings: LocationSettings(
            accuracy: LocationAccuracy.bestForNavigation,
            distanceFilter: filter,
          ),
        ).listen(
          (position) {
            final fix = _accept(position);
            if (fix == null) return;
            _publish(fix);
          },
          onError: (Object e) {
            _lastError = e.toString();
            debugPrint('ParentLocationService stream error: $e');
          },
          cancelOnError: false,
        );
        return true;
      } catch (e2) {
        _lastError = e2.toString();
        _tracking = false;
        debugPrint('ParentLocationService.start failed: $e2');
        return false;
      }
    }
  }

  Future<void> stop() async {
    _tracking = false;
    await _subscription?.cancel();
    _subscription = null;
  }

  Future<void> dispose() async {
    await stop();
    await _controller.close();
  }

  void _publish(ParentLocationFix fix) {
    // Prefer a more accurate/newer fix when replacing.
    final previous = _latest;
    if (previous != null && previous.isValid) {
      final age = DateTime.now().difference(previous.receivedAt);
      if (fix.accuracyMeters > previous.accuracyMeters + 40 &&
          age < const Duration(seconds: 20)) {
        // Ignore a sudden much-worse reading (common IP/cell jump on web).
        return;
      }
      // Reject impossible teleport jumps while keeping genuine movement.
      if (age < const Duration(seconds: 8)) {
        final jumped = ProximityCalculator.haversineMeters(
          lat1: previous.latitude,
          lon1: previous.longitude,
          lat2: fix.latitude,
          lon2: fix.longitude,
        );
        final maxJump = AppConfig.liveParentMaxJumpMeters.toDouble();
        if (jumped > maxJump &&
            fix.accuracyMeters >= previous.accuracyMeters) {
          debugPrint(
            'ParentLocationService: rejected ${jumped.round()}m jump '
            '(±${fix.accuracyMeters.round()}m)',
          );
          return;
        }
      }
    }
    _latest = fix;
    if (!_controller.isClosed) _controller.add(fix);
  }

  bool _isRecentPlatformFix(Position position) {
    try {
      final age = DateTime.now().difference(position.timestamp);
      if (age.isNegative) return true;
      return age <= maxLastKnownAge;
    } catch (_) {
      return false;
    }
  }

  ParentLocationFix? _accept(
    Position position, {
    bool allowCoarse = false,
    bool requireRecentPlatform = false,
  }) {
    if (requireRecentPlatform && !_isRecentPlatformFix(position)) {
      return null;
    }
    // Stream updates: reject stale platform caches presented as "live".
    if (!allowCoarse && !_isRecentPlatformFix(position)) {
      // Allow slightly older readings outdoors, but not multi-minute caches.
      try {
        final age = DateTime.now().difference(position.timestamp);
        if (!age.isNegative && age > const Duration(minutes: 5)) {
          return null;
        }
      } catch (_) {}
    }
    final now = DateTime.now();
    final lat = position.latitude;
    final lng = position.longitude;
    // Guard against NaN / swapped absurd values without altering order.
    if (!lat.isFinite || !lng.isFinite) return null;
    final fix = ParentLocationFix(
      latitude: lat,
      longitude: lng,
      accuracyMeters: position.accuracy.isFinite ? position.accuracy : 9999,
      timestamp: position.timestamp,
      receivedAt: now,
    );
    if (!fix.isValid) return null;
    if (!allowCoarse && position.accuracy > maxAccuracyMeters) {
      return null;
    }
    return fix;
  }

  ParentGpsPermissionState _mapPermission(LocationPermission permission) {
    switch (permission) {
      case LocationPermission.denied:
        return ParentGpsPermissionState.denied;
      case LocationPermission.deniedForever:
        return ParentGpsPermissionState.deniedForever;
      case LocationPermission.whileInUse:
      case LocationPermission.always:
        return ParentGpsPermissionState.granted;
      case LocationPermission.unableToDetermine:
        return ParentGpsPermissionState.unknown;
    }
  }
}
