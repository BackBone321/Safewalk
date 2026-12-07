import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:intl/intl.dart';

/// Display timestamps in Asia/Manila for reports and movement history.
class ManilaTime {
  static const String zoneLabel = 'Asia/Manila';

  /// Convert any local/UTC [DateTime] to Manila wall-clock for formatting.
  static DateTime toManila(DateTime value) {
    final utc = value.isUtc ? value : value.toUtc();
    return utc.add(const Duration(hours: 8));
  }

  static String formatDateTime(DateTime value) {
    return DateFormat('yyyy-MM-dd HH:mm:ss').format(toManila(value));
  }

  static String formatDate(DateTime value) {
    return DateFormat('yyyy-MM-dd').format(toManila(value));
  }

  static String formatTime(DateTime value) {
    return DateFormat('HH:mm:ss').format(toManila(value));
  }

  static String formatNow() => formatDateTime(DateTime.now().toUtc());

  /// Safe parse for Firestore fields that may be Timestamp, ISO string, or DateTime.
  /// ESP32 REST writes sometimes land as strings — never cast with `as Timestamp?`.
  static DateTime? tryParse(dynamic value) {
    if (value == null) return null;
    if (value is Timestamp) return value.toDate();
    if (value is DateTime) return value;
    if (value is int) {
      // Heuristic: seconds vs milliseconds.
      if (value > 1000000000000) {
        return DateTime.fromMillisecondsSinceEpoch(value, isUtc: true);
      }
      return DateTime.fromMillisecondsSinceEpoch(value * 1000, isUtc: true);
    }
    if (value is String && value.trim().isNotEmpty) {
      return DateTime.tryParse(value.trim());
    }
    return null;
  }

  static int millisOf(dynamic value) =>
      tryParse(value)?.millisecondsSinceEpoch ?? 0;

  static String formatAny(dynamic value, {String fallback = '—'}) {
    final dt = tryParse(value);
    if (dt == null) return fallback;
    return formatDateTime(dt.toUtc());
  }
}
