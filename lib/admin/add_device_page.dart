import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import '../login_dashboard/login_page.dart';

class AddDevicePage extends StatefulWidget {
  const AddDevicePage({super.key});

  @override
  State<AddDevicePage> createState() => _AddDevicePageState();
}

class _AddDevicePageState extends State<AddDevicePage> {
  final _deviceIdCtrl = TextEditingController();
  final _deviceNameCtrl = TextEditingController();
  final _phoneCtrl = TextEditingController();
  final _locationCtrl = TextEditingController();

  bool _isSaving = false;
  bool _isDetectingLocation = false;

  bool _isValidPhilippineMobile(String value) {
    // Philippine mobile only (normalized later to +639…).
    final regex = RegExp(r'^(09\d{9}|\+639\d{9}|639\d{9}|9\d{9})$');
    return regex.hasMatch(value);
  }

  Future<void> _detectCurrentLocation() async {
    setState(() => _isDetectingLocation = true);
    try {
      LocationPermission permission = await Geolocator.checkPermission();
      if (permission == LocationPermission.denied) {
        permission = await Geolocator.requestPermission();
      }
      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Location permission denied. Please allow location access in your browser or device settings.',
            ),
          ),
        );
        return;
      }

      Position position;
      try {
        position = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.high,
          timeLimit: const Duration(seconds: 15),
        );
      } catch (_) {
        position = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.medium,
          timeLimit: const Duration(seconds: 10),
        );
      }

      final label =
          '${position.latitude.toStringAsFixed(6)}, ${position.longitude.toStringAsFixed(6)}';
      _locationCtrl.text = label;

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Exact location detected: $label')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to detect location: $e')),
      );
    } finally {
      if (mounted) setState(() => _isDetectingLocation = false);
    }
  }

  Future<void> _saveDevice() async {
    final deviceId = _deviceIdCtrl.text.trim();
    final deviceName = _deviceNameCtrl.text.trim();
    final phone = _phoneCtrl.text.trim();
    final location = _locationCtrl.text.trim();

    if (deviceId.isEmpty ||
        deviceName.isEmpty ||
        phone.isEmpty ||
        location.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please complete all fields.')),
      );
      return;
    }

    if (!_isValidPhilippineMobile(phone)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Enter a valid Philippine mobile number like 09123456789'),
        ),
      );
      return;
    }

    if (!RegExp(r'^[A-Za-z0-9_\-]{4,64}$').hasMatch(deviceId)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'Device ID must be 4–64 characters (letters, numbers, _ or -).',
          ),
        ),
      );
      return;
    }

    setState(() => _isSaving = true);

    try {
      final devices = FirebaseFirestore.instance.collection('devices');
      final existing = await devices.doc(deviceId).get();
      if (existing.exists) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Device ID "$deviceId" is already registered. Choose a unique ID.',
            ),
          ),
        );
        return;
      }
      // Also reject if another doc already uses this deviceId field.
      final byField = await devices
          .where('deviceId', isEqualTo: deviceId)
          .limit(1)
          .get();
      if (byField.docs.isNotEmpty) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              'Device ID "$deviceId" already exists on another registry entry.',
            ),
          ),
        );
        return;
      }

      final parts = location.split(',');
      double? lat;
      double? lng;
      if (parts.length == 2) {
        lat = double.tryParse(parts[0].trim());
        lng = double.tryParse(parts[1].trim());
      }

      final deviceData = <String, dynamic>{
        'deviceId': deviceId,
        'deviceName': deviceName,
        'deviceType': 'esp32_safewalk',
        'phoneNumber': phone,
        'location': location,
        'status': 'active',
        'isActive': true,
        'pairingQrPayload': 'SAFEWALK:DEVICE:$deviceId',
        'createdAt': FieldValue.serverTimestamp(),
        'updatedAt': FieldValue.serverTimestamp(),
      };
      if (lat != null && lng != null) {
        // Never treat 0,0 as a valid seed location.
        if (!(lat.abs() < 0.0001 && lng.abs() < 0.0001)) {
          deviceData['latitude'] = lat;
          deviceData['longitude'] = lng;
          deviceData['coordinates'] = GeoPoint(lat, lng);
        }
      }

      await devices.doc(deviceId).set(deviceData);

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Device "$deviceId" registered successfully.')),
      );
      Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Failed to save device: $e')),
      );
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  @override
  void dispose() {
    _deviceIdCtrl.dispose();
    _deviceNameCtrl.dispose();
    _phoneCtrl.dispose();
    _locationCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.offWhite,
      appBar: AppBar(
        backgroundColor: AppColors.offWhite,
        elevation: 0,
        iconTheme: const IconThemeData(color: AppColors.green),
        title: Text(
          'Provision Device ID',
          style: TextStyle(color: AppColors.green),
        ),
      ),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: Container(
            width: 500,
            padding: const EdgeInsets.all(32),
            decoration: BoxDecoration(
              color: AppColors.white,
              border: Border.all(color: AppColors.border),
              boxShadow: [
                BoxShadow(
                  color: AppColors.shadow,
                  blurRadius: 30,
                  offset: Offset(0, 12),
                ),
              ],
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'OPTIONAL PROVISIONING',
                  style: TextStyle(
                    fontSize: 9,
                    letterSpacing: 5,
                    color: AppColors.gold.withOpacity(0.9),
                    fontWeight: FontWeight.w300,
                  ),
                ),
                const SizedBox(height: 10),
                const Text(
                  'Pre-create\nDevice ID',
                  style: TextStyle(
                    fontFamily: 'CormorantGaramond',
                    fontSize: 34,
                    fontWeight: FontWeight.w300,
                    height: 1.1,
                    color: AppColors.green,
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  'Parents register devices in the Parent App. Use this only to '
                  'pre-create an unused Device ID shell if needed.',
                  style: TextStyle(
                    fontFamily: 'JosefinSans',
                    fontSize: 12,
                    color: AppColors.textSub,
                    height: 1.35,
                  ),
                ),
                const SizedBox(height: 24),
                _AdminTextField(
                  label: 'DEVICE ID',
                  hint: 'SW-001',
                  controller: _deviceIdCtrl,
                ),
                const SizedBox(height: 20),
                _AdminTextField(
                  label: 'DEVICE NAME',
                  hint: 'Emergency Button 1',
                  controller: _deviceNameCtrl,
                ),
                const SizedBox(height: 20),
                _AdminTextField(
                  label: 'PHILIPPINE MOBILE NUMBER',
                  hint: '09123456789',
                  controller: _phoneCtrl,
                  keyboardType: TextInputType.phone,
                ),
                const SizedBox(height: 20),
                _AdminTextField(
                  label: 'LOCATION (COORDINATES OR ADDRESS)',
                  hint: 'e.g. 14.599512, 120.984210',
                  controller: _locationCtrl,
                  suffix: IconButton(
                    icon: _isDetectingLocation
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: AppColors.green,
                            ),
                          )
                        : const Icon(
                            Icons.my_location_rounded,
                            color: AppColors.green,
                            size: 20,
                          ),
                    tooltip: 'Detect Exact Device Location',
                    onPressed: _isDetectingLocation ? null : _detectCurrentLocation,
                  ),
                ),
                const SizedBox(height: 4),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    onPressed: _isDetectingLocation ? null : _detectCurrentLocation,
                    icon: const Icon(
                      Icons.my_location,
                      size: 14,
                      color: AppColors.green,
                    ),
                    label: const Text(
                      'Detect Current Location',
                      style: TextStyle(
                        fontSize: 11,
                        color: AppColors.green,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 20),
                SizedBox(
                  width: double.infinity,
                  height: 50,
                  child: ElevatedButton(
                    onPressed: _isSaving ? null : _saveDevice,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.green,
                      foregroundColor: AppColors.goldLt,
                      shape: RoundedRectangleBorder(
                        side: const BorderSide(color: AppColors.gold),
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                    child: _isSaving
                        ? const CircularProgressIndicator()
                        : const Text(
                            'SAVE DEVICE',
                            style: TextStyle(letterSpacing: 3),
                          ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _AdminTextField extends StatelessWidget {
  final String label;
  final String hint;
  final TextEditingController controller;
  final TextInputType keyboardType;
  final Widget? suffix;

  _AdminTextField({
    required this.label,
    required this.hint,
    required this.controller,
    this.keyboardType = TextInputType.text,
    this.suffix,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: 9,
            letterSpacing: 4,
            color: AppColors.gold.withOpacity(0.9),
            fontWeight: FontWeight.w300,
          ),
        ),
        SizedBox(height: 8),
        TextField(
          controller: controller,
          keyboardType: keyboardType,
          decoration: InputDecoration(
            hintText: hint,
            suffixIcon: suffix,
            filled: true,
            fillColor: AppColors.offWhite,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(2),
              borderSide: BorderSide(
                color: AppColors.border.withOpacity(0.5),
              ),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(2),
              borderSide: BorderSide(
                color: AppColors.border.withOpacity(0.5),
              ),
            ),
            focusedBorder: const OutlineInputBorder(
              borderRadius: BorderRadius.all(Radius.circular(2)),
              borderSide: BorderSide(
                color: AppColors.gold,
                width: 1.2,
              ),
            ),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 14,
              vertical: 14,
            ),
          ),
        ),
      ],
    );
  }
}
