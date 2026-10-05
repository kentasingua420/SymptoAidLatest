import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../constants.dart';
import '../screens/login_screen.dart';
import 'device_service.dart';
import 'notification_service.dart';
import 'saved_profiles_service.dart';

class SessionService {
  static Timer? _sessionTimer;
  static bool _isChecking = false;
  static bool _isDialogShowing = false;

  /// Starts periodic active session monitoring (every 4 seconds).
  static void startMonitoring() {
    stopMonitoring();
    // Run an immediate check, then schedule every 4 seconds
    _validateCurrentSession();
    _sessionTimer = Timer.periodic(const Duration(seconds: 4), (_) {
      _validateCurrentSession();
    });
  }

  /// Stops session monitoring.
  static void stopMonitoring() {
    _sessionTimer?.cancel();
    _sessionTimer = null;
    _isChecking = false;
  }

  /// Validates session with backend.
  static Future<void> _validateCurrentSession() async {
    if (_isChecking || _isDialogShowing) return;

    final prefs = await SharedPreferences.getInstance();
    final int? userId = prefs.getInt('user_id');
    if (userId == null) {
      stopMonitoring();
      return;
    }

    _isChecking = true;

    try {
      final deviceId = await DeviceService.getDeviceId();
      final sessionToken = prefs.getString('session_token');

      final response = await http
          .post(
            Uri.parse('$backendUrl/api/user/validate-session'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'user_id': userId,
              'device_id': deviceId,
              'session_token': sessionToken,
            }),
          )
          .timeout(const Duration(seconds: 6));

      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        final bool isValid = data['valid'] ?? true;
        final String reason = data['reason'] ?? '';

        // Update local session token if backend generated an adoption token
        if (data['session_token'] != null) {
          await prefs.setString('session_token', data['session_token']);
        }

        if (!isValid && reason == 'concurrent_login') {
          // Another device has logged in!
          stopMonitoring();
          final String otherDevice = data['device_name'] ?? 'another device';
          _triggerConcurrentLogout(otherDevice);
        }
      }
    } catch (_) {
      // Network hiccup; keep monitoring silently
    } finally {
      _isChecking = false;
    }
  }

  /// Displays the un-dismissible countdown dialog and redirects to Login.
  static void _triggerConcurrentLogout(String otherDevice) {
    if (_isDialogShowing) return;
    _isDialogShowing = true;

    final context = NotificationService.navigatorKey.currentContext;
    if (context == null) {
      _performCleanLogout();
      return;
    }

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogCtx) => PopScope(
        canPop: false,
        child: _ConcurrentLogoutDialog(
          otherDevice: otherDevice,
          onComplete: () {
            Navigator.of(dialogCtx, rootNavigator: true).pop();
            _performCleanLogout();
          },
        ),
      ),
    );
  }

  /// Clears stored user credentials and redirects to LoginScreen.
  static Future<void> _performCleanLogout() async {
    _isDialogShowing = false;
    stopMonitoring();

    final prefs = await SharedPreferences.getInstance();
    final email = prefs.getString('user_email');
    final name = prefs.getString('user_name');
    if (email != null && email.isNotEmpty) {
      await SavedProfilesService.saveProfile(email: email, name: name ?? '');
    }

    await prefs.remove('user_id');
    await prefs.remove('user_name');
    await prefs.remove('user_email');
    await prefs.remove('session_token');
    await prefs.remove('pin_verified_session');

    final navState = NotificationService.navigatorKey.currentState;
    if (navState != null) {
      navState.pushAndRemoveUntil(
        MaterialPageRoute(builder: (_) => const LoginScreen()),
        (route) => false,
      );
    }
  }

  /// Inform the backend that the user explicitly logged out.
  static Future<void> notifyManualLogout(int? userId) async {
    stopMonitoring();
    if (userId == null) return;
    try {
      final deviceId = await DeviceService.getDeviceId();
      await http.post(
        Uri.parse('$backendUrl/api/user/logout-session'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'user_id': userId,
          'device_id': deviceId,
        }),
      ).timeout(const Duration(seconds: 4));
    } catch (_) {}
  }
}

/// Interactive countdown dialog informing the user of the remote login.
class _ConcurrentLogoutDialog extends StatefulWidget {
  final String otherDevice;
  final VoidCallback onComplete;

  const _ConcurrentLogoutDialog({
    required this.otherDevice,
    required this.onComplete,
  });

  @override
  State<_ConcurrentLogoutDialog> createState() => _ConcurrentLogoutDialogState();
}

class _ConcurrentLogoutDialogState extends State<_ConcurrentLogoutDialog> {
  int _secondsLeft = 5;
  Timer? _countdownTimer;

  @override
  void initState() {
    super.initState();
    _countdownTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) return;
      if (_secondsLeft <= 1) {
        timer.cancel();
        widget.onComplete();
      } else {
        setState(() {
          _secondsLeft--;
        });
      }
    });
  }

  @override
  void dispose() {
    _countdownTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      backgroundColor: Colors.white,
      surfaceTintColor: Colors.transparent,
      contentPadding: const EdgeInsets.fromLTRB(24, 24, 24, 20),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: const Color(0xFFFFF1F2),
              shape: BoxShape.circle,
              border: Border.all(color: const Color(0xFFFECDD3), width: 1.5),
            ),
            child: const Icon(
              Icons.devices_other_rounded,
              color: Color(0xFFE11D48),
              size: 36,
            ),
          ),
          const SizedBox(height: 18),
          const Text(
            'Logged In Elsewhere',
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w800,
              color: Color(0xFF0A2540),
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 10),
          Text(
            'Your account was just logged in from "${widget.otherDevice}".',
            style: const TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: Color(0xFF334155),
              height: 1.4,
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 8),
          const Text(
            'For your privacy and security, only one active device is allowed at a time. This device is being logged out.',
            style: TextStyle(
              fontSize: 12.5,
              color: Color(0xFF64748B),
              height: 1.4,
            ),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 20),
          // Countdown indicator
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              color: const Color(0xFFF1F5F9),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    valueColor: AlwaysStoppedAnimation<Color>(Color(0xFFE11D48)),
                  ),
                ),
                const SizedBox(width: 10),
                Text(
                  'Auto logging out in ${_secondsLeft}s...',
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.bold,
                    color: Color(0xFFE11D48),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF0A2540),
                foregroundColor: Colors.white,
                padding: const EdgeInsets.symmetric(vertical: 13),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
                elevation: 0,
              ),
              onPressed: () {
                _countdownTimer?.cancel();
                widget.onComplete();
              },
              child: const Text(
                'Log Out Now',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
