import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import '../models/guardian_contact.dart';
import '../models/managed_device.dart';
import '../services/parent_device_service.dart';
import '../theme/app_colors_bridge.dart';
import '../utils/manila_time.dart';
import 'location_history_page.dart';

/// CCTV-style multi-device manager for parents.
class MyDevicesPage extends StatefulWidget {
  const MyDevicesPage({
    super.key,
    required this.parentUid,
    required this.parentName,
    required this.parentPhone,
    this.parentEmail = '',
    this.linkedStudents = const [],
    this.onTrackChild,
    this.onTrackDevice,
    this.onOpenHistory,
    this.embedded = false,
  });

  final String parentUid;
  final String parentName;
  final String parentPhone;
  final String parentEmail;
  /// Legacy optional list — parent-only mode no longer requires student accounts.
  final List<LinkedChildOption> linkedStudents;
  final Future<void> Function(String studentUid)? onTrackChild;
  final Future<void> Function(ManagedDevice device)? onTrackDevice;
  final Future<void> Function(ManagedDevice device)? onOpenHistory;
  final bool embedded;

  @override
  State<MyDevicesPage> createState() => _MyDevicesPageState();
}

class LinkedChildOption {
  const LinkedChildOption({
    required this.uid,
    required this.name,
    this.phone = '',
  });

  final String uid;
  final String name;
  final String phone;
}

class _MyDevicesPageState extends State<MyDevicesPage> {
  static const _bf = 'JosefinSans';
  static const _hf = 'CormorantGaramond';

  final _service = ParentDeviceService();
  String? _busyDeviceId;
  late Stream<List<ManagedDevice>> _devicesStream;
  int _streamEpoch = 0;

  @override
  void initState() {
    super.initState();
    _devicesStream = _service.watchParentDevices(widget.parentUid);
  }

