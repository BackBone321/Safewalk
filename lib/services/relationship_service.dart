import 'package:cloud_firestore/cloud_firestore.dart';

import '../config/app_config.dart';

/// Canonical Parent↔Student and Student↔Device relationship helpers.
///
/// Cardinality:
/// - Parent → Students: 1:N via `parent_student_links`
/// - Student → Parents: N:M in data; one primary parent by newest link
/// - Student ↔ Device: exclusive 1:1 via `users.linkedDeviceId` + `devices.studentUid`
class RelationshipService {
  RelationshipService({FirebaseFirestore? firestore})
      : _firestore = firestore ?? FirebaseFirestore.instance;

  final FirebaseFirestore _firestore;

  static String get demoDeviceId => AppConfig.demoDeviceId;

  /// True only for empty / UI placeholder labels — never blocks a real registry ID
  /// (including legacy `safewalk_device_001`, which is a normal device).
  static bool isDemoOrPlaceholderDevice(String? raw) {
    final cleaned = (raw ?? '').trim().toLowerCase();
    return cleaned.isEmpty ||
        cleaned == 'not linked' ||
        cleaned == 'unpaired' ||
        cleaned.startsWith('device gps') ||
        cleaned.startsWith('student device');
  }

  static int _linkRecencyMs(Map<String, dynamic> data) {
    final ts = (data['updatedAt'] ?? data['linkedAt']) as Timestamp?;
    return ts?.millisecondsSinceEpoch ?? 0;
  }

  /// Newest accepted link first (primary parent = first).
  static List<QueryDocumentSnapshot<Map<String, dynamic>>> sortLinksByRecency(
    Iterable<QueryDocumentSnapshot<Map<String, dynamic>>> docs,
  ) {
    final list = docs.toList();
    list.sort(
      (a, b) => _linkRecencyMs(b.data()).compareTo(_linkRecencyMs(a.data())),
    );
    return list;
  }

  static List<QueryDocumentSnapshot<Map<String, dynamic>>> acceptedLinksOnly(
    Iterable<QueryDocumentSnapshot<Map<String, dynamic>>> docs,
  ) {
    return docs.where((doc) {
      final status =
          (doc.data()['status'] ?? 'accepted').toString().toLowerCase();
      return status == 'accepted';
    }).toList();
  }

  /// Primary parent for a student: newest accepted `parent_student_links` row.
  Future<PrimaryParent?> resolvePrimaryParent(String studentUid) async {
    final uid = studentUid.trim();
    if (uid.isEmpty) return null;

    final snap = await _firestore
        .collection('parent_student_links')
        .where('studentUid', isEqualTo: uid)
        .limit(50)
        .get();

    final accepted = sortLinksByRecency(acceptedLinksOnly(snap.docs));
    if (accepted.isEmpty) return null;

    final data = accepted.first.data();
    final parentUid = (data['parentUid'] ?? '').toString().trim();
    if (parentUid.isEmpty) return null;

    return PrimaryParent(
      parentUid: parentUid,
      parentPhone: (data['parentPhone'] ?? '').toString().trim(),
      parentName: (data['parentName'] ?? 'Parent').toString().trim(),
    );
  }

