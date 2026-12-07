import 'package:flutter_test/flutter_test.dart';
import 'package:safewalk/utils/manila_time.dart';

void main() {
  test('formats UTC into Asia/Manila wall clock', () {
    final utc = DateTime.utc(2026, 12, 5, 16, 30, 0);
    expect(ManilaTime.formatDate(utc), '2026-12-06');
    expect(ManilaTime.formatTime(utc), '00:30:00');
  });
}