  @override
  void didUpdateWidget(covariant MyDevicesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.parentUid != widget.parentUid) {
      _restartDeviceStream();
    }
  }

  void _restartDeviceStream() {
    setState(() {
      _streamEpoch++;
      _devicesStream = _service.watchParentDevices(widget.parentUid);
    });
  }

  Future<void> _refreshDeviceList() async {
    setState(() => _busyDeviceId = '__refresh__');
    try {
      final devices = await _service.repairAndListParentDevices(widget.parentUid);
      _restartDeviceStream();
      if (devices.isEmpty) {
        _snack(
          'No devices found for this account yet. Tap Add device to register one.',
          error: true,
        );
      } else {
        _snack('Found ${devices.length} device(s) on your account.');
      }
    } catch (e) {
      _snack(e.toString().replaceFirst('Bad state: ', ''), error: true);
    } finally {
      if (mounted) setState(() => _busyDeviceId = null);
    }
  }

  void _snack(String message, {bool error = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message, style: const TextStyle(fontFamily: _bf)),
        backgroundColor: error ? Colors.red.shade700 : AppColors.green,
      ),
    );
  }

  Future<void> _openAddDevice() async {
    final result = await showModalBottomSheet<_PairFormResult>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => const _PairDeviceSheet(),
    );
    if (result == null) return;

    setState(() => _busyDeviceId = result.deviceId);
    try {
      await _service.submitRegistrationRequest(
        parentUid: widget.parentUid,
        parentName: widget.parentName,
        parentEmail: widget.parentEmail,
        parentPhone: widget.parentPhone,
        rawDeviceId: result.deviceId,
        childName: result.studentName,
        deviceNickname: result.nickname,
        guardianName: result.guardianName,
        guardianMobileNumber: result.guardianMobile,
        secondaryGuardianMobileNumber: result.secondaryGuardianMobile,
      );
      _restartDeviceStream();
      _snack(
        'Device is on your account. It should appear in My Devices now.',
      );
    } catch (e) {
      _snack(e.toString().replaceFirst('Bad state: ', ''), error: true);
    } finally {
      if (mounted) setState(() => _busyDeviceId = null);
    }
  }

  Future<void> _rename(ManagedDevice device) async {
    final ctrl = TextEditingController(text: device.deviceName);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.white,
        title: const Text('Rename device', style: TextStyle(fontFamily: _hf)),
        content: TextField(
          controller: ctrl,
          decoration: const InputDecoration(
            labelText: 'Nickname',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.green),
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty || name == device.deviceName) return;
    try {
      await _service.renameDevice(
        parentUid: widget.parentUid,
        deviceId: device.deviceId,
        newName: name,
      );
      _snack('Device renamed.');
    } catch (e) {
      _snack('$e', error: true);
    }
  }

  Future<void> _reassign(ManagedDevice device) async {
    final ctrl = TextEditingController(text: device.studentName);
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.white,
        title: const Text('Child name', style: TextStyle(fontFamily: _hf)),
        content: TextField(
          controller: ctrl,
          decoration: const InputDecoration(
            labelText: 'Child name',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.green),
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty) return;
    try {
      await _service.updateChildName(
        parentUid: widget.parentUid,
        deviceId: device.deviceId,
        childName: name,
      );
      _snack('Child name updated.');
    } catch (e) {
      _snack('$e', error: true);
    }
  }

  Future<void> _editGuardian(ManagedDevice device) async {
    // Seed from devices/{id} — same doc ESP32 + My Devices use.
    ManagedDevice latest = device;
    setState(() => _busyDeviceId = device.deviceId);
    try {
      final fresh = await _service.loadDeviceSosConfig(
        parentUid: widget.parentUid,
        deviceId: device.deviceId,
      );
      if (fresh != null) latest = fresh;
    } catch (_) {
      // Fall back to streamed card values if the one-shot read fails.
    } finally {
      if (mounted) setState(() => _busyDeviceId = null);
    }

    final nameCtrl = TextEditingController(text: latest.guardianName);
    final phoneCtrl =
        TextEditingController(text: latest.guardianMobileNumber);
    final secondaryCtrl =
        TextEditingController(text: latest.secondaryGuardianMobileNumber);

    final savedOk = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        var saving = false;
        String? formError;
        return StatefulBuilder(
          builder: (context, setDialogState) {
            Future<void> onSave() async {
              if (saving) return;
              // Capture live field values BEFORE closing (web can clear
              // controllers when the dialog TextFields dispose).
              final name = nameCtrl.text.trim();
              final primary = phoneCtrl.text.trim();
              final secondary = secondaryCtrl.text.trim();

              final primaryErr = GuardianPhone.validationError(primary);
              if (primaryErr != null) {
                setDialogState(() => formError = primaryErr);
                return;
              }
              if (secondary.isNotEmpty) {
                final secondaryErr = GuardianPhone.validationError(secondary);
                if (secondaryErr != null) {
                  setDialogState(() => formError = 'Secondary: $secondaryErr');
                  return;
                }
                if (GuardianPhone.normalize(secondary) ==
                    GuardianPhone.normalize(primary)) {
                  setDialogState(
                    () => formError =
                        'Secondary SOS number must differ from the primary number.',
                  );
                  return;
                }
              }

              setDialogState(() {
                saving = true;
                formError = null;
              });
              try {
                await _service.updateEmergencyContact(
                  parentUid: widget.parentUid,
                  deviceId: device.deviceId,
                  guardianName: name,
                  guardianMobileNumber: primary,
                  secondaryGuardianMobileNumber: secondary,
                );
                if (ctx.mounted) Navigator.pop(ctx, true);
              } catch (e) {
                setDialogState(() {
                  saving = false;
                  formError =
                      e.toString().replaceFirst('Bad state: ', '');
                });
              }
            }

            return AlertDialog(
              backgroundColor: AppColors.white,
              title: const Text(
                'SOS SMS recipients',
                style: TextStyle(fontFamily: _hf),
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'These mobile numbers will only receive emergency SOS/HELP '
                      'text messages from ${latest.deviceName}. They will not receive '
                      'regular GPS updates or routine notifications.',
                      style: TextStyle(
                        fontFamily: _bf,
                        fontSize: 12,
                        color: AppColors.textSub,
                        height: 1.35,
                      ),
                    ),
                    if (latest.configurationVersion > 0) ...[
                      const SizedBox(height: 8),
                      Text(
                        'Current config: ${latest.sosSyncLabel}'
                        ' (v${latest.configurationVersion})'
                        '${latest.appliedConfigurationVersion > 0 ? ' · device applied v${latest.appliedConfigurationVersion}' : ''}',
                        style: TextStyle(
                          fontFamily: _bf,
                          fontSize: 11,
                          color: AppColors.textSub,
                        ),
                      ),
                    ],
                    const SizedBox(height: 12),
                    TextField(
                      controller: nameCtrl,
                      enabled: !saving,
                      textCapitalization: TextCapitalization.words,
                      decoration: const InputDecoration(
                        labelText: 'Guardian name',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: phoneCtrl,
                      enabled: !saving,
                      keyboardType: TextInputType.phone,
                      decoration: const InputDecoration(
                        labelText: 'Guardian Mobile (Primary SOS SMS)',
                        helperText:
                            'Primary number that receives SOS/HELP SMS from this device.',
                        hintText: '09XXXXXXXXX or +639…',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: secondaryCtrl,
                      enabled: !saving,
                      keyboardType: TextInputType.phone,
                      decoration: const InputDecoration(
                        labelText: 'Secondary Mobile (Optional SOS SMS)',
                        helperText:
                            'Optional additional number that also receives SOS/HELP SMS.',
                        hintText: 'Leave blank to remove',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    if (formError != null) ...[
                      const SizedBox(height: 10),
                      Text(
                        formError!,
                        style: TextStyle(
                          fontFamily: _bf,
                          fontSize: 12,
                          color: Colors.red.shade700,
                        ),
                      ),
                    ],
                    if (saving) ...[
                      const SizedBox(height: 12),
                      const LinearProgressIndicator(),
                    ],
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: saving ? null : () => Navigator.pop(ctx, false),
                  child: const Text('Cancel'),
                ),
                FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.green,
                  ),
                  onPressed: saving ? null : onSave,
                  child: Text(saving ? 'Saving…' : 'Save'),
                ),
              ],
            );
          },
        );
      },
    );

    nameCtrl.dispose();
    phoneCtrl.dispose();
    secondaryCtrl.dispose();

    if (savedOk != true || !mounted) return;
    _restartDeviceStream();
    _snack(
      'SOS SMS recipients saved. Status is PENDING until the device '
      'pulls the new numbers (online heartbeat / CFGSYNC). '
      'No firmware re-upload needed.',
    );
  }

  Future<void> _refreshPresence(ManagedDevice device) async {
    setState(() => _busyDeviceId = device.deviceId);
    try {
      await _service.refreshDevicePresence(
        parentUid: widget.parentUid,
        deviceId: device.deviceId,
      );
      // LBS tower pins are often kilometers off — replace with this phone's GPS
      // when parent and device are together (or whenever LBS is the only fix).
      final src = device.locationSource.trim().toLowerCase();
      final needsExactGps = !device.hasGpsFix ||
          src.contains('lbs') ||
          src.contains('cell') ||
          src == 'none' ||
          src == 'last_known' ||
          src.isEmpty;
      if (needsExactGps) {
        final pin = await _service.pinExactPhoneGps(
          parentUid: widget.parentUid,
          deviceId: device.deviceId,
        );
        _snack(
          'Online + exact GPS set '
          '(${pin.lat.toStringAsFixed(5)}, ${pin.lng.toStringAsFixed(5)} '
          '±${pin.accuracyMeters.round()}m).',
        );
      } else {
        _snack('Status refreshed — device should show Online.');
      }
    } catch (e) {
      _snack(e.toString().replaceFirst('Bad state: ', ''), error: true);
    } finally {
      if (mounted) setState(() => _busyDeviceId = null);
    }
  }

  Future<void> _fixExactGps(ManagedDevice device) async {
    setState(() => _busyDeviceId = device.deviceId);
    try {
      final pin = await _service.pinExactPhoneGps(
        parentUid: widget.parentUid,
        deviceId: device.deviceId,
      );
      _snack(
        'Pinned to your GPS '
        '(${pin.lat.toStringAsFixed(5)}, ${pin.lng.toStringAsFixed(5)} '
        '±${pin.accuracyMeters.round()}m).',
      );
    } catch (e) {
      _snack(e.toString().replaceFirst('Bad state: ', ''), error: true);
    } finally {
      if (mounted) setState(() => _busyDeviceId = null);
    }
  }

  Future<void> _unpair(ManagedDevice device) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: AppColors.white,
        title: const Text('Remove device?', style: TextStyle(fontFamily: _hf)),
        content: Text(
          'Remove "${device.deviceName}" from your parent account?\n\n'
          'You will lose live tracking for this device. '
          'Emergency history and GPS records are preserved.',
          style: const TextStyle(fontFamily: _bf, height: 1.4),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red.shade700),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    setState(() => _busyDeviceId = device.deviceId);
    try {
      await _service.requestRemoval(
        parentUid: widget.parentUid,
        deviceId: device.deviceId,
      );
      _snack('Device removed from your account.');
    } catch (e) {
      _snack('$e', error: true);
    } finally {
      if (mounted) setState(() => _busyDeviceId = null);
    }
  }

  Future<void> _showAlerts(ManagedDevice device) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return DraggableScrollableSheet(
          initialChildSize: 0.65,
          minChildSize: 0.4,
          maxChildSize: 0.92,
          builder: (_, scrollController) {
            return Container(
              decoration: BoxDecoration(
                color: AppColors.offWhite,
                borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
              ),
              child: Column(
                children: [
                  const SizedBox(height: 10),
                  Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: AppColors.border,
                      borderRadius: BorderRadius.circular(99),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
                    child: Text(
                      'Alerts · ${device.deviceName}',
                      style: const TextStyle(
                        fontFamily: _hf,
                        fontSize: 22,
                        color: AppColors.green,
                      ),
                    ),
                  ),
                  Expanded(
                    child: StreamBuilder<
                        List<QueryDocumentSnapshot<Map<String, dynamic>>>>(
                      stream: _service.watchDeviceAlerts(device.deviceId),
                      builder: (context, snapshot) {
                        if (!snapshot.hasData) {
                          return const Center(child: CircularProgressIndicator());
                        }
                        final docs = snapshot.data!;
                        if (docs.isEmpty) {
                          return Center(
                            child: Text(
                              'No emergency alerts for this device.',
                              style: TextStyle(
                                fontFamily: _bf,
                                color: AppColors.textSub,
                              ),
                            ),
                          );
                        }
                        return ListView.separated(
                          controller: scrollController,
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                          itemCount: docs.length,
                          separatorBuilder: (_, __) => const SizedBox(height: 8),
                          itemBuilder: (context, i) {
                            final data = docs[i].data();
                            final type = (data['type'] ?? 'alert').toString();
                            final status = (data['status'] ?? '').toString();
                            final ts = data['timestamp'];
                            final when = ts is Timestamp
                                ? ManilaTime.formatDateTime(ts.toDate().toUtc())
                                : 'Unknown time';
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
                                    type.toUpperCase(),
                                    style: const TextStyle(
                                      fontFamily: _bf,
                                      fontWeight: FontWeight.w700,
                                      color: AppColors.green,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    'Status: $status',
                                    style: TextStyle(
                                      fontFamily: _bf,
                                      color: AppColors.textSub,
                                      fontSize: 12,
                                    ),
                                  ),
                                  Text(
                                    when,
                                    style: TextStyle(
                                      fontFamily: _bf,
                                      color: AppColors.textSub,
                                      fontSize: 12,
                                    ),
                                  ),
                                ],
                              ),
                            );
                          },
                        );
                      },
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final body = StreamBuilder<List<ManagedDevice>>(
      key: ValueKey('devices-$_streamEpoch-${widget.parentUid}'),
      stream: _devicesStream,
      builder: (context, snapshot) {
        if (snapshot.hasError) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                'Could not load devices:\n${snapshot.error}',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontFamily: _bf,
                  color: Colors.red.shade700,
                  height: 1.4,
                ),
              ),
            ),
          );
        }
        if (snapshot.connectionState == ConnectionState.waiting &&
            !snapshot.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        final devices = snapshot.data ?? const <ManagedDevice>[];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text(
                    'MY DEVICES',
                    style: TextStyle(
                      fontFamily: _bf,
                      fontSize: 11,
                      letterSpacing: 2.4,
                      color: AppColors.gold,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                TextButton(
                  onPressed:
                      _busyDeviceId != null ? null : _refreshDeviceList,
                  child: const Text(
                    'Refresh',
                    style: TextStyle(fontFamily: _bf),
                  ),
                ),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    backgroundColor: AppColors.green,
                    foregroundColor: AppColors.goldLt,
                  ),
                  onPressed: _busyDeviceId != null ? null : _openAddDevice,
                  icon: const Icon(Icons.add_rounded, size: 18),
                  label: const Text(
                    'Add device',
                    style: TextStyle(fontFamily: _bf),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'Register trackers yourself with each Device ID. Assign a student '
              'name, nickname, and SOS/HELP SMS recipients per device — '
              'those numbers only get emergency texts, not routine GPS updates.',
              style: TextStyle(
                fontFamily: _bf,
                fontSize: 12,
                color: AppColors.textSub,
                height: 1.35,
              ),
            ),
            const SizedBox(height: 14),
            if (devices.isEmpty)
              Expanded(
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          'No devices yet.\nTap Add device to register a Safewalk tracker with a Device ID.\n\n'
                          'If you already registered one, tap Refresh.',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontFamily: _bf,
                            color: AppColors.textSub,
                            height: 1.4,
                          ),
                        ),
                        const SizedBox(height: 16),
                        FilledButton(
                          style: FilledButton.styleFrom(
                            backgroundColor: AppColors.green,
                            foregroundColor: AppColors.goldLt,
                          ),
                          onPressed: _busyDeviceId != null
                              ? null
                              : _refreshDeviceList,
                          child: const Text(
                            'Refresh list',
                            style: TextStyle(fontFamily: _bf),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else
              Expanded(
                child: ListView.separated(
                  itemCount: devices.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 12),
                  itemBuilder: (context, index) {
                    final device = devices[index];
                    final busy = _busyDeviceId == device.deviceId;
                    final status = device.registrationStatus.toLowerCase();
                    final canTrack = status == 'active' || status == 'approved';
                    return _DeviceCard(
                      device: device,
                      busy: busy,
                      onTrack: !canTrack
                          ? null
                          : () async {
                              if (widget.onTrackDevice != null) {
                                await widget.onTrackDevice!(device);
                              } else {
                                await widget.onTrackChild
                                    ?.call('device:${device.deviceId}');
                              }
                            },
                      onHistory: !canTrack
                          ? null
                          : () async {
                              if (widget.onOpenHistory != null) {
                                await widget.onOpenHistory!(device);
                              } else {
                                if (!mounted) return;
                                await Navigator.of(context).push(
                                  MaterialPageRoute<void>(
                                    builder: (_) => LocationHistoryPage(
                                      parentUid: widget.parentUid,
                                      initialDevice: device,
                                    ),
                                  ),
                                );
                              }
                            },
                      onRefreshStatus:
                          canTrack ? () => _refreshPresence(device) : null,
                      onFixGps: canTrack ? () => _fixExactGps(device) : null,
                      onRename: () => _rename(device),
                      onAssignChild: canTrack ? () => _reassign(device) : null,
                      onEditGuardian:
                          canTrack ? () => _editGuardian(device) : null,
                      onAlerts: () => _showAlerts(device),
                      onUnpair: () => _unpair(device),
                    );
                  },
                ),
              ),
          ],
        );
      },
    );

    if (widget.embedded) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
        child: body,
      );
    }

    return Scaffold(
      backgroundColor: AppColors.offWhite,
      appBar: AppBar(
        title: const Text('My Devices'),
        backgroundColor: AppColors.white,
        foregroundColor: AppColors.green,
      ),
      body: SafeArea(child: body),
    );
  }
}

