import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import '../utils/manila_time.dart';

class BackupResult {
  final String backupId;
  final int totalDocuments;

  const BackupResult({required this.backupId, required this.totalDocuments});
}

class SystemAdminService {
  SystemAdminService({FirebaseFirestore? firestore, FirebaseAuth? auth})
    : _firestore = firestore ?? FirebaseFirestore.instance,
      _auth = auth ?? FirebaseAuth.instance;

  final FirebaseFirestore _firestore;
  final FirebaseAuth _auth;

  /// Backend-side role gate for admin-only report modules (#15 E).
  Future<void> assertCallerIsAdmin() async {
    final user = _auth.currentUser;
    if (user == null) {
      throw StateError('You must be signed in as an administrator.');
    }
    final doc = await _firestore.collection('users').doc(user.uid).get();
    final role = (doc.data()?['role'] ?? '').toString().trim().toLowerCase();
    if (role != 'admin') {
      throw StateError('Only administrators can access movement history reports.');
    }
  }

  static const List<String> defaultCollections = [
    'users',
    'devices',
    'parent_device_assignments',
    'emergency_alerts',
    'login_logs',
    'sms_logs',
    'email_logs',
  ];

  Future<Map<String, dynamic>> generateSystemReport({
    List<String> collections = defaultCollections,
  }) async {
    final counts = <String, int>{};
    for (final collection in collections) {
      final snapshot = await _firestore.collection(collection).get();
      counts[collection] = snapshot.docs.length;
    }

    final latestLogins = await _firestore
        .collection('login_logs')
        .orderBy('timestamp', descending: true)
        .limit(40)
        .get();

    final failedLogins = latestLogins.docs
        .where((doc) => (doc.data()['status'] ?? '').toString() == 'failed')
        .take(10)
        .map((doc) => _serializeMap(doc.data()))
        .toList();

    final latestAlerts = await _firestore
        .collection('emergency_alerts')
        .orderBy('timestamp', descending: true)
        .limit(10)
        .get();

    final parentRegisteredDevices = await _listParentRegisteredDevices();

    return {
      'generatedAt': DateTime.now().toUtc().toIso8601String(),
      'counts': counts,
      'failedLoginSamples': failedLogins,
      'recentAlerts': latestAlerts.docs
          .map((doc) => _serializeMap(doc.data()))
          .toList(),
      'parentRegisteredDeviceCount': parentRegisteredDevices.length,
      'parentRegisteredDevices': parentRegisteredDevices,
    };
  }

