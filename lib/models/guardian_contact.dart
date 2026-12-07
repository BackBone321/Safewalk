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

  /// Legacy demo / device-SIM numbers — never use as SOS SMS recipients.
  static const Set<String> blockedNormalized = {
    '+639568165326',
    '+639129457063',
  };

  static bool isBlocked(String raw) {
    final digits = raw.replaceAll(RegExp(r'\D'), '');
    if (digits == '9568165326' ||
        digits == '09568165326' ||
        digits == '639568165326' ||
        digits.endsWith('9568165326') ||
        digits == '9129457063' ||
        digits == '09129457063' ||
        digits == '639129457063' ||
        digits.endsWith('9129457063')) {
      return true;
    }
    final cleaned = raw.trim().replaceAll(RegExp(r'[\s\-().]'), '');
    return cleaned == '+639568165326' ||
        cleaned == '639568165326' ||
        cleaned == '+639129457063' ||
        cleaned == '639129457063';
  }

  /// Digits / + only; strips spaces, dashes, parentheses, and dots.
  /// Returns empty string for blocked legacy numbers.
  static String normalize(String raw) {
    final cleaned = raw.trim().replaceAll(RegExp(r'[\s\-().]'), '');
    if (cleaned.isEmpty) return '';

    String normalized;
    if (cleaned.startsWith('+6309') && cleaned.length == 14) {
      normalized = '+63${cleaned.substring(4)}';
    } else if (cleaned.startsWith('+639') && cleaned.length == 13) {
      normalized = cleaned;
    } else if (cleaned.startsWith('+63') && cleaned.length == 13) {
      normalized = cleaned;
    } else if (cleaned.startsWith('09') && cleaned.length == 11) {
      normalized = '+63${cleaned.substring(1)}';
    } else if (cleaned.startsWith('639') && cleaned.length == 12) {
      normalized = '+$cleaned';
    } else if (cleaned.startsWith('9') && cleaned.length == 10) {
      normalized = '+63$cleaned';
    } else if (cleaned.startsWith('+')) {
      normalized = cleaned;
    } else {
      normalized = cleaned;
    }

    if (blockedNormalized.contains(normalized)) return '';
    final digits = normalized.replaceAll(RegExp(r'\D'), '');
    if (digits.endsWith('9568165326')) return '';
    return normalized;
  }

  /// Strict PH mobile: exactly +639 + 9 digits (Globe/Smart/DITO-style).
  static bool isValid(String raw) {
    if (isBlocked(raw)) return false;
    final normalized = normalize(raw);
    return RegExp(r'^\+639\d{9}$').hasMatch(normalized);
  }

  static String? validationError(String raw) {
    if (raw.trim().isEmpty) return invalidMessage;
    if (isBlocked(raw)) {
      return 'That number is not allowed. Enter the parent or guardian mobile only.';
    }
    if (!isValid(raw)) return invalidMessage;
    return null;
  }

  /// Drop blocked numbers from a CSV of SOS recipients.
  static String scrubCsv(String csv) {
    final parts = csv
        .split(RegExp(r'[,;]'))
        .map((p) => normalize(p.trim()))
        .where((p) => p.isNotEmpty && isValid(p))
        .toList();
    return parts.join(',');
  }
}
