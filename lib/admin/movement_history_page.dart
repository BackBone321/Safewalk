import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';

import '../login_dashboard/login_page.dart';
import '../services/report_document_service.dart';
import '../services/system_admin_service.dart';
import '../theme/app_theme.dart';
import '../utils/manila_time.dart';

/// Admin-only Movement History Reports module (#15).
class MovementHistoryReportsPage extends StatefulWidget {
  MovementHistoryReportsPage({
    super.key,
    SystemAdminService? systemAdminService,
  }) : systemAdminService = systemAdminService ?? SystemAdminService();

  final SystemAdminService systemAdminService;

  @override
  State<MovementHistoryReportsPage> createState() =>
      _MovementHistoryReportsPageState();
}

class _MovementHistoryReportsPageState
    extends State<MovementHistoryReportsPage> {
  final _searchCtrl = TextEditingController();
  final _docs = ReportDocumentService();

  List<_StudentOption> _students = const [];
  List<_DeviceOption> _devices = const [];
  String? _selectedStudentUid;
  String? _selectedDeviceId;
  DateTime _from = DateTime.now().toUtc().subtract(const Duration(days: 7));
  DateTime _to = DateTime.now().toUtc();
  bool _loadingMeta = true;
  bool _loadingPoints = false;
  bool _exporting = false;
  String? _error;
  Map<String, dynamic>? _report;
  GoogleMapController? _mapController;
  int? _selectedPointIndex;

  static final Set<Factory<OneSequenceGestureRecognizer>> _gestures =
      <Factory<OneSequenceGestureRecognizer>>{
    Factory<OneSequenceGestureRecognizer>(() => EagerGestureRecognizer()),
  };

  @override
  void initState() {
    super.initState();
    _bootstrap();
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    _mapController?.dispose();
    super.dispose();
  }

  Future<void> _bootstrap() async {
    setState(() {
      _loadingMeta = true;
      _error = null;
    });
    try {
      await widget.systemAdminService.assertCallerIsAdmin();
      final users = await FirebaseFirestore.instance.collection('users').get();
      final devices = await FirebaseFirestore.instance.collection('devices').get();
      final studentOpts = users.docs
          .where((doc) {
            final role =
                (doc.data()['role'] ?? '').toString().toLowerCase().trim();
            return role == 'student' || role == 'user' || role.isEmpty;
          })
          .map((doc) {
            final data = doc.data();
            return _StudentOption(
              uid: doc.id,
              name: (data['fullName'] ?? 'Student').toString(),
              phone: (data['phoneNumber'] ?? '').toString(),
              linkedDeviceId: (data['linkedDeviceId'] ?? '').toString(),
            );
          })
          .toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

      final deviceOpts = devices.docs.map((doc) {
        final data = doc.data();
        return _DeviceOption(
          docId: doc.id,
          deviceId: (data['deviceId'] ?? doc.id).toString(),
          deviceName: (data['deviceName'] ?? 'Device').toString(),
          studentUid: (data['studentUid'] ?? '').toString(),
        );
      }).toList()
        ..sort(
          (a, b) => a.deviceName.toLowerCase().compareTo(b.deviceName.toLowerCase()),
        );

      if (!mounted) return;
      setState(() {
        _students = studentOpts;
        _devices = deviceOpts;
        _loadingMeta = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingMeta = false;
        _error = e.toString();
      });
    }
  }

  List<_StudentOption> get _filteredStudents {
    final q = _searchCtrl.text.trim().toLowerCase();
    if (q.isEmpty) return _students;
    return _students
        .where(
          (s) =>
              s.name.toLowerCase().contains(q) ||
              s.uid.toLowerCase().contains(q) ||
              s.phone.toLowerCase().contains(q),
        )
        .toList();
  }

  List<_DeviceOption> get _devicesForStudent {
    final uid = _selectedStudentUid;
    if (uid == null || uid.isEmpty) return _devices;
    final linked = _students
        .where((s) => s.uid == uid)
        .map((s) => s.linkedDeviceId)
        .firstWhere((_) => true, orElse: () => '');
    return _devices.where((d) {
      if (d.studentUid == uid) return true;
      if (linked.isNotEmpty &&
          (d.deviceId == linked || d.docId == linked)) {
        return true;
      }
      return false;
    }).toList();
  }

  Future<void> _pickDate({required bool isFrom}) async {
    final initial = isFrom ? _from.toLocal() : _to.toLocal();
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2024),
      lastDate: DateTime.now().add(const Duration(days: 1)),
    );
    if (picked == null) return;
    setState(() {
      if (isFrom) {
        _from = DateTime.utc(picked.year, picked.month, picked.day);
      } else {
        _to = DateTime.utc(
          picked.year,
          picked.month,
          picked.day,
          23,
          59,
          59,
        );
      }
    });
  }

  Future<void> _loadHistory() async {
    final uid = _selectedStudentUid?.trim() ?? '';
    if (uid.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Select a student first.')),
      );
      return;
    }
    setState(() {
      _loadingPoints = true;
      _error = null;
      _selectedPointIndex = null;
    });
    try {
      final report = await widget.systemAdminService.generateMovementHistoryReport(
        studentUid: uid,
        from: _from,
        to: _to,
        deviceId: _selectedDeviceId,
        limit: 1000,
      );
      if (!mounted) return;
      setState(() {
        _report = report;
        _loadingPoints = false;
      });
      final points = _points;
      if (points.isNotEmpty && _mapController != null) {
        final first = points.first;
        final lat = _asDouble(first['latitude'] ?? first['lat']);
        final lng = _asDouble(first['longitude'] ?? first['lng']);
        if (lat != null && lng != null) {
          await _mapController!.animateCamera(
            CameraUpdate.newLatLngZoom(LatLng(lat, lng), 15),
          );
        }
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingPoints = false;
        _error = e.toString();
      });
    }
  }

  List<Map<String, dynamic>> get _points {
    final report = _report;
    if (report == null) return const [];
    return List<Map<String, dynamic>>.from(
      (report['points'] as List?)?.map(
            (item) => Map<String, dynamic>.from(item as Map),
          ) ??
          const <Map<String, dynamic>>[],
    );
  }

  Set<Marker> get _markers {
    final markers = <Marker>{};
    final points = _points;
    for (var i = 0; i < points.length; i++) {
      final lat = _asDouble(points[i]['latitude'] ?? points[i]['lat']);
      final lng = _asDouble(points[i]['longitude'] ?? points[i]['lng']);
      if (lat == null || lng == null) continue;
      markers.add(
        Marker(
          markerId: MarkerId('mh_$i'),
          position: LatLng(lat, lng),
          infoWindow: InfoWindow(
            title: '#${i + 1}',
            snippet: _when(points[i]),
          ),
          onTap: () => setState(() => _selectedPointIndex = i),
          icon: BitmapDescriptor.defaultMarkerWithHue(
            i == _selectedPointIndex
                ? BitmapDescriptor.hueAzure
                : BitmapDescriptor.hueOrange,
          ),
        ),
      );
    }
    return markers;
  }

  Set<Polyline> get _polylines {
    final coords = <LatLng>[];
    for (final point in _points) {
      final lat = _asDouble(point['latitude'] ?? point['lat']);
      final lng = _asDouble(point['longitude'] ?? point['lng']);
      if (lat == null || lng == null) continue;
      final next = LatLng(lat, lng);
      if (coords.isNotEmpty) {
        final prev = coords.last;
        final jump = (prev.latitude - next.latitude).abs() +
            (prev.longitude - next.longitude).abs();
        // Skip connecting widely separated / unrelated points.
        if (jump > 0.15) {
          continue;
        }
      }
      coords.add(next);
    }
    if (coords.length < 2) return {};
    return {
      Polyline(
        polylineId: const PolylineId('route'),
        points: coords,
        color: SafewalkBrand.bright,
        width: 4,
      ),
    };
  }

  Future<void> _export({required bool pdf}) async {
    final report = _report;
    if (report == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Load movement history before exporting.')),
      );
      return;
    }
    setState(() => _exporting = true);
    try {
      await widget.systemAdminService.assertCallerIsAdmin();
      final adminName =
          FirebaseAuth.instance.currentUser?.email ?? 'Admin';
      final bytes = pdf
          ? await _docs.buildMovementHistoryPdf(
              report: report,
              generatedBy: adminName,
            )
          : await _docs.buildMovementHistoryDocx(
              report: report,
              generatedBy: adminName,
            );
      await widget.systemAdminService.saveGeneratedReport({
        ...report,
        'exportFormat': pdf ? 'pdf' : 'docx',
        'exportedBy': adminName,
      });
      final name =
          'SafeWalk_Movement_${(report['studentUid'] ?? 'student')}.${pdf ? 'pdf' : 'docx'}';
      if (pdf) {
        await _docs.shareOrPrintPdf(bytes: bytes, filename: name);
      } else {
        await _downloadBytes(bytes, name);
      }
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            pdf ? 'PDF report ready.' : 'DOCX report downloaded.',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Export failed: $e')),
      );
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _downloadBytes(Uint8List bytes, String filename) async {
    // printing.sharePdf also works for arbitrary bytes on many platforms;
    // for DOCX we reuse share sheet via Printing when available.
    await _docs.shareOrPrintPdf(bytes: bytes, filename: filename);
  }

  @override
  Widget build(BuildContext context) {
    if (_loadingMeta) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _students.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            _error!,
            style: TextStyle(color: AppColors.textMain),
            textAlign: TextAlign.center,
          ),
        ),
      );
    }

    final points = _points;
    final selected =
        _selectedPointIndex != null && _selectedPointIndex! < points.length
            ? points[_selectedPointIndex!]
            : null;

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text(
          'Movement History Reports',
          style: TextStyle(
            fontFamily: 'CormorantGaramond',
            fontSize: 28,
            color: AppColors.green,
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          'Admin-only view of recorded student GPS points. Export PDF or DOCX.',
          style: TextStyle(color: AppColors.textSub, fontSize: 13),
        ),
        const SizedBox(height: 16),
        TextField(
          controller: _searchCtrl,
          decoration: const InputDecoration(
            labelText: 'Search students',
            prefixIcon: Icon(Icons.search),
          ),
          onChanged: (_) => setState(() {}),
        ),
        const SizedBox(height: 12),
        DropdownButtonFormField<String>(
          // ignore: deprecated_member_use
          value: _selectedStudentUid,
          decoration: const InputDecoration(labelText: 'Student'),
          items: [
            for (final s in _filteredStudents)
              DropdownMenuItem(
                value: s.uid,
                child: Text('${s.name} (${s.uid.substring(0, s.uid.length.clamp(0, 6))}…)'),
              ),
          ],
          onChanged: (value) {
            setState(() {
              _selectedStudentUid = value;
              _selectedDeviceId = null;
              _report = null;
            });
          },
        ),
        const SizedBox(height: 12),
        DropdownButtonFormField<String>(
          // ignore: deprecated_member_use
          value: _selectedDeviceId ?? '',
          decoration: const InputDecoration(labelText: 'Device (optional)'),
          items: [
            const DropdownMenuItem(value: '', child: Text('All / phone GPS')),
            for (final d in _devicesForStudent)
              DropdownMenuItem(
                value: d.deviceId,
                child: Text('${d.deviceName} · ${d.deviceId}'),
              ),
          ],
          onChanged: (value) => setState(
            () => _selectedDeviceId =
                (value == null || value.isEmpty) ? null : value,
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => _pickDate(isFrom: true),
                icon: const Icon(Icons.date_range),
                label: Text('From ${ManilaTime.formatDate(_from)}'),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => _pickDate(isFrom: false),
                icon: const Icon(Icons.event),
                label: Text('To ${ManilaTime.formatDate(_to)}'),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        ElevatedButton.icon(
          onPressed: _loadingPoints ? null : _loadHistory,
          icon: _loadingPoints
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.timeline),
          label: Text(_loadingPoints ? 'Loading…' : 'Load movement history'),
        ),
        if (_error != null) ...[
          const SizedBox(height: 8),
          Text(_error!, style: const TextStyle(color: Colors.redAccent)),
        ],
        if (_report != null) ...[
          const SizedBox(height: 20),
          _summaryCard(points),
          const SizedBox(height: 12),
          SizedBox(
            height: 280,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: GoogleMap(
                initialCameraPosition: const CameraPosition(
                  target: LatLng(14.5995, 120.9842),
                  zoom: 12,
                ),
                markers: _markers,
                polylines: _polylines,
                onMapCreated: (c) => _mapController = c,
                gestureRecognizers: _gestures,
                myLocationButtonEnabled: false,
              ),
            ),
          ),
          const SizedBox(height: 12),
          if (selected != null) _pointDetails(selected),
          const SizedBox(height: 12),
          const Text(
            'Chronological timeline',
            style: TextStyle(
              fontWeight: FontWeight.w700,
              color: AppColors.green,
            ),
          ),
          const SizedBox(height: 8),
          ...List.generate(points.length, (i) {
            final p = points[i];
            final selectedRow = i == _selectedPointIndex;
            return ListTile(
              selected: selectedRow,
              selectedTileColor: AppColors.forest,
              leading: CircleAvatar(
                radius: 14,
                backgroundColor: AppColors.green,
                child: Text(
                  '${i + 1}',
                  style: const TextStyle(fontSize: 11, color: Colors.white),
                ),
              ),
              title: Text(_when(p)),
              subtitle: Text(
                '${_place(p)} · ${_asDouble(p['latitude'] ?? p['lat']) ?? '—'}, '
                '${_asDouble(p['longitude'] ?? p['lng']) ?? '—'}',
              ),
              onTap: () => setState(() => _selectedPointIndex = i),
            );
          }),
          if (points.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 12),
              child: Text('No GPS points in this range.'),
            ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              ElevatedButton.icon(
                onPressed: _exporting ? null : () => _export(pdf: true),
                icon: const Icon(Icons.picture_as_pdf_outlined),
                label: const Text('Export PDF'),
              ),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.gold,
                  foregroundColor: AppColors.green,
                ),
                onPressed: _exporting ? null : () => _export(pdf: false),
                icon: const Icon(Icons.description_outlined),
                label: const Text('Export DOCX'),
              ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _summaryCard(List<Map<String, dynamic>> points) {
    final first = points.isNotEmpty ? points.first : null;
    final last = points.isNotEmpty ? points.last : null;
    return Container(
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
            'Summary · ${points.length} points',
            style: const TextStyle(
              fontWeight: FontWeight.w700,
              color: AppColors.green,
            ),
          ),
          const SizedBox(height: 6),
          Text('First: ${first == null ? '—' : _when(first)}'),
          Text('Last: ${last == null ? '—' : _when(last)}'),
          Text(
            'Device filter: ${_selectedDeviceId?.isNotEmpty == true ? _selectedDeviceId : 'All / phone GPS'}',
          ),
        ],
      ),
    );
  }

  Widget _pointDetails(Map<String, dynamic> point) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppColors.cream,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Selected point',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
          Text('When: ${_when(point)}'),
          Text('Place: ${_place(point)}'),
          Text(
            'Coords: ${_asDouble(point['latitude'] ?? point['lat']) ?? '—'}, '
            '${_asDouble(point['longitude'] ?? point['lng']) ?? '—'}',
          ),
          if (point['accuracyMeters'] != null || point['gpsAccuracyMeters'] != null)
            Text(
              'Accuracy: ${point['accuracyMeters'] ?? point['gpsAccuracyMeters']} m',
            ),
        ],
      ),
    );
  }

  String _when(Map<String, dynamic> point) {
    final dt = ManilaTime.tryParse(point['recordedAt'] ?? point['recordedAtIso']);
    return dt == null ? '—' : ManilaTime.formatDateTime(dt);
  }

  String _place(Map<String, dynamic> point) {
    final text =
        (point['locationText'] ?? point['address'] ?? '').toString().trim();
    return text.isEmpty ? 'Coordinates only' : text;
  }

  double? _asDouble(dynamic value) {
    if (value is num) return value.toDouble();
    if (value is String) return double.tryParse(value);
    return null;
  }
}

class _StudentOption {
  const _StudentOption({
    required this.uid,
    required this.name,
    required this.phone,
    required this.linkedDeviceId,
  });

  final String uid;
  final String name;
  final String phone;
  final String linkedDeviceId;
}

class _DeviceOption {
  const _DeviceOption({
    required this.docId,
    required this.deviceId,
    required this.deviceName,
    required this.studentUid,
  });

  final String docId;
  final String deviceId;
  final String deviceName;
  final String studentUid;
}
