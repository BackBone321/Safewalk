import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';

import '../config/app_config.dart';
import '../models/guardian_contact.dart';
import '../models/managed_device.dart';
import 'parent_location_service.dart';
import 'relationship_service.dart';

/// Parent multi-device registry (parent-only accounts).
///
/// Relationship: Parent → student profile (name) → device → guardian SMS contact.
/// ESP32 reads `devices/{id}.parentPhoneNumber` + `guardianPhonesCsv`.
class ParentDeviceService {
  ParentDeviceService({
    FirebaseFirestore? firestore,
  }) : _firestore = firestore ?? FirebaseFirestore.instance;

  final FirebaseFirestore _firestore;

  /// Avoid re-patching the same bad modem clock stamp forever in one session.
  final Map<String, DateTime> _repairedClockAt = <String, DateTime>{};

  CollectionReference<Map<String, dynamic>> get _assignments =>
      _firestore.collection('parent_device_assignments');
  CollectionReference<Map<String, dynamic>> get _devices =>
      _firestore.collection('devices');
  CollectionReference<Map<String, dynamic>> get _audit =>
      _firestore.collection('device_assignment_audit');
  CollectionReference<Map<String, dynamic>> get _requests =>
      _firestore.collection('device_registration_requests');

  static String assignmentDocId(String parentUid, String deviceId) =>
      '${parentUid.trim()}_${deviceId.trim()}';

  static const activeStatuses = {'active', 'approved'};
  static const visibleToParentStatuses = {
    'pending',
    'active',
    'approved',
    'removal_pending',
  };

  String _resolveParentUid(String parentUid) {
    final trimmed = parentUid.trim();
    if (trimmed.isNotEmpty) return trimmed;
    return (FirebaseAuth.instance.currentUser?.uid ?? '').trim();
  }

  /// Devices visible to the parent (pending + approved + removal pending).
  ///
  /// Finds rows by:
  /// 1) assignment doc id prefix `{parentUid}_…` (source of truth)
  /// 2) `parentUid` field query (may miss bad/legacy writes)
  /// 3) `devices` stamped with parentUid / registeredByParentUid
  Stream<List<ManagedDevice>> watchParentDevices(String parentUid) {
    final uid = _resolveParentUid(parentUid);
    if (uid.isEmpty) {
      return Stream<List<ManagedDevice>>.value(const []);
    }

    // Doc ids are always `{parentUid}_{deviceId}` — this finds rows even when
    // the parentUid field was missing/wrong (which breaks the field query).
    final byDocId = _assignments
        .where(FieldPath.documentId, isGreaterThanOrEqualTo: '${uid}_')
        .where(FieldPath.documentId, isLessThanOrEqualTo: '${uid}_\uf8ff');

    return byDocId.snapshots().asyncMap((_) => _loadParentDevices(uid));
  }

  /// One-shot repair used by My Devices "Refresh list".
  Future<List<ManagedDevice>> repairAndListParentDevices(String parentUid) {
    return _loadParentDevices(_resolveParentUid(parentUid), heal: true);
  }

  Future<List<ManagedDevice>> _loadParentDevices(
    String uid, {
    bool heal = true,
  }) async {
    if (uid.isEmpty) return const [];

    final assignmentDocs =
        <String, QueryDocumentSnapshot<Map<String, dynamic>>>{};

    Future<void> absorb(QuerySnapshot<Map<String, dynamic>> snap) async {
      for (final doc in snap.docs) {
        assignmentDocs[doc.id] = doc;
      }
    }

    try {
      await absorb(
        await _assignments
            .where(FieldPath.documentId, isGreaterThanOrEqualTo: '${uid}_')
            .where(FieldPath.documentId, isLessThanOrEqualTo: '${uid}_\uf8ff')
            .get(),
      );
    } catch (e) {
      debugPrint('parent devices docId query failed: $e');
    }

    try {
      await absorb(
        await _assignments.where('parentUid', isEqualTo: uid).get(),
      );
    } catch (e) {
      debugPrint('parent devices parentUid query failed: $e');
    }

    // Last resort: scan recent assignments and keep those owned by this parent
    // (doc id prefix or parentUid field). Caps at 200 for safety.
    if (assignmentDocs.isEmpty) {
      try {
        final scan = await _assignments.limit(200).get();
        for (final doc in scan.docs) {
          final data = doc.data();
          final fieldUid = (data['parentUid'] ?? '').toString().trim();
          if (doc.id.startsWith('${uid}_') || fieldUid == uid) {
            assignmentDocs[doc.id] = doc;
          }
        }
      } catch (e) {
        debugPrint('parent devices scan fallback failed: $e');
      }
    }

    final devices = <ManagedDevice>[];
    final seenDeviceIds = <String>{};

    for (final doc in assignmentDocs.values) {
      final built = await _managedFromAssignmentDoc(
        uid: uid,
        doc: doc,
        heal: heal,
      );
      if (built == null) continue;
      if (seenDeviceIds.contains(built.deviceId.toLowerCase())) continue;
      seenDeviceIds.add(built.deviceId.toLowerCase());
      devices.add(built);
    }

    Future<void> absorbDeviceQuery(Query<Map<String, dynamic>> query) async {
      try {
        final snap = await query.limit(40).get();
        for (final doc in snap.docs) {
          final data = doc.data();
          final deviceId = (data['deviceId'] ?? doc.id).toString().trim();
          if (deviceId.isEmpty) continue;
          if (seenDeviceIds.contains(deviceId.toLowerCase())) continue;
          final deviceStatus =
              (data['status'] ?? 'active').toString().toLowerCase();
          if (deviceStatus == 'deleted') continue;

          if (heal) {
            unawaited(_ensureAssignmentFromDevice(
              parentUid: uid,
              deviceDocId: doc.id,
              deviceData: data,
            ));
          }

          devices.add(
            ManagedDevice.fromMaps(
              assignmentId: assignmentDocId(uid, deviceId),
              assignment: {
                'parentUid': uid,
                'deviceId': deviceId,
                'deviceDocId': doc.id,
                'deviceName':
                    (data['deviceName'] ?? 'Safewalk Device').toString(),
                'childName':
                    (data['childName'] ?? data['studentName'] ?? 'Child')
                        .toString(),
                'studentName':
                    (data['studentName'] ?? data['childName'] ?? 'Child')
                        .toString(),
                'isActive': true,
                'registrationStatus': 'active',
                'guardianMobileNumber':
                    (data['guardianMobileNumber'] ??
                            data['parentPhoneNumber'] ??
                            '')
                        .toString(),
                'guardianName': (data['guardianName'] ?? '').toString(),
              },
              deviceDocId: doc.id,
              device: {
                ...data,
                'isActive': true,
                'status': deviceStatus.isEmpty ? 'active' : data['status'],
              },
            ),
          );
          seenDeviceIds.add(deviceId.toLowerCase());
        }
      } catch (e) {
        debugPrint('parent devices device-query fallback failed: $e');
      }
    }

    await absorbDeviceQuery(
      _devices.where('parentUid', isEqualTo: uid),
    );
    await absorbDeviceQuery(
      _devices.where('registeredByParentUid', isEqualTo: uid),
    );
    await absorbDeviceQuery(
      _devices.where('pairedByParentUid', isEqualTo: uid),
    );

    devices.sort(
      (a, b) =>
          a.deviceName.toLowerCase().compareTo(b.deviceName.toLowerCase()),
    );
    debugPrint(
      'watchParentDevices($uid) → ${devices.length} device(s): '
      '${devices.map((d) => d.deviceId).join(', ')}',
    );
    return devices;
  }

