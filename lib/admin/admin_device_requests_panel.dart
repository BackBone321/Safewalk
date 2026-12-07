import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';

import '../services/parent_device_service.dart';
import '../theme/app_colors_bridge.dart';
import '../utils/manila_time.dart';

/// Admin live monitor of parent-managed devices.
/// No approve/reject gate — parent add/rename/remove syncs here automatically.
class AdminDeviceRequestsPanel extends StatelessWidget {
  const AdminDeviceRequestsPanel({super.key});

  static const _bf = 'JosefinSans';
  static const _hf = 'CormorantGaramond';

  @override
  Widget build(BuildContext context) {
    final service = ParentDeviceService();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
          child: Text(
            'Live monitor only — parents register devices in the Parent App. '
            'This list updates when a parent adds, renames, reassigns a child, '
            'or removes a device.',
            style: TextStyle(
              fontFamily: _bf,
              fontSize: 12,
              color: AppColors.textSub,
              height: 1.4,
            ),
          ),
        ),
        Expanded(
          child: StreamBuilder<List<QueryDocumentSnapshot<Map<String, dynamic>>>>(
            stream: service.watchAdminConnectedDevices(),
            builder: (context, snapshot) {
              if (snapshot.connectionState == ConnectionState.waiting &&
                  !snapshot.hasData) {
                return const Center(child: CircularProgressIndicator());
              }
              final docs = snapshot.data ?? const [];
              if (docs.isEmpty) {
                return Center(
                  child: Text(
                    'No parent-connected devices yet.',
                    style: TextStyle(fontFamily: _bf, color: AppColors.textSub),
                  ),
                );
              }
              return ListView.separated(
                padding: const EdgeInsets.all(16),
                itemCount: docs.length,
                separatorBuilder: (_, __) => const SizedBox(height: 12),
                itemBuilder: (context, index) {
                  final data = docs[index].data();
                  final status = (data['registrationStatus'] ?? 'active')
                      .toString()
                      .toLowerCase();
                  final when = ManilaTime.formatAny(
                    data['updatedAt'] ??
                        data['approvedAt'] ??
                        data['assignedAt'] ??
                        data['submittedAt'],
                  );

                  return Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: AppColors.white,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: AppColors.border),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Text(
                                'PARENT DEVICE',
                                style: TextStyle(
                                  fontFamily: _bf,
                                  fontSize: 10,
                                  letterSpacing: 1.5,
                                  color: AppColors.gold,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 3,
                              ),
                              decoration: BoxDecoration(
                                color: AppColors.green.withValues(alpha: 0.1),
                                borderRadius: BorderRadius.circular(99),
                                border: Border.all(
                                  color: AppColors.gold.withValues(alpha: 0.35),
                                ),
                              ),
                              child: Text(
                                status.toUpperCase(),
                                style: const TextStyle(
                                  fontFamily: _bf,
                                  fontSize: 9,
                                  letterSpacing: 1,
                                  color: AppColors.green,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          (data['deviceName'] ?? 'Device').toString(),
                          style: const TextStyle(
                            fontFamily: _hf,
                            fontSize: 20,
                            color: AppColors.green,
                          ),
                        ),
                        const SizedBox(height: 8),
                        _row('Parent', (data['parentName'] ?? '—').toString()),
                        _row('Email', (data['parentEmail'] ?? '—').toString()),
                        _row(
                          'Parent UID',
                          (data['parentUid'] ?? '—').toString(),
                        ),
                        _row(
                          'Child',
                          (data['childName'] ?? data['studentName'] ?? '—')
                              .toString(),
                        ),
                        _row('Device ID', (data['deviceId'] ?? '—').toString()),
                        _row(
                          'Nickname',
                          (data['deviceName'] ?? '—').toString(),
                        ),
                        _row(
                          'SOS primary',
                          _maskGuardian(
                            (data['guardianName'] ?? '').toString(),
                            (data['guardianMobileNumber'] ??
                                    data['primaryEmergencyMobile'] ??
                                    data['parentPhoneNumber'] ??
                                    '')
                                .toString(),
                          ),
                        ),
                        _row(
                          'SOS secondary',
                          _maskPhoneOnly(
                            (data['secondaryGuardianMobileNumber'] ??
                                    data['secondaryEmergencyMobile'] ??
                                    '')
                                .toString(),
                          ),
                        ),
                        _row(
                          'SOS SMS',
                          (data['isEmergencyContactActive'] == true ||
                                  ((data['guardianMobileNumber'] ??
                                              data['primaryEmergencyMobile'] ??
                                              data['parentPhoneNumber'] ??
                                              '')
                                          .toString()
                                          .trim()
                                          .isNotEmpty))
                              ? 'Configured (emergency only)'
                              : 'Missing — parent must set',
                        ),
                        _row('Last update', when),
                      ],
                    ),
                  );
                },
              );
            },
          ),
        ),
      ],
    );
  }

  String _maskGuardian(String name, String phone) {
    final p = phone.trim();
    if (p.isEmpty) return 'Not set';
    final masked = p.length >= 7
        ? '${p.substring(0, 4)}****${p.substring(p.length - 3)}'
        : '****';
    final n = name.trim();
    return n.isEmpty ? masked : '$n · $masked';
  }

  String _maskPhoneOnly(String phone) {
    final p = phone.trim();
    if (p.isEmpty) return 'None';
    return p.length >= 7
        ? '${p.substring(0, 4)}****${p.substring(p.length - 3)}'
        : '****';
  }

  Widget _row(String k, String v) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 100,
            child: Text(
              k,
              style: TextStyle(
                fontFamily: _bf,
                fontSize: 11,
                color: AppColors.textSub,
              ),
            ),
          ),
          Expanded(
            child: Text(
              v,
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
}
