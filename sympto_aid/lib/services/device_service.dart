import 'dart:math';
import 'dart:convert';
import 'dart:io' show Platform;
import 'package:flutter/foundation.dart' show kIsWeb;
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

  /// Returns a descriptive device label (e.g. "Web Browser (Chrome)", "Android Phone").
  static String getDeviceName() {
    if (kIsWeb) {
      return 'Web Browser (Chrome)';
    }
    try {
      if (Platform.isAndroid) return 'Android Phone';
      if (Platform.isIOS) return 'iPhone';
      if (Platform.isWindows) return 'Windows PC';
      if (Platform.isMacOS) return 'Mac';
      if (Platform.isLinux) return 'Linux PC';
    } catch (_) {}
    return 'Mobile Device';
  }
}