  /// Devices registered / claimed by parent accounts (source of truth:
  /// `parent_device_assignments`, joined with `devices` + parent `users`).
  Future<List<Map<String, dynamic>>> _listParentRegisteredDevices() async {
    final snap =
        await _firestore.collection('parent_device_assignments').get();
    final rows = <Map<String, dynamic>>[];
    final parentCache = <String, Map<String, dynamic>>{};

    for (final doc in snap.docs) {
      final data = doc.data();
      final status =
          (data['registrationStatus'] ?? '').toString().toLowerCase();
      if (status == 'unpaired' ||
          status == 'deactivated' ||
          status == 'rejected') {
        continue;
      }
      if (data['isActive'] == false &&
          status != 'active' &&
          status != 'approved' &&
          status != 'pending') {
        continue;
      }

      final parentUid = (data['parentUid'] ?? '').toString().trim();
      final deviceId = (data['deviceId'] ?? '').toString().trim();
      final deviceDocId =
          (data['deviceDocId'] ?? deviceId).toString().trim();

      Map<String, dynamic> parentUser = const {};
      if (parentUid.isNotEmpty) {
        if (!parentCache.containsKey(parentUid)) {
          final userDoc =
              await _firestore.collection('users').doc(parentUid).get();
          parentCache[parentUid] = userDoc.data() ?? <String, dynamic>{};
        }
        parentUser = parentCache[parentUid]!;
      }

      Map<String, dynamic> deviceData = const {};
      if (deviceDocId.isNotEmpty) {
        final deviceDoc =
            await _firestore.collection('devices').doc(deviceDocId).get();
        if (deviceDoc.exists && deviceDoc.data() != null) {
          deviceData = deviceDoc.data()!;
        } else if (deviceId.isNotEmpty) {
          final byField = await _firestore
              .collection('devices')
              .where('deviceId', isEqualTo: deviceId)
              .limit(1)
              .get();
          if (byField.docs.isNotEmpty) {
            deviceData = byField.docs.first.data();
          }
        }
      }

      final parentName = (data['parentName'] ??
              parentUser['fullName'] ??
              parentUser['name'] ??
              '')
          .toString()
          .trim();
      final parentEmail = (data['parentEmail'] ??
              parentUser['email'] ??
              '')
          .toString()
          .trim();
      final parentPhone = (data['parentPhone'] ??
              parentUser['phoneNumber'] ??
              '')
          .toString()
          .trim();
      final childName = (data['childName'] ??
              data['studentName'] ??
              deviceData['childName'] ??
              deviceData['studentName'] ??
              '')
          .toString()
          .trim();
      final deviceName = (data['deviceName'] ??
              deviceData['deviceName'] ??
              'Safewalk Device')
          .toString()
          .trim();
      final registrationSource = (data['registrationSource'] ??
              deviceData['registrationSource'] ??
              'parent_app')
          .toString()
          .trim();
      final deviceStatus =
          (deviceData['status'] ?? data['registrationStatus'] ?? 'active')
              .toString()
              .trim();
      final guardianPhone = (data['guardianMobileNumber'] ??
              deviceData['guardianMobileNumber'] ??
              data['parentPhoneNumber'] ??
              '')
          .toString()
          .trim();

      rows.add({
        'assignmentId': doc.id,
        'deviceId': deviceId,
        'deviceDocId': deviceDocId,
        'deviceName': deviceName,
        'parentUid': parentUid,
        'parentName': parentName.isEmpty ? 'Parent' : parentName,
        'parentEmail': parentEmail,
        'parentPhone': parentPhone,
        'childName': childName.isEmpty ? '—' : childName,
        'registrationStatus': status.isEmpty ? 'active' : status,
        'registrationSource': registrationSource,
        'deviceStatus': deviceStatus,
        'guardianMobileNumber': guardianPhone,
        'assignedAt': _serializeValue(
          data['assignedAt'] ?? data['submittedAt'] ?? data['createdAt'],
        ),
        'updatedAt': _serializeValue(
          data['updatedAt'] ?? deviceData['updatedAt'],
        ),
        'lastSeen': _serializeValue(deviceData['lastSeen']),
        'locationSource':
            (deviceData['locationSource'] ?? deviceData['gpsSource'] ?? '')
                .toString(),
        'latitude': deviceData['latitude'],
        'longitude': deviceData['longitude'],
      });
    }

    rows.sort((a, b) {
      final aTs = DateTime.tryParse((a['updatedAt'] ?? a['assignedAt'] ?? '')
              .toString())
          ?.millisecondsSinceEpoch ??
          0;
      final bTs = DateTime.tryParse((b['updatedAt'] ?? b['assignedAt'] ?? '')
              .toString())
          ?.millisecondsSinceEpoch ??
          0;
      return bTs.compareTo(aTs);
    });
    return rows;
  }

  Future<String> saveGeneratedReport(Map<String, dynamic> report) async {
    final ref = await _firestore.collection('system_reports').add({
      ...report,
      'createdAt': FieldValue.serverTimestamp(),
    });
    return ref.id;
  }

