import 'package:flutter/material.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';

import '../services/location_share_service.dart';
import '../theme/app_theme.dart';
import '../utils/manila_time.dart';

/// Public viewer for tokenized emergency location shares (#12).
class SharedLocationPage extends StatefulWidget {
  const SharedLocationPage({super.key, required this.token});

  final String token;

  @override
  State<SharedLocationPage> createState() => _SharedLocationPageState();
}

class _SharedLocationPageState extends State<SharedLocationPage> {
  final _service = LocationShareService();

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return Scaffold(
      backgroundColor: colors.mainBg,
      appBar: AppBar(
        title: const Text('Shared Student Location'),
        backgroundColor: colors.secondaryBg,
      ),
      body: StreamBuilder<SharedLocationView?>(
        stream: _service.watchShare(widget.token),
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          final view = snapshot.data;
          if (view == null) {
            return _message(
              colors,
              'Shared location not found or access denied.',
            );
          }
          if (!view.isValid) {
            return _message(colors, view.invalidReason ?? 'Unavailable');
          }

          final hasPoint = view.hasCoordinates;
          final point = hasPoint
              ? LatLng(view.latitude!, view.longitude!)
              : const LatLng(14.5995, 120.9842);

          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Text(
                view.studentName,
                style: TextStyle(
                  fontFamily: 'CormorantGaramond',
                  fontSize: 28,
                  color: colors.primaryText,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                hasPoint
                    ? '${view.latitude!.toStringAsFixed(6)}, ${view.longitude!.toStringAsFixed(6)}'
                    : 'GPS coordinates unavailable',
                style: TextStyle(color: colors.secondaryText),
              ),
              if (view.updatedAt != null) ...[
                const SizedBox(height: 4),
                Text(
                  'Updated: ${ManilaTime.formatDateTime(view.updatedAt!.toUtc())} (${ManilaTime.zoneLabel})',
                  style: TextStyle(color: colors.secondaryText, fontSize: 12),
                ),
              ],
              if (view.expiresAt != null) ...[
                const SizedBox(height: 4),
                Text(
                  'Link expires: ${ManilaTime.formatDateTime(view.expiresAt!.toUtc())}',
                  style: TextStyle(color: colors.secondaryText, fontSize: 12),
                ),
              ],
              const SizedBox(height: 16),
              SizedBox(
                height: 320,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: hasPoint
                      ? GoogleMap(
                          initialCameraPosition: CameraPosition(
                            target: point,
                            zoom: 16,
                          ),
                          markers: {
                            Marker(
                              markerId: const MarkerId('shared'),
                              position: point,
                              infoWindow: InfoWindow(
                                title: view.studentName,
                                snippet: view.locationText.isEmpty
                                    ? null
                                    : view.locationText,
                              ),
                            ),
                          },
                          myLocationButtonEnabled: false,
                          zoomControlsEnabled: true,
                        )
                      : Container(
                          color: colors.card,
                          alignment: Alignment.center,
                          child: Text(
                            'Waiting for a valid GPS fix…',
                            style: TextStyle(color: colors.secondaryText),
                          ),
                        ),
                ),
              ),
              if (view.mapsUrl != null) ...[
                const SizedBox(height: 16),
                SelectableText(
                  view.mapsUrl!,
                  style: TextStyle(color: SafewalkBrand.bright, fontSize: 13),
                ),
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _message(AppThemeColors colors, String text) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: TextStyle(color: colors.primaryText, fontSize: 16),
        ),
      ),
    );
  }
}