  Future<ManagedDevice?> _managedFromAssignmentDoc({
    required String uid,
    required QueryDocumentSnapshot<Map<String, dynamic>> doc,
    required bool heal,
  }) async {
    final assignment = doc.data();
    final status = (assignment['registrationStatus'] ??
            (assignment['isActive'] == true ? 'active' : ''))
        .toString()
        .toLowerCase()
        .trim();
    if (status == 'unpaired' ||
        status == 'deactivated' ||
        status == 'rejected') {
      return null;
    }

    final effectiveStatus = status.isEmpty
        ? (assignment['isActive'] == false ? 'unpaired' : 'active')
        : status;
    if (effectiveStatus == 'unpaired') return null;

    // Doc-id ownership wins over a missing/wrong parentUid field.
    final fieldUid = (assignment['parentUid'] ?? '').toString().trim();
    final ownedByDocId = doc.id.startsWith('${uid}_');
    if (!ownedByDocId && fieldUid.isNotEmpty && fieldUid != uid) {
      return null;
    }

    var deviceId = (assignment['deviceId'] ?? '').toString().trim();
    if (deviceId.isEmpty && ownedByDocId && doc.id.length > uid.length + 1) {
      deviceId = doc.id.substring(uid.length + 1);
    }
    if (deviceId.isEmpty) return null;

    final deviceDocId =
        (assignment['deviceDocId'] ?? deviceId).toString().trim();

    Map<String, dynamic> deviceData = {};
    var resolvedDocId = deviceDocId;
    try {
      final direct = await _devices.doc(deviceDocId).get();
      if (direct.exists && direct.data() != null) {
        deviceData = direct.data()!;
        resolvedDocId = direct.id;
      } else {
        final byField = await _devices
            .where('deviceId', isEqualTo: deviceId)
            .limit(1)
            .get();
        if (byField.docs.isNotEmpty) {
          deviceData = byField.docs.first.data();
          resolvedDocId = byField.docs.first.id;
        }
      }
    } catch (e) {
      debugPrint('device lookup failed for $deviceId: $e');
    }

    final deviceStatus =
        (deviceData['status'] ?? 'active').toString().toLowerCase();
    if (deviceStatus == 'deleted') return null;

    if (heal) {
      final needsHeal = assignment['isActive'] == false ||
          fieldUid != uid ||
          (assignment['registrationStatus'] ?? '').toString().isEmpty;
      if (needsHeal) {
        unawaited(_assignments.doc(doc.id).set({
          'parentUid': uid,
          'deviceId': deviceId,
          'deviceDocId': resolvedDocId.isEmpty ? deviceId : resolvedDocId,
          'isActive': true,
          'registrationStatus':
              visibleToParentStatuses.contains(effectiveStatus)
                  ? effectiveStatus
                  : 'active',
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true)));
      }
      if (deviceData.isNotEmpty) {
        await _repairStaleModemClock(
          deviceDocId: resolvedDocId,
          deviceData: deviceData,
        );
      }
    }

    return ManagedDevice.fromMaps(
      assignmentId: doc.id,
      assignment: {
        ...assignment,
        'parentUid': uid,
        'deviceId': deviceId,
        'isActive': true,
        'registrationStatus':
            visibleToParentStatuses.contains(effectiveStatus)
                ? effectiveStatus
                : 'active',
        'studentName':
            (assignment['childName'] ?? assignment['studentName'] ?? 'Child')
                .toString(),
      },
      deviceDocId: resolvedDocId.isEmpty ? deviceId : resolvedDocId,
      device: {
        ...deviceData,
        'deviceId': deviceId,
        if (deviceData['deviceName'] == null)
          'deviceName':
              (assignment['deviceName'] ?? 'Safewalk Device').toString(),
        'isActive': true,
        if ((deviceData['status'] ?? '').toString().isEmpty) 'status': 'active',
      },
    );
  }

