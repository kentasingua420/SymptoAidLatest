import 'dart:math';
import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

class DeviceService {
  static const String _deviceIdKey = 'symptoaid_device_unique_id';

  /// Returns a persistent unique device identifier for this app installation.
  /// If none exists, a cryptographically random token is generated and stored.
  static Future<String> getDeviceId() async {
    final prefs = await SharedPreferences.getInstance();
    String? deviceId = prefs.getString(_deviceIdKey);
    if (deviceId == null || deviceId.isEmpty) {
      final random = Random.secure();
      final values = List<int>.generate(32, (i) => random.nextInt(256));
      final timestamp = DateTime.now().microsecondsSinceEpoch.toString();
      deviceId = sha256.convert(utf8.encode('$timestamp-${base64Url.encode(values)}')).toString();
      await prefs.setString(_deviceIdKey, deviceId);
    }
    return deviceId;
  }

  /// Returns a device label (e.g. "Mobile Device").
  static String getDeviceName() {
    return 'Mobile Device';
  }
}
