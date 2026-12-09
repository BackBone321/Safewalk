import 'package:cloud_firestore/cloud_firestore.dart';

/// One emergency contact saved for a student.
///
/// Stored at `users/{studentUid}/guardians/{id}`.
class GuardianContact {
  static const int maxPerStudent = 12;

  final String id;
  final String name;
  final String phoneNumber;
  final String phoneNormalized;
  final String relationship;

  const GuardianContact({
    required this.id,
    required this.name,
    required this.phoneNumber,
    required this.phoneNormalized,
    required this.relationship,
  });

  factory GuardianContact.fromDoc(
    DocumentSnapshot<Map<String, dynamic>> doc,
  ) {
    final data = doc.data() ?? <String, dynamic>{};
    final phone = (data['phoneNumber'] ?? '').toString();
    return GuardianContact(
      id: doc.id,
      name: (data['name'] ?? '').toString(),
      phoneNumber: phone,
      phoneNormalized: (data['phoneNormalized'] ?? GuardianPhone.normalize(phone))
          .toString(),
      relationship: (data['relationship'] ?? 'Guardian').toString(),
    );
  }

  Map<String, dynamic> toAlertMap() {
    return <String, dynamic>{
      'id': id,
      'name': name,
      'phoneNumber': phoneNumber,
      'phoneNormalized': phoneNormalized,
      'relationship': relationship,
      'source': 'guardian',
    };
  }
}

/// People who must be told when this student triggers help.
class AlertAudience {
  final List<Map<String, dynamic>> contacts;
  final List<String> phones;
  final String phonesCsv;
  final List<String> recipientUids;
  final String primaryParentUid;
  final String primaryParentPhone;
  final String primaryParentName;

  const AlertAudience({
    required this.contacts,
    required this.phones,
    required this.phonesCsv,
    required this.recipientUids,
    required this.primaryParentUid,
    required this.primaryParentPhone,
    required this.primaryParentName,
  });

  static const empty = AlertAudience(
    contacts: <Map<String, dynamic>>[],
    phones: <String>[],
    phonesCsv: '',
    recipientUids: <String>[],
    primaryParentUid: '',
    primaryParentPhone: '',
    primaryParentName: '',
  );

  bool get isEmpty => phones.isEmpty && recipientUids.isEmpty;

  int get contactCount => contacts.length;
}

/// Shared phone cleanup so the app, device CSV, and cloud function match.
///
/// Philippine mobile numbers are normalized to `+639XXXXXXXXX`.
class GuardianPhone {
  static const String invalidMessage =
      'Enter a valid Philippine mobile number (09XXXXXXXXX or +639XXXXXXXXX).';

  /// Digits / + only; strips spaces, dashes, parentheses, and dots.
  static String normalize(String raw) {
    final cleaned = raw.trim().replaceAll(RegExp(r'[\s\-().]'), '');
    if (cleaned.isEmpty) return '';

    if (cleaned.startsWith('+6309') && cleaned.length == 14) {
      return '+63${cleaned.substring(4)}';
    }
    if (cleaned.startsWith('+639') && cleaned.length == 13) {
      return cleaned;
    }
    if (cleaned.startsWith('+63') && cleaned.length == 13) {
      return cleaned;
    }
    if (cleaned.startsWith('09') && cleaned.length == 11) {
      return '+63${cleaned.substring(1)}';
    }
    if (cleaned.startsWith('639') && cleaned.length == 12) {
      return '+$cleaned';
    }
    if (cleaned.startsWith('9') && cleaned.length == 10) {
      return '+63$cleaned';
    }
    if (cleaned.startsWith('+')) {
      return cleaned;
    }
    return cleaned;
  }

  /// Strict PH mobile: exactly +639 + 9 digits (Globe/Smart/DITO-style).
  static bool isValid(String raw) {
    final normalized = normalize(raw);
    return RegExp(r'^\+639\d{9}$').hasMatch(normalized);
  }

  static String? validationError(String raw) {
    if (raw.trim().isEmpty) return invalidMessage;
    if (!isValid(raw)) return invalidMessage;
    return null;
  }

  /// Normalize and keep valid PH mobiles from a CSV.
  static String scrubCsv(String csv) {
    final parts = csv
        .split(RegExp(r'[,;]'))
        .map((p) => normalize(p.trim()))
        .where((p) => p.isNotEmpty && isValid(p))
        .toList();
    return parts.join(',');
  }
}