  Future<void> _healActiveAssignment(String assignmentId) async {
    try {
      await _assignments.doc(assignmentId).set({
        'isActive': true,
        'registrationStatus': 'active',
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (e) {
      debugPrint('healActiveAssignment failed for $assignmentId: $e');
    }
  }

  static bool _looksPaired(Map<String, dynamic>? data) {
    if (data == null) return false;
    final status =
        (data['registrationStatus'] ?? '').toString().toLowerCase().trim();
    if (status == 'unpaired' ||
        status == 'deactivated' ||
        status == 'rejected') {
      return false;
    }
    if (data['isActive'] == true) return true;
    return status == 'active' ||
        status == 'approved' ||
        status == 'pending' ||
        status == 'removal_pending' ||
        status.isEmpty;
  }

  /// Ensures the parent owns this device; heals missing `isActive` flags.
  /// Returns assignment doc id + device doc id for follow-up writes.
  Future<({String assignmentId, String deviceDocId, Map<String, dynamic> data})>
      _requirePairedAssignment({
    required String parentUid,
    required String deviceId,
  }) async {
    final uid = parentUid.trim();
    final dId = deviceId.trim();
    if (uid.isEmpty || dId.isEmpty) {
      throw StateError('Parent and device are required.');
    }

    final assignmentId = assignmentDocId(uid, dId);
    var snap = await _assignments.doc(assignmentId).get();
    var data = snap.data();

    // Owned by doc id / active status even when isActive was never written.
    if (snap.exists && _looksPaired(data)) {
      if (data?['isActive'] != true ||
          (data?['parentUid'] ?? '').toString().trim() != uid) {
        await _assignments.doc(assignmentId).set({
          'parentUid': uid,
          'deviceId': dId,
          'isActive': true,
          'registrationStatus':
              ((data?['registrationStatus'] ?? 'active').toString().isEmpty
                  ? 'active'
                  : data!['registrationStatus']),
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
        snap = await _assignments.doc(assignmentId).get();
        data = snap.data();
      }
      final deviceDocId =
          (data?['deviceDocId'] ?? dId).toString().trim();
      return (
        assignmentId: assignmentId,
        deviceDocId: deviceDocId.isEmpty ? dId : deviceDocId,
        data: data ?? <String, dynamic>{},
      );
    }

    // Device row may still mark this parent as owner (list shows it).
    final found = await _findDevice(dId);
    if (found != null) {
      final device = found.data;
      final owner = (device['parentUid'] ??
              device['registeredByParentUid'] ??
              device['pairedByParentUid'] ??
              '')
          .toString()
          .trim();
      final status = (device['status'] ?? '').toString().toLowerCase();
      if (owner == uid && status != 'deleted') {
        await _ensureAssignmentFromDevice(
          parentUid: uid,
          deviceDocId: found.id,
          deviceData: device,
        );
        await _assignments.doc(assignmentId).set({
          'parentUid': uid,
          'deviceId': dId,
          'deviceDocId': found.id,
          'deviceName':
              (device['deviceName'] ?? 'Safewalk Device').toString(),
          'isActive': true,
          'registrationStatus': 'active',
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
        return (
          assignmentId: assignmentId,
          deviceDocId: found.id,
          data: {
            ...device,
            'parentUid': uid,
            'deviceId': dId,
            'deviceDocId': found.id,
            'isActive': true,
            'registrationStatus': 'active',
          },
        );
      }
    }

    throw StateError('Device is not paired to your account.');
  }

  Future<void> _ensureAssignmentFromDevice({
    required String parentUid,
    required String deviceDocId,
    required Map<String, dynamic> deviceData,
  }) async {
    final deviceId =
        (deviceData['deviceId'] ?? deviceDocId).toString().trim();
    if (deviceId.isEmpty || parentUid.isEmpty) return;
    final assignmentId = assignmentDocId(parentUid, deviceId);
    try {
      final existing = await _assignments.doc(assignmentId).get();
      if (existing.exists) {
        final st = (existing.data()?['registrationStatus'] ?? '')
            .toString()
            .toLowerCase();
        if (st == 'unpaired' || st == 'deactivated' || st == 'rejected') {
          return;
        }
        if (existing.data()?['isActive'] == false) {
          await _healActiveAssignment(assignmentId);
        }
        return;
      }
      await _assignments.doc(assignmentId).set({
        'assignmentId': assignmentId,
        'parentUid': parentUid,
        'parentName': (deviceData['parentName'] ?? '').toString(),
        'parentEmail': (deviceData['parentEmail'] ?? '').toString(),
        'parentPhone': (deviceData['parentPhone'] ??
                deviceData['parentPhoneNumber'] ??
                '')
            .toString(),
        'studentUid': (deviceData['studentUid'] ?? '').toString(),
        'studentProfileId': assignmentId,
        'childName':
            (deviceData['childName'] ?? deviceData['studentName'] ?? 'Child')
                .toString(),
        'studentName':
            (deviceData['studentName'] ?? deviceData['childName'] ?? 'Child')
                .toString(),
        'deviceId': deviceId,
        'deviceDocId': deviceDocId,
        'deviceName':
            (deviceData['deviceName'] ?? 'Safewalk Device').toString(),
        'isActive': true,
        'registrationStatus': 'active',
        'registrationSource':
            (deviceData['registrationSource'] ?? 'parent_app_heal').toString(),
        'guardianName': (deviceData['guardianName'] ?? '').toString(),
        'guardianMobileNumber':
            (deviceData['guardianMobileNumber'] ??
                    deviceData['parentPhoneNumber'] ??
                    '')
                .toString(),
        'assignedAt': FieldValue.serverTimestamp(),
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (e) {
      debugPrint('ensureAssignmentFromDevice failed for $deviceId: $e');
    }
  }

  /// Admin live view: all parent-managed device assignments (no approval gate).
  /// Parent add / rename / child-name / remove updates appear here automatically.
  Stream<List<QueryDocumentSnapshot<Map<String, dynamic>>>>
      watchAdminConnectedDevices() {
    return _assignments.snapshots().map((snap) {
      final docs = snap.docs.where((d) {
        final data = d.data();
        final s = (data['registrationStatus'] ?? '')
            .toString()
            .toLowerCase();
        if (s == 'unpaired' || s == 'deactivated' || s == 'rejected') {
          return false;
        }
        if (data['isActive'] == false) return false;
        return s == 'active' ||
            s == 'approved' ||
            s == 'pending' ||
            data['isActive'] == true;
      }).toList()
        ..sort((a, b) {
          final aTs = a.data()['updatedAt'] ?? a.data()['assignedAt'];
          final bTs = b.data()['updatedAt'] ?? b.data()['assignedAt'];
          final aMs = aTs is Timestamp ? aTs.millisecondsSinceEpoch : 0;
          final bMs = bTs is Timestamp ? bTs.millisecondsSinceEpoch : 0;
          return bMs.compareTo(aMs);
        });
      return docs;
    });
  }

  /// @Deprecated — approval queue removed; use [watchAdminConnectedDevices].
  Stream<List<QueryDocumentSnapshot<Map<String, dynamic>>>>
      watchAdminRegistrationQueue() => watchAdminConnectedDevices();

  Future<DeviceClaimPreview> previewClaim({
    required String parentUid,
    required String rawDeviceId,
  }) async {
    final uid = parentUid.trim();
    final payload = DevicePairingPayload.parse(rawDeviceId);
    if (payload == null) {
      throw StateError(
        'Invalid device ID. Use the sticker QR or the exact Device ID.',
      );
    }
    final deviceId = payload.deviceId;
    if (RelationshipService.isDemoOrPlaceholderDevice(deviceId)) {
      throw StateError(
        'Enter a valid Device ID from the device sticker or QR.',
      );
    }
    if (!RegExp(r'^[A-Za-z0-9_\-]{4,64}$').hasMatch(deviceId)) {
      throw StateError(
        'Device ID must be 4–64 characters (letters, numbers, _ or -).',
      );
    }

    final found = await _findDevice(deviceId);

    // New physical unit: parent may register it (creates devices/{deviceId}).
    if (found == null) {
      final activeOther = await _assignments
          .where('deviceId', isEqualTo: deviceId)
          .limit(10)
          .get();
      for (final doc in activeOther.docs) {
        final otherParent = (doc.data()['parentUid'] ?? '').toString().trim();
        final reg = (doc.data()['registrationStatus'] ?? '')
            .toString()
            .toLowerCase();
        final active = doc.data()['isActive'] == true ||
            reg == 'active' ||
            reg == 'approved' ||
            reg == 'pending' ||
            reg == 'removal_pending';
        if (active && otherParent.isNotEmpty && otherParent != uid) {
          throw StateError(
            'Device "$deviceId" is already paired to another parent account.',
          );
        }
      }
      return DeviceClaimPreview(
        deviceDocId: deviceId,
        deviceId: deviceId,
        deviceName: 'Safewalk Device',
        alreadyPairedToYou: false,
        isNewDevice: true,
        suggestedStudentUid: '',
        suggestedStudentName: '',
      );
    }

    final data = found.data;
    final status = (data['status'] ?? 'active').toString().toLowerCase();
    if (status == 'deleted' ||
        status == 'inactive' ||
        data['isActive'] == false) {
      throw StateError('This device is deactivated and cannot be paired.');
    }

    final existingParent = (data['parentUid'] ?? '').toString().trim();
    if (existingParent.isNotEmpty && existingParent != uid) {
      throw StateError(
        'Device "$deviceId" is already assigned to another parent.',
      );
    }

    final activeOther = await _assignments
        .where('deviceId', isEqualTo: deviceId)
        .limit(10)
        .get();
    for (final doc in activeOther.docs) {
      final otherParent = (doc.data()['parentUid'] ?? '').toString().trim();
      final reg = (doc.data()['registrationStatus'] ?? '')
          .toString()
          .toLowerCase();
      final active = doc.data()['isActive'] == true ||
          reg == 'active' ||
          reg == 'approved' ||
          reg == 'pending' ||
          reg == 'removal_pending';
      if (active && otherParent.isNotEmpty && otherParent != uid) {
        throw StateError(
          'Device "$deviceId" is already paired to another parent account.',
        );
      }
    }

    final mine = await _assignments.doc(assignmentDocId(uid, deviceId)).get();
    final mineStatus =
        (mine.data()?['registrationStatus'] ?? '').toString().toLowerCase();
    final already = mine.exists &&
        (mineStatus == 'active' ||
            mineStatus == 'approved' ||
            mineStatus == 'pending' ||
            mineStatus == 'removal_pending');

    return DeviceClaimPreview(
      deviceDocId: found.id,
      deviceId: deviceId,
      deviceName: (data['deviceName'] ?? 'Safewalk Device').toString(),
      alreadyPairedToYou: already || existingParent == uid,
      isNewDevice: false,
      suggestedStudentUid: '',
      suggestedStudentName: (data['studentName'] ?? data['childName'] ?? '')
          .toString(),
    );
  }

  /// Build per-device SOS/HELP SMS recipient fields (no hardcoded numbers).
  ///
  /// ESP32 caches `parentPhoneNumber` + `guardianPhonesCsv` for offline SMS.
  /// Alias fields mirror the product naming without duplicating collections.
  static Map<String, dynamic> _contactFields({
    required String guardianName,
    required String guardianMobile,
    String secondaryGuardianMobile = '',
  }) {
    final primary = GuardianPhone.normalize(guardianMobile);
    final secondaryRaw = secondaryGuardianMobile.trim();
    final secondary = secondaryRaw.isEmpty
        ? ''
        : GuardianPhone.normalize(secondaryRaw);
    final csvParts = <String>[
      if (primary.isNotEmpty) primary,
      if (secondary.isNotEmpty && secondary != primary) secondary,
    ];
    return {
      'guardianName': guardianName.trim(),
      'guardianMobileNumber': primary,
      'secondaryGuardianMobileNumber': secondary,
      // Product aliases (same values — device-specific SOS recipients only).
      'primaryEmergencyMobile': primary,
      'secondaryEmergencyMobile': secondary,
      // ESP32 reads these two fields for emergency SMS (HELP/SOS only).
      'parentPhoneNumber': primary,
      'guardianPhonesCsv': GuardianPhone.scrubCsv(csvParts.join(',')),
      // Overwrite any stale legacy array so firmware/CF never SMS old numbers.
      'guardianPhones': csvParts
          .map(GuardianPhone.normalize)
          .where((p) => p.isNotEmpty && GuardianPhone.isValid(p))
          .toList(),
      // Clear account/login phone leftovers — never SOS recipients.
      'parentPhone': '',
      'phoneNumber': '',
      'isEmergencyContactActive': primary.isNotEmpty,
      'emergencySmsPurpose': 'sos_help_only',
      'emergencyContactUpdatedAt': FieldValue.serverTimestamp(),
    };
  }

  Future<void> submitRegistrationRequest({
    required String parentUid,
    required String parentName,
    required String parentEmail,
    required String parentPhone,
    required String rawDeviceId,
    required String childName,
    required String deviceNickname,
    String guardianName = '',
    String guardianMobileNumber = '',
    String secondaryGuardianMobileNumber = '',
  }) async {
    final uid = parentUid.trim();
    final child = childName.trim();
    final nick = deviceNickname.trim();
    if (uid.isEmpty) throw StateError('Please log in again.');
    if (child.isEmpty) throw StateError('Enter the child\'s name.');
    if (nick.isEmpty) throw StateError('Enter a device nickname.');
    if (!GuardianPhone.isValid(guardianMobileNumber)) {
      throw StateError(GuardianPhone.invalidMessage);
    }
    final secondary = secondaryGuardianMobileNumber.trim();
    if (secondary.isNotEmpty && !GuardianPhone.isValid(secondary)) {
      throw StateError('Secondary ${GuardianPhone.invalidMessage}');
    }

    final preview = await previewClaim(parentUid: uid, rawDeviceId: rawDeviceId);
    if (preview.alreadyPairedToYou) {
      // Heal list visibility instead of failing — parent already owns it.
      final deviceId = preview.deviceId;
      final assignmentId = assignmentDocId(uid, deviceId);
      await _assignments.doc(assignmentId).set({
        'parentUid': uid,
        'parentName': parentName.trim(),
        'parentEmail': parentEmail.trim(),
        'parentPhone': parentPhone.trim(),
        'deviceId': deviceId,
        'deviceDocId': preview.isNewDevice
            ? deviceId
            : preview.deviceDocId.trim(),
        'deviceName': nick.isNotEmpty ? nick : preview.deviceName,
        'childName': child,
        'studentName': child,
        'isActive': true,
        'registrationStatus': 'active',
        'updatedAt': FieldValue.serverTimestamp(),
        ..._contactFields(
          guardianName: guardianName.trim().isEmpty
              ? 'Guardian'
              : guardianName.trim(),
          guardianMobile: guardianMobileNumber,
          secondaryGuardianMobile: secondaryGuardianMobileNumber.trim(),
        ),
      }, SetOptions(merge: true));
      await _devices.doc(
        preview.isNewDevice ? deviceId : preview.deviceDocId.trim(),
      ).set({
        'deviceId': deviceId,
        'parentUid': uid,
        'deviceName': nick.isNotEmpty ? nick : preview.deviceName,
        'childName': child,
        'studentName': child,
        'isActive': true,
        'status': 'active',
        'registrationStatus': 'active',
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
      return;
    }

    // New parent registrations use doc id == deviceId. Claims keep existing doc id.
    final deviceId = preview.deviceId;
    final deviceDocId =
        preview.isNewDevice ? deviceId : preview.deviceDocId.trim();
    final assignmentId = assignmentDocId(uid, deviceId);
    final studentProfileId = assignmentId;
    final gName = guardianName.trim().isEmpty ? 'Guardian' : guardianName.trim();
    final contact = _contactFields(
      guardianName: gName,
      guardianMobile: guardianMobileNumber,
      secondaryGuardianMobile: secondary,
    );

    // Parent-controlled registry: create or claim devices/{deviceId}.
    // Admin Dashboard monitors via devices + parent_device_assignments.
    final devicePayload = <String, dynamic>{
      'deviceId': deviceId,
      'deviceName': nick,
      'parentUid': uid,
      'parentName': parentName.trim(),
      'parentEmail': parentEmail.trim(),
      'studentName': child,
      'childName': child,
      'studentProfileId': studentProfileId,
      'pairedByParentUid': uid,
      'registeredByParentUid': uid,
      'deviceType': 'esp32_safewalk',
      'isActive': true,
      'status': 'active',
      'registrationStatus': 'active',
      'pairingQrPayload': 'SAFEWALK:DEVICE:$deviceId',
      'pairedAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
      ...contact,
    };
    if (preview.isNewDevice) {
      devicePayload['createdAt'] = FieldValue.serverTimestamp();
      devicePayload['registeredAt'] = FieldValue.serverTimestamp();
      devicePayload['registrationSource'] = 'parent_app';
    } else {
      // Clear stale student link when reclaiming an unpaired registry row.
      devicePayload['studentUid'] = FieldValue.delete();
    }

    await _devices.doc(deviceDocId).set(
      devicePayload,
      SetOptions(merge: !preview.isNewDevice),
    );

    await _assignments.doc(assignmentId).set({
      'assignmentId': assignmentId,
      'parentUid': uid,
      'parentName': parentName.trim(),
      'parentEmail': parentEmail.trim(),
      'parentPhone': parentPhone.trim(),
      'studentUid': '',
      'studentProfileId': studentProfileId,
      'childName': child,
      'studentName': child,
      'deviceId': deviceId,
      'deviceDocId': deviceDocId,
      'deviceName': nick,
      'isActive': true,
      'registrationStatus': 'active',
      'assignedAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
      'submittedAt': FieldValue.serverTimestamp(),
      'registrationSource': preview.isNewDevice ? 'parent_app' : 'parent_claim',
      ...contact,
    }, SetOptions(merge: true));

    await _requests.doc(assignmentId).set({
      'requestId': assignmentId,
      'type': preview.isNewDevice ? 'parent_registration' : 'parent_claim',
      'status': 'active',
      'parentUid': uid,
      'parentName': parentName.trim(),
      'parentEmail': parentEmail.trim(),
      'childName': child,
      'deviceId': deviceId,
      'deviceDocId': deviceDocId,
      'deviceName': nick,
      'guardianName': gName,
      'guardianMobileNumber': contact['guardianMobileNumber'],
      'createdAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
      'note': preview.isNewDevice
          ? 'Parent registered new device — visible in Admin monitor'
          : 'Parent claimed existing device with emergency contact',
    }, SetOptions(merge: true));

    await _writeAudit(
      action: preview.isNewDevice ? 'parent_register_device' : 'device_connected',
      parentUid: uid,
      studentUid: '',
      deviceId: deviceId,
      deviceDocId: deviceDocId,
      details: preview.isNewDevice
          ? 'Parent registered new device "$nick" for child "$child"'
          : 'Parent connected "$nick" for child "$child" with guardian SMS contact',
      actorUid: uid,
    );
  }

  /// Update per-device guardian emergency contact and push to ESP32 device doc.
  Future<void> updateEmergencyContact({
    required String parentUid,
    required String deviceId,
    required String guardianName,
    required String guardianMobileNumber,
    String secondaryGuardianMobileNumber = '',
  }) async {
    final uid = parentUid.trim();
    final dId = deviceId.trim();
    if (uid.isEmpty || dId.isEmpty) {
      throw StateError('Parent and device are required.');
    }
    if (!GuardianPhone.isValid(guardianMobileNumber)) {
      throw StateError(GuardianPhone.invalidMessage);
    }
    final secondary = secondaryGuardianMobileNumber.trim();
    if (secondary.isNotEmpty && !GuardianPhone.isValid(secondary)) {
      throw StateError('Secondary ${GuardianPhone.invalidMessage}');
    }

    final paired = await _requirePairedAssignment(
      parentUid: uid,
      deviceId: dId,
    );
    final assignmentId = paired.assignmentId;
    final deviceDocId = paired.deviceDocId;
    final gName = guardianName.trim().isEmpty ? 'Guardian' : guardianName.trim();
    final contact = _contactFields(
      guardianName: gName,
      guardianMobile: guardianMobileNumber,
      secondaryGuardianMobile: secondary,
    );

    await _assignments.doc(assignmentId).set({
      ...contact,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
    await _devices.doc(deviceDocId).set({
      ...contact,
      // Ensure ESP32 config fetch always sees these exact keys.
      'parentPhoneNumber': contact['parentPhoneNumber'],
      'guardianPhonesCsv': contact['guardianPhonesCsv'],
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
    await _assignments.doc(assignmentId).set({
      'parentPhoneNumber': contact['parentPhoneNumber'],
      'guardianPhonesCsv': contact['guardianPhonesCsv'],
      'primaryEmergencyMobile': contact['primaryEmergencyMobile'],
      'secondaryEmergencyMobile': contact['secondaryEmergencyMobile'],
    }, SetOptions(merge: true));
    await _requests.doc(assignmentId).set({
      'guardianName': gName,
      'guardianMobileNumber': contact['guardianMobileNumber'],
      'secondaryGuardianMobileNumber':
          contact['secondaryGuardianMobileNumber'],
      'primaryEmergencyMobile': contact['primaryEmergencyMobile'],
      'secondaryEmergencyMobile': contact['secondaryEmergencyMobile'],
      'parentPhoneNumber': contact['parentPhoneNumber'],
      'guardianPhonesCsv': contact['guardianPhonesCsv'],
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));

    await _writeAudit(
      action: 'emergency_sms_recipients_updated',
      parentUid: uid,
      studentUid: '',
      deviceId: dId,
      deviceDocId: deviceDocId,
      details: 'Guardian SMS contact updated for device',
      actorUid: uid,
    );
  }

  /// Admin approves a pending registration → device becomes active for parent.
  Future<void> approveRegistration({
    required String assignmentId,
    required String adminUid,
  }) async {
    final snap = await _assignments.doc(assignmentId).get();
    if (!snap.exists || snap.data() == null) {
      throw StateError('Registration request not found.');
    }
    final data = snap.data()!;
    final status =
        (data['registrationStatus'] ?? '').toString().toLowerCase();
    if (status != 'pending') {
      throw StateError('Only pending registrations can be approved.');
    }

    final parentUid = (data['parentUid'] ?? '').toString().trim();
    final parentPhone = (data['parentPhone'] ?? '').toString().trim();
    final childName =
        (data['childName'] ?? data['studentName'] ?? 'Child').toString().trim();
    final deviceId = (data['deviceId'] ?? '').toString().trim();
    final deviceDocId =
        (data['deviceDocId'] ?? deviceId).toString().trim();
    final nick = (data['deviceName'] ?? 'Safewalk Device').toString().trim();

    await _devices.doc(deviceDocId).set({
      'deviceId': deviceId,
      'deviceName': nick,
      'parentUid': parentUid,
      'parentPhoneNumber': parentPhone,
      'studentName': childName,
      'childName': childName,
      'pairedByParentUid': parentUid,
      'deviceType': 'esp32_safewalk',
      'isActive': true,
      'status': 'active',
      'registrationStatus': 'active',
      'pairedAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
      // Do not invent a student login UID in parent-only mode.
      'studentUid': FieldValue.delete(),
    }, SetOptions(merge: true));

    await _assignments.doc(assignmentId).set({
      'isActive': true,
      'registrationStatus': 'active',
      'approvedAt': FieldValue.serverTimestamp(),
      'approvedBy': adminUid,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));

    await _requests.doc(assignmentId).set({
      'status': 'approved',
      'reviewedBy': adminUid,
      'reviewedAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));

    await _writeAudit(
      action: 'registration_approved',
      parentUid: parentUid,
      studentUid: '',
      deviceId: deviceId,
      deviceDocId: deviceDocId,
      details: 'Admin approved device "$nick" for child "$childName"',
      actorUid: adminUid,
    );
  }

  Future<void> rejectRegistration({
    required String assignmentId,
    required String adminUid,
    String reason = '',
  }) async {
    final snap = await _assignments.doc(assignmentId).get();
    if (!snap.exists || snap.data() == null) {
      throw StateError('Registration request not found.');
    }
    final data = snap.data()!;
    if ((data['registrationStatus'] ?? '').toString().toLowerCase() !=
        'pending') {
      throw StateError('Only pending registrations can be rejected.');
    }

    await _assignments.doc(assignmentId).set({
      'isActive': false,
      'registrationStatus': 'rejected',
      'rejectedAt': FieldValue.serverTimestamp(),
      'rejectedBy': adminUid,
      'rejectionReason': reason.trim(),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));

    await _requests.doc(assignmentId).set({
      'status': 'rejected',
      'reviewedBy': adminUid,
      'reviewedAt': FieldValue.serverTimestamp(),
      'rejectionReason': reason.trim(),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));

    await _writeAudit(
      action: 'registration_rejected',
      parentUid: (data['parentUid'] ?? '').toString(),
      studentUid: '',
      deviceId: (data['deviceId'] ?? '').toString(),
      deviceDocId: (data['deviceDocId'] ?? '').toString(),
      details: 'Admin rejected registration${reason.isEmpty ? '' : ': $reason'}',
      actorUid: adminUid,
    );
  }

  Future<void> renameDevice({
    required String parentUid,
    required String deviceId,
    required String newName,
  }) async {
    final uid = parentUid.trim();
    final dId = deviceId.trim();
    final name = newName.trim();
    if (uid.isEmpty || dId.isEmpty || name.isEmpty) {
      throw StateError('Device and nickname are required.');
    }

    final paired = await _requirePairedAssignment(
      parentUid: uid,
      deviceId: dId,
    );
    final assignmentId = paired.assignmentId;
    final deviceDocId = paired.deviceDocId;
    await _assignments.doc(assignmentId).set({
      'deviceName': name,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
    await _devices.doc(deviceDocId).set({
      'deviceName': name,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
    await _requests.doc(assignmentId).set({
      'deviceName': name,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));

    await _writeAudit(
      action: 'rename',
      parentUid: uid,
      studentUid: '',
      deviceId: dId,
      deviceDocId: deviceDocId,
      details: 'Renamed to "$name"',
      actorUid: uid,
    );
  }

  /// Update child display name (no student account required).
  Future<void> updateChildName({
    required String parentUid,
    required String deviceId,
    required String childName,
  }) async {
    final uid = parentUid.trim();
    final dId = deviceId.trim();
    final child = childName.trim();
    if (uid.isEmpty || dId.isEmpty || child.isEmpty) {
      throw StateError('Parent, device, and child name are required.');
    }
    final paired = await _requirePairedAssignment(
      parentUid: uid,
      deviceId: dId,
    );
    final assignmentId = paired.assignmentId;
    final deviceDocId = paired.deviceDocId;
    await _assignments.doc(assignmentId).set({
      'childName': child,
      'studentName': child,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
    await _devices.doc(deviceDocId).set({
      'childName': child,
      'studentName': child,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
    await _requests.doc(assignmentId).set({
      'childName': child,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));

    await _writeAudit(
      action: 'update_child_name',
      parentUid: uid,
      studentUid: '',
      deviceId: dId,
      deviceDocId: deviceDocId,
      details: 'Child name set to "$child"',
      actorUid: uid,
    );
  }

  /// Parent removes/unpairs a device immediately.
  /// Historical alerts and GPS records are preserved.
  Future<void> requestRemoval({
    required String parentUid,
    required String deviceId,
  }) async {
    final uid = parentUid.trim();
    final dId = deviceId.trim();
    final assignmentId = assignmentDocId(uid, dId);
    final snap = await _assignments.doc(assignmentId).get();
    final found = await _findDevice(dId);
    final data = snap.data() ?? <String, dynamic>{
      'parentUid': uid,
      'deviceId': dId,
      'deviceDocId': found?.id ?? dId,
      'deviceName': (found?.data['deviceName'] ?? 'Safewalk Device').toString(),
      'childName':
          (found?.data['childName'] ?? found?.data['studentName'] ?? '').toString(),
    };

    // Always force-unpair for this parent + device (assignment and/or device doc).
    await _finalizeUnpair(
      parentUid: uid,
      deviceId: dId,
      actorUid: uid,
      assignmentData: {
        ...data,
        'deviceDocId': (data['deviceDocId'] ?? found?.id ?? dId).toString(),
      },
    );
  }

  /// Admin finalizes unpair after parent removal request (or force unpair).
  Future<void> approveRemoval({
    required String assignmentId,
    required String adminUid,
  }) async {
    final snap = await _assignments.doc(assignmentId).get();
    if (!snap.exists || snap.data() == null) {
      throw StateError('Removal request not found.');
    }
    final data = snap.data()!;
    final parentUid = (data['parentUid'] ?? '').toString().trim();
    final deviceId = (data['deviceId'] ?? '').toString().trim();
    await _finalizeUnpair(
      parentUid: parentUid,
      deviceId: deviceId,
      actorUid: adminUid,
      assignmentData: data,
    );
  }

  /// Immediate unpair used by admin deactivate / approved removal.
  Future<void> unpairDevice({
    required String parentUid,
    required String deviceId,
    String actorUid = '',
  }) async {
    final assignmentId = assignmentDocId(parentUid, deviceId);
    final snap = await _assignments.doc(assignmentId).get();
    await _finalizeUnpair(
      parentUid: parentUid,
      deviceId: deviceId,
      actorUid: actorUid.isEmpty ? parentUid : actorUid,
      assignmentData: snap.data() ?? <String, dynamic>{},
    );
  }

  Future<void> _finalizeUnpair({
    required String parentUid,
    required String deviceId,
    required String actorUid,
    required Map<String, dynamic> assignmentData,
  }) async {
    final uid = parentUid.trim();
    final dId = deviceId.trim();
    final assignmentId = assignmentDocId(uid, dId);
    final deviceDocId =
        (assignmentData['deviceDocId'] ?? dId).toString().trim();
    final found = await _findDevice(dId);
    final resolvedDocId = found?.id ?? deviceDocId;
    final legacyStudent =
        (found?.data['studentUid'] ?? assignmentData['studentUid'] ?? '')
            .toString()
            .trim();

    await _assignments.doc(assignmentId).set({
      'isActive': false,
      'registrationStatus': 'unpaired',
      'childName': FieldValue.delete(),
      'studentName': FieldValue.delete(),
      'guardianName': FieldValue.delete(),
      'guardianMobileNumber': FieldValue.delete(),
      'secondaryGuardianMobileNumber': FieldValue.delete(),
      'parentPhoneNumber': FieldValue.delete(),
      'guardianPhonesCsv': '',
      'isEmergencyContactActive': false,
      'unpairedAt': FieldValue.serverTimestamp(),
      'unpairedBy': actorUid,
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));

    if (legacyStudent.isNotEmpty) {
      final studentRef = _firestore.collection('users').doc(legacyStudent);
      final studentSnap = await studentRef.get();
      final linked =
          (studentSnap.data()?['linkedDeviceId'] ?? '').toString().trim();
      if (linked == dId) {
        await studentRef.set({
          'linkedDeviceId': FieldValue.delete(),
        }, SetOptions(merge: true));
      }
    }

    await _devices.doc(resolvedDocId).set({
      'studentUid': FieldValue.delete(),
      'studentName': FieldValue.delete(),
      'childName': FieldValue.delete(),
      'parentUid': FieldValue.delete(),
      'parentPhoneNumber': FieldValue.delete(),
      'pairedByParentUid': FieldValue.delete(),
      'guardianName': FieldValue.delete(),
      'guardianMobileNumber': FieldValue.delete(),
      'secondaryGuardianMobileNumber': FieldValue.delete(),
      'guardianPhonesCsv': '',
      'isEmergencyContactActive': false,
      'registrationStatus': 'unpaired',
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));

    await _requests.doc(assignmentId).set({
      'status': 'unpaired',
      'reviewedBy': actorUid,
      'reviewedAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));

    await _writeAudit(
      action: 'unpair',
      parentUid: uid,
      studentUid: legacyStudent,
      deviceId: dId,
      deviceDocId: resolvedDocId,
      details:
          'Device unpaired (soft). Historical alerts and GPS records preserved.',
      actorUid: actorUid,
    );
  }

  Stream<List<QueryDocumentSnapshot<Map<String, dynamic>>>> watchDeviceAlerts(
    String deviceId, {
    int limit = 30,
  }) {
    final dId = deviceId.trim();
    if (dId.isEmpty) {
      return Stream.value(const []);
    }
    return _firestore
        .collection('emergency_alerts')
        .where('deviceId', isEqualTo: dId)
        .limit(limit)
        .snapshots()
        .map((snap) {
      final docs = snap.docs.toList()
        ..sort((a, b) {
          final aTs = a.data()['timestamp'];
          final bTs = b.data()['timestamp'];
          final aMs = aTs is Timestamp ? aTs.millisecondsSinceEpoch : 0;
          final bMs = bTs is Timestamp ? bTs.millisecondsSinceEpoch : 0;
          return bMs.compareTo(aMs);
        });
      return docs;
    });
  }

  /// True when lastSeen/updatedAt is from a wrong modem year or absurdly old.
  static bool _hasStaleModemClock(Map<String, dynamic> deviceData) {
    DateTime? asDate(dynamic value) {
      if (value is Timestamp) return value.toDate().toUtc();
      if (value is DateTime) return value.toUtc();
      if (value is String) return DateTime.tryParse(value)?.toUtc();
      return null;
    }

    final seen = asDate(deviceData['lastSeen'] ?? deviceData['updatedAt']);
    if (seen == null) return true;
    if (seen.isBefore(DateTime.utc(2026, 1, 1))) return true;
    // Also repair if stamp is > 1 day old (device looks permanently Offline).
    return DateTime.now().toUtc().difference(seen).inHours >= 24;
  }

  static bool isApproximateLbs(Map<String, dynamic> deviceData) {
    final src = (deviceData['locationSource'] ?? deviceData['gpsSource'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    return src.contains('lbs') ||
        src == 'cellular' ||
        src == 'cell' ||
        src == 'none';
  }

  Future<void> _repairStaleModemClock({
    required String deviceDocId,
    required Map<String, dynamic> deviceData,
  }) async {
    final id = deviceDocId.trim();
    if (id.isEmpty) return;
    if (!_hasStaleModemClock(deviceData)) return;
    // Cooldown so ESP CCLK can re-stale; allow repair again after 2 minutes.
    final last = _repairedClockAt[id];
    if (last != null &&
        DateTime.now().difference(last) < const Duration(minutes: 2)) {
      return;
    }
    _repairedClockAt[id] = DateTime.now();
    try {
      final now = FieldValue.serverTimestamp();
      await _devices.doc(id).set({
        'lastSeen': now,
        'updatedAt': now,
        'status': 'active',
        'isActive': true,
        'clockRepairedAt': now,
        'clockRepairReason': 'stale_modem_cclk_year',
      }, SetOptions(merge: true));
      deviceData['lastSeen'] = Timestamp.now();
      deviceData['updatedAt'] = deviceData['lastSeen'];
      deviceData['status'] = 'active';
      debugPrint('Repaired stale lastSeen on devices/$id');
    } catch (e) {
      _repairedClockAt.remove(id);
      debugPrint('lastSeen clock repair failed for $id: $e');
    }
  }

  /// Parent taps Refresh — writes server lastSeen (UI Online check).
  Future<void> refreshDevicePresence({
    required String parentUid,
    required String deviceId,
  }) async {
    final uid = parentUid.trim();
    final dId = deviceId.trim();
    if (uid.isEmpty || dId.isEmpty) {
      throw StateError('Parent and device are required.');
    }
    final paired = await _requirePairedAssignment(
      parentUid: uid,
      deviceId: dId,
    );
    final deviceDocId = paired.deviceDocId;
    final now = FieldValue.serverTimestamp();
    await _devices.doc(deviceDocId).set({
      'lastSeen': now,
      'updatedAt': now,
      'status': 'active',
      'isActive': true,
    }, SetOptions(merge: true));
    _repairedClockAt[deviceDocId] = DateTime.now();
  }

  /// Replace LBS / cleared coords with this phone's high-accuracy GPS.
  /// Also refreshes lastSeen so the device shows Online.
  Future<({double lat, double lng, double accuracyMeters})> pinExactPhoneGps({
    required String parentUid,
    required String deviceId,
    bool updateOpenAlerts = true,
  }) async {
    final uid = parentUid.trim();
    final dId = deviceId.trim();
    if (uid.isEmpty || dId.isEmpty) {
      throw StateError('Parent and device are required.');
    }
    final paired = await _requirePairedAssignment(
      parentUid: uid,
      deviceId: dId,
    );
    var deviceDocId = paired.deviceDocId;

    final gps = ParentLocationService();
    final fix = await gps.getCurrentFix(
      timeLimit: const Duration(seconds: 20),
    );
    await gps.dispose();
    if (fix == null || !fix.isValid) {
      throw StateError(
        'Could not get phone GPS. Enable location and try again.',
      );
    }
    if (fix.latitude.abs() < 0.0001 && fix.longitude.abs() < 0.0001) {
      throw StateError('Invalid GPS fix (0,0).');
    }
    // Reject obvious default Manila seed if accuracy is also terrible.
    if ((fix.latitude - 14.5995).abs() < 0.005 &&
        (fix.longitude - 120.9842).abs() < 0.005 &&
        fix.accuracyMeters > 500) {
      throw StateError('GPS still on default Manila — wait for a real fix.');
    }

    final label =
        '${fix.latitude.toStringAsFixed(6)}, ${fix.longitude.toStringAsFixed(6)}';
    final geo = GeoPoint(fix.latitude, fix.longitude);
    final now = FieldValue.serverTimestamp();

    final direct = await _devices.doc(deviceDocId).get();
    if (!direct.exists) {
      final byField =
          await _devices.where('deviceId', isEqualTo: dId).limit(1).get();
      if (byField.docs.isNotEmpty) deviceDocId = byField.docs.first.id;
    }

    await _devices.doc(deviceDocId).set({
      'deviceId': dId,
      'location': label,
      'locationText': label,
      'latitude': fix.latitude,
      'longitude': fix.longitude,
      'coordinates': geo,
      'locationSource': 'phone_gps_exact',
      'locationCleared': false,
      'lastSeen': now,
      'lastLocationUpdate': now,
      'updatedAt': now,
      'status': 'active',
      'isActive': true,
      'exactGpsAccuracyMeters': fix.accuracyMeters,
      'exactGpsPinnedBy': uid,
      'exactGpsPinnedAt': now,
    }, SetOptions(merge: true));

    if (updateOpenAlerts) {
      final open = await _firestore
          .collection('emergency_alerts')
          .where('deviceId', isEqualTo: dId)
          .limit(25)
          .get();
      for (final doc in open.docs) {
        final st = (doc.data()['status'] ?? '').toString().toLowerCase();
        if (st != 'active' &&
            st != 'verifying_speech' &&
            st != 'acknowledged' &&
            st != 'not_resolved' &&
            st != 'responded') {
          continue;
        }
        if (doc.data()['locationCleared'] == true) continue;
        await doc.reference.set({
          'location': label,
          'latitude': fix.latitude,
          'longitude': fix.longitude,
          'coordinates': geo,
          'locationSource': 'phone_gps_exact',
          'locationCleared': false,
          'locationBackfilledAt': now,
        }, SetOptions(merge: true));
      }
    }

    await _writeAudit(
      action: 'pin_phone_gps_exact',
      parentUid: uid,
      studentUid: '',
      deviceId: dId,
      deviceDocId: deviceDocId,
      details:
          'Pinned phone GPS $label (±${fix.accuracyMeters.round()}m) over LBS/stale fix',
      actorUid: uid,
    );

    return (
      lat: fix.latitude,
      lng: fix.longitude,
      accuracyMeters: fix.accuracyMeters,
    );
  }

  Future<({String id, Map<String, dynamic> data})?> _findDevice(
    String deviceId,
  ) async {
    final dId = deviceId.trim();
    if (dId.isEmpty) return null;
    final direct = await _devices.doc(dId).get();
    if (direct.exists && direct.data() != null) {
      return (id: direct.id, data: direct.data()!);
    }
    final byField =
        await _devices.where('deviceId', isEqualTo: dId).limit(1).get();
    if (byField.docs.isEmpty) return null;
    return (id: byField.docs.first.id, data: byField.docs.first.data());
  }

  Future<void> _writeAudit({
    required String action,
    required String parentUid,
    required String studentUid,
    required String deviceId,
    required String deviceDocId,
    required String details,
    required String actorUid,
  }) async {
    try {
      await _audit.add({
        'action': action,
        'parentUid': parentUid,
        'studentUid': studentUid,
        'deviceId': deviceId,
        'deviceDocId': deviceDocId,
        'details': details,
        'actorUid': actorUid,
        'createdAt': FieldValue.serverTimestamp(),
        'onlineTimeoutSeconds': AppConfig.deviceOnlineTimeoutSeconds,
      });
    } catch (e) {
      debugPrint('device_assignment_audit write failed: $e');
    }
  }
}

class DeviceClaimPreview {
  const DeviceClaimPreview({
    required this.deviceDocId,
    required this.deviceId,
    required this.deviceName,
    required this.alreadyPairedToYou,
    this.isNewDevice = false,
    this.suggestedStudentUid = '',
    this.suggestedStudentName = '',
  });

  final String deviceDocId;
  final String deviceId;
  final String deviceName;
  final bool alreadyPairedToYou;
  /// True when no `devices/{id}` doc exists yet — parent will create it.
  final bool isNewDevice;
  final String suggestedStudentUid;
  final String suggestedStudentName;
}