  /// Admin movement-history report for one student (item #15).
  Future<Map<String, dynamic>> generateMovementHistoryReport({
    required String studentUid,
    DateTime? from,
    DateTime? to,
    String? deviceId,
    String? emergencyStatus,
    int limit = 500,
  }) async {
    await assertCallerIsAdmin();
    final uid = studentUid.trim();
    if (uid.isEmpty) {
      throw StateError('Student UID is required.');
    }

    final userDoc = await _firestore.collection('users').doc(uid).get();
    final userData = userDoc.data() ?? <String, dynamic>{};
    final fromTs = from ?? DateTime.now().toUtc().subtract(const Duration(days: 1));
    final toTs = to ?? DateTime.now().toUtc();
    final filterDevice = (deviceId ?? '').trim();
    final statusFilter = (emergencyStatus ?? '').trim().toLowerCase();

    Query<Map<String, dynamic>> query = _firestore
        .collection('users')
        .doc(uid)
        .collection('location_history')
        .where('recordedAt', isGreaterThanOrEqualTo: Timestamp.fromDate(fromTs))
        .where('recordedAt', isLessThanOrEqualTo: Timestamp.fromDate(toTs))
        .orderBy('recordedAt', descending: false)
        .limit(limit);

    final snap = await query.get();
    var points = snap.docs.map((doc) {
      final data = doc.data();
      return <String, dynamic>{
        'id': doc.id,
        ..._serializeMap(data),
      };
    }).toList();

    // Prefer / also merge device-scoped history (ESP32 append writer).
    final deviceIds = <String>{
      if (filterDevice.isNotEmpty) filterDevice,
      (userData['linkedDeviceId'] ?? '').toString().trim(),
    }..removeWhere((id) => id.isEmpty);

    for (final deviceKey in deviceIds) {
      final deviceDoc = await _firestore.collection('devices').doc(deviceKey).get();
      String? resolvedDocId = deviceDoc.exists ? deviceDoc.id : null;
      if (resolvedDocId == null || resolvedDocId.isEmpty) {
        final byField = await _firestore
            .collection('devices')
            .where('deviceId', isEqualTo: deviceKey)
            .limit(1)
            .get();
        if (byField.docs.isNotEmpty) {
          resolvedDocId = byField.docs.first.id;
        }
      }
      if (resolvedDocId == null || resolvedDocId.isEmpty) continue;
      final deviceHist = await _firestore
          .collection('devices')
          .doc(resolvedDocId)
          .collection('location_history')
          .where(
            'recordedAt',
            isGreaterThanOrEqualTo: Timestamp.fromDate(fromTs),
          )
          .where('recordedAt', isLessThanOrEqualTo: Timestamp.fromDate(toTs))
          .orderBy('recordedAt')
          .limit(limit)
          .get();
      for (final doc in deviceHist.docs) {
        points.add({
          'id': doc.id,
          ..._serializeMap(doc.data()),
        });
      }
    }

    // De-dupe by approximate time+coords.
    final seen = <String>{};
    points = points.where((point) {
      final lat = (point['latitude'] ?? point['lat'] ?? '').toString();
      final lng = (point['longitude'] ?? point['lng'] ?? '').toString();
      final ts = (point['recordedAt'] ?? '').toString();
      final key = '$ts|$lat|$lng';
      if (seen.contains(key)) return false;
      seen.add(key);
      return true;
    }).toList()
      ..sort((a, b) {
        final aTs = ManilaTime.millisOf(a['recordedAt'] ?? a['gpsTimestamp']);
        final bTs = ManilaTime.millisOf(b['recordedAt'] ?? b['gpsTimestamp']);
        return aTs.compareTo(bTs);
      });

    if (filterDevice.isNotEmpty) {
      points = points.where((point) {
        final pointDevice =
            (point['deviceId'] ?? point['linkedDeviceId'] ?? '').toString();
        // Phone-GPS history often has no deviceId — keep those unless a
        // device-only filter is explicitly required by matching field.
        return pointDevice.isEmpty || pointDevice == filterDevice;
      }).toList();
    }

    // Optional: annotate points that fall near SOS events in range.
    final alerts = await _firestore
        .collection('emergency_alerts')
        .where('studentUid', isEqualTo: uid)
        .where('timestamp', isGreaterThanOrEqualTo: Timestamp.fromDate(fromTs))
        .where('timestamp', isLessThanOrEqualTo: Timestamp.fromDate(toTs))
        .limit(50)
        .get();
    final alertSummaries = alerts.docs.map((doc) {
      final data = doc.data();
      return <String, dynamic>{
        'id': doc.id,
        'status': (data['status'] ?? '').toString(),
        'type': (data['type'] ?? '').toString(),
        'timestamp': _serializeValue(data['timestamp']),
      };
    }).where((alert) {
      if (statusFilter.isEmpty) return true;
      return (alert['status'] ?? '').toString().toLowerCase() == statusFilter;
    }).toList();

    return {
      'type': 'movement_history',
      'generatedAt': DateTime.now().toUtc().toIso8601String(),
      'studentUid': uid,
      'studentName': (userData['fullName'] ?? 'Student').toString(),
      'studentPhone': (userData['phoneNumber'] ?? '').toString(),
      'linkedDeviceId': filterDevice.isNotEmpty
          ? filterDevice
          : (userData['linkedDeviceId'] ?? '').toString(),
      'deviceId': filterDevice,
      'from': fromTs.toIso8601String(),
      'to': toTs.toIso8601String(),
      'pointCount': points.length,
      'points': points,
      'relatedAlerts': alertSummaries,
    };
  }

