import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../constants.dart';
import '../utils/responsive.dart';
import '../utils/app_toast.dart';
import 'dashboard_screen.dart';
import 'login_screen.dart';
import 'onboarding_screen.dart';
import 'medical_profile_screen.dart';
import '../services/saved_profiles_service.dart';

class PinScreen extends StatefulWidget {
  final String mode; // 'setup' or 'verify'
  final int userId;
  final bool requireTermsAcceptance;

  const PinScreen({
    super.key,
    required this.mode,
    required this.userId,
    this.requireTermsAcceptance = false,
  });

  @override
  State<PinScreen> createState() => _PinScreenState();
}

class _PinScreenState extends State<PinScreen> with SingleTickerProviderStateMixin {
  String _pin = '';
  String _confirmPin = '';
  bool _isConfirming = false;
  bool _isLoading = false;
  int _wrongAttempts = 0;
  int _lockoutLevel = 0;
  bool _isLocked = false;
  int _lockSecondsLeft = 0;
  Timer? _lockoutTimer;

  late AnimationController _shakeController;
  late Animation<double> _shakeAnimation;

  bool get _isSetupMode => widget.mode == 'setup' || widget.mode == 'change';
  bool get _isChangingPin => widget.mode == 'change';

  @override
  void initState() {
    super.initState();
    if (widget.mode == 'verify') {
      _clearIncompleteSession();
      _checkExistingPinLockout();
    }
    _shakeController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 500),
    );
    _shakeAnimation = Tween<double>(begin: 0, end: 1).animate(
      CurvedAnimation(parent: _shakeController, curve: Curves.elasticOut),
    );
  }

  @override
  void dispose() {
    _lockoutTimer?.cancel();
    _shakeController.dispose();
    super.dispose();
  }

  Future<void> _checkExistingPinLockout() async {
    final prefs = await SharedPreferences.getInstance();
    final keyPrefix = 'pin_${widget.userId}';
    final lockoutUntil = prefs.getInt('${keyPrefix}_lockout_until') ?? 0;
    final now = DateTime.now().millisecondsSinceEpoch;
    _wrongAttempts = prefs.getInt('${keyPrefix}_failed_attempts') ?? 0;
    _lockoutLevel = prefs.getInt('${keyPrefix}_lockout_level') ?? 0;

    if (lockoutUntil > now) {
      final remaining = ((lockoutUntil - now) / 1000).ceil();
      _startLockoutCountdown(remaining);
    } else if (lockoutUntil > 0) {
      await prefs.remove('${keyPrefix}_lockout_until');
      _wrongAttempts = 0;
      await prefs.setInt('${keyPrefix}_failed_attempts', 0);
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
        final keyPrefix = 'pin_${widget.userId}';
        await prefs.remove('${keyPrefix}_lockout_until');
        await prefs.setInt('${keyPrefix}_failed_attempts', 0);
        setState(() {
          _isLocked = false;
          _lockSecondsLeft = 0;
          _wrongAttempts = 0;
          _pin = '';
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

  void _onDigit(String digit) {
    if (_isLocked || _isLoading) return;
    final current = _isConfirming ? _confirmPin : _pin;
    if (current.length >= 4) return;
    setState(() {
      if (_isConfirming) {
        _confirmPin += digit;
      } else {
        _pin += digit;
      }
    });
    if ((_isConfirming ? _confirmPin : _pin).length == 4) {
      Future.delayed(const Duration(milliseconds: 150), _handlePinComplete);
    }
  }

  void _onBackspace() {
    if (_isLocked || _isLoading) return;
    setState(() {
      if (_isConfirming && _confirmPin.isNotEmpty) {
        _confirmPin = _confirmPin.substring(0, _confirmPin.length - 1);
      } else if (!_isConfirming && _pin.isNotEmpty) {
        _pin = _pin.substring(0, _pin.length - 1);
      }
    });
  }

  Future<void> _clearIncompleteSession() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('user_id');
    await prefs.remove('user_name');
    await prefs.remove('pin_verified_session');
  }

  Future<void> _completePinAuthentication() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('user_id', widget.userId);
    await prefs.setBool('pin_verified_session', true);
    final userEmail = prefs.getString('user_email') ?? '';
    final pendingName = prefs.getString('pending_user_name');
    final finalName = (pendingName != null && pendingName.isNotEmpty)
        ? pendingName
        : (prefs.getString('user_name') ?? '');
    if (pendingName != null && pendingName.isNotEmpty) {
      await prefs.setString('user_name', pendingName);
    }
    await prefs.remove('pending_user_name');

    if (userEmail.isNotEmpty) {
      await SavedProfilesService.saveProfile(
        email: userEmail,
        name: finalName.isNotEmpty ? finalName : userEmail.split('@')[0],
      );
    }
  }

  Future<void> _proceedAfterAuth() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('has_completed_medical_profile'); // Clean up any leaked global key

    // Fresh PIN setup on signup: immediately direct to mandatory medical profile intake!
    if (_isSetupMode && !_isChangingPin) {
      await prefs.setBool('has_completed_medical_profile_${widget.userId}', false);
      if (!mounted) return;
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) => MedicalProfileScreen(
            isMandatorySetup: true,
            userId: widget.userId,
          ),
        ),
      );
      return;
    }

    bool? isProfileCompleted = prefs.getBool('has_completed_medical_profile_${widget.userId}');
    if (isProfileCompleted == null) {
      try {
        final profileRes = await http
            .get(Uri.parse('$backendUrl/api/medical-profile/${widget.userId}'))
            .timeout(const Duration(seconds: 3));
        if (profileRes.statusCode == 200) {
          final profileData = jsonDecode(profileRes.body);
          isProfileCompleted = profileData is Map && profileData['is_completed'] == true;
          await prefs.setBool('has_completed_medical_profile_${widget.userId}', isProfileCompleted);
        } else {
          isProfileCompleted = false;
        }
      } catch (_) {
        isProfileCompleted = false;
      }
    }

    if (!mounted) return;
    if (isProfileCompleted != true) {
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) => MedicalProfileScreen(
            isMandatorySetup: true,
            userId: widget.userId,
          ),
        ),
      );
    } else {
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(builder: (_) => const DashboardScreen()),
      );
    }
  }

  Future<void> _handlePinComplete() async {
    if (_isSetupMode) {
      if (!_isConfirming) {
        // Move to confirmation step
        setState(() => _isConfirming = true);
      } else {
        // Check they match
        if (_pin == _confirmPin) {
          await _setPin();
        } else {
          _triggerShake();
          AppToast.showError(
            context,
            title: 'PIN Mismatch',
            message: 'PINs do not match. Try again.',
          );
          setState(() {
            _pin = '';
            _confirmPin = '';
            _isConfirming = false;
          });
        }
      }
    } else {
      // verify mode
      await _verifyPin();
    }
  }

  Future<void> _setPin() async {
    setState(() => _isLoading = true);
    try {
      final response = await http.post(
        Uri.parse('$backendUrl/api/pin/set'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'user_id': widget.userId, 'pin': _pin}),
      );
      if (response.statusCode == 200) {
        if (!mounted) return;
        if (_isChangingPin) {
          Navigator.pop(context, true);
          return;
        }

        try {
          final resData = jsonDecode(response.body);
          if (resData is Map && resData.containsKey('has_medical_profile')) {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setBool('has_completed_medical_profile_${widget.userId}', resData['has_medical_profile'] == true);
          }
        } catch (_) {}

        if (widget.requireTermsAcceptance) {
          await _showFullTermsAndConditions();
          if (!mounted) return;
        }
        await _completePinAuthentication();
        if (!mounted) return;
        await _proceedAfterAuth();
      } else {
        _triggerShake();
        setState(() { _pin = ''; _confirmPin = ''; _isConfirming = false; });
      }
    } catch (_) {
      _triggerShake();
      setState(() { _pin = ''; _confirmPin = ''; _isConfirming = false; });
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _showTermsAndConditions() async {
    bool accepted = false;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setStateDialog) => AlertDialog(
          backgroundColor: Colors.white,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: const Row(
            children: [
              Icon(Icons.description_outlined, color: Color(0xFF0052CC)),
              SizedBox(width: 10),
              Expanded(
                child: Text(
                  'Terms & Conditions',
                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 18, color: Color(0xFF0A2540)),
                ),
              ),
            ],
          ),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Before continuing, please confirm that you understand:',
                  style: TextStyle(color: Colors.black87, height: 1.4),
                ),
                const SizedBox(height: 12),
                const Text('• SymptoAid provides health information, not a medical diagnosis.\n• Seek urgent medical care for emergency symptoms.\n• Keep your account, password, and PIN private.\n• Your health details are used to personalize your app experience.',
                    style: TextStyle(color: Colors.black54, height: 1.55)),
                const SizedBox(height: 12),
                CheckboxListTile(
                  value: accepted,
                  onChanged: (value) => setStateDialog(() => accepted = value ?? false),
                  activeColor: const Color(0xFF0052CC),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: const Text(
                    'I have read and accept the Terms & Conditions.',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                  ),
                ),
              ],
            ),
          ),
          actions: [
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF0052CC),
                foregroundColor: Colors.white,
              ),
              onPressed: accepted ? () => Navigator.pop(dialogContext) : null,
              child: const Text('Accept & Continue'),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showFullTermsAndConditions() async {
    bool accepted = false;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setStateDialog) => Dialog(
          insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
          backgroundColor: Colors.white,
          surfaceTintColor: Colors.transparent,
          clipBehavior: Clip.antiAlias,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
          child: SizedBox(
            width: 460,
            height: MediaQuery.sizeOf(context).height * 0.84,
            child: Column(
              children: [
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(18),
                  color: const Color(0xFFF4F7FF),
                  child: const Row(
                    children: [
                      Icon(Icons.description_outlined, color: Color(0xFF0052CC), size: 25),
                      SizedBox(width: 10),
                      Expanded(child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Terms & Conditions', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: Color(0xFF0A2540))),
                          SizedBox(height: 2),
                          Text('Last Updated: August 2026', style: TextStyle(fontSize: 12, color: Color(0xFF667085))),
                        ],
                      )),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: Scrollbar(
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.all(20),
                      child: const SelectableText(
                        _termsAndConditionsText,
                        style: TextStyle(fontSize: 13, color: Color(0xFF344054), height: 1.55),
                      ),
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.fromLTRB(16, 10, 16, 16),
                  decoration: const BoxDecoration(border: Border(top: BorderSide(color: Color(0xFFEAECF0)))),
                  child: Column(
                    children: [
                      CheckboxListTile(
                        value: accepted,
                        onChanged: (value) => setStateDialog(() => accepted = value ?? false),
                        activeColor: const Color(0xFF0052CC),
                        contentPadding: EdgeInsets.zero,
                        controlAffinity: ListTileControlAffinity.leading,
                        title: const Text('I have read and accept the Terms & Conditions.', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700)),
                      ),
                      SizedBox(
                        width: double.infinity,
                        child: ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF0052CC),
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(vertical: 13),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                          ),
                          onPressed: accepted ? () => Navigator.pop(dialogContext) : null,
                          child: const Text('Accept & Continue', style: TextStyle(fontWeight: FontWeight.w700)),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  static const String _termsAndConditionsText = '''Welcome to SymptomAid. Please read these Terms & Conditions carefully before using the application. By creating an account or using SymptomAid, you agree to these terms.

1. Purpose of the Application

SymptomAid is an AI-powered symptom assistance application designed to provide general health information and educational guidance. The information provided is intended to help users better understand common symptoms and should not be considered professional medical advice.

2. No Medical Diagnosis

SymptomAid does not diagnose diseases, prescribe medications, or replace licensed healthcare professionals. AI-generated responses are for informational purposes only and should not be relied upon as the sole basis for medical decisions.

If you are experiencing severe symptoms, difficulty breathing, chest pain, heavy bleeding, loss of consciousness, or any medical emergency, immediately contact your local emergency services or visit the nearest hospital.

3. AI-Generated Responses

The application uses Artificial Intelligence to generate responses based on the information you provide. Although we strive to provide helpful and accurate information, AI responses may be incomplete, inaccurate, outdated, or inappropriate for your specific situation.

You acknowledge that any decisions regarding your health remain your own responsibility.

4. User Responsibilities

By using SymptomAid, you agree to:

• Provide accurate information whenever possible.
• Use the application responsibly.
• Consult a licensed healthcare professional for medical concerns.
• Not misuse the application for illegal, harmful, or fraudulent activities.
• Not attempt to disrupt, hack, or interfere with the application's services.

5. Account Security

You are responsible for maintaining the confidentiality of your account credentials, including your password and PIN.

You agree to notify us immediately if you believe your account has been accessed without authorization.

6. Privacy

SymptomAid collects personal information necessary to provide its services, including account information and health-related data that you voluntarily provide.

Your information is used to:

• Personalize AI responses.
• Improve application performance.
• Maintain your account.
• Synchronize your data across devices.

We do not sell your personal information to third parties.

7. Offline Features

Some features of SymptomAid may function without an internet connection. Offline responses are limited and may not contain the most current health information. Once an internet connection becomes available, offline data may be synchronized with your account.

8. Limitation of Liability

To the fullest extent permitted by law, SymptomAid and its developers shall not be liable for any direct, indirect, incidental, or consequential damages resulting from:

• Use of the application.
• Reliance on AI-generated information.
• Incorrect or incomplete responses.
• Delays or interruptions of service.

Use of the application is entirely at your own risk.

9. Intellectual Property

All content, software, logos, designs, and features within SymptomAid are the property of the developers unless otherwise stated.

You may not copy, modify, distribute, reverse engineer, or reproduce any part of the application without permission.

10. Changes to These Terms

We reserve the right to update or modify these Terms & Conditions at any time. Changes become effective immediately after being published within the application.

Continued use of the application after updates constitutes acceptance of the revised Terms.

11. Termination

We reserve the right to suspend or terminate accounts that violate these Terms & Conditions or misuse the application.

12. Acceptance

By selecting "I have read and accept the Terms & Conditions" and using SymptomAid, you acknowledge that:

• You have read these Terms & Conditions.
• You understand that SymptomAid does not replace professional medical advice.
• You agree to use the application responsibly.
• You accept all the terms described above.

Developer: SymptomAid Development Team
Version: 1.0''';

  Future<void> _openForgotPinRecovery() async {
    final wasReset = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => ForgotPinRecoveryScreen(userId: widget.userId)),
    );
    if (wasReset == true && mounted) {
      await _completePinAuthentication();
      if (!mounted) return;
      AppToast.showSuccess(
        context,
        title: 'PIN Reset',
        message: 'Your PIN was reset successfully.',
      );
      await _proceedAfterAuth();
    }
  }

  Future<void> _showForgotPinDialog() async {
    final emailController = TextEditingController();
    final codeController = TextEditingController();
    final newPinController = TextEditingController();
    final confirmPinController = TextEditingController();
    bool codeSent = false;
    bool isLoading = false;
    int resendSeconds = 0;
    String errorMessage = '';

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setStateDialog) {
          Future<void> sendCode({bool resend = false}) async {
            final email = emailController.text.trim().toLowerCase();
            if (!email.contains('@')) {
              setStateDialog(() => errorMessage = 'Enter your account email address.');
              return;
            }
            setStateDialog(() { isLoading = true; errorMessage = ''; });
            try {
              final response = await http.post(
                Uri.parse('$backendUrl/api/pin/request-reset-code'),
                headers: {'Content-Type': 'application/json'},
                body: jsonEncode({'user_id': widget.userId, 'email': email}),
              ).timeout(const Duration(seconds: 30));
              if (!dialogContext.mounted) return;
              if (response.statusCode != 200) {
                final data = jsonDecode(response.body);
                setStateDialog(() => errorMessage = data['detail'] ?? 'Unable to send a code.');
                return;
              }
              setStateDialog(() { codeSent = true; resendSeconds = 30; });
              Future.doWhile(() async {
                await Future.delayed(const Duration(seconds: 1));
                if (!dialogContext.mounted) return false;
                setStateDialog(() => resendSeconds--);
                return resendSeconds > 0;
              });
              if (resend && mounted) {
                AppToast.showSuccess(
                  this.context,
                  title: 'Code Sent',
                  message: 'A new verification code was sent.',
                );
              }
            } catch (_) {
              if (dialogContext.mounted) {
                setStateDialog(() => errorMessage = 'Could not send the code. Please try again.');
              }
            } finally {
              if (dialogContext.mounted) setStateDialog(() => isLoading = false);
            }
          }

          Future<void> resetPin() async {
            if (codeController.text.trim().length != 6) {
              setStateDialog(() => errorMessage = 'Enter the 6-digit verification code.');
              return;
            }
            if (newPinController.text.length != 4 || confirmPinController.text.length != 4) {
              setStateDialog(() => errorMessage = 'Enter a 4-digit new PIN and confirm it.');
              return;
            }
            if (newPinController.text != confirmPinController.text) {
              setStateDialog(() => errorMessage = 'The new PINs do not match.');
              return;
            }
            setStateDialog(() { isLoading = true; errorMessage = ''; });
            try {
              final response = await http.post(
                Uri.parse('$backendUrl/api/pin/reset-forgotten'),
                headers: {'Content-Type': 'application/json'},
                body: jsonEncode({
                  'user_id': widget.userId,
                  'email': emailController.text.trim().toLowerCase(),
                  'code': codeController.text.trim(),
                  'new_pin': newPinController.text,
                }),
              ).timeout(const Duration(seconds: 30));
              if (!dialogContext.mounted) return;
              if (response.statusCode != 200) {
                final data = jsonDecode(response.body);
                setStateDialog(() => errorMessage = data['detail'] ?? 'Unable to reset PIN.');
                return;
              }
              Navigator.of(dialogContext).pop();
              if (!mounted) return;
              AppToast.showSuccess(
                this.context,
                title: 'PIN Reset',
                message: 'Your PIN was reset successfully.',
              );
              await _proceedAfterAuth();
            } catch (_) {
              if (dialogContext.mounted) {
                setStateDialog(() => errorMessage = 'Could not reset PIN. Please try again.');
              }
            } finally {
              if (dialogContext.mounted) setStateDialog(() => isLoading = false);
            }
          }

          InputDecoration inputDecoration(String label) => InputDecoration(
                labelText: label,
                filled: true,
                fillColor: const Color(0xFFF8FAFC),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              );

          return AlertDialog(
            backgroundColor: Colors.white,
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            title: const Row(children: [
              Icon(Icons.lock_reset_rounded, color: Color(0xFF0052CC)),
              SizedBox(width: 10),
              Text('Forgot PIN?', style: TextStyle(fontWeight: FontWeight.w800, color: Color(0xFF0A2540))),
            ]),
            content: SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(
                  codeSent ? 'Enter the email code, then choose a new PIN.' : 'We will send a verification code to your account email.',
                  style: const TextStyle(color: Color(0xFF667085), height: 1.4),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: emailController,
                  enabled: !codeSent && !isLoading,
                  keyboardType: TextInputType.emailAddress,
                  decoration: inputDecoration('Account email address'),
                ),
                if (codeSent) ...[
                  const SizedBox(height: 12),
                  TextField(
                    controller: codeController,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
                    decoration: inputDecoration('6-digit verification code'),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: newPinController,
                    obscureText: true,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(4)],
                    decoration: inputDecoration('New 4-digit PIN'),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: confirmPinController,
                    obscureText: true,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(4)],
                    decoration: inputDecoration('Confirm new PIN'),
                  ),
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton(
                      onPressed: isLoading || resendSeconds > 0 ? null : () => sendCode(resend: true),
                      child: Text(resendSeconds > 0 ? 'Resend code in ${resendSeconds}s' : 'Resend code'),
                    ),
                  ),
                ],
                if (errorMessage.isNotEmpty)
                  Text(errorMessage, style: const TextStyle(color: Colors.red, fontSize: 13)),
              ]),
            ),
            actions: [
              TextButton(onPressed: isLoading ? null : () => Navigator.of(dialogContext).pop(), child: const Text('Cancel')),
              ElevatedButton(
                style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF0052CC), foregroundColor: Colors.white),
                onPressed: isLoading ? null : (codeSent ? resetPin : sendCode),
                child: isLoading
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                    : Text(codeSent ? 'Verify & Reset PIN' : 'Send Code'),
              ),
            ],
          );
        },
      ),
    );
    emailController.dispose();
    codeController.dispose();
    newPinController.dispose();
    confirmPinController.dispose();
  }

  Future<void> _verifyPin() async {
    if (_isLocked) return;
    setState(() => _isLoading = true);
    try {
      final response = await http.post(
        Uri.parse('$backendUrl/api/pin/verify'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'user_id': widget.userId, 'pin': _pin}),
      );

      final prefs = await SharedPreferences.getInstance();
      final keyPrefix = 'pin_${widget.userId}';

      if (response.statusCode == 200) {
        // Success: clear lockout counters and attempt records
        await prefs.remove('${keyPrefix}_failed_attempts');
        await prefs.remove('${keyPrefix}_lockout_level');
        await prefs.remove('${keyPrefix}_lockout_until');
        _wrongAttempts = 0;
        _lockoutLevel = 0;
        _isLocked = false;
        _lockoutTimer?.cancel();

        try {
          final resData = jsonDecode(response.body);
          if (resData is Map && resData.containsKey('has_medical_profile')) {
            await prefs.setBool('has_completed_medical_profile_${widget.userId}', resData['has_medical_profile'] == true);
          }
        } catch (_) {}

        if (!mounted) return;
        await _completePinAuthentication();
        if (!mounted) return;
        await _proceedAfterAuth();
      } else if (response.statusCode == 429) {
        final data = jsonDecode(response.body);
        _lockoutLevel = (_lockoutLevel < 3) ? _lockoutLevel + 1 : 3;
        await prefs.setInt('${keyPrefix}_lockout_level', _lockoutLevel);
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
        await prefs.setInt('${keyPrefix}_lockout_until', lockUntil);
        await prefs.setInt('${keyPrefix}_failed_attempts', 0);
        _triggerShake();
        setState(() => _pin = '');
        _startLockoutCountdown(lockoutSecs);
        if (mounted) {
          AppToast.showError(
            context,
            title: 'Account Locked',
            message: data['detail'] ?? 'Too many attempts. Locked out for ${lockoutSecs ~/ 60} minutes.',
          );
        }
      } else {
        _wrongAttempts++;
        await prefs.setInt('${keyPrefix}_failed_attempts', _wrongAttempts);
        _triggerShake();
        setState(() => _pin = '');

        if (_wrongAttempts >= 3) {
          _lockoutLevel = (_lockoutLevel < 3) ? _lockoutLevel + 1 : 3;
          await prefs.setInt('${keyPrefix}_lockout_level', _lockoutLevel);
          int lockoutSecs = 300; // Level 1 = 5m
          if (_lockoutLevel == 2) {
            lockoutSecs = 900;  // Level 2 = 15m
          } else if (_lockoutLevel >= 3) {
            lockoutSecs = 1800; // Level 3+ = 30m (stays at 30m)
          }
          final lockUntil = DateTime.now().millisecondsSinceEpoch + (lockoutSecs * 1000);
          await prefs.setInt('${keyPrefix}_lockout_until', lockUntil);
          await prefs.setInt('${keyPrefix}_failed_attempts', 0);
          _startLockoutCountdown(lockoutSecs);
          if (mounted) {
            AppToast.showError(
              context,
              title: 'Account Locked',
              message: 'Too many failed attempts. Locked out for ${lockoutSecs ~/ 60} minutes.',
            );
          }
        } else {
          final attemptsLeft = 3 - _wrongAttempts;
          if (mounted) {
            AppToast.showWarning(
              context,
              title: 'Incorrect PIN',
              message: 'Incorrect PIN. $attemptsLeft attempt(s) left before lockout.',
            );
          }
        }
      }
    } catch (_) {
      _triggerShake();
      setState(() => _pin = '');
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  void _triggerShake() {
    _shakeController.forward(from: 0);
  }

  String get _title {
    if (_isSetupMode) {
      if (_isChangingPin) {
        return _isConfirming ? 'Confirm New PIN' : 'Create New PIN';
      }
      return _isConfirming ? 'Confirm Your PIN' : 'Set Up Your PIN';
    }
    return 'Enter Your PIN';
  }

  String get _subtitle {
    if (_isSetupMode) {
      return _isConfirming
          ? 'Please re-enter your PIN to confirm'
          : _isChangingPin
              ? 'Choose a new 4-digit PIN'
              : 'Please choose a 4-digit PIN to continue';
    }
    return 'Enter your 4-digit PIN to continue';
  }

  String get _currentPin => _isConfirming ? _confirmPin : _pin;

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // A PIN verification screen must never be dismissed with Android Back.
      // Only the optional Change PIN flow may return to Settings.
      canPop: _isChangingPin,
      child: Scaffold(
      backgroundColor: Colors.white,
      body: SafeArea(
        child: SingleChildScrollView(
          padding: EdgeInsets.symmetric(
            horizontal: Responsive.isCompact(context) ? 16.0 : 32.0,
            vertical: 12.0,
          ),
          child: ResponsiveCenter(
            maxWidth: 450,
            padding: EdgeInsets.zero,
            child: Column(
              children: [
              const SizedBox(height: 16),

              // App logo / icon
              Container(
                width: 72,
                height: 72,
                decoration: BoxDecoration(
                  color: const Color(0xFFEBF2FF),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: const Icon(Icons.lock_rounded, size: 38, color: Color(0xFF0052CC)),
              ),
              const SizedBox(height: 16),

              Text(
                _title,
                style: const TextStyle(
                  fontSize: 26,
                  fontWeight: FontWeight.w900,
                  color: Color(0xFF0A2540),
                ),
              ),
              const SizedBox(height: 10),
              Text(
                _isLocked
                    ? 'Too many failed attempts. Try again in ${_formatLockoutTime(_lockSecondsLeft)}'
                    : _subtitle,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w500,
                  color: _isLocked ? Colors.red : Colors.black54,
                  height: 1.4,
                ),
              ),

              // Info banner for new users on first setup step
              if (_isSetupMode && !_isConfirming) ...[
                const SizedBox(height: 20),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  decoration: BoxDecoration(
                    color: const Color(0xFFEBF3FF),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFF0052CC).withOpacity(0.3)),
                  ),
                  child: const Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.info_outline_rounded, color: Color(0xFF0052CC), size: 18),
                      SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'This PIN will be needed every time you log in. Please remember it!',
                          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: Color(0xFF0052CC), height: 1.5),
                        ),
                      ),
                    ],
                  ),
                ),
              ],

              const SizedBox(height: 20),

              // PIN Dots with shake animation
              AnimatedBuilder(
                animation: _shakeAnimation,
                builder: (context, child) {
                  final offset = _shakeController.isAnimating
                      ? Offset(12 * (0.5 - _shakeAnimation.value).abs() * (_shakeAnimation.value > 0.5 ? 1 : -1), 0)
                      : Offset.zero;
                  return Transform.translate(
                    offset: offset,
                    child: child,
                  );
                },
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: List.generate(4, (i) {
                    final filled = i < _currentPin.length;
                    return AnimatedContainer(
                      duration: const Duration(milliseconds: 200),
                      margin: const EdgeInsets.symmetric(horizontal: 12),
                      width: 22,
                      height: 22,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: filled ? const Color(0xFF0052CC) : Colors.transparent,
                        border: Border.all(
                          color: filled ? const Color(0xFF0052CC) : Colors.grey.shade400,
                          width: 2.5,
                        ),
                      ),
                    );
                  }),
                ),
              ),

              const SizedBox(height: 20),

              // Numeric Keypad
              if (_isLoading)
                const CircularProgressIndicator(color: Color(0xFF0052CC))
              else ...[
                for (final row in [
                  ['1', '2', '3'],
                  ['4', '5', '6'],
                  ['7', '8', '9'],
                  ['', '0', 'del'],
                ])
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                      children: row.map((key) {
                        final isCompact = Responsive.isCompact(context);
                        if (key.isEmpty) {
                          return SizedBox(width: isCompact ? 70 : 80, height: isCompact ? 56 : 64);
                        }
                        if (key == 'del') {
                          return _buildKeyButton(
                            child: const Icon(Icons.backspace_outlined, size: 24, color: Color(0xFF0A2540)),
                            onTap: _onBackspace,
                          );
                        }
                        return _buildKeyButton(
                          child: Text(
                            key,
                            style: const TextStyle(
                              fontSize: 26,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFF0A2540),
                            ),
                          ),
                          onTap: () => _onDigit(key),
                        );
                      }).toList(),
                    ),
                  ),
              ],

              const SizedBox(height: 16),

              // Setup mode: back step; Verify mode: skip/logout option
              if (_isSetupMode && _isConfirming)
                TextButton(
                  onPressed: () => setState(() {
                    _isConfirming = false;
                    _pin = '';
                    _confirmPin = '';
                  }),
                  child: const Text('← Back', style: TextStyle(color: Color(0xFF0052CC))),
                ),

              if (!_isSetupMode)
                TextButton.icon(
                  onPressed: _isLoading || _isLocked ? null : _openForgotPinRecovery,
                  icon: const Icon(Icons.lock_reset_rounded, size: 18),
                  label: const Text('Forgot PIN?'),
                  style: TextButton.styleFrom(foregroundColor: const Color(0xFF0052CC)),
                ),

              TextButton(
                onPressed: () async {
                  final prefs = await SharedPreferences.getInstance();
                  await prefs.remove('user_id');
                  await prefs.remove('user_name');
                  await prefs.remove('pending_user_name');
                  await prefs.remove('pin_verified_session');
                  if (!mounted) return;
                  Navigator.of(context).pushAndRemoveUntil(
                    MaterialPageRoute(builder: (_) => const LoginScreen()),
                    (route) => false,
                  );
                },
                child: Text('Back to Login', style: TextStyle(color: Colors.grey.shade500)),
              ),

              const SizedBox(height: 16),
            ],
          ),
          ),
        ),
      ),
    ),
    );
  }

  Widget _buildKeyButton({required Widget child, required VoidCallback onTap}) {
    return _PinKeyButton(
      isLocked: _isLocked,
      onTap: onTap,
      child: child,
    );
  }
}

