import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';

import '../models/location_history_event.dart';
import '../models/location_history_point.dart';
import '../models/managed_device.dart';
import '../services/location_history_service.dart';
import '../theme/app_colors_bridge.dart';
import '../theme/app_theme.dart';
import '../utils/manila_time.dart';
import '../utils/proximity_calculator.dart';

/// Parent Location History — historical GPS map, timeline, and daily summary.
///
/// Separate from live Child-tab tracking. Uses one-shot Firestore reads only.
class LocationHistoryPage extends StatefulWidget {
  const LocationHistoryPage({
    super.key,
    required this.parentUid,
    this.initialDevice,
    this.embedded = false,
  });

  final String parentUid;
  final ManagedDevice? initialDevice;
  final bool embedded;

  @override
  State<LocationHistoryPage> createState() => _LocationHistoryPageState();
}

class _LocationHistoryPageState extends State<LocationHistoryPage> {
  static const String _hf = 'CormorantGaramond';
  static const String _bf = 'JosefinSans';

  final _service = LocationHistoryService();
  final Set<Factory<OneSequenceGestureRecognizer>> _gestures =
      <Factory<OneSequenceGestureRecognizer>>{
    Factory<OneSequenceGestureRecognizer>(() => EagerGestureRecognizer()),
  };

  List<ManagedDevice> _devices = const [];
  ManagedDevice? _selectedDevice;
  DateTime _selectedDay = DateTime(
    DateTime.now().year,
    DateTime.now().month,
    DateTime.now().day,
  );
  Set<DateTime> _datesWithData = {};
  LocationHistoryRoute? _route;
  GoogleMapController? _mapController;
  int? _selectedPointIndex;
  int? _selectedStayIndex;
  bool _loadingDevices = true;
  bool _loadingHistory = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  @override
  void dispose() {
    _mapController?.dispose();
    super.dispose();
  }