  /// Filtered system/incident report (#10).
  Future<Map<String, dynamic>> generateFilteredIncidentReport({
    DateTime? from,
    DateTime? to,
    String? studentUid,
    String? deviceId,
    String? emergencyStatus,
  }) async {
    await assertCallerIsAdmin();
    final fromTs = from ?? DateTime.now().toUtc().subtract(const Duration(days: 7));
    final toTs = to ?? DateTime.now().toUtc();
    final uid = (studentUid ?? '').trim();
    final device = (deviceId ?? '').trim();
    final status = (emergencyStatus ?? '').trim().toLowerCase();

    Query<Map<String, dynamic>> query = _firestore
        .collection('emergency_alerts')
        .where('timestamp', isGreaterThanOrEqualTo: Timestamp.fromDate(fromTs))
        .where('timestamp', isLessThanOrEqualTo: Timestamp.fromDate(toTs))
        .orderBy('timestamp', descending: true)
        .limit(200);

    final snap = await query.get();
    final incidents = <Map<String, dynamic>>[];
    for (final doc in snap.docs) {
      final data = doc.data();
      final rowUid = (data['studentUid'] ?? data['uid'] ?? '').toString();
      final rowDevice = (data['deviceId'] ?? '').toString();
      final rowStatus = (data['status'] ?? '').toString().toLowerCase();
      if (uid.isNotEmpty && rowUid != uid) continue;
      if (device.isNotEmpty && rowDevice != device) continue;
      if (status.isNotEmpty && rowStatus != status) continue;
      incidents.add({
        'id': doc.id,
        ..._serializeMap(data),
      });
    }

    return {
      'type': 'incident_report',
      'generatedAt': DateTime.now().toUtc().toIso8601String(),
      'from': fromTs.toIso8601String(),
      'to': toTs.toIso8601String(),
      'filters': {
        'studentUid': uid,
        'deviceId': device,
        'emergencyStatus': status,
      },
      'incidentCount': incidents.length,
      'incidents': incidents,
    };
  }

