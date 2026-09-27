import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../constants.dart';
import '../services/device_service.dart';
import '../services/app_update_service.dart';
import '../utils/responsive.dart';
import 'register_screen.dart';
import 'pin_screen.dart';

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();
  bool _isLoading = false;
  bool _isPasswordVisible = false;

  // Progressive Lockout (5 attempts -> 5m, 15m, 30m)
  bool _isLocked = false;
  int _lockSecondsLeft = 0;
  Timer? _lockoutTimer;
  int _failedAttempts = 0;
  int _lockoutLevel = 0;

  @override
  void initState() {
    super.initState();
    _checkExistingLockout();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        AppUpdateService.checkForUpdate(context, silent: true);
      }
    });
  }

  @override
  void dispose() {
    _lockoutTimer?.cancel();
    _emailController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  Future<void> _checkExistingLockout() async {
    final prefs = await SharedPreferences.getInstance();
    final lockoutUntil = prefs.getInt('login_lockout_until') ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    _failedAttempts = prefs.getInt('login_failed_attempts') ?? 0;
    _lockoutLevel = prefs.getInt('login_lockout_level') ?? 0;

    if (lockoutUntil > now) {
      final remaining = ((lockoutUntil - now) / 1000).ceil();
      _startLockoutCountdown(remaining);
    } else if (lockoutUntil > 0) {
      await prefs.remove('login_lockout_until');
      _failedAttempts = 0;
      await prefs.setInt('login_failed_attempts', 0);
      if (mounted) setState(() => _isLocked = false);
    }
  }

  void _startLockoutCountdown(int seconds) {
    _lockoutTimer?.cancel();
    if (!mounted) return;
    setState(() {
      _isLocked = true;
      _lockSecondsLeft = seconds;
    });

    _lockoutTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_lockSecondsLeft <= 1) {
        timer.cancel();
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove('login_lockout_until');
        await prefs.setInt('login_failed_attempts', 0);
        setState(() {
          _isLocked = false;
          _lockSecondsLeft = 0;
          _failedAttempts = 0;
        });
      } else {
        setState(() {
          _lockSecondsLeft--;
        });
      }
    });
  }

  String _formatLockoutTime(int totalSeconds) {
    final minutes = totalSeconds ~/ 60;
    final seconds = totalSeconds % 60;
    return '${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
  }

  Future<void> _login() async {
    if (_isLocked) {
      _showError('Account locked. Please wait ${_formatLockoutTime(_lockSecondsLeft)} before trying again.');
      return;
    }

    setState(() => _isLoading = true);

    try {
      final deviceId = await DeviceService.getDeviceId();
      final deviceName = DeviceService.getDeviceName();

      final response = await http.post(
        Uri.parse('$backendUrl/api/login'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'email': _emailController.text.trim(),
          'password': _passwordController.text,
          'device_id': deviceId,
          'device_name': deviceName,
        }),
      );

      final data = jsonDecode(response.body);

      if (response.statusCode == 200) {
        // Successful authentication: clear all lockout counters
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove('login_failed_attempts');
        await prefs.remove('login_lockout_level');
        await prefs.remove('login_lockout_until');
        _failedAttempts = 0;
        _lockoutLevel = 0;
        _isLocked = false;
        _lockoutTimer?.cancel();

        final String status = data['status'] ?? '';
        final int userId = data['user_id'] ?? 0;

        if (status == 'requires_2fa') {
          // New/untrusted device detected -> prompt for 6-digit email OTP
          if (!mounted) return;
          _show2FaOtpDialog(userId, data['email'] ?? _emailController.text.trim(), data['has_pin'] ?? false);
          return;
        } else if (status == 'account_deactivated') {
          if (!mounted) return;
          final reactivate = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              backgroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              title: const Text('Account Deactivated', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18, color: Color(0xFF0A2540))),
              content: const Text('Your account is currently deactivated. Would you like to reactivate your account now?'),
              actions: [
                TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF0052CC), foregroundColor: Colors.white),
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('Reactivate Account'),
                ),
              ],
            ),
          );

          if (reactivate == true) {
            final res = await http.post(
              Uri.parse('$backendUrl/api/user/reactivate'),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({'user_id': userId}),
            );
            if (res.statusCode == 200) {
              await _completeLogin(userId, data['has_pin'] ?? false);
            } else {
              _showError('Failed to reactivate account.');
            }
          }
          return;
        } else if (status == 'deletion_scheduled') {
          final int daysLeft = data['days_left'] ?? 15;
          if (!mounted) return;
          final cancelDelete = await showDialog<bool>(
            context: context,
            builder: (ctx) => AlertDialog(
              backgroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
              title: const Text('Account Scheduled for Deletion', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18, color: Color(0xFF0A2540))),
              content: Text('Your account is scheduled for permanent deletion in $daysLeft day(s).\n\nWould you like to cancel deletion and restore your account?'),
              actions: [
                TextButton(
                  style: TextButton.styleFrom(foregroundColor: const Color(0xFF0052CC)),
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('Keep Scheduled'),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF0052CC),
                    foregroundColor: Colors.white,
                  ),
                  onPressed: () => Navigator.pop(ctx, true),
                  child: const Text('Cancel Deletion & Restore'),
                ),
              ],
            ),
          );

          if (cancelDelete == true) {
            final res = await http.post(
              Uri.parse('$backendUrl/api/user/reactivate'),
              headers: {'Content-Type': 'application/json'},
              body: jsonEncode({'user_id': userId}),
            );
            if (res.statusCode == 200) {
              await _completeLogin(userId, data['has_pin'] ?? false);
            } else {
              _showError('Failed to restore account.');
            }
          }
          return;
        }

        await _completeLogin(userId, data['has_pin'] ?? false);
      } else if (response.statusCode == 429) {
        // Backend active lockout triggered
        final prefs = await SharedPreferences.getInstance();
        _lockoutLevel = (_lockoutLevel < 3) ? _lockoutLevel + 1 : 3;
        await prefs.setInt('login_lockout_level', _lockoutLevel);
        int lockoutSecs = (data['lockout_seconds'] is num) ? (data['lockout_seconds'] as num).toInt() : 0;
        if (lockoutSecs <= 0) {
          if (_lockoutLevel == 2) {
            lockoutSecs = 900;
          } else if (_lockoutLevel >= 3) {
            lockoutSecs = 1800; // Capped at 30 minutes
          } else {
            lockoutSecs = 300;
          }
        }
        final lockUntil = DateTime.now().millisecondsSinceEpoch + (lockoutSecs * 1000);
        await prefs.setInt('login_lockout_until', lockUntil);
        await prefs.setInt('login_failed_attempts', 0);
        _startLockoutCountdown(lockoutSecs);
        _showError(data['detail'] ?? 'Too many failed attempts. Locked out for ${lockoutSecs ~/ 60} minutes.');
      } else {
        // Incorrect password or invalid credentials
        final prefs = await SharedPreferences.getInstance();
        _failedAttempts++;
        await prefs.setInt('login_failed_attempts', _failedAttempts);

        if (_failedAttempts >= 5) {
          _lockoutLevel = (_lockoutLevel < 3) ? _lockoutLevel + 1 : 3;
          await prefs.setInt('login_lockout_level', _lockoutLevel);
          int lockoutSecs = 300; // Level 1 = 5m
          if (_lockoutLevel == 2) {
            lockoutSecs = 900;  // Level 2 = 15m
          } else if (_lockoutLevel >= 3) {
            lockoutSecs = 1800; // Level 3+ = 30m (stays at 30m)
          }
          final lockUntil = DateTime.now().millisecondsSinceEpoch + (lockoutSecs * 1000);
          await prefs.setInt('login_lockout_until', lockUntil);
          await prefs.setInt('login_failed_attempts', 0);
          _startLockoutCountdown(lockoutSecs);
          _showError('Too many failed attempts. You are locked out for ${lockoutSecs ~/ 60} minutes.');
        } else {
          final attemptsLeft = 5 - _failedAttempts;
          _showError('Incorrect credentials. $attemptsLeft attempt(s) remaining before lockout.');
        }
      }
    } catch (e) {
      _showError('Unable to connect to server. Please check your internet connection and try again.');
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _completeLogin(int userId, bool hasPIN) async {
    final prefs = await SharedPreferences.getInstance();
    // Password verification alone must not create a session. The PIN screen
    // promotes these temporary details to a signed-in session after success.
    await prefs.remove('user_id');
    await prefs.remove('user_name');
    await prefs.remove('pin_verified_session');

    String rawEmail = _emailController.text.trim();
    await prefs.setString('user_email', rawEmail);
    String namePart = rawEmail.split('@')[0];
    String capitalizedName = namePart.isNotEmpty
        ? namePart[0].toUpperCase() + namePart.substring(1).toLowerCase()
        : 'User';
    await prefs.setString('pending_user_name', capitalizedName);

    if (!mounted) return;
    Navigator.pushReplacement(
      context,
      MaterialPageRoute(
        builder: (context) => PinScreen(
          mode: hasPIN ? 'verify' : 'setup',
          userId: userId,
        ),
      ),
    );
  }

  void _show2FaOtpDialog(int userId, String email, bool hasPin) {
    final List<TextEditingController> digitControllers = List.generate(6, (_) => TextEditingController());
    final List<FocusNode> focusNodes = List.generate(6, (_) => FocusNode());
    bool isVerifying = false;
    bool isResending = false;
    int resendSecondsLeft = 0;
    String resendMessage = '';

    showDialog(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (dialogContext, setStateDialog) {
            String getOtp() => digitControllers.map((c) => c.text).join();

            Future<void> startResendCooldown() async {
              for (var seconds = 30; seconds > 0; seconds--) {
                if (!dialogContext.mounted) return;
                setStateDialog(() => resendSecondsLeft = seconds);
                await Future.delayed(const Duration(seconds: 1));
              }
              if (dialogContext.mounted) {
                setStateDialog(() => resendSecondsLeft = 0);
              }
            }

            Widget buildDigitBox(int index) {
              final isCompact = Responsive.isCompact(dialogContext);
              return SizedBox(
                height: isCompact ? 46 : 52,
                child: TextField(
                  controller: digitControllers[index],
                  focusNode: focusNodes[index],
                  keyboardType: TextInputType.number,
                  textAlign: TextAlign.center,
                  maxLength: 1,
                  style: TextStyle(
                    fontSize: isCompact ? 18 : 20,
                    fontWeight: FontWeight.bold,
                    color: const Color(0xFF0A2540),
                  ),
                  decoration: InputDecoration(
                    counterText: '',
                    contentPadding: EdgeInsets.symmetric(vertical: isCompact ? 8 : 12),
                    filled: true,
                    fillColor: const Color(0xFFF5F8FC),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFFE0E7EF))),
                    enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFFE0E7EF))),
                    focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: Color(0xFF3B82F6), width: 2)),
                  ),
                  onChanged: (value) {
                    if (value.isNotEmpty && index < 5) {
                      focusNodes[index + 1].requestFocus();
                    } else if (value.isEmpty && index > 0) {
                      focusNodes[index - 1].requestFocus();
                    }
                  },
                ),
              );
            }

            return Dialog(
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
              backgroundColor: Colors.white,
              insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
              child: SingleChildScrollView(
                child: Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: Responsive.isCompact(dialogContext) ? 14 : 18,
                    vertical: 24,
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Close Button Row
                      Align(
                        alignment: Alignment.topRight,
                        child: GestureDetector(
                          onTap: () => Navigator.pop(dialogContext),
                          child: Container(
                            width: 32,
                            height: 32,
                            decoration: BoxDecoration(
                              color: const Color(0xFFF5F8FC),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Icon(Icons.close, size: 18, color: Color(0xFF94A3B8)),
                          ),
                        ),
                      ),
                      // Shield Icon
                      Container(
                        width: 56,
                        height: 56,
                        decoration: BoxDecoration(
                          color: const Color(0xFFEBF3FE),
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: const Icon(Icons.security_rounded, color: Color(0xFF3B82F6), size: 30),
                      ),
                      const SizedBox(height: 16),

                      // Title
                      const Text('New Device Detected', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: Color(0xFF0A2540))),
                      const SizedBox(height: 10),

                      // Description
                      RichText(
                        textAlign: TextAlign.center,
                        text: TextSpan(
                          style: const TextStyle(fontSize: 13.5, color: Colors.grey, height: 1.4),
                          children: [
                            const TextSpan(text: "We noticed a sign-in from a new device. For your security, we've sent a 6-digit code to "),
                            TextSpan(text: email, style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
                            const TextSpan(text: "."),
                          ],
                        ),
                      ),
                      const SizedBox(height: 24),

                      // 6 Digit Boxes
                      Row(
                        children: [
                          for (int i = 0; i < 6; i++) ...[
                            if (i > 0) SizedBox(width: Responsive.isCompact(dialogContext) ? 4 : 6),
                            Expanded(child: buildDigitBox(i)),
                          ],
                        ],
                      ),
                      const SizedBox(height: 24),

                      // Verify Device Button
                      SizedBox(
                        width: double.infinity,
                        height: 48,
                        child: ElevatedButton(
                          onPressed: isVerifying ? null : () async {
                            final otp = getOtp();
                            if (otp.length != 6) return;
                            setStateDialog(() => isVerifying = true);

                            try {
                              final deviceId = await DeviceService.getDeviceId();
                              final deviceName = DeviceService.getDeviceName();

                              final verifyRes = await http.post(
                                Uri.parse('$backendUrl/api/login/verify-2fa'),
                                headers: {'Content-Type': 'application/json'},
                                body: jsonEncode({
                                  'email': email,
                                  'code': otp,
                                  'device_id': deviceId,
                                  'device_name': deviceName,
                                }),
                              ).timeout(const Duration(seconds: 30));

                              if (verifyRes.statusCode == 200) {
                                final resData = jsonDecode(verifyRes.body);
                                Navigator.pop(dialogContext);
                                await _completeLogin(resData['user_id'] ?? userId, resData['has_pin'] ?? hasPin);
                              } else {
                                final errorData = jsonDecode(verifyRes.body);
                                if (!dialogContext.mounted) return;
                                ScaffoldMessenger.of(dialogContext).showSnackBar(SnackBar(content: Text(errorData['detail'] ?? 'Invalid verification code'), backgroundColor: Colors.red));
                                setStateDialog(() => isVerifying = false);
                              }
                            } catch (e) {
                              if (!dialogContext.mounted) return;
                              ScaffoldMessenger.of(dialogContext).showSnackBar(const SnackBar(content: Text('Verification error.'), backgroundColor: Colors.red));
                              setStateDialog(() => isVerifying = false);
                            }
                          },
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF0052CC),
                            foregroundColor: Colors.white,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                            elevation: 0,
                          ),
                          child: isVerifying
                              ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                              : const Text('Verify & Trust Device', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
                        ),
                      ),
                      const SizedBox(height: 16),

                      if (resendMessage.isNotEmpty) ...[
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                          decoration: BoxDecoration(
                            color: const Color(0xFFEAF2FF),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: const Color(0xFFBBD5FF)),
                          ),
                          child: const Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(Icons.mark_email_read_outlined, size: 18, color: Color(0xFF0052CC)),
                              SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'New verification code sent. Please check your email.',
                                  style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: Color(0xFF0052CC), height: 1.35),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),
                      ],

                      // Resend Code
                      GestureDetector(
                        onTap: isVerifying || isResending || resendSecondsLeft > 0 ? null : () async {
                          setStateDialog(() {
                            isResending = true;
                            resendMessage = '';
                          });
                          try {
                            final response = await http.post(
                              Uri.parse('$backendUrl/api/send-verification-code?check_existing=false'),
                              headers: {'Content-Type': 'application/json'},
                              body: jsonEncode({'email': email}),
                            ).timeout(const Duration(seconds: 30));
                            if (response.statusCode == 200) {
                              if (!dialogContext.mounted) return;
                              setStateDialog(() {
                                isResending = false;
                                resendMessage = 'sent';
                              });
                              startResendCooldown();
                            } else {
                              final data = jsonDecode(response.body);
                              if (!dialogContext.mounted) return;
                              setStateDialog(() => isResending = false);
                              ScaffoldMessenger.of(dialogContext).showSnackBar(SnackBar(content: Text(data['detail'] ?? 'Failed to send code'), backgroundColor: Colors.red));
                            }
                          } catch (e) {
                            if (!dialogContext.mounted) return;
                            setStateDialog(() => isResending = false);
                            ScaffoldMessenger.of(dialogContext).showSnackBar(const SnackBar(content: Text('Cannot connect to server.'), backgroundColor: Colors.red));
                          }
                        },
                        child: RichText(
                          text: TextSpan(
                            style: const TextStyle(fontSize: 13, color: Colors.grey),
                            children: [
                              const TextSpan(text: "Didn't receive the code? "),
                              TextSpan(
                                text: isResending
                                    ? 'Sending...'
                                    : resendSecondsLeft > 0
                                        ? 'Resend in ${resendSecondsLeft}s'
                                        : 'Resend Code',
                                style: TextStyle(
                                  color: isResending || resendSecondsLeft > 0
                                      ? Colors.grey.shade500
                                      : const Color(0xFF0052CC),
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  void _showError(String message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message), backgroundColor: Colors.red));
  }

  void _showForgotPasswordDialog() {
    final emailController = TextEditingController();
    final codeController = TextEditingController();
    final newPasswordController = TextEditingController();
    final confirmPasswordController = TextEditingController();
    bool codeSent = false;
    bool isLoading = false;
    String errorMessage = '';

    showDialog(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setStateDialog) => AlertDialog(
          backgroundColor: Colors.white,
          surfaceTintColor: Colors.transparent,
          scrollable: true,
          insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: const Row(
            children: [
              Icon(Icons.lock_reset_rounded, color: Color(0xFF0052CC)),
              SizedBox(width: 10),
              Text('Forgot Password', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 18, color: Color(0xFF0A2540))),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                codeSent
                    ? 'Enter the code sent to your email, then choose a new password.'
                    : 'Enter the email address linked to your SymptoAid account.',
                style: const TextStyle(color: Colors.black54, height: 1.4),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: emailController,
                enabled: !codeSent && !isLoading,
                keyboardType: TextInputType.emailAddress,
                decoration: InputDecoration(
                  labelText: 'Email address',
                  prefixIcon: const Icon(Icons.email_outlined),
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
              if (codeSent) ...[
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(color: const Color(0xFFEAF2FF), borderRadius: BorderRadius.circular(10)),
                  child: Text('Verification code sent to ${emailController.text.trim()}', style: const TextStyle(color: Color(0xFF0052CC), fontSize: 12.5)),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: codeController,
                  enabled: !isLoading,
                  keyboardType: TextInputType.number,
                  maxLength: 6,
                  decoration: InputDecoration(
                    labelText: 'Verification code',
                    counterText: '',
                    prefixIcon: const Icon(Icons.verified_outlined),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: newPasswordController,
                  enabled: !isLoading,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: 'New password',
                    helperText: 'At least 8 characters',
                    prefixIcon: const Icon(Icons.lock_outline),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: confirmPasswordController,
                  enabled: !isLoading,
                  obscureText: true,
                  decoration: InputDecoration(
                    labelText: 'Confirm new password',
                    prefixIcon: const Icon(Icons.lock_outline),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                ),
              ],
              if (errorMessage.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(errorMessage, style: const TextStyle(color: Colors.red, fontSize: 13)),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: isLoading ? null : () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF0052CC), foregroundColor: Colors.white),
              onPressed: isLoading ? null : () async {
                final email = emailController.text.trim().toLowerCase();
                if (!email.contains('@')) {
                  setStateDialog(() => errorMessage = 'Enter a valid email address.');
                  return;
                }
                if (codeSent) {
                  if (codeController.text.trim().length != 6) {
                    setStateDialog(() => errorMessage = 'Enter the 6-digit verification code.');
                    return;
                  }
                  if (newPasswordController.text.length < 8) {
                    setStateDialog(() => errorMessage = 'New password must be at least 8 characters.');
                    return;
                  }
                  if (newPasswordController.text != confirmPasswordController.text) {
                    setStateDialog(() => errorMessage = 'New passwords do not match.');
                    return;
                  }
                }

                setStateDialog(() {
                  isLoading = true;
                  errorMessage = '';
                });
                try {
                  final response = await http.post(
                    Uri.parse(codeSent ? '$backendUrl/api/reset-forgotten-password' : '$backendUrl/api/request-password-reset'),
                    headers: {'Content-Type': 'application/json'},
                    body: jsonEncode(codeSent
                        ? {'email': email, 'code': codeController.text.trim(), 'new_password': newPasswordController.text}
                        : {'email': email}),
                  ).timeout(const Duration(seconds: 30));
                  if (!dialogContext.mounted) return;
                  if (response.statusCode != 200) {
                    final data = jsonDecode(response.body);
                    setStateDialog(() {
                      isLoading = false;
                      errorMessage = data['detail'] ?? 'Unable to reset password.';
                    });
                    return;
                  }
                  if (!codeSent) {
                    setStateDialog(() {
                      codeSent = true;
                      isLoading = false;
                    });
                    return;
                  }
                  Navigator.pop(dialogContext);
                  if (mounted) {
                    ScaffoldMessenger.of(this.context).showSnackBar(const SnackBar(
                      content: Text('Password reset successfully. You can now sign in.'),
                      backgroundColor: Color(0xFF0052CC),
                    ));
                  }
                } catch (_) {
                  if (dialogContext.mounted) {
                    setStateDialog(() {
                      isLoading = false;
                      errorMessage = 'Request timed out or could not reach the server.';
                    });
                  }
                }
              },
              child: isLoading
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                  : Text(codeSent ? 'Reset Password' : 'Send Code'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      // Matching Dashboard Background
      backgroundColor: const Color(0xFFF5F8FC),
      body: Center(
        child: SingleChildScrollView(
          padding: EdgeInsets.symmetric(
            horizontal: Responsive.horizontalPadding(context),
            vertical: 24.0,
          ),
          child: ResponsiveCenter(
            maxWidth: 460,
            padding: EdgeInsets.zero,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
              // Logo/Icon
              Container(
                padding: const EdgeInsets.all(20),
                decoration: BoxDecoration(
                  color: Colors.blue.shade50,
                  shape: BoxShape.circle,
                ),
                child: Icon(Icons.health_and_safety, size: 60, color: Colors.blue.shade700),
              ),
              const SizedBox(height: 24),
              const Text('SymptoAid', style: TextStyle(fontSize: 32, fontWeight: FontWeight.w900, color: Color(0xFF0A2540))),
              const SizedBox(height: 8),
              const Text('Welcome back! Please sign in.', style: TextStyle(color: Colors.grey, fontSize: 16)),
              const SizedBox(height: 40),

              // Floating Form Card
              Container(
                padding: const EdgeInsets.all(24),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(20),
                  boxShadow: [
                    BoxShadow(color: Colors.black.withOpacity(0.04), blurRadius: 15, offset: const Offset(0, 5))
                  ],
                ),
                child: Column(
                  children: [
                    TextField(
                      controller: _emailController,
                      decoration: InputDecoration(
                        labelText: 'Email Address',
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        contentPadding: const EdgeInsets.symmetric(vertical: 16, horizontal: 16),
                      ),
                      keyboardType: TextInputType.emailAddress,
                    ),
                    const SizedBox(height: 20),
                    TextField(
                      controller: _passwordController,
                      readOnly: _isLocked,
                      decoration: InputDecoration(
                        labelText: 'Password',
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        contentPadding: const EdgeInsets.symmetric(vertical: 16, horizontal: 16),
                        suffixIcon: IconButton(
                          icon: Icon(_isPasswordVisible ? Icons.visibility : Icons.visibility_off),
                          onPressed: () {
                            setState(() {
                              _isPasswordVisible = !_isPasswordVisible;
                            });
                          },
                        ),
                      ),
                      obscureText: !_isPasswordVisible,
                    ),
                    Align(
                      alignment: Alignment.centerRight,
                      child: TextButton(
                        onPressed: _showForgotPasswordDialog,
                        child: const Text('Forgot Password?', style: TextStyle(color: Color(0xFF0052CC), fontWeight: FontWeight.w700)),
                      ),
                    ),
                    const SizedBox(height: 8),

                    // Active Lockout Indicator Card
                    if (_isLocked) ...[
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFEF2F2),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFFCA5A5)),
                        ),
                        child: Row(
                          children: [
                            const Icon(Icons.lock_clock_rounded, color: Color(0xFFDC2626), size: 22),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                'Too many failed attempts.\nTry again in ${_formatLockoutTime(_lockSecondsLeft)}',
                                style: const TextStyle(
                                  color: Color(0xFF991B1B),
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                  height: 1.3,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],

                    SizedBox(
                      width: double.infinity,
                      height: 56,
                      child: ElevatedButton(
                        onPressed: (_isLoading || _isLocked) ? null : _login,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: _isLocked ? Colors.grey.shade400 : const Color(0xFF0052CC),
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                          elevation: _isLocked ? 0 : 1,
                        ),
                        child: _isLoading
                            ? const CircularProgressIndicator(color: Colors.white)
                            : Text(
                                _isLocked ? 'Locked (${_formatLockoutTime(_lockSecondsLeft)})' : 'Login',
                                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                              ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 24),
              TextButton(
                onPressed: () async {
                  final returnedEmail = await Navigator.push<String>(context, MaterialPageRoute(builder: (context) => const RegisterScreen()));
                  if (returnedEmail != null && returnedEmail.isNotEmpty && mounted) {
                    setState(() {
                      _emailController.text = returnedEmail;
                    });
                  }
                },
                child: const Text('New User? Create an account here.', style: TextStyle(color: Color(0xFF0052CC), fontWeight: FontWeight.w600)),
              )
            ],
          ),
          ),
        ),
      ),
    );
  }
}