class _DeviceCard extends StatelessWidget {
  const _DeviceCard({
    required this.device,
    required this.busy,
    this.onTrack,
    this.onHistory,
    this.onRefreshStatus,
    this.onFixGps,
    required this.onRename,
    this.onAssignChild,
    this.onEditGuardian,
    required this.onAlerts,
    required this.onUnpair,
  });

  final ManagedDevice device;
  final bool busy;
  final VoidCallback? onTrack;
  final VoidCallback? onHistory;
  final VoidCallback? onRefreshStatus;
  final VoidCallback? onFixGps;
  final VoidCallback onRename;
  final VoidCallback? onAssignChild;
  final VoidCallback? onEditGuardian;
  final VoidCallback onAlerts;
  final VoidCallback onUnpair;

  String _maskPhone(String phone) {
    final p = phone.trim();
    if (p.isEmpty) return '';
    return p.length >= 7
        ? '${p.substring(0, 4)}****${p.substring(p.length - 3)}'
        : p;
  }

  String get _guardianLabel {
    final phone = device.guardianMobileNumber.trim();
    if (phone.isEmpty) return 'Not set — tap Contact';
    final name = device.guardianName.trim();
    final primary = _maskPhone(phone);
    final secondary = _maskPhone(device.secondaryGuardianMobileNumber);
    final who = name.isEmpty ? primary : '$name · $primary';
    if (secondary.isEmpty) return '$who (primary SOS)';
    return '$who + $secondary (SOS)';
  }