  static String formatMovementHistoryAsHtml(Map<String, dynamic> report) {
    final name = (report['studentName'] ?? 'Student').toString();
    final uid = (report['studentUid'] ?? '').toString();
    final from = (report['from'] ?? '').toString();
    final to = (report['to'] ?? '').toString();
    final points = List<Map<String, dynamic>>.from(
      (report['points'] as List?)?.map(
            (item) => Map<String, dynamic>.from(item as Map),
          ) ??
          const <Map<String, dynamic>>[],
    );

    final rows = StringBuffer();
    for (final point in points) {
      final lat = point['latitude'] ?? point['lat'] ?? '';
      final lng = point['longitude'] ?? point['lng'] ?? '';
      final recorded = (point['recordedAt'] ?? point['recordedAtIso'] ?? '')
          .toString();
      final label = (point['locationText'] ?? '').toString();
      rows.writeln(
        '<tr><td>$recorded</td><td>$lat</td><td>$lng</td><td>$label</td></tr>',
      );
    }

    return '''
<h1>SafeWalk Movement History</h1>
<p><strong>Student:</strong> $name</p>
<p><strong>UID:</strong> $uid</p>
<p><strong>Range (UTC):</strong> $from → $to</p>
<p><strong>Points:</strong> ${points.length}</p>
<table border="1" cellpadding="6" cellspacing="0">
  <thead><tr><th>Time</th><th>Latitude</th><th>Longitude</th><th>Label</th></tr></thead>
  <tbody>
    ${rows.isEmpty ? '<tr><td colspan="4">No movement points in range.</td></tr>' : rows.toString()}
  </tbody>
</table>
''';
  }

  static String formatReportAsHtml(Map<String, dynamic> report) {
    if ((report['type'] ?? '').toString() == 'movement_history') {
      return formatMovementHistoryAsHtml(report);
    }
    final text = formatReportAsText(report);
    final escaped = text
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;');
    return '<pre style="font-family:Segoe UI,Arial,sans-serif;white-space:pre-wrap;">$escaped</pre>';
  }