  /// Enforce Student↔Device 1:1 assignment.
  ///
  /// Clears previous device(s) for [studentUid], clears other users pointing at
  /// this device, then sets both sides.
  Future<void> assignDeviceToStudent({
    required String deviceDocId,
    required String deviceId,
    required String studentUid,
    String studentName = '',
    String parentUid = '',
    String parentPhone = '',
    String? deviceName,
    String? phoneNumber,
    Map<String, dynamic>? extraDeviceFields,
  }) async {
    final docId = deviceDocId.trim();
    final dId = deviceId.trim();
    final sUid = studentUid.trim();
    if (docId.isEmpty || dId.isEmpty || sUid.isEmpty) {
      throw StateError('Device and student are required for assignment.');
    }
    if (isDemoOrPlaceholderDevice(dId)) {
      throw StateError(
        'Cannot link an empty or placeholder Device ID.',
      );
    }

    // 1) Clear other devices currently owned by this student.
    final owned = await _firestore
        .collection('devices')
        .where('studentUid', isEqualTo: sUid)
        .limit(25)
        .get();
    final batch = _firestore.batch();
    for (final doc in owned.docs) {
      if (doc.id == docId) continue;
      batch.set(doc.reference, {
        'studentUid': FieldValue.delete(),
        'studentName': FieldValue.delete(),
        'parentUid': FieldValue.delete(),
        'parentPhoneNumber': FieldValue.delete(),
        'guardianPhonesCsv': '',
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    }

    // 2) Clear other users that pointed at this deviceId.
    final claimants = await _firestore
        .collection('users')
        .where('linkedDeviceId', isEqualTo: dId)
        .limit(25)
        .get();
    for (final doc in claimants.docs) {
      if (doc.id == sUid) continue;
      batch.set(doc.reference, {
        'linkedDeviceId': FieldValue.delete(),
      }, SetOptions(merge: true));
    }

    // Also clear student's previous linkedDeviceId if it differed.
    final studentRef = _firestore.collection('users').doc(sUid);
    final studentSnap = await studentRef.get();
    final previousLinked =
        (studentSnap.data()?['linkedDeviceId'] ?? '').toString().trim();
    if (previousLinked.isNotEmpty &&
        previousLinked != dId &&
        !isDemoOrPlaceholderDevice(previousLinked)) {
      final prevByField = await _firestore
          .collection('devices')
          .where('deviceId', isEqualTo: previousLinked)
          .limit(5)
          .get();
      for (final doc in prevByField.docs) {
        if (doc.id == docId) continue;
        batch.set(doc.reference, {
          'studentUid': FieldValue.delete(),
          'studentName': FieldValue.delete(),
          'parentUid': FieldValue.delete(),
          'parentPhoneNumber': FieldValue.delete(),
          'guardianPhonesCsv': '',
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      }
      final prevDirect = await _firestore
          .collection('devices')
          .doc(previousLinked)
          .get();
      if (prevDirect.exists && prevDirect.id != docId) {
        batch.set(prevDirect.reference, {
          'studentUid': FieldValue.delete(),
          'studentName': FieldValue.delete(),
          'parentUid': FieldValue.delete(),
          'parentPhoneNumber': FieldValue.delete(),
          'guardianPhonesCsv': '',
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      }
    }

    // 3) Write both sides.
    final devicePatch = <String, dynamic>{
      'deviceId': dId,
      'studentUid': sUid,
      if (studentName.trim().isNotEmpty) 'studentName': studentName.trim(),
      if (parentUid.trim().isNotEmpty) 'parentUid': parentUid.trim(),
      if (parentPhone.trim().isNotEmpty)
        'parentPhoneNumber': parentPhone.trim(),
      if (deviceName != null && deviceName.trim().isNotEmpty)
        'deviceName': deviceName.trim(),
      if (phoneNumber != null) 'phoneNumber': phoneNumber.trim(),
      'updatedAt': FieldValue.serverTimestamp(),
      ...?extraDeviceFields,
    };
    batch.set(
      _firestore.collection('devices').doc(docId),
      devicePatch,
      SetOptions(merge: true),
    );
    batch.set(studentRef, {
      'linkedDeviceId': dId,
    }, SetOptions(merge: true));

    await batch.commit();
  }

  /// Unassign a student from any device (1:1 clear).
  Future<void> unassignStudentDevice(String studentUid) async {
    final sUid = studentUid.trim();
    if (sUid.isEmpty) return;

    final studentRef = _firestore.collection('users').doc(sUid);
    final studentSnap = await studentRef.get();
    final linkedId =
        (studentSnap.data()?['linkedDeviceId'] ?? '').toString().trim();

    final batch = _firestore.batch();
    batch.set(studentRef, {
      'linkedDeviceId': FieldValue.delete(),
    }, SetOptions(merge: true));

    final owned = await _firestore
        .collection('devices')
        .where('studentUid', isEqualTo: sUid)
        .limit(25)
        .get();
    for (final doc in owned.docs) {
      batch.set(doc.reference, {
        'studentUid': FieldValue.delete(),
        'studentName': FieldValue.delete(),
        'parentUid': FieldValue.delete(),
        'parentPhoneNumber': FieldValue.delete(),
        'guardianPhonesCsv': '',
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    }

    if (linkedId.isNotEmpty && !isDemoOrPlaceholderDevice(linkedId)) {
      final byField = await _firestore
          .collection('devices')
          .where('deviceId', isEqualTo: linkedId)
          .limit(5)
          .get();
      for (final doc in byField.docs) {
        batch.set(doc.reference, {
          'studentUid': FieldValue.delete(),
          'studentName': FieldValue.delete(),
          'parentUid': FieldValue.delete(),
          'parentPhoneNumber': FieldValue.delete(),
          'guardianPhonesCsv': '',
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      }
    }

    await batch.commit();
  }

  /// Revoke all parent↔student links and invitations involving [uid].
  ///
  /// Call when changing role so alerts stop using orphaned relationships.
  Future<void> revokeAllRelationshipsForUser(String uid) async {
    final userUid = uid.trim();
    if (userUid.isEmpty) return;

    Future<void> revokeCollection(
      String collection, {
      required String field,
    }) async {
      final snap = await _firestore
          .collection(collection)
          .where(field, isEqualTo: userUid)
          .limit(100)
          .get();
      if (snap.docs.isEmpty) return;
      final batch = _firestore.batch();
      for (final doc in snap.docs) {
        batch.set(doc.reference, {
          'status': 'revoked',
          'revokedAt': FieldValue.serverTimestamp(),
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      }
      await batch.commit();
    }

    await revokeCollection('parent_student_links', field: 'parentUid');
    await revokeCollection('parent_student_links', field: 'studentUid');
    await revokeCollection('parent_student_invitations', field: 'parentUid');
    await revokeCollection('parent_student_invitations', field: 'studentUid');

    // Clear device parent stamps that pointed at this user as parent.
    final devicesAsParent = await _firestore
        .collection('devices')
        .where('parentUid', isEqualTo: userUid)
        .limit(50)
        .get();
    if (devicesAsParent.docs.isNotEmpty) {
      final batch = _firestore.batch();
      for (final doc in devicesAsParent.docs) {
        batch.set(doc.reference, {
          'parentUid': FieldValue.delete(),
          'parentPhoneNumber': FieldValue.delete(),
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      }
      await batch.commit();
    }

    // If this user was a student, clear their device assignment.
    await unassignStudentDevice(userUid);

    await _firestore.collection('user_settings').doc(userUid).set({
      'childUid': FieldValue.delete(),
    }, SetOptions(merge: true));
  }

  /// Revoke a single parent↔student link (and matching invitation).
  Future<void> unlinkParentStudent({
    required String parentUid,
    required String studentUid,
  }) async {
    final pUid = parentUid.trim();
    final sUid = studentUid.trim();
    if (pUid.isEmpty || sUid.isEmpty) {
      throw StateError('Parent and student are required to unlink.');
    }
    final id = linkDocId(pUid, sUid);
    final batch = _firestore.batch();
    final patch = <String, dynamic>{
      'status': 'revoked',
      'revokedAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
    };
    batch.set(
      _firestore.collection('parent_student_links').doc(id),
      patch,
      SetOptions(merge: true),
    );
    batch.set(
      _firestore.collection('parent_student_invitations').doc(id),
      patch,
      SetOptions(merge: true),
    );
    await batch.commit();

    final settings = await _firestore.collection('user_settings').doc(pUid).get();
    final childUid = (settings.data()?['childUid'] ?? '').toString().trim();
    if (childUid == sUid) {
      await _firestore.collection('user_settings').doc(pUid).set({
        'childUid': FieldValue.delete(),
      }, SetOptions(merge: true));
    }

    // Clear parent stamp on the student's device if this was the primary parent.
    final primary = await resolvePrimaryParent(sUid);
    final devices = await _firestore
        .collection('devices')
        .where('studentUid', isEqualTo: sUid)
        .limit(10)
        .get();
    if (devices.docs.isNotEmpty) {
      final deviceBatch = _firestore.batch();
      for (final doc in devices.docs) {
        if (primary == null) {
          deviceBatch.set(doc.reference, {
            'parentUid': FieldValue.delete(),
            'parentPhoneNumber': FieldValue.delete(),
            'updatedAt': FieldValue.serverTimestamp(),
          }, SetOptions(merge: true));
        } else if ((doc.data()['parentUid'] ?? '').toString().trim() == pUid) {
          deviceBatch.set(doc.reference, {
            'parentUid': primary.parentUid,
            'parentPhoneNumber': primary.parentPhone,
            'updatedAt': FieldValue.serverTimestamp(),
          }, SetOptions(merge: true));
        }
      }
      await deviceBatch.commit();
    }
  }

  /// Link document id: `{parentUid}_{studentUid}`.
  static String linkDocId(String parentUid, String studentUid) =>
      '${parentUid.trim()}_${studentUid.trim()}';
}

class PrimaryParent {
  const PrimaryParent({
    required this.parentUid,
    required this.parentPhone,
    required this.parentName,
  });

  final String parentUid;
  final String parentPhone;
  final String parentName;
}