  Future<void> _bootstrap() async {
    setState(() {
      _loadingDevices = true;
      _error = null;
    });
    try {
      final devices = await _service.listAssignedDevices(widget.parentUid);
      ManagedDevice? selected;
      final initial = widget.initialDevice;
      if (initial != null) {
        for (final d in devices) {
          if (d.deviceDocId == initial.deviceDocId ||
              d.deviceId == initial.deviceId) {
            selected = d;
            break;
          }
        }
        selected ??= initial;
      }
      selected ??= devices.isNotEmpty ? devices.first : null;

      if (!mounted) return;
      setState(() {
        _devices = devices;
        _selectedDevice = selected;
        _loadingDevices = false;
      });

      if (selected != null) {
        await _refreshDatesAndHistory(selected);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingDevices = false;
        _error = e.toString();
      });
    }
  }

  Future<void> _refreshDatesAndHistory(ManagedDevice device) async {
    try {
      final dates = await _service.listDatesWithHistory(device: device);
      if (!mounted) return;
      setState(() => _datesWithData = dates);
    } catch (_) {
      // Date hints are optional; day load still works.
    }
    await _loadHistory();
  }

  Future<void> _loadHistory() async {
    final device = _selectedDevice;
    if (device == null) return;

    setState(() {
      _loadingHistory = true;
      _error = null;
      _selectedPointIndex = null;
      _selectedStayIndex = null;
    });

    try {
      final route = await _service.loadDayHistory(
        parentUid: widget.parentUid,
        device: device,
        day: _selectedDay,
      );
      if (!mounted) return;
      setState(() {
        _route = route;
        _loadingHistory = false;
      });
      await _fitMap(route);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingHistory = false;
        _error = e.toString();
        _route = null;
      });
    }
  }

  Future<void> _fitMap(LocationHistoryRoute route) async {
    final controller = _mapController;
    if (controller == null || route.points.isEmpty) return;

    if (route.points.length == 1) {
      await controller.animateCamera(
        CameraUpdate.newLatLngZoom(route.points.first.latLng, 16),
      );
      return;
    }

    double minLat = route.points.first.latitude;
    double maxLat = minLat;
    double minLng = route.points.first.longitude;
    double maxLng = minLng;
    for (final p in route.points) {
      minLat = minLat < p.latitude ? minLat : p.latitude;
      maxLat = maxLat > p.latitude ? maxLat : p.latitude;
      minLng = minLng < p.longitude ? minLng : p.longitude;
      maxLng = maxLng > p.longitude ? maxLng : p.longitude;
    }
    await controller.animateCamera(
      CameraUpdate.newLatLngBounds(
        LatLngBounds(
          southwest: LatLng(minLat, minLng),
          northeast: LatLng(maxLat, maxLng),
        ),
        56,
      ),
    );
  }

  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: _selectedDay,
      firstDate: DateTime(2024),
      lastDate: DateTime.now().add(const Duration(days: 1)),
      selectableDayPredicate: _datesWithData.isEmpty
          ? null
          : (day) {
              final key = DateTime(day.year, day.month, day.day);
              final today = DateTime(
                DateTime.now().year,
                DateTime.now().month,
                DateTime.now().day,
              );
              // Always allow today/yesterday so parents can check empty states.
              final yesterday = today.subtract(const Duration(days: 1));
              if (key == today || key == yesterday) return true;
              return _datesWithData.contains(key);
            },
      helpText: 'Select history date',
    );
    if (picked == null) return;
    setState(() {
      _selectedDay = DateTime(picked.year, picked.month, picked.day);
    });
    await _loadHistory();
  }

  void _selectQuickDay(DateTime day) {
    setState(() {
      _selectedDay = DateTime(day.year, day.month, day.day);
    });
    _loadHistory();
  }

  Set<Marker> get _markers {
    final route = _route;
    if (route == null || route.points.isEmpty) return {};
    final markers = <Marker>{};
    final points = route.points;
    // Sparse GPS trail markers (stays get distinct markers below).
    for (var i = 0; i < points.length; i++) {
      final p = points[i];
      final isFirst = i == 0;
      final isLast = i == points.length - 1;
      if (!isFirst && !isLast && i % 4 != 0) continue;
      final selected = i == _selectedPointIndex;
      BitmapDescriptor icon;
      if (selected) {
        icon = BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueAzure);
      } else if (isFirst) {
        icon = BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueGreen);
      } else if (isLast) {
        icon = BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueRed);
      } else {
        icon =
            BitmapDescriptor.defaultMarkerWithHue(BitmapDescriptor.hueOrange);
      }
      markers.add(
        Marker(
          markerId: MarkerId('hist_$i'),
          position: p.latLng,
          icon: icon,
          infoWindow: InfoWindow(
            title: isFirst
                ? 'Start'
                : isLast
                    ? 'Last recorded'
                    : 'Point ${i + 1}',
            snippet:
                '${ManilaTime.formatTime(p.effectiveAt)}\n'
                '${p.latitude.toStringAsFixed(5)}, ${p.longitude.toStringAsFixed(5)}'
                '${p.accuracy != null ? '\n±${p.accuracy!.round()} m' : ''}'
                '\n${p.sourceLabel}',
          ),
          onTap: () async {
            setState(() {
              _selectedPointIndex = i;
              _selectedStayIndex = null;
            });
            await _mapController?.animateCamera(
              CameraUpdate.newLatLngZoom(p.latLng, 17),
            );
          },
          zIndex: selected ? 2 : 1,
        ),
      );
    }

    for (var s = 0; s < route.stays.length; s++) {
      final stay = route.stays[s];
      final selected = s == _selectedStayIndex;
      markers.add(
        Marker(
          markerId: MarkerId('stay_$s'),
          position: stay.latLng,
          icon: BitmapDescriptor.defaultMarkerWithHue(
            selected
                ? BitmapDescriptor.hueAzure
                : BitmapDescriptor.hueCyan,
          ),
          infoWindow: InfoWindow(
            title: stay.displayTitle,
            snippet:
                'Arrived ${stay.arrivalTime != null ? ManilaTime.formatTime(stay.arrivalTime!) : '—'}\n'
                'Departed ${stay.departureTime != null ? ManilaTime.formatTime(stay.departureTime!) : '—'}\n'
                '${_formatDuration(stay.duration)} · ${stay.statusLabel}\n'
                '${stay.latitude.toStringAsFixed(5)}, ${stay.longitude.toStringAsFixed(5)}',
          ),
          onTap: () async {
            setState(() {
              _selectedStayIndex = s;
              _selectedPointIndex = null;
            });
            await _mapController?.animateCamera(
              CameraUpdate.newLatLngZoom(stay.latLng, 17),
            );
          },
          zIndex: selected ? 4 : 3,
        ),
      );
    }
    return markers;
  }

  String _formatDuration(Duration? d) {
    if (d == null) return '—';
    if (d.inHours > 0) {
      return '${d.inHours}h ${d.inMinutes.remainder(60)}m';
    }
    if (d.inMinutes > 0) {
      return '${d.inMinutes}m ${d.inSeconds.remainder(60)}s';
    }
    return '${d.inSeconds}s';
  }

  Set<Polyline> get _polylines {
    final route = _route;
    if (route == null) return {};
    final lines = <Polyline>{};
    for (var s = 0; s < route.segments.length; s++) {
      final segment = route.segments[s];
      if (segment.length < 2) continue;
      lines.add(
        Polyline(
          polylineId: PolylineId('seg_$s'),
          points: segment.map((p) => p.latLng).toList(),
          color: SafewalkBrand.bright,
          width: 4,
        ),
      );
      // Gap indicator: dashed connector between disconnected recording segments
      // (visual only — not counted as movement distance).
      if (s + 1 < route.segments.length) {
        final nextSeg = route.segments[s + 1];
        if (nextSeg.isEmpty) continue;
        lines.add(
          Polyline(
            polylineId: PolylineId('gap_$s'),
            points: [segment.last.latLng, nextSeg.first.latLng],
            color: const Color(0xFF9CA3AF),
            width: 2,
            patterns: [
              PatternItem.dash(12),
              PatternItem.gap(8),
            ],
            geodesic: true,
          ),
        );
      }
    }
    return lines;
  }

  Widget _buildBody() {
    if (_loadingDevices) {
      return const Center(child: CircularProgressIndicator(color: AppColors.gold));
    }

    if (_error != null && _devices.isEmpty) {
      return _emptyState(
        icon: Icons.error_outline,
        title: 'Could not load history',
        message: _error!,
      );
    }

    if (_devices.isEmpty) {
      return _emptyState(
        icon: Icons.devices_other_outlined,
        title: 'No assigned devices',
        message:
            'Pair a Safewalk device under Devices to review location history.',
      );
    }

    final today = DateTime(
      DateTime.now().year,
      DateTime.now().month,
      DateTime.now().day,
    );
    final yesterday = today.subtract(const Duration(days: 1));
    final summary = _route?.summary;
    final points = _route?.points ?? const <LocationHistoryPoint>[];
    final selected = _selectedPointIndex != null &&
            _selectedPointIndex! >= 0 &&
            _selectedPointIndex! < points.length
        ? points[_selectedPointIndex!]
        : null;

    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        Text(
          'Location History',
          style: TextStyle(
            fontFamily: _hf,
            fontSize: 28,
            color: AppColors.green,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          'Review where your child has been. Live tracking stays on the Child tab.',
          style: TextStyle(
            fontFamily: _bf,
            color: AppColors.textSub,
            fontSize: 13,
          ),
        ),
        const SizedBox(height: 16),
        DropdownButtonFormField<String>(
          // ignore: deprecated_member_use
          value: _selectedDevice?.deviceDocId,
          decoration: const InputDecoration(
            labelText: 'Child / device',
            border: OutlineInputBorder(),
          ),
          items: _devices
              .map(
                (d) => DropdownMenuItem(
                  value: d.deviceDocId,
                  child: Text(
                    '${d.studentName.isNotEmpty ? d.studentName : 'Child'} · '
                    '${d.deviceName} · ${d.deviceId}',
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontFamily: _bf, fontSize: 13),
                  ),
                ),
              )
              .toList(),
          onChanged: (docId) async {
            final device = _devices.firstWhere((d) => d.deviceDocId == docId);
            setState(() => _selectedDevice = device);
            await _refreshDatesAndHistory(device);
          },
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _chip(
              label: 'Today',
              selected: _selectedDay == today,
              onTap: () => _selectQuickDay(today),
            ),
            _chip(
              label: 'Yesterday',
              selected: _selectedDay == yesterday,
              onTap: () => _selectQuickDay(yesterday),
            ),
            OutlinedButton.icon(
              onPressed: _pickDate,
              icon: const Icon(Icons.calendar_today_outlined, size: 16),
              label: Text(
                '${_selectedDay.year.toString().padLeft(4, '0')}-'
                '${_selectedDay.month.toString().padLeft(2, '0')}-'
                '${_selectedDay.day.toString().padLeft(2, '0')}',
                style: const TextStyle(fontFamily: _bf),
              ),
            ),
            if (_loadingHistory)
              const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
          ],
        ),
        if (_selectedDevice != null) ...[
          const SizedBox(height: 8),
          Text(
            'Device ID: ${_selectedDevice!.deviceId}',
            style: TextStyle(
              fontFamily: _bf,
              fontSize: 12,
              color: AppColors.textSub,
            ),
          ),
        ],
        const SizedBox(height: 16),
        _buildMapCard(),
        if (selected != null) ...[
          const SizedBox(height: 12),
          _selectedPointCard(selected),
        ],
        if (_selectedStayIndex != null &&
            _route != null &&
            _selectedStayIndex! < _route!.stays.length) ...[
          const SizedBox(height: 12),
          _selectedStayCard(_route!.stays[_selectedStayIndex!]),
        ],
        const SizedBox(height: 16),
        _buildSummaryCard(summary),
        const SizedBox(height: 16),
        Text(
          'Stay history',
          style: TextStyle(
            fontFamily: _hf,
            fontSize: 22,
            color: AppColors.green,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          'Places where the student stayed at least 5 minutes (GPS area).',
          style: TextStyle(
            fontFamily: _bf,
            fontSize: 12,
            color: AppColors.textSub,
          ),
        ),
        const SizedBox(height: 8),
        if (!_loadingHistory && (_route?.stays.isEmpty ?? true))
          _emptyState(
            icon: Icons.hourglass_empty,
            title: 'No stays recorded',
            message:
                'A stay appears after about 5 minutes in the same area. '
                'Short visits under 5 minutes are not listed.',
            compact: true,
          )
        else
          ...List.generate(_route?.stays.length ?? 0, (i) {
            final stay = _route!.stays[i];
            final selectedStay = i == _selectedStayIndex;
            return Card(
              elevation: selectedStay ? 2 : 0,
              color: selectedStay
                  ? AppColors.green.withValues(alpha: 0.06)
                  : AppColors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(
                  color: selectedStay
                      ? AppColors.gold.withValues(alpha: 0.5)
                      : AppColors.border,
                ),
              ),
              child: ListTile(
                onTap: () async {
                  setState(() {
                    _selectedStayIndex = i;
                    _selectedPointIndex = null;
                  });
                  await _mapController?.animateCamera(
                    CameraUpdate.newLatLngZoom(stay.latLng, 17),
                  );
                },
                leading: CircleAvatar(
                  backgroundColor: SafewalkBrand.bright.withValues(alpha: 0.18),
                  child: Icon(
                    Icons.place,
                    color: AppColors.green,
                    size: 20,
                  ),
                ),
                title: Text(
                  stay.displayTitle,
                  style: TextStyle(
                    fontFamily: _bf,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textMain,
                  ),
                ),
                subtitle: Text(
                  'Arrived: ${stay.arrivalTime != null ? ManilaTime.formatTime(stay.arrivalTime!) : '—'}\n'
                  'Departed: ${stay.departureTime != null ? ManilaTime.formatTime(stay.departureTime!) : '—'}\n'
                  'Duration: ${_formatDuration(stay.duration)} · ${stay.statusLabel}',
                  style: TextStyle(
                    fontFamily: _bf,
                    fontSize: 12,
                    color: AppColors.textSub,
                  ),
                ),
                isThreeLine: true,
                trailing: selectedStay
                    ? Icon(Icons.my_location, color: AppColors.green)
                    : null,
              ),
            );
          }),
        const SizedBox(height: 16),
        Text(
          'Movement history',
          style: TextStyle(
            fontFamily: _hf,
            fontSize: 22,
            color: AppColors.green,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          'GPS trail for this day (raw recorded points).',
          style: TextStyle(
            fontFamily: _bf,
            fontSize: 12,
            color: AppColors.textSub,
          ),
        ),
        const SizedBox(height: 8),
        if (_error != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Text(
              _error!,
              style: TextStyle(color: Colors.red.shade700, fontFamily: _bf),
            ),
          ),
        if (!_loadingHistory && points.isEmpty)
          _emptyState(
            icon: Icons.location_off_outlined,
            title: 'No location history',
            message: summary?.emptyReason ??
                'No valid GPS records for this date. The device may have been '
                    'offline or without a GPS fix.',
            compact: true,
          )
        else
          ...List.generate(points.length, (i) {
            final p = points[i];
            final selectedRow = i == _selectedPointIndex;
            return Card(
              elevation: selectedRow ? 2 : 0,
              color: selectedRow
                  ? AppColors.green.withValues(alpha: 0.06)
                  : AppColors.white,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(12),
                side: BorderSide(
                  color: selectedRow
                      ? AppColors.gold.withValues(alpha: 0.5)
                      : AppColors.border,
                ),
              ),
              child: ListTile(
                onTap: () async {
                  setState(() {
                    _selectedPointIndex = i;
                    _selectedStayIndex = null;
                  });
                  await _mapController?.animateCamera(
                    CameraUpdate.newLatLngZoom(p.latLng, 17),
                  );
                },
                leading: CircleAvatar(
                  backgroundColor: i == 0
                      ? SafewalkBrand.bright.withValues(alpha: 0.2)
                      : i == points.length - 1
                          ? SafewalkBrand.red.withValues(alpha: 0.15)
                          : AppColors.cream,
                  child: Text(
                    '${i + 1}',
                    style: TextStyle(
                      fontFamily: _bf,
                      fontSize: 12,
                      color: AppColors.green,
                    ),
                  ),
                ),
                title: Text(
                  ManilaTime.formatTime(p.effectiveAt),
                  style: TextStyle(
                    fontFamily: _bf,
                    fontWeight: FontWeight.w600,
                    color: AppColors.textMain,
                  ),
                ),
                subtitle: Text(
                  '${p.latitude.toStringAsFixed(5)}, '
                  '${p.longitude.toStringAsFixed(5)}'
                  '${p.accuracy != null ? ' · ±${p.accuracy!.round()} m' : ''}'
                  '\n${p.sourceLabel}'
                  '${i == 0 ? ' · Start' : ''}'
                  '${i == points.length - 1 && points.length > 1 ? ' · Last recorded' : ''}',
                  style: TextStyle(
                    fontFamily: _bf,
                    fontSize: 12,
                    color: AppColors.textSub,
                  ),
                ),
                isThreeLine: true,
                trailing: selectedRow
                    ? Icon(Icons.place, color: AppColors.green)
                    : null,
              ),
            );
          }),
      ],
    );
  }

  Widget _buildMapCard() {
    final hasPoints = (_route?.points.isNotEmpty ?? false);
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: SizedBox(
        height: 280,
        child: Stack(
          children: [
            GoogleMap(
              initialCameraPosition: const CameraPosition(
                target: LatLng(14.5995, 120.9842),
                zoom: 12,
              ),
              markers: _markers,
              polylines: _polylines,
              myLocationButtonEnabled: false,
              zoomControlsEnabled: true,
              compassEnabled: true,
              gestureRecognizers: _gestures,
              onMapCreated: (c) async {
                _mapController = c;
                final route = _route;
                if (route != null) await _fitMap(route);
              },
            ),
            if (_loadingHistory)
              const Positioned.fill(
                child: ColoredBox(
                  color: Color(0x66FFFFFF),
                  child: Center(child: CircularProgressIndicator()),
                ),
              ),
            if (!_loadingHistory && !hasPoints)
              Positioned.fill(
                child: ColoredBox(
                  color: AppColors.offWhite.withValues(alpha: 0.92),
                  child: _emptyState(
                    icon: Icons.map_outlined,
                    title: 'No route to display',
                    message:
                        'Recorded GPS points for this day will appear here.',
                    compact: true,
                  ),
                ),
              ),
            if ((_route?.summary.hasGaps ?? false) && hasPoints)
              Positioned(
                left: 12,
                bottom: 12,
                child: Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: AppColors.white.withValues(alpha: 0.95),
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: AppColors.border),
                  ),
                  child: Text(
                    'Gaps in recording — route segments are not continuous',
                    style: TextStyle(
                      fontFamily: _bf,
                      fontSize: 11,
                      color: AppColors.textSub,
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildSummaryCard(LocationHistorySummary? summary) {
    if (summary == null || summary.isEmpty) {
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: AppColors.white,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: AppColors.border),
        ),
        child: Text(
          summary?.emptyReason ??
              'Daily movement summary will appear when GPS records are available.',
          style: TextStyle(fontFamily: _bf, color: AppColors.textSub),
        ),
      );
    }

    final distanceText = summary.distanceSufficient &&
            summary.estimatedDistanceMeters != null
        ? '${ProximityCalculator.formatDistance(summary.estimatedDistanceMeters!)} (estimate)'
        : 'Insufficient GPS data to estimate distance';

    final duration = summary.recordingDuration;
    final durationText = duration == null
        ? '—'
        : duration.inHours > 0
            ? '${duration.inHours}h ${duration.inMinutes.remainder(60)}m'
            : '${duration.inMinutes}m ${duration.inSeconds.remainder(60)}s';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Daily movement summary',
            style: TextStyle(
              fontFamily: _hf,
              fontSize: 20,
              color: AppColors.green,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 10),
          _summaryRow(
            'First recorded',
            summary.first == null
                ? '—'
                : ManilaTime.formatDateTime(summary.first!.effectiveAt),
          ),
          _summaryRow(
            'Last recorded',
            summary.last == null
                ? '—'
                : ManilaTime.formatDateTime(summary.last!.effectiveAt),
          ),
          _summaryRow(
            'Start coordinates',
            summary.first == null
                ? '—'
                : '${summary.first!.latitude.toStringAsFixed(6)}, '
                    '${summary.first!.longitude.toStringAsFixed(6)}',
          ),
          _summaryRow(
            'End coordinates',
            summary.last == null
                ? '—'
                : '${summary.last!.latitude.toStringAsFixed(6)}, '
                    '${summary.last!.longitude.toStringAsFixed(6)}',
          ),
          _summaryRow('Valid GPS records', '${summary.validPointCount}'),
          _summaryRow(
            'Recording segments',
            '${summary.segmentCount}'
                '${summary.hasGaps ? ' (gaps present)' : ''}',
          ),
          _summaryRow('Recording period', durationText),
          _summaryRow('Distance traveled', distanceText),
          _summaryRow('Stay events (≥5 min)', '${summary.stayCount}'),
          _summaryRow(
            'Longest stay',
            summary.longestStay == null
                ? '—'
                : _formatDuration(summary.longestStay!.duration),
          ),
          _summaryRow(
            'Total stay time',
            summary.totalStayDuration == null
                ? '—'
                : _formatDuration(summary.totalStayDuration),
          ),
          _summaryRow(
            'Total movement time',
            summary.totalMovementDuration == null
                ? '—'
                : _formatDuration(summary.totalMovementDuration),
          ),
          if (summary.hasGaps)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                'Recording gaps detected (${summary.segmentCount} segments). '
                'Grey dashed lines mark gaps only — they are not traveled routes. '
                'Distance and stays ignore missing GPS intervals.',
                style: TextStyle(
                  fontFamily: _bf,
                  fontSize: 12,
                  color: AppColors.textSub,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _selectedStayCard(LocationHistoryEvent stay) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.forest,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.gold.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Selected stay',
            style: TextStyle(
              fontFamily: _bf,
              fontWeight: FontWeight.w600,
              color: AppColors.green,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            stay.displayTitle,
            style: TextStyle(fontFamily: _bf, color: AppColors.textMain),
          ),
          Text(
            'Arrived: ${stay.arrivalTime != null ? ManilaTime.formatDateTime(stay.arrivalTime!) : '—'}',
            style: TextStyle(fontFamily: _bf, color: AppColors.textMain),
          ),
          Text(
            'Departed: ${stay.departureTime != null ? ManilaTime.formatDateTime(stay.departureTime!) : '—'}',
            style: TextStyle(fontFamily: _bf, color: AppColors.textMain),
          ),
          Text(
            'Duration: ${_formatDuration(stay.duration)}',
            style: TextStyle(fontFamily: _bf, color: AppColors.textMain),
          ),
          Text(
            'Status: ${stay.statusLabel}',
            style: TextStyle(fontFamily: _bf, color: AppColors.textSub),
          ),
          Text(
            'Coordinates: ${stay.latitude.toStringAsFixed(6)}, '
            '${stay.longitude.toStringAsFixed(6)}',
            style: TextStyle(fontFamily: _bf, color: AppColors.textMain),
          ),
        ],
      ),
    );
  }

  Widget _selectedPointCard(LocationHistoryPoint p) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.forest,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.gold.withValues(alpha: 0.35)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Selected location',
            style: TextStyle(
              fontFamily: _bf,
              fontWeight: FontWeight.w600,
              color: AppColors.green,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            'Date: ${ManilaTime.formatDate(p.effectiveAt)}',
            style: TextStyle(fontFamily: _bf, color: AppColors.textMain),
          ),
          Text(
            'Time: ${ManilaTime.formatTime(p.effectiveAt)} (${ManilaTime.zoneLabel})',
            style: TextStyle(fontFamily: _bf, color: AppColors.textMain),
          ),
          Text(
            'Lat: ${p.latitude.toStringAsFixed(6)}',
            style: TextStyle(fontFamily: _bf, color: AppColors.textMain),
          ),
          Text(
            'Lng: ${p.longitude.toStringAsFixed(6)}',
            style: TextStyle(fontFamily: _bf, color: AppColors.textMain),
          ),
          Text(
            'Source: ${p.sourceLabel}',
            style: TextStyle(fontFamily: _bf, color: AppColors.textMain),
          ),
          Text(
            'Device: ${p.deviceId.isNotEmpty ? p.deviceId : p.deviceDocId}',
            style: TextStyle(fontFamily: _bf, color: AppColors.textSub),
          ),
          if (p.accuracy != null)
            Text(
              'Accuracy: ±${p.accuracy!.round()} m',
              style: TextStyle(fontFamily: _bf, color: AppColors.textMain),
            ),
          Text(
            'Source: ${p.sourceLabel}',
            style: TextStyle(fontFamily: _bf, color: AppColors.textSub),
          ),
        ],
      ),
    );
  }

  Widget _summaryRow(String label, String value) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 140,
            child: Text(
              label,
              style: TextStyle(
                fontFamily: _bf,
                fontSize: 12,
                color: AppColors.textSub,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: TextStyle(
                fontFamily: _bf,
                fontSize: 13,
                color: AppColors.textMain,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _chip({
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return ChoiceChip(
      label: Text(label, style: const TextStyle(fontFamily: _bf)),
      selected: selected,
      onSelected: (_) => onTap(),
      selectedColor: AppColors.green.withValues(alpha: 0.15),
      labelStyle: TextStyle(
        color: selected ? AppColors.green : AppColors.textMain,
        fontFamily: _bf,
      ),
    );
  }

  Widget _emptyState({
    required IconData icon,
    required String title,
    required String message,
    bool compact = false,
  }) {
    return Padding(
      padding: EdgeInsets.symmetric(vertical: compact ? 16 : 48, horizontal: 12),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(icon, size: compact ? 36 : 48, color: AppColors.textSub),
          const SizedBox(height: 10),
          Text(
            title,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: _hf,
              fontSize: compact ? 18 : 22,
              color: AppColors.green,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            message,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontFamily: _bf,
              fontSize: 13,
              color: AppColors.textSub,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final body = _buildBody();
    if (widget.embedded) {
      // Fill the dashboard tab; avoid 0-size collapse inside Stack.
      return SizedBox.expand(child: body);
    }
    return Scaffold(
      backgroundColor: AppColors.offWhite,
      appBar: AppBar(
        title: const Text('Location History'),
        backgroundColor: AppColors.white,
        foregroundColor: AppColors.green,
      ),
      body: SafeArea(child: body),
    );
  }
}