  Future<BackupResult> createBackupSnapshot({
    List<String> collections = defaultCollections,
  }) async {
    final backupRef = _firestore.collection('system_backups').doc();

    await backupRef.set({
      'createdAt': FieldValue.serverTimestamp(),
      'createdAtIso': DateTime.now().toUtc().toIso8601String(),
      'collections': collections,
      'status': 'running',
      'totalDocuments': 0,
    });

    var totalDocuments = 0;

    for (final collection in collections) {
      final snapshot = await _firestore.collection(collection).get();

      for (final doc in snapshot.docs) {
        totalDocuments += 1;
        await backupRef.collection('documents').add({
          'collection': collection,
          'sourceId': doc.id,
          'data': _serializeMap(doc.data()),
          'createdAt': FieldValue.serverTimestamp(),
        });
      }
    }

    await backupRef.set({
      'status': 'completed',
      'totalDocuments': totalDocuments,
      'completedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));

    return BackupResult(backupId: backupRef.id, totalDocuments: totalDocuments);
  }

  static String formatReportAsText(Map<String, dynamic> report) {
    final buffer = StringBuffer();
    final generatedAt = (report['generatedAt'] ?? '').toString();
    final counts = Map<String, dynamic>.from(
      (report['counts'] as Map?) ?? const {},
    );
    final failedLoginSamples = List<Map<String, dynamic>>.from(
      (report['failedLoginSamples'] as List?)?.map(
            (item) => Map<String, dynamic>.from(item as Map),
          ) ??
          const <Map<String, dynamic>>[],
    );
    final recentAlerts = List<Map<String, dynamic>>.from(
      (report['recentAlerts'] as List?)?.map(
            (item) => Map<String, dynamic>.from(item as Map),
          ) ??
          const <Map<String, dynamic>>[],
    );

    buffer.writeln('SAFEWALK SYSTEM REPORT');
    buffer.writeln('Generated At (UTC): $generatedAt');
    buffer.writeln('');
    buffer.writeln('COUNTS');
    counts.forEach((key, value) {
      buffer.writeln('- $key: $value');
    });

    buffer.writeln('');
    buffer.writeln('RECENT FAILED LOGINS');
    if (failedLoginSamples.isEmpty) {
      buffer.writeln('- None');
    } else {
      for (final sample in failedLoginSamples) {
        buffer.writeln(
          '- ${sample['loginInput'] ?? 'unknown'} | '
          'reason: ${sample['reason'] ?? 'n/a'}',
        );
      }
    }

    buffer.writeln('');
    buffer.writeln('RECENT ALERTS');
    if (recentAlerts.isEmpty) {
      buffer.writeln('- None');
    } else {
      for (final alert in recentAlerts) {
        buffer.writeln(
          '- ${alert['userName'] ?? alert['email'] ?? 'unknown'} | '
          'status: ${alert['status'] ?? 'n/a'}',
        );
      }
    }

    final parentDevices = List<Map<String, dynamic>>.from(
      (report['parentRegisteredDevices'] as List?)?.map(
            (item) => Map<String, dynamic>.from(item as Map),
          ) ??
          const <Map<String, dynamic>>[],
    );
    buffer.writeln('');
    buffer.writeln(
      'DEVICES REGISTERED BY PARENT ACCOUNTS '
      '(${report['parentRegisteredDeviceCount'] ?? parentDevices.length})',
    );
    if (parentDevices.isEmpty) {
      buffer.writeln('- None');
    } else {
      for (final row in parentDevices) {
        buffer.writeln(
          '- ${row['deviceId'] ?? '—'} | '
          '${row['deviceName'] ?? 'Device'} | '
          'parent: ${row['parentName'] ?? '—'} '
          '(${row['parentEmail'] ?? row['parentUid'] ?? '—'}) | '
          'child: ${row['childName'] ?? '—'} | '
          'status: ${row['registrationStatus'] ?? '—'} | '
          'source: ${row['registrationSource'] ?? '—'}',
        );
      }
    }

    return buffer.toString();
  }

  static String formatMovementHistoryAsText(Map<String, dynamic> report) {
    final buffer = StringBuffer();
    buffer.writeln('SAFEWALK MOVEMENT HISTORY');
    buffer.writeln('Student: ${report['studentName'] ?? ''}');
    buffer.writeln('UID: ${report['studentUid'] ?? ''}');
    buffer.writeln('Range (UTC): ${report['from'] ?? ''} → ${report['to'] ?? ''}');
    buffer.writeln('Points: ${report['pointCount'] ?? 0}');
    buffer.writeln('');
    final points = List<Map<String, dynamic>>.from(
      (report['points'] as List?)?.map(
            (item) => Map<String, dynamic>.from(item as Map),
          ) ??
          const <Map<String, dynamic>>[],
    );
    if (points.isEmpty) {
      buffer.writeln('- No movement points in range.');
    } else {
      for (final point in points) {
        buffer.writeln(
          '- ${point['recordedAt'] ?? point['recordedAtIso'] ?? ''} | '
          '${point['latitude'] ?? point['lat'] ?? ''} ,'
          '${point['longitude'] ?? point['lng'] ?? ''} | '
          '${point['locationText'] ?? ''}',
        );
      }
    }
    return buffer.toString();
  }

  Map<String, dynamic> _serializeMap(Map<String, dynamic> input) {
    final output = <String, dynamic>{};
    input.forEach((key, value) {
      output[key] = _serializeValue(value);
    });
    return output;
  }

  dynamic _serializeValue(dynamic value) {
    if (value is Timestamp) {
      return value.toDate().toUtc().toIso8601String();
    }
    if (value is GeoPoint) {
      return {'latitude': value.latitude, 'longitude': value.longitude};
    }
    if (value is DocumentReference) {
      return value.path;
    }
    if (value is List) {
      return value.map(_serializeValue).toList();
    }
    if (value is Map) {
      final mapped = <String, dynamic>{};
      value.forEach((key, item) {
        mapped[key.toString()] = _serializeValue(item);
      });
      return mapped;
    }
    return value;
  }
}
