import 'package:cloud_firestore/cloud_firestore.dart';

/// Database-driven emergency / runtime settings (#2).
///
/// Document: `system_settings/emergency`
class SystemSettingsService {
  SystemSettingsService({FirebaseFirestore? firestore})
      : _firestore = firestore ?? FirebaseFirestore.instance;

  final FirebaseFirestore _firestore;

  DocumentReference<Map<String, dynamic>> get _doc =>
      _firestore.collection('system_settings').doc('emergency');

  Stream<Map<String, dynamic>> watchEmergencySettings() {
    return _doc.snapshots().map((snap) => snap.data() ?? defaultSettings);
  }

  Future<Map<String, dynamic>> getEmergencySettings() async {
    final snap = await _doc.get();
    if (!snap.exists || snap.data() == null) return Map.of(defaultSettings);
    return {...defaultSettings, ...snap.data()!};
  }

  Future<void> saveEmergencySettings(Map<String, dynamic> values) async {
    final sosCooldown = _asInt(values['sosCooldownSeconds'], 20);
    final voiceConfirm = _asInt(values['voiceConfirmWindowMs'], 3500);
    final shareTtl = _asInt(values['locationShareTtlHours'], 24);
    if (sosCooldown < 5 || sosCooldown > 300) {
      throw StateError('SOS cooldown must be between 5 and 300 seconds.');
    }
    if (voiceConfirm < 500 || voiceConfirm > 10000) {
      throw StateError('Voice confirm window must be between 500 and 10000 ms.');
    }
    if (shareTtl < 1 || shareTtl > 168) {
      throw StateError('Location share TTL must be between 1 and 168 hours.');
    }

    await _doc.set({
      'sosCooldownSeconds': sosCooldown,
      'voiceConfirmWindowMs': voiceConfirm,
      'locationShareTtlHours': shareTtl,
      'requireGuardianBeforeSos': values['requireGuardianBeforeSos'] == true,
      'autoCreateLocationShareOnSos':
          values['autoCreateLocationShareOnSos'] != false,
      'institutionName': (values['institutionName'] ??
              'SafeWalk Safety Monitoring System')
          .toString()
          .trim(),
      'updatedAt': FieldValue.serverTimestamp(),
    }, SetOptions(merge: true));
  }

  static const Map<String, dynamic> defaultSettings = {
    'sosCooldownSeconds': 20,
    'voiceConfirmWindowMs': 3500,
    'locationShareTtlHours': 24,
    'requireGuardianBeforeSos': true,
    'autoCreateLocationShareOnSos': true,
    'institutionName': 'SafeWalk Safety Monitoring System',
  };

  static int _asInt(dynamic value, int fallback) {
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) return int.tryParse(value.trim()) ?? fallback;
    return fallback;
  }
}