  static const _bf = 'JosefinSans';

  @override
  Widget build(BuildContext context) {
    final online = device.isOnline;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: AppColors.white,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppColors.border),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 42,
                height: 42,
                decoration: BoxDecoration(
                  color: AppColors.green,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: AppColors.gold, width: 0.8),
                ),
                child: const Icon(Icons.videocam_outlined, color: AppColors.goldLt),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      device.deviceName,
                      style: const TextStyle(
                        fontFamily: _bf,
                        fontWeight: FontWeight.w700,
                        color: AppColors.green,
                        fontSize: 15,
                      ),
                    ),
                    Text(
                      device.studentName,
                      style: TextStyle(
                        fontFamily: _bf,
                        color: AppColors.textSub,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: online ? const Color(0xFFEAF7F0) : AppColors.cream,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      device.connectionLabel,
                      style: TextStyle(
                        fontFamily: _bf,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: online ? const Color(0xFF0E5B3C) : AppColors.textSub,
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    device.registrationStatus.toUpperCase(),
                    style: TextStyle(
                      fontFamily: _bf,
                      fontSize: 9,
                      letterSpacing: 0.8,
                      color: AppColors.textSub,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
            ],
          ),
          const SizedBox(height: 12),
          _kv('Device ID', device.deviceId),
          _kv('Student', device.studentName),
          _kv(
            'Last communication',
            device.lastSeen == null
                ? 'Never'
                : ManilaTime.formatDateTime(device.lastSeen!.toUtc()),
          ),
          _kv(
            'Last GPS',
            device.lastGpsUpdate == null
                ? '—'
                : ManilaTime.formatDateTime(device.lastGpsUpdate!.toUtc()),
          ),
          _kv('GPS status', device.gpsLabel),
          _kv(
            'Coordinates',
            device.hasGpsFix
                ? '${device.latitude!.toStringAsFixed(6)}, ${device.longitude!.toStringAsFixed(6)}'
                : 'No valid fix',
          ),
          _kv('Registration', device.registrationStatus),
          _kv('SOS SMS recipients', _guardianLabel),
          _kv(
            'Primary guardian',
            _maskPhone(device.guardianMobileNumber).isEmpty
                ? 'Not set'
                : '${device.guardianName.isEmpty ? 'Guardian' : device.guardianName} · ${_maskPhone(device.guardianMobileNumber)}',
          ),
          _kv(
            'Secondary guardian',
            _maskPhone(device.secondaryGuardianMobileNumber).isEmpty
                ? 'None'
                : _maskPhone(device.secondaryGuardianMobileNumber),
          ),
          _kv(
            'SOS config status',
            () {
              final base = device.sosSyncLabel;
              if (device.configurationVersion <= 0) return base;
              final applied = device.appliedConfigurationVersion > 0
                  ? ' · applied v${device.appliedConfigurationVersion}'
                  : '';
              return '$base (v${device.configurationVersion}$applied)';
            }(),
          ),
          if (device.batteryPercent != null)
            _kv('Battery', '${device.batteryPercent!.round()}%'),
          const SizedBox(height: 10),
          if (busy)
            const LinearProgressIndicator()
          else
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: [
                if (onTrack != null)
                  TextButton.icon(
                    onPressed: onTrack,
                    icon: const Icon(Icons.map_outlined, size: 16),
                    label: const Text('Track', style: TextStyle(fontFamily: _bf)),
                  ),
                if (onHistory != null)
                  TextButton.icon(
                    onPressed: onHistory,
                    icon: const Icon(Icons.route_outlined, size: 16),
                    label: const Text(
                      'History',
                      style: TextStyle(fontFamily: _bf),
                    ),
                  ),
                if (onRefreshStatus != null)
                  TextButton.icon(
                    onPressed: onRefreshStatus,
                    icon: const Icon(Icons.wifi_tethering_rounded, size: 16),
                    label: const Text(
                      'Refresh status',
                      style: TextStyle(fontFamily: _bf),
                    ),
                  ),
                if (onFixGps != null)
                  TextButton.icon(
                    onPressed: onFixGps,
                    icon: const Icon(Icons.my_location, size: 16),
                    label: const Text(
                      'Use my GPS',
                      style: TextStyle(fontFamily: _bf),
                    ),
                  ),
                TextButton.icon(
                  onPressed: onRename,
                  icon: const Icon(Icons.edit_outlined, size: 16),
                  label: const Text('Rename', style: TextStyle(fontFamily: _bf)),
                ),
                if (onAssignChild != null)
                  TextButton.icon(
                    onPressed: onAssignChild,
                    icon: const Icon(Icons.child_care_outlined, size: 16),
                    label: const Text('Child', style: TextStyle(fontFamily: _bf)),
                  ),
                if (onEditGuardian != null)
                  TextButton.icon(
                    onPressed: onEditGuardian,
                    icon: const Icon(Icons.contact_phone_outlined, size: 16),
                    label: const Text(
                      'SOS SMS',
                      style: TextStyle(fontFamily: _bf),
                    ),
                  ),
                TextButton.icon(
                  onPressed: onAlerts,
                  icon: const Icon(Icons.notification_important_outlined, size: 16),
                  label: const Text('Alerts', style: TextStyle(fontFamily: _bf)),
                ),
                TextButton.icon(
                  onPressed: onUnpair,
                  icon: Icon(Icons.link_off, size: 16, color: Colors.red.shade700),
                  label: Text(
                    'Unpair',
                    style: TextStyle(fontFamily: _bf, color: Colors.red.shade700),
                  ),
                ),
              ],
            ),
        ],
      ),
    );
  }

  Widget _kv(String k, String v) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 130,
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