class ForgotPinRecoveryScreen extends StatefulWidget {
  final int userId;

  const ForgotPinRecoveryScreen({super.key, required this.userId});

  @override
  State<ForgotPinRecoveryScreen> createState() => _ForgotPinRecoveryScreenState();
}

class _ForgotPinRecoveryScreenState extends State<ForgotPinRecoveryScreen> {
  final _emailController = TextEditingController();
  final _codeController = TextEditingController();
  final _newPinController = TextEditingController();
  final _confirmPinController = TextEditingController();
  Timer? _resendTimer;
  bool _codeSent = false;
  bool _isLoading = false;
  int _resendSeconds = 0;
  String _errorMessage = '';

  @override
  void dispose() {
    _resendTimer?.cancel();
    _emailController.dispose();
    _codeController.dispose();
    _newPinController.dispose();
    _confirmPinController.dispose();
    super.dispose();
  }

  void _startCooldown() {
    _resendTimer?.cancel();
    setState(() => _resendSeconds = 30);
    _resendTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted || _resendSeconds <= 1) {
        timer.cancel();
        if (mounted) setState(() => _resendSeconds = 0);
      } else {
        setState(() => _resendSeconds--);
      }
    });
  }

  Future<void> _sendCode({bool resend = false}) async {
    final email = _emailController.text.trim().toLowerCase();
    if (!email.contains('@')) {
      setState(() => _errorMessage = 'Enter your account email address.');
      return;
    }
    setState(() {
      _isLoading = true;
      _errorMessage = '';
    });
    try {
      final response = await http.post(
        Uri.parse('$backendUrl/api/pin/request-reset-code'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({'user_id': widget.userId, 'email': email}),
      ).timeout(const Duration(seconds: 30));
      if (!mounted) return;
      if (response.statusCode != 200) {
        final data = jsonDecode(response.body);
        setState(() => _errorMessage = data['detail'] ?? 'Unable to send a code.');
        return;
      }
      setState(() => _codeSent = true);
      _startCooldown();
      if (resend) {
        AppToast.showSuccess(
          context,
          title: 'Code Sent',
          message: 'A new verification code was sent.',
        );
      }
    } catch (_) {
      if (mounted) setState(() => _errorMessage = 'Could not send the code. Please try again.');
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _resetPin() async {
    if (_codeController.text.trim().length != 6) {
      setState(() => _errorMessage = 'Enter the 6-digit verification code.');
      return;
    }
    if (_newPinController.text.length != 4 || _confirmPinController.text.length != 4) {
      setState(() => _errorMessage = 'Enter and confirm a 4-digit PIN.');
      return;
    }
    if (_newPinController.text != _confirmPinController.text) {
      setState(() => _errorMessage = 'The new PINs do not match.');
      return;
    }
    setState(() {
      _isLoading = true;
      _errorMessage = '';
    });
    try {
      final response = await http.post(
        Uri.parse('$backendUrl/api/pin/reset-forgotten'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'user_id': widget.userId,
          'email': _emailController.text.trim().toLowerCase(),
          'code': _codeController.text.trim(),
          'new_pin': _newPinController.text,
        }),
      ).timeout(const Duration(seconds: 30));
      if (!mounted) return;
      if (response.statusCode != 200) {
        final data = jsonDecode(response.body);
        setState(() => _errorMessage = data['detail'] ?? 'Unable to reset PIN.');
        return;
      }
      Navigator.of(context).pop(true);
    } catch (_) {
      if (mounted) setState(() => _errorMessage = 'Could not reset PIN. Please try again.');
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  InputDecoration _inputDecoration(String label, {String? hint}) => InputDecoration(
        labelText: label,
        hintText: hint,
        filled: true,
        fillColor: const Color(0xFFF8FAFC),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: Color(0xFFD7E0EC)),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        leading: IconButton(onPressed: _isLoading ? null : () => Navigator.pop(context), icon: const Icon(Icons.arrow_back_ios_new_rounded)),
        title: const Text('Reset PIN', style: TextStyle(fontWeight: FontWeight.w800, color: Color(0xFF0A2540))),
        centerTitle: true,
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: EdgeInsets.symmetric(
            horizontal: Responsive.horizontalPadding(context),
            vertical: 28.0,
          ),
          child: ResponsiveCenter(
            maxWidth: 480,
            padding: EdgeInsets.zero,
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Container(
              width: 76,
              height: 76,
              alignment: Alignment.center,
              decoration: BoxDecoration(color: const Color(0xFFEBF2FF), borderRadius: BorderRadius.circular(22)),
              child: const Icon(Icons.lock_reset_rounded, size: 40, color: Color(0xFF0052CC)),
            ),
            const SizedBox(height: 22),
            const Text('Forgot your PIN?', textAlign: TextAlign.center, style: TextStyle(fontSize: 25, fontWeight: FontWeight.w900, color: Color(0xFF0A2540))),
            const SizedBox(height: 10),
            Text(
              _codeSent
                  ? 'Enter the code sent to your account email and create a new PIN.'
                  : 'We will verify your account email before you can create a new PIN.',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Color(0xFF667085), height: 1.45),
            ),
            const SizedBox(height: 28),
            TextField(
              controller: _emailController,
              enabled: !_codeSent && !_isLoading,
              keyboardType: TextInputType.emailAddress,
              decoration: _inputDecoration('Account email address', hint: 'you@example.com'),
            ),
            if (_codeSent) ...[
              const SizedBox(height: 16),
              TextField(
                controller: _codeController,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
                decoration: _inputDecoration('6-digit verification code'),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _newPinController,
                obscureText: true,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(4)],
                decoration: _inputDecoration('New 4-digit PIN'),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _confirmPinController,
                obscureText: true,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(4)],
                decoration: _inputDecoration('Confirm new PIN'),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: _isLoading || _resendSeconds > 0 ? null : () => _sendCode(resend: true),
                  child: Text(_resendSeconds > 0 ? 'Resend code in ${_resendSeconds}s' : 'Resend code'),
                ),
              ),
            ],
            if (_errorMessage.isNotEmpty) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(color: const Color(0xFFFFF1F1), borderRadius: BorderRadius.circular(10)),
                child: Text(_errorMessage, style: const TextStyle(color: Color(0xFFB42318))),
              ),
            ],
            const SizedBox(height: 24),
            SizedBox(
              height: 52,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF0052CC), foregroundColor: Colors.white, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14))),
                onPressed: _isLoading ? null : (_codeSent ? _resetPin : _sendCode),
                child: _isLoading
                    ? const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                    : Text(_codeSent ? 'Verify & Reset PIN' : 'Send Verification Code', style: const TextStyle(fontWeight: FontWeight.w700)),
              ),
            ),
          ]),
          ),
        ),
      ),
    );
  }
}

