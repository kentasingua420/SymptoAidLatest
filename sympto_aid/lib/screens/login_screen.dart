import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../constants.dart';
import '../services/device_service.dart';
import '../services/app_update_service.dart';
import '../services/saved_profiles_service.dart';
import '../widgets/user_avatar.dart';
import '../utils/responsive.dart';
import '../utils/app_toast.dart';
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

  // Quick Profile Login State
  List<SavedProfile> _savedProfiles = [];
  SavedProfile? _selectedProfile;
  bool _showStandardLoginForm = false;
  bool _isLoadingProfiles = true;

  @override
  void initState() {
    super.initState();
    _checkExistingLockout();
    _loadSavedProfiles();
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

  Future<void> _loadSavedProfiles() async {
    final prefs = await SharedPreferences.getInstance();
    var profiles = await SavedProfilesService.getProfiles();

    // Auto-migrate if empty but user_email exists from previous session
    if (profiles.isEmpty) {
      final lastEmail = prefs.getString('user_email');
      final lastName = prefs.getString('user_name') ?? (lastEmail != null ? lastEmail.split('@')[0] : '');
      if (lastEmail != null && lastEmail.trim().isNotEmpty) {
        await SavedProfilesService.saveProfile(
          email: lastEmail.trim(),
          name: lastName.trim().isNotEmpty ? lastName.trim() : lastEmail.trim().split('@')[0],
        );
        profiles = await SavedProfilesService.getProfiles();
      }
    }

    if (!mounted) return;
    setState(() {
      _savedProfiles = profiles;
      _isLoadingProfiles = false;
      if (profiles.isNotEmpty) {
        _selectedProfile = profiles.first;
        _showStandardLoginForm = false;
      } else {
        _showStandardLoginForm = true;
      }
    });
  }

  Future<void> _login({String? email, String? password, String? knownName}) async {
    if (_isLocked) {
      _showError('Account locked. Please wait ${_formatLockoutTime(_lockSecondsLeft)} before trying again.');
      return;
    }

    final targetEmail = (email ?? _emailController.text).trim();
    final targetPassword = password ?? _passwordController.text;

    if (targetEmail.isEmpty || targetPassword.isEmpty) {
      _showError('Please enter both email and password.');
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
          'email': targetEmail,
          'password': targetPassword,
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
        final String userFullName = (data['full_name'] != null && data['full_name'].toString().isNotEmpty)
            ? data['full_name'].toString()
            : (knownName ?? '');

        if (status == 'requires_2fa') {
          // New/untrusted device detected -> prompt for 6-digit email OTP
          if (!mounted) return;
          _show2FaOtpDialog(userId, data['email'] ?? targetEmail, data['has_pin'] ?? false, initialFullName: userFullName);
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
              await _completeLogin(userId, data['has_pin'] ?? false, userEmail: targetEmail, fullName: userFullName);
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
              await _completeLogin(userId, data['has_pin'] ?? false, userEmail: targetEmail, fullName: userFullName);
            } else {
              _showError('Failed to restore account.');
            }
          }
          return;
        }

        await _completeLogin(userId, data['has_pin'] ?? false, userEmail: targetEmail, fullName: userFullName);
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

  Future<void> _completeLogin(int userId, bool hasPIN, {String? userEmail, String? fullName}) async {
    final prefs = await SharedPreferences.getInstance();
    // Password verification alone must not create a session. The PIN screen
    // promotes these temporary details to a signed-in session after success.
    await prefs.remove('user_id');
    await prefs.remove('user_name');
    await prefs.remove('pin_verified_session');

    String rawEmail = (userEmail ?? _emailController.text).trim();
    await prefs.setString('user_email', rawEmail);
    String displayName = (fullName != null && fullName.isNotEmpty) ? fullName : '';
    if (displayName.isEmpty) {
      String namePart = rawEmail.split('@')[0];
      displayName = namePart.isNotEmpty
          ? namePart[0].toUpperCase() + namePart.substring(1).toLowerCase()
          : 'User';
    }
    await prefs.setString('pending_user_name', displayName);

    // Save or update profile for quick login (strictly enforced max 5 limit)
    await SavedProfilesService.saveProfile(
      email: rawEmail,
      name: displayName,
    );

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

  void _show2FaOtpDialog(int userId, String email, bool hasPin, {String? initialFullName}) {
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
                                if (!dialogContext.mounted) return;
                                Navigator.pop(dialogContext);
                                await _completeLogin(
                                  resData['user_id'] ?? userId,
                                  resData['has_pin'] ?? hasPin,
                                  userEmail: email,
                                  fullName: resData['full_name'] ?? initialFullName,
                                );
                              } else {
                                final errorData = jsonDecode(verifyRes.body);
                                if (!dialogContext.mounted) return;
                                AppToast.showError(
                                  dialogContext,
                                  title: 'Verification Failed',
                                  message: errorData['detail'] ?? 'Invalid verification code',
                                );
                                setStateDialog(() => isVerifying = false);
                              }
                            } catch (e) {
                              if (!dialogContext.mounted) return;
                              AppToast.showError(
                                dialogContext,
                                title: 'Verification Error',
                                message: 'Could not verify code. Please try again.',
                              );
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
                              AppToast.showError(
                                dialogContext,
                                title: 'Resend Failed',
                                message: data['detail'] ?? 'Failed to send code',
                              );
                            }
                          } catch (e) {
                            if (!dialogContext.mounted) return;
                            setStateDialog(() => isResending = false);
                            AppToast.showError(
                              dialogContext,
                              title: 'Connection Error',
                              message: 'Cannot connect to server.',
                            );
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
    AppToast.showError(context, message: message, title: 'Notice');
  }

  void _showForgotPasswordDialog({String? initialEmail}) {
    final emailController = TextEditingController(text: initialEmail ?? '');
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
                    AppToast.showSuccess(
                      context,
                      title: 'Password Reset',
                      message: 'Password reset successfully. You can now sign in.',
                    );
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

  void _showPasswordPromptModal(SavedProfile profile) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (bctx) => _PasswordPromptSheet(
        profile: profile,
        isLocked: _isLocked,
        lockSecondsLeft: _lockSecondsLeft,
        formatLockoutTime: _formatLockoutTime,
        onForgotPassword: (email) {
          Navigator.pop(bctx);
          _showForgotPasswordDialog(initialEmail: email);
        },
        onLoginSubmit: (email, password, name) => _loginFromModal(email, password, name, bctx),
      ),
    );
  }

  Future<String?> _loginFromModal(
    String email,
    String password,
    String knownName,
    BuildContext sheetContext,
  ) async {
    final deviceId = await DeviceService.getDeviceId();
    final deviceName = DeviceService.getDeviceName();

    try {
      final response = await http.post(
        Uri.parse('$backendUrl/api/login'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'email': email,
          'password': password,
          'device_id': deviceId,
          'device_name': deviceName,
        }),
      );

      final data = jsonDecode(response.body);

      if (response.statusCode == 200) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.remove('login_failed_attempts');
        await prefs.remove('login_lockout_level');
        await prefs.remove('login_lockout_until');
        _failedAttempts = 0;
        _lockoutLevel = 0;
        _isLocked = false;
        _lockoutTimer?.cancel();

        if (sheetContext.mounted) {
          Navigator.pop(sheetContext);
        }

        final String status = data['status'] ?? '';
        final int userId = data['user_id'] ?? 0;
        final String userFullName = (data['full_name'] != null && data['full_name'].toString().isNotEmpty)
            ? data['full_name'].toString()
            : knownName;

        if (status == 'requires_2fa') {
          if (mounted) {
            _show2FaOtpDialog(userId, email, data['has_pin'] ?? false, initialFullName: userFullName);
          }
          return null;
        } else if (status == 'account_deactivated') {
          if (!mounted) return null;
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
              await _completeLogin(userId, data['has_pin'] ?? false, userEmail: email, fullName: userFullName);
            } else {
              _showError('Failed to reactivate account.');
            }
          }
          return null;
        } else if (status == 'deletion_scheduled') {
          final int daysLeft = data['days_left'] ?? 15;
          if (!mounted) return null;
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
              await _completeLogin(userId, data['has_pin'] ?? false, userEmail: email, fullName: userFullName);
            } else {
              _showError('Failed to restore account.');
            }
          }
          return null;
        }

        await _completeLogin(userId, data['has_pin'] ?? false, userEmail: email, fullName: userFullName);
        return null;
      } else if (response.statusCode == 429) {
        final prefs = await SharedPreferences.getInstance();
        _lockoutLevel = (_lockoutLevel < 3) ? _lockoutLevel + 1 : 3;
        await prefs.setInt('login_lockout_level', _lockoutLevel);
        int lockoutSecs = (data['lockout_seconds'] is num) ? (data['lockout_seconds'] as num).toInt() : 0;
        if (lockoutSecs <= 0) {
          lockoutSecs = _lockoutLevel == 2 ? 900 : (_lockoutLevel >= 3 ? 1800 : 300);
        }
        final lockUntil = DateTime.now().millisecondsSinceEpoch + (lockoutSecs * 1000);
        await prefs.setInt('login_lockout_until', lockUntil);
        await prefs.setInt('login_failed_attempts', 0);
        _startLockoutCountdown(lockoutSecs);
        return data['detail'] ?? 'Too many failed attempts. Locked out for ${lockoutSecs ~/ 60} minutes.';
      } else {
        final prefs = await SharedPreferences.getInstance();
        _failedAttempts++;
        await prefs.setInt('login_failed_attempts', _failedAttempts);
        if (_failedAttempts >= 5) {
          _lockoutLevel = (_lockoutLevel < 3) ? _lockoutLevel + 1 : 3;
          await prefs.setInt('login_lockout_level', _lockoutLevel);
          int lockoutSecs = _lockoutLevel == 2 ? 900 : (_lockoutLevel >= 3 ? 1800 : 300);
          final lockUntil = DateTime.now().millisecondsSinceEpoch + (lockoutSecs * 1000);
          await prefs.setInt('login_lockout_until', lockUntil);
          await prefs.setInt('login_failed_attempts', 0);
          _startLockoutCountdown(lockoutSecs);
          return 'Too many failed attempts. You are locked out for ${lockoutSecs ~/ 60} minutes.';
        } else {
          final attemptsLeft = 5 - _failedAttempts;
          return 'Incorrect password. $attemptsLeft attempt(s) remaining.';
        }
      }
    } catch (_) {
      return 'Unable to connect to server. Check your connection.';
    }
  }

  void _showManageProfilesModal() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (bctx) => StatefulBuilder(
        builder: (sheetContext, setSheetState) {
          final isMax = _savedProfiles.length >= SavedProfilesService.maxProfiles;
          final bottomInset = MediaQuery.of(bctx).viewInsets.bottom;
          final bottomPadding = MediaQuery.of(bctx).viewPadding.bottom;

          return SafeArea(
            top: false,
            bottom: true,
            child: Container(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.of(bctx).size.height * 0.85,
              ),
              padding: EdgeInsets.fromLTRB(20, 16, 20, 20 + bottomInset + (bottomPadding > 0 ? 8 : 16)),
              decoration: const BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
              ),
              child: SingleChildScrollView(
                physics: const BouncingScrollPhysics(),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Center(
                      child: Container(
                        width: 44,
                        height: 5,
                        decoration: BoxDecoration(
                          color: Colors.grey.shade300,
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        const Icon(Icons.manage_accounts_outlined, color: Color(0xFF0052CC), size: 24),
                        const SizedBox(width: 10),
                        const Text(
                          'Saved Profiles',
                          style: TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.bold,
                            color: Color(0xFF0A2540),
                          ),
                        ),
                        const Spacer(),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                            color: isMax ? const Color(0xFFFEE2E2) : const Color(0xFFE8F0FE),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Text(
                            '${_savedProfiles.length} / ${SavedProfilesService.maxProfiles}',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color: isMax ? const Color(0xFFDC2626) : const Color(0xFF1967D2),
                            ),
                          ),
                        ),
                        const SizedBox(width: 4),
                        IconButton(
                          icon: const Icon(Icons.close, color: Colors.grey),
                          onPressed: () => Navigator.pop(bctx),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    if (isMax)
                      Container(
                        margin: const EdgeInsets.only(bottom: 12),
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFFFBEB),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFFDE68A)),
                        ),
                        child: const Row(
                          children: [
                            Icon(Icons.info_outline, color: Color(0xFFD97706), size: 18),
                            SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Profile limit reached (5/5). To add another profile, please delete one below.',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFF92400E),
                                ),
                              ),
                            ),
                          ],
                        ),
                      )
                    else
                      Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Text(
                          '${SavedProfilesService.maxProfiles - _savedProfiles.length} slot(s) remaining for quick login.',
                          style: TextStyle(fontSize: 12.5, color: Colors.grey.shade600),
                        ),
                      ),
                    if (_savedProfiles.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 24),
                        child: Center(
                          child: Text(
                            'No saved profiles yet.',
                            style: TextStyle(color: Colors.grey.shade500),
                          ),
                        ),
                      )
                    else
                      ..._savedProfiles.map((p) {
                        final isCurrentSelected = p.email == _selectedProfile?.email;
                        final isRecent = _savedProfiles.isNotEmpty && p.email == _savedProfiles.first.email;
                        final displayName = p.name.contains('@') ? p.name.split('@')[0] : p.name;
                        return Container(
                          margin: const EdgeInsets.only(bottom: 10),
                          decoration: BoxDecoration(
                            color: isCurrentSelected ? const Color(0xFFF0F7FF) : const Color(0xFFF8FAFC),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(
                              color: isCurrentSelected ? const Color(0xFFBBD5FF) : Colors.grey.shade200,
                              width: isCurrentSelected ? 1.5 : 1.0,
                            ),
                          ),
                          child: ListTile(
                            contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
                            onTap: () {
                              Navigator.pop(bctx);
                              setState(() {
                                _selectedProfile = p;
                                _showStandardLoginForm = false;
                              });
                            },
                            leading: UserAvatar(
                              email: p.email,
                              name: displayName,
                              radius: 20,
                              fontSize: 14,
                            ),
                            title: Row(
                              children: [
                                Flexible(
                                  child: Text(
                                    displayName,
                                    style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                                if (isRecent) ...[
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFF0066FF),
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: const Text(
                                      'Recent',
                                      style: TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.bold),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                            subtitle: Text(
                              p.email,
                              style: TextStyle(color: Colors.grey.shade600, fontSize: 12),
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: IconButton(
                              icon: const Icon(Icons.delete_outline_rounded, color: Color(0xFFDC2626)),
                              tooltip: 'Remove account',
                              onPressed: () async {
                                final confirm = await showDialog<bool>(
                                  context: context,
                                  builder: (ctx) => AlertDialog(
                                    backgroundColor: Colors.white,
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                                    title: const Text(
                                      'Remove Saved Account?',
                                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 17),
                                    ),
                                    content: Text(
                                      'Are you sure you want to remove "$displayName" (${p.email}) from quick login on this device? You can log in again anytime.',
                                      style: const TextStyle(fontSize: 13.5),
                                    ),
                                    actions: [
                                      TextButton(
                                        onPressed: () => Navigator.pop(ctx, false),
                                        child: const Text('Cancel'),
                                      ),
                                      ElevatedButton(
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor: const Color(0xFFDC2626),
                                          foregroundColor: Colors.white,
                                        ),
                                        onPressed: () => Navigator.pop(ctx, true),
                                        child: const Text('Remove'),
                                      ),
                                    ],
                                  ),
                                );

                                if (confirm == true) {
                                  await SavedProfilesService.removeProfile(p.email);
                                  final updated = await SavedProfilesService.getProfiles();
                                  if (mounted) {
                                    setState(() {
                                      _savedProfiles = updated;
                                      if (_selectedProfile?.email == p.email) {
                                        _selectedProfile = updated.isNotEmpty ? updated.first : null;
                                        if (updated.isEmpty) {
                                          _showStandardLoginForm = true;
                                        }
                                      }
                                    });
                                  }
                                  setSheetState(() {});
                                  if (mounted) {
                                    AppToast.showInfo(
                                      context,
                                      message: 'Removed $displayName from saved accounts.',
                                    );
                                  }
                                }
                              },
                            ),
                          ),
                        );
                      }),
                    const SizedBox(height: 12),
                    SizedBox(
                      height: 48,
                      child: OutlinedButton.icon(
                        icon: const Icon(Icons.add_rounded, size: 20),
                        label: const Text('Use another account'),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: const Color(0xFF0066FF),
                          side: const BorderSide(color: Color(0xFF0066FF)),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
                        ),
                        onPressed: () {
                          Navigator.pop(bctx);
                          setState(() {
                            _showStandardLoginForm = true;
                            _emailController.clear();
                            _passwordController.clear();
                          });
                        },
                      ),
                    ),
                    const SizedBox(height: 16),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildQuickProfileView() {
    final profile = _selectedProfile!;
    return Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            return SingleChildScrollView(
              padding: const EdgeInsets.symmetric(horizontal: 24.0, vertical: 16.0),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minHeight: constraints.maxHeight - 32,
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    // Top Bar: Gear icon on top right (matching mockup)
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const SizedBox(width: 48),
                        const Spacer(),
                        IconButton(
                          icon: const Icon(Icons.settings, color: Colors.black87, size: 24),
                          tooltip: 'Manage saved profiles',
                          onPressed: _showManageProfilesModal,
                        ),
                      ],
                    ),

                    // Centered Content (Avatar, Name, Continue, Use another profile)
                    Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        // Large Avatar
                        Container(
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            border: Border.all(
                              color: Colors.black.withValues(alpha: 0.08),
                              width: 1.5,
                            ),
                          ),
                          child: ClipOval(
                            child: UserAvatar(
                              email: profile.email,
                              name: profile.name,
                              radius: 64,
                              backgroundColor: const Color(0xFFF0F4F9),
                              foregroundColor: const Color(0xFF1E293B),
                              fontSize: 44,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                        const SizedBox(height: 24),

                        // User Full Name
                        Text(
                          profile.name.contains('@') ? profile.name.split('@')[0] : profile.name,
                          style: const TextStyle(
                            fontSize: 22,
                            fontWeight: FontWeight.w700,
                            color: Colors.black87,
                            letterSpacing: -0.2,
                          ),
                          textAlign: TextAlign.center,
                        ),
                        const SizedBox(height: 4),
                        Text(
                          profile.email,
                          style: TextStyle(
                            fontSize: 14,
                            color: Colors.grey.shade600,
                            fontWeight: FontWeight.w500,
                          ),
                          textAlign: TextAlign.center,
                        ),

                        // Multiple Profile Selector Chips (if 2 to 5 profiles saved)
                        if (_savedProfiles.length > 1) ...[
                          const SizedBox(height: 18),
                          SingleChildScrollView(
                            scrollDirection: Axis.horizontal,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: _savedProfiles.map((p) {
                                final isSelected = p.email == profile.email;
                                return GestureDetector(
                                  onTap: () {
                                    setState(() => _selectedProfile = p);
                                  },
                                  child: Container(
                                    margin: const EdgeInsets.symmetric(horizontal: 6),
                                    padding: const EdgeInsets.all(2.5),
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      border: Border.all(
                                        color: isSelected ? const Color(0xFF0066FF) : Colors.transparent,
                                        width: 2.5,
                                      ),
                                    ),
                                    child: Opacity(
                                      opacity: isSelected ? 1.0 : 0.45,
                                      child: UserAvatar(
                                        email: p.email,
                                        name: p.name,
                                        radius: 18,
                                        fontSize: 13,
                                      ),
                                    ),
                                  ),
                                );
                              }).toList(),
                            ),
                          ),
                        ],

                        const SizedBox(height: 36),

                        // Responsive constraints for buttons
                        ResponsiveCenter(
                          maxWidth: 380,
                          padding: EdgeInsets.zero,
                          child: Column(
                            children: [
                              // Blue "Continue" Button (matching mockup)
                              SizedBox(
                                width: double.infinity,
                                height: 50,
                                child: ElevatedButton(
                                  onPressed: () => _showPasswordPromptModal(profile),
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: const Color(0xFF0066FF),
                                    foregroundColor: Colors.white,
                                    elevation: 0,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(26),
                                    ),
                                  ),
                                  child: const Text(
                                    'Continue',
                                    style: TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(height: 12),

                              // Light Gray "Use another profile" Button (matching mockup)
                              SizedBox(
                                width: double.infinity,
                                height: 50,
                                child: ElevatedButton(
                                  onPressed: () {
                                    setState(() {
                                      _showStandardLoginForm = true;
                                      _emailController.clear();
                                      _passwordController.clear();
                                    });
                                  },
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: const Color(0xFFF0F2F5),
                                    foregroundColor: Colors.black87,
                                    elevation: 0,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(26),
                                    ),
                                  ),
                                  child: const Text(
                                    'Use another profile',
                                    style: TextStyle(
                                      fontSize: 16,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),

                    // Bottom empty spacing for balance
                    const SizedBox(height: 20),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildStandardLoginForm() {
    final bool isMaxProfiles = _savedProfiles.length >= SavedProfilesService.maxProfiles;
    return Scaffold(
      backgroundColor: const Color(0xFFF5F8FC),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        leading: _savedProfiles.isNotEmpty
            ? IconButton(
                icon: const Icon(Icons.arrow_back, color: Color(0xFF0A2540)),
                tooltip: 'Back to saved profile',
                onPressed: () {
                  setState(() => _showStandardLoginForm = false);
                },
              )
            : null,
        actions: [
          IconButton(
            icon: const Icon(Icons.settings_outlined, color: Color(0xFF0A2540)),
            tooltip: 'Manage saved profiles',
            onPressed: _showManageProfilesModal,
          ),
        ],
      ),
      body: Center(
        child: SingleChildScrollView(
          padding: EdgeInsets.symmetric(
            horizontal: Responsive.horizontalPadding(context),
            vertical: 16.0,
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
                const SizedBox(height: 20),
                const Text('SymptoAid', style: TextStyle(fontSize: 32, fontWeight: FontWeight.w900, color: Color(0xFF0A2540))),
                const SizedBox(height: 6),
                const Text('Welcome back! Please sign in.', style: TextStyle(color: Colors.grey, fontSize: 16)),
                const SizedBox(height: 28),

                // 5/5 Capacity Notice
                if (isMaxProfiles) ...[
                  Container(
                    margin: const EdgeInsets.only(bottom: 16),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFFFBEB),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: const Color(0xFFFDE68A)),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.info_outline, color: Color(0xFFD97706), size: 20),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'All 5 profile slots are full. You can still log in, but to remember this account, delete an existing one in Settings (⚙️).',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: Colors.amber.shade900,
                              height: 1.3,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],

                // Floating Form Card
                Container(
                  padding: const EdgeInsets.all(24),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(20),
                    boxShadow: [
                      BoxShadow(color: Colors.black.withValues(alpha: 0.04), blurRadius: 15, offset: const Offset(0, 5))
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
                          onPressed: () => _showForgotPasswordDialog(initialEmail: _emailController.text.trim()),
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
                          onPressed: (_isLoading || _isLocked) ? null : () => _login(),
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

  @override
  Widget build(BuildContext context) {
    if (_isLoadingProfiles) {
      return const Scaffold(
        backgroundColor: Colors.white,
        body: Center(
          child: CircularProgressIndicator(color: Color(0xFF0066FF)),
        ),
      );
    }

    if (!_showStandardLoginForm && _selectedProfile != null) {
      return _buildQuickProfileView();
    }

    return _buildStandardLoginForm();
  }
}

class _PasswordPromptSheet extends StatefulWidget {
  final SavedProfile profile;
  final bool isLocked;
  final int lockSecondsLeft;
  final String Function(int) formatLockoutTime;
  final void Function(String email) onForgotPassword;
  final Future<String?> Function(String email, String password, String name) onLoginSubmit;

  const _PasswordPromptSheet({
    required this.profile,
    required this.isLocked,
    required this.lockSecondsLeft,
    required this.formatLockoutTime,
    required this.onForgotPassword,
    required this.onLoginSubmit,
  });

  @override
  State<_PasswordPromptSheet> createState() => _PasswordPromptSheetState();
}

class _PasswordPromptSheetState extends State<_PasswordPromptSheet> {
  final _passwordController = TextEditingController();
  bool _isPasswordVisible = false;
  bool _isLoading = false;
  String? _errorMessage;

  @override
  void dispose() {
    _passwordController.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final pwd = _passwordController.text;
    if (pwd.trim().isEmpty) {
      setState(() => _errorMessage = 'Please enter your password.');
      return;
    }
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    final error = await widget.onLoginSubmit(
      widget.profile.email,
      pwd,
      widget.profile.name,
    );

    if (mounted) {
      setState(() {
        _isLoading = false;
        _errorMessage = error;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final bottomPadding = MediaQuery.of(context).viewInsets.bottom;
    return Container(
      padding: EdgeInsets.fromLTRB(24, 16, 24, bottomPadding + 24),
      decoration: const BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 44,
                height: 5,
                decoration: BoxDecoration(
                  color: Colors.grey.shade300,
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
            ),
            const SizedBox(height: 20),
            Row(
              children: [
                UserAvatar(
                  email: widget.profile.email,
                  name: widget.profile.name,
                  radius: 26,
                  backgroundColor: const Color(0xFFE8F0FE),
                  foregroundColor: const Color(0xFF1967D2),
                  fontSize: 18,
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        widget.profile.name,
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                          color: Color(0xFF0A2540),
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        widget.profile.email,
                        style: TextStyle(
                          fontSize: 13,
                          color: Colors.grey.shade600,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close, color: Colors.grey),
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
            const SizedBox(height: 22),
            const Text(
              'Enter your password',
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: Color(0xFF1E293B),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _passwordController,
              autofocus: true,
              obscureText: !_isPasswordVisible,
              readOnly: widget.isLocked || _isLoading,
              decoration: InputDecoration(
                hintText: 'Password',
                prefixIcon: const Icon(Icons.lock_outline, size: 20),
                suffixIcon: IconButton(
                  icon: Icon(
                    _isPasswordVisible ? Icons.visibility : Icons.visibility_off,
                    size: 20,
                  ),
                  onPressed: () => setState(() => _isPasswordVisible = !_isPasswordVisible),
                ),
                filled: true,
                fillColor: const Color(0xFFF8FAFC),
                contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: BorderSide(color: Colors.grey.shade300),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: BorderSide(color: Colors.grey.shade300),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(14),
                  borderSide: const BorderSide(color: Color(0xFF0066FF), width: 1.8),
                ),
              ),
              onSubmitted: (_) {
                if (!widget.isLocked && !_isLoading) {
                  _submit();
                }
              },
            ),
            if (_errorMessage != null) ...[
              const SizedBox(height: 8),
              Text(
                _errorMessage!,
                style: const TextStyle(color: Colors.red, fontSize: 12.5, fontWeight: FontWeight.w500),
              ),
            ],
            if (widget.isLocked) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: const Color(0xFFFEF2F2),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFFCA5A5)),
                ),
                child: Row(
                  children: [
                    const Icon(Icons.lock_clock_rounded, color: Color(0xFFDC2626), size: 18),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Locked out. Try again in ${widget.formatLockoutTime(widget.lockSecondsLeft)}',
                        style: const TextStyle(color: Color(0xFF991B1B), fontSize: 12, fontWeight: FontWeight.w600),
                      ),
                    ),
                  ],
                ),
              ),
            ],
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () => widget.onForgotPassword(widget.profile.email),
                child: const Text(
                  'Forgot Password?',
                  style: TextStyle(
                    color: Color(0xFF0066FF),
                    fontWeight: FontWeight.w600,
                    fontSize: 13,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            SizedBox(
              height: 50,
              child: ElevatedButton(
                onPressed: (widget.isLocked || _isLoading) ? null : _submit,
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF0066FF),
                  foregroundColor: Colors.white,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(25)),
                  elevation: 0,
                ),
                child: _isLoading
                    ? const SizedBox(
                        width: 22,
                        height: 22,
                        child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
                      )
                    : const Text(
                        'Sign In',
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