class _PairFormResult {
  const _PairFormResult({
    required this.deviceId,
    required this.nickname,
    required this.studentName,
    required this.guardianName,
    required this.guardianMobile,
    this.secondaryGuardianMobile = '',
  });

  final String deviceId;
  final String nickname;
  final String studentName;
  final String guardianName;
  final String guardianMobile;
  final String secondaryGuardianMobile;
}

class _PairDeviceSheet extends StatefulWidget {
  const _PairDeviceSheet();

  @override
  State<_PairDeviceSheet> createState() => _PairDeviceSheetState();
}

class _PairDeviceSheetState extends State<_PairDeviceSheet> {
  static const _bf = 'JosefinSans';
  static const _hf = 'CormorantGaramond';

  final _idCtrl = TextEditingController();
  final _nickCtrl = TextEditingController();
  final _childCtrl = TextEditingController();
  final _guardianNameCtrl = TextEditingController();
  final _guardianPhoneCtrl = TextEditingController();
  final _secondaryPhoneCtrl = TextEditingController();
  bool _scanning = false;

  @override
  void dispose() {
    _idCtrl.dispose();
    _nickCtrl.dispose();
    _childCtrl.dispose();
    _guardianNameCtrl.dispose();
    _guardianPhoneCtrl.dispose();
    _secondaryPhoneCtrl.dispose();
    super.dispose();
  }