class _PinKeyButton extends StatefulWidget {
  final bool isLocked;
  final VoidCallback onTap;
  final Widget child;

  const _PinKeyButton({
    required this.isLocked,
    required this.onTap,
    required this.child,
  });

  @override
  State<_PinKeyButton> createState() => _PinKeyButtonState();
}

class _PinKeyButtonState extends State<_PinKeyButton>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _scaleAnimation;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 120),
      reverseDuration: const Duration(milliseconds: 200),
    );
    _scaleAnimation = Tween<double>(begin: 1.0, end: 0.85).animate(
      CurvedAnimation(parent: _controller, curve: Curves.easeInOut),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _handleTap() {
    if (widget.isLocked) return;
    _controller.forward().then((_) {
      _controller.reverse();
    });
    widget.onTap();
  }

  @override
  Widget build(BuildContext context) {
    final isCompact = Responsive.isCompact(context);
    return GestureDetector(
      onTapDown: widget.isLocked ? null : (_) => _controller.forward(),
      onTapUp: widget.isLocked ? null : (_) {
        _controller.reverse();
        widget.onTap();
      },
      onTapCancel: widget.isLocked ? null : () => _controller.reverse(),
      child: ScaleTransition(
        scale: _scaleAnimation,
        child: Container(
          width: isCompact ? 70 : 80,
          height: isCompact ? 56 : 64,
          decoration: BoxDecoration(
            color: widget.isLocked ? Colors.grey.shade100 : const Color(0xFFF4F7FF),
            borderRadius: BorderRadius.circular(16),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.04),
                blurRadius: 4,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          child: Center(child: widget.child),
        ),
      ),
    );
  }
}