  Future<void> _scanQr() async {
    if (kIsWeb) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Camera QR scan is unavailable on web. Paste the QR text or enter the Device ID.',
          ),
        ),
      );
      return;
    }
    final scanned = await Navigator.of(context).push<String>(
      MaterialPageRoute(builder: (_) => const _QrScanPage()),
    );
    if (scanned == null || scanned.trim().isEmpty) return;
    final payload = DevicePairingPayload.parse(scanned);
    setState(() {
      _idCtrl.text = payload?.deviceId ?? scanned.trim();
      if (_nickCtrl.text.trim().isEmpty && payload != null) {
        _nickCtrl.text = payload.deviceId;
      }
    });
  }

  void _submit() {
    final payload = DevicePairingPayload.parse(_idCtrl.text);
    if (payload == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Enter a valid Device ID or QR payload.')),
      );
      return;
    }
    final child = _childCtrl.text.trim();
    if (child.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Enter the child\'s name.')),
      );
      return;
    }
    final guardianPhone = _guardianPhoneCtrl.text.trim();
    if (!GuardianPhone.isValid(guardianPhone)) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(GuardianPhone.invalidMessage)),
      );
      return;
    }
    final secondary = _secondaryPhoneCtrl.text.trim();
    if (secondary.isNotEmpty && !GuardianPhone.isValid(secondary)) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Secondary ${GuardianPhone.invalidMessage}')),
      );
      return;
    }
    final nick = _nickCtrl.text.trim().isEmpty
        ? payload.deviceId
        : _nickCtrl.text.trim();
    final gName = _guardianNameCtrl.text.trim().isEmpty
        ? 'Guardian'
        : _guardianNameCtrl.text.trim();
    Navigator.pop(
      context,
      _PairFormResult(
        deviceId: payload.deviceId,
        nickname: nick,
        studentName: child,
        guardianName: gName,
        guardianMobile: guardianPhone,
        secondaryGuardianMobile: secondary,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.of(context).viewInsets.bottom;
    return Container(
      margin: EdgeInsets.only(bottom: bottom),
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
      decoration: BoxDecoration(
        color: AppColors.offWhite,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                  color: AppColors.border,
                  borderRadius: BorderRadius.circular(99),
                ),
              ),
            ),
            const SizedBox(height: 14),
            const Text(
              'Register Safewalk device',
              style: TextStyle(
                fontFamily: _hf,
                fontSize: 24,
                color: AppColors.green,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Scan the sticker QR or enter the unique Device ID printed on '
              'your ESP32. You register and manage devices here — admins only monitor.',
              style: TextStyle(
                fontFamily: _bf,
                fontSize: 12,
                color: AppColors.textSub,
                height: 1.35,
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _idCtrl,
              decoration: InputDecoration(
                labelText: 'Device ID / QR Payload',
                border: const OutlineInputBorder(),
                suffixIcon: IconButton(
                  tooltip: 'Scan QR',
                  onPressed: _scanning ? null : () async {
                    setState(() => _scanning = true);
                    try {
                      await _scanQr();
                    } finally {
                      if (mounted) setState(() => _scanning = false);
                    }
                  },
                  icon: const Icon(Icons.qr_code_scanner_rounded),
                ),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _nickCtrl,
              decoration: const InputDecoration(
                labelText: 'Device Nickname',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _childCtrl,
              decoration: const InputDecoration(
                labelText: 'Child / Student Name',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _guardianNameCtrl,
              decoration: const InputDecoration(
                labelText: 'Guardian Name',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _guardianPhoneCtrl,
              keyboardType: TextInputType.phone,
              decoration: const InputDecoration(
                labelText: 'Guardian Mobile (Primary SOS SMS Recipient)',
                helperText:
                    'Primary mobile number that receives SOS/HELP SMS messages when this device triggers an emergency.',
                hintText: '09XXXXXXXXX or +639…',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _secondaryPhoneCtrl,
              keyboardType: TextInputType.phone,
              decoration: const InputDecoration(
                labelText: 'Secondary Mobile (Optional SOS SMS Recipient)',
                helperText:
                    'Optional additional mobile number that also receives SOS/HELP SMS messages when this device triggers an emergency.',
                hintText: 'Optional',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.cream,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: AppColors.border),
              ),
              child: Text(
                'These mobile numbers will only receive emergency SOS/HELP '
                'text messages from this device. They will not receive regular '
                'GPS updates or routine notifications.',
                style: TextStyle(
                  fontFamily: _bf,
                  fontSize: 12,
                  color: AppColors.textSub,
                  height: 1.4,
                ),
              ),
            ),
            const SizedBox(height: 18),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                style: FilledButton.styleFrom(backgroundColor: AppColors.green),
                onPressed: _submit,
                child: const Text(
                  'Connect Device',
                  style: TextStyle(fontFamily: _bf, fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _QrScanPage extends StatefulWidget {
  const _QrScanPage();

  @override
  State<_QrScanPage> createState() => _QrScanPageState();
}

class _QrScanPageState extends State<_QrScanPage> {
  bool _handled = false;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Scan device QR')),
      body: MobileScanner(
        onDetect: (capture) {
          if (_handled) return;
          final barcodes = capture.barcodes;
          if (barcodes.isEmpty) return;
          final raw = barcodes.first.rawValue;
          if (raw == null || raw.trim().isEmpty) return;
          _handled = true;
          Navigator.pop(context, raw.trim());
        },
      ),
    );
  }
}
