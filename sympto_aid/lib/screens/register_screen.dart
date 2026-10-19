import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../constants.dart';
import '../services/device_service.dart';
import '../utils/responsive.dart';
import '../utils/app_toast.dart';
import 'verification_success_screen.dart';

class RegisterScreen extends StatefulWidget {
  const RegisterScreen({super.key});

  @override
  State<RegisterScreen> createState() => _RegisterScreenState();
}

class _RegisterScreenState extends State<RegisterScreen> {
  final _fullNameController = TextEditingController();
  final _emailController = TextEditingController();
  final _passwordController = TextEditingController();
  final _confirmPasswordController = TextEditingController();
  bool _isLoading = false;
  bool _isPasswordVisible = false;
  bool _isConfirmPasswordVisible = false;

  static const List<String> _allowedDomains = [
    'gmail.com',
    'yahoo.com',
    'outlook.com',
    'hotmail.com',
    'icloud.com',
  ];

  @override
  void initState() {
    super.initState();
    _emailController.addListener(_onEmailChanged);
  }

  void _onEmailChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _emailController.removeListener(_onEmailChanged);
    _fullNameController.dispose();
    _emailController.dispose();
    _passwordController.dispose();
    _confirmPasswordController.dispose();
    super.dispose();
  }

  bool _isAllowedEmailDomain(String email) {
    final lower = email.trim().toLowerCase();
    final parts = lower.split('@');
    if (parts.length != 2 || parts[0].isEmpty) return false;
    return _allowedDomains.contains(parts[1]);
  }

  void _applyDomain(String domain) {
    final text = _emailController.text.trim();
    String prefix = text;
    if (prefix.contains('@')) {
      prefix = prefix.split('@').first;
    }
    if (prefix.isEmpty) {
      _emailController.text = '@$domain';
    } else {
      _emailController.text = '$prefix@$domain';
    }
    _emailController.selection = TextSelection.fromPosition(
      TextPosition(offset: _emailController.text.length),
    );
    setState(() {});
  }

  void _showFloatingFeedback(
    BuildContext ctx, {
    required String title,
    required String message,
    IconData icon = Icons.info_outline_rounded,
    Color accentColor = const Color(0xFFEF4444),
    Duration duration = const Duration(seconds: 4),
  }) {
    AppToast.show(
      ctx,
      title: title,
      message: message,
      icon: icon,
      accentColor: accentColor,
      duration: duration,
    );
  }

  Future<void> _register() async {
    final name = _fullNameController.text.trim();
    final email = _emailController.text.trim();
    final password = _passwordController.text;
    final confirmPassword = _confirmPasswordController.text;

    if (name.isEmpty || email.isEmpty || password.isEmpty || confirmPassword.isEmpty) {
      _showFloatingFeedback(
        context,
        title: 'Missing Information',
        message: 'Please fill in all fields before registering.',
        icon: Icons.edit_note_rounded,
        accentColor: const Color(0xFFF59E0B),
      );
      return;
    }

    if (password != confirmPassword) {
      _showFloatingFeedback(
        context,
        title: 'Password Mismatch',
        message: 'Passwords do not match. Please verify and try again.',
        icon: Icons.lock_reset_rounded,
        accentColor: const Color(0xFFEF4444),
      );
      return;
    }

    if (password.length < 6) {
      _showFloatingFeedback(
        context,
        title: 'Weak Password',
        message: 'Password must be at least 6 characters long.',
        icon: Icons.password_rounded,
        accentColor: const Color(0xFFF59E0B),
      );
      return;
    }

    if (!_isAllowedEmailDomain(email)) {
      _showFloatingFeedback(
        context,
        title: 'Unsupported Email Provider',
        message: 'Only Gmail, Yahoo, Outlook, Hotmail, or iCloud email addresses are allowed.',
        icon: Icons.mark_email_unread_rounded,
        accentColor: const Color(0xFFEF4444),
      );
      return;
    }

    setState(() => _isLoading = true);

    try {
      final response = await http.post(
        Uri.parse('$backendUrl/api/send-verification-code?check_existing=true'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'email': _emailController.text.trim(),
        }),
      ).timeout(const Duration(seconds: 60));


      final data = jsonDecode(response.body);

      if (response.statusCode == 200) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).hideCurrentSnackBar();
        final String? fallbackCode = data['code']?.toString();
        _showOtpDialog(initialCode: fallbackCode);
      } else if (response.statusCode == 409 || (data['detail'] != null && data['detail'].toString().toLowerCase().contains('already registered'))) {
        if (!mounted) return;
        _showAlreadyRegisteredDialog(_emailController.text.trim());
      } else {
        if (!mounted) return;
        _showFloatingFeedback(
          context,
          title: 'Registration Error',
          message: data['detail'] ?? 'Failed to send verification code',
          icon: Icons.error_outline_rounded,
          accentColor: const Color(0xFFEF4444),
        );
      }
    } catch (e) {
      if (!mounted) return;
      _showFloatingFeedback(
        context,
        title: 'Connection Failed',
        message: 'Cannot connect to server. Please check your network.',
        icon: Icons.wifi_off_rounded,
        accentColor: const Color(0xFFEF4444),
      );
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  void _showAlreadyRegisteredDialog(String email) {
    if (!mounted) return;
    showDialog(
      context: context,
      barrierDismissible: true,
      builder: (dialogCtx) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
        backgroundColor: Colors.white,
        elevation: 8,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Icon Badge
              Container(
                width: 64,
                height: 64,
                decoration: BoxDecoration(
                  color: const Color(0xFFFEF2F2),
                  shape: BoxShape.circle,
                  border: Border.all(color: const Color(0xFFFEE2E2), width: 2),
                ),
                child: const Icon(
                  Icons.account_circle_rounded,
                  color: Color(0xFFEF4444),
                  size: 36,
                ),
              ),
              const SizedBox(height: 18),

              // Title
              const Text(
                'Account Already Exists',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 19,
                  fontWeight: FontWeight.w800,
                  color: Color(0xFF0A2540),
                  letterSpacing: -0.3,
                ),
              ),
              const SizedBox(height: 10),

              // Description
              RichText(
                textAlign: TextAlign.center,
                text: TextSpan(
                  style: const TextStyle(
                    fontSize: 13.5,
                    color: Color(0xFF64748B),
                    height: 1.5,
                  ),
                  children: [
                    const TextSpan(text: "The email "),
                    TextSpan(
                      text: email,
                      style: const TextStyle(
                        fontWeight: FontWeight.w700,
                        color: Color(0xFF0A2540),
                      ),
                    ),
                    const TextSpan(text: " is already registered with SymptoAid. Would you like to log in instead?"),
                  ],
                ),
              ),
              const SizedBox(height: 24),

              // Primary Action: Log In Instead
              SizedBox(
                width: double.infinity,
                height: 48,
                child: ElevatedButton.icon(
                  onPressed: () {
                    Navigator.pop(dialogCtx);
                    Navigator.pop(context, email);
                  },
                  icon: const Icon(Icons.login_rounded, size: 18),
                  label: const Text(
                    'Log In to Account',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                  ),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF0052CC),
                    foregroundColor: Colors.white,
                    elevation: 0,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 8),

              // Secondary Action: Use Different Email
              SizedBox(
                width: double.infinity,
                child: TextButton(
                  onPressed: () => Navigator.pop(dialogCtx),
                  style: TextButton.styleFrom(
                    foregroundColor: const Color(0xFF64748B),
                    padding: const EdgeInsets.symmetric(vertical: 10),
                  ),
                  child: const Text(
                    'Use a Different Email',
                    style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13.5),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showOtpDialog({String? initialCode}) {
    final List<TextEditingController> digitControllers = List.generate(6, (i) => TextEditingController(
      text: (initialCode != null && initialCode.length == 6) ? initialCode[i] : '',
    ));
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
                        child: const Icon(Icons.verified_user_rounded, color: Color(0xFF3B82F6), size: 30),
                      ),
                    const SizedBox(height: 16),

                    // Title
                    const Text('Email Verification', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: Color(0xFF0A2540))),
                    const SizedBox(height: 10),

                    // Description
                    RichText(
                      textAlign: TextAlign.center,
                      text: TextSpan(
                        style: const TextStyle(fontSize: 13.5, color: Colors.grey, height: 1.4),
                        children: [
                          const TextSpan(text: "We've sent a 6-digit verification code to "),
                          TextSpan(text: _emailController.text.trim(), style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
                          const TextSpan(text: ". Please enter it below to verify your account."),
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

                    // Verify Account Button
                    SizedBox(
                      width: double.infinity,
                      height: 48,
                      child: ElevatedButton(
                        onPressed: isVerifying ? null : () async {
                          final otp = getOtp();
                          if (otp.length != 6) return;
                          setStateDialog(() => isVerifying = true);

                          try {
                            final verifyRes = await http.post(
                              Uri.parse('$backendUrl/api/verify-code'),
                              headers: {'Content-Type': 'application/json'},
                              body: jsonEncode({
                                'email': _emailController.text.trim(),
                                'code': otp,
                              }),
                            ).timeout(const Duration(seconds: 30));

                            if (verifyRes.statusCode == 200) {
                              await _finalizeRegistration();
                            } else {
                              final errorData = jsonDecode(verifyRes.body);
                              if (!dialogContext.mounted) return;
                              _showFloatingFeedback(
                                dialogContext,
                                title: 'Invalid Code',
                                message: errorData['detail'] ?? 'Verification code is invalid or has expired.',
                                icon: Icons.pin_outlined,
                                accentColor: const Color(0xFFEF4444),
                              );
                              setStateDialog(() => isVerifying = false);
                            }
                          } catch (e) {
                            if (!dialogContext.mounted) return;
                            _showFloatingFeedback(
                              dialogContext,
                              title: 'Verification Error',
                              message: 'Failed to verify code. Please try again.',
                              icon: Icons.error_outline_rounded,
                              accentColor: const Color(0xFFEF4444),
                            );
                            setStateDialog(() => isVerifying = false);
                          }
                        },
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF3B82F6),
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                          elevation: 0,
                        ),
                        child: isVerifying
                            ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2))
                            : const Text('Verify Account', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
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
                                'New verification code sent successfully. Please check your email.',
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
                            Uri.parse('$backendUrl/api/send-verification-code?check_existing=true'),
                            headers: {'Content-Type': 'application/json'},
                            body: jsonEncode({'email': _emailController.text.trim()}),
                          ).timeout(const Duration(seconds: 60));
                          final data = jsonDecode(response.body);
                          if (response.statusCode == 200) {
                            if (!dialogContext.mounted) return;
                            final String? newCode = data['code']?.toString();
                            if (newCode != null && newCode.length == 6) {
                              for (int i = 0; i < 6; i++) {
                                digitControllers[i].text = newCode[i];
                              }
                            }
                            setStateDialog(() {
                              isResending = false;
                              resendMessage = 'sent';
                            });
                            startResendCooldown();
                          } else {
                            if (!dialogContext.mounted) return;
                            setStateDialog(() => isResending = false);
                            _showFloatingFeedback(
                              dialogContext,
                              title: 'Resend Failed',
                              message: data['detail'] ?? 'Failed to send verification code.',
                              icon: Icons.error_outline_rounded,
                              accentColor: const Color(0xFFEF4444),
                            );
                          }
                        } catch (e) {
                          if (!dialogContext.mounted) return;
                          setStateDialog(() => isResending = false);
                          _showFloatingFeedback(
                            dialogContext,
                            title: 'Connection Failed',
                            message: 'Cannot connect to server.',
                            icon: Icons.wifi_off_rounded,
                            accentColor: const Color(0xFFEF4444),
                          );
                        }
                      },
                      child: RichText(
                        text: TextSpan(
                          style: TextStyle(fontSize: 13, color: Colors.grey),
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
                                    : const Color(0xFF3B82F6),
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),

                    // Change Email
                    GestureDetector(
                      onTap: isVerifying ? null : () => Navigator.pop(dialogContext),
                      child: RichText(
                        text: const TextSpan(
                          style: TextStyle(fontSize: 13, color: Colors.grey),
                          children: [
                            TextSpan(text: "Wrong email address? "),
                            TextSpan(text: "Change Email", style: TextStyle(color: Color(0xFF3B82F6), fontWeight: FontWeight.w600)),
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

  Future<void> _finalizeRegistration() async {
    try {
      final deviceId = await DeviceService.getDeviceId();
      final deviceName = DeviceService.getDeviceName();

      final response = await http.post(
        Uri.parse('$backendUrl/api/register'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'email': _emailController.text.trim(),
          'password': _passwordController.text,
          'full_name': _fullNameController.text.trim(),
          'phone_number': 'Not specified',
          'device_id': deviceId,
          'device_name': deviceName,
        }),
      ).timeout(const Duration(seconds: 30));

      final data = jsonDecode(response.body);

      if (response.statusCode == 200) {
        final prefs = await SharedPreferences.getInstance();
        // Do not create a signed-in session until the new user has set a PIN.
        await prefs.remove('user_id');
        await prefs.remove('user_name');
        await prefs.remove('pin_verified_session');

        String rawEmail = _emailController.text.trim();
        String namePart = rawEmail.split('@')[0]; 
        String capitalizedName = namePart[0].toUpperCase() + namePart.substring(1).toLowerCase();
        
        String displayName = _fullNameController.text.trim().isNotEmpty 
            ? _fullNameController.text.trim() 
            : capitalizedName;
            
        await prefs.setString('pending_user_name', displayName);

        if (!mounted) return;
        Navigator.pop(context); 
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(
            builder: (context) => VerificationSuccessScreen(
              userId: data['user_id'],
            ),
          ),
        );
      } else if (response.statusCode == 409 || (data['detail'] != null && data['detail'].toString().toLowerCase().contains('already registered'))) {
        if (!mounted) return;
        Navigator.pop(context);
        _showAlreadyRegisteredDialog(_emailController.text.trim());
      } else {
        if (!mounted) return;
        Navigator.pop(context); 
        _showFloatingFeedback(
          context,
          title: 'Registration Failed',
          message: data['detail'] ?? 'Registration failed. Please try again.',
          icon: Icons.error_outline_rounded,
          accentColor: const Color(0xFFEF4444),
        );
      }
    } catch (e) {
      if (!mounted) return;
      Navigator.pop(context); 
      _showFloatingFeedback(
        context,
        title: 'Connection Failed',
        message: 'Cannot connect to server. Please check your network.',
        icon: Icons.wifi_off_rounded,
        accentColor: const Color(0xFFEF4444),
      );
    }
  }

  Widget? _buildEmailSuffixIcon() {
    final email = _emailController.text.trim();
    if (email.isEmpty) return null;

    if (_isAllowedEmailDomain(email)) {
      return const Tooltip(
        message: 'Valid email domain',
        child: Icon(Icons.check_circle_rounded, color: Color(0xFF10B981), size: 20),
      );
    }

    if (email.contains('@')) {
      final parts = email.split('@');
      if (parts.length > 1 && parts[1].isNotEmpty && (parts[1].contains('.') || parts[1].length >= 3)) {
        return const Tooltip(
          message: 'Unsupported provider',
          child: Icon(Icons.error_outline_rounded, color: Color(0xFFEF4444), size: 20),
        );
      }
    }

    return IconButton(
      icon: const Icon(Icons.clear_rounded, size: 18, color: Color(0xFF94A3B8)),
      onPressed: () {
        _emailController.clear();
        setState(() {});
      },
    );
  }

  Widget _buildEmailDomainHelper() {
    final email = _emailController.text.trim();
    final hasAt = email.contains('@');
    final isAllowed = _isAllowedEmailDomain(email);

    if (hasAt) {
      final parts = email.split('@');
      if (parts.length > 1 && parts[1].isNotEmpty && !isAllowed && (parts[1].contains('.') || parts[1].length >= 3)) {
        return Container(
          width: double.infinity,
          margin: const EdgeInsets.only(top: 8),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
          decoration: BoxDecoration(
            color: const Color(0xFFFEF2F2),
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: const Color(0xFFFCA5A5)),
          ),
          child: const Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.error_outline_rounded, size: 16, color: Color(0xFFDC2626)),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Only Gmail, Yahoo, Outlook, Hotmail, or iCloud email addresses are allowed.',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: Color(0xFF991B1B),
                    height: 1.3,
                  ),
                ),
              ),
            ],
          ),
        );
      }
    }

    if (isAllowed) {
      return Container(
        width: double.infinity,
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: const Color(0xFFF0FDF4),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: const Color(0xFF86EFAC)),
        ),
        child: const Row(
          children: [
            Icon(Icons.check_circle_outline_rounded, size: 15, color: Color(0xFF16A34A)),
            SizedBox(width: 7),
            Expanded(
              child: Text(
                'Supported email domain recognized.',
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFF166534),
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 8),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          physics: const BouncingScrollPhysics(),
          child: Row(
            children: _allowedDomains.map((domain) {
              return Padding(
                padding: const EdgeInsets.only(right: 6),
                child: InkWell(
                  onTap: () => _applyDomain(domain),
                  borderRadius: BorderRadius.circular(8),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF1F5F9),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(color: const Color(0xFFE2E8F0)),
                    ),
                    child: Text(
                      '@$domain',
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF0052CC),
                      ),
                    ),
                  ),
                ),
              );
            }).toList(),
          ),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            const Icon(Icons.verified_user_outlined, size: 13, color: Color(0xFF64748B)),
            const SizedBox(width: 5),
            Text(
              'Allowed: Gmail, Yahoo, Outlook, Hotmail, iCloud',
              style: TextStyle(fontSize: 11, color: Colors.grey.shade600, fontWeight: FontWeight.w500),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF5F8FC),
      appBar: AppBar(
        title: const Text('Create Account', style: TextStyle(fontWeight: FontWeight.bold)), 
        backgroundColor: const Color(0xFFF5F8FC), 
        foregroundColor: const Color(0xFF0A2540),
        elevation: 0,
        centerTitle: true,
      ),
      body: Center(
        child: SingleChildScrollView(
          padding: EdgeInsets.symmetric(
            horizontal: Responsive.horizontalPadding(context),
            vertical: 24.0,
          ),
          child: ResponsiveCenter(
            maxWidth: 480,
            padding: EdgeInsets.zero,
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
              const Icon(Icons.security, size: 60, color: Color(0xFF00875A)), // Medical Green Icon
              const SizedBox(height: 16),
              const Text('Secure Registration', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w900, color: Color(0xFF0A2540))),
              const SizedBox(height: 8),
              const Text('Your medical data is encrypted and securely stored.', textAlign: TextAlign.center, style: TextStyle(color: Colors.grey, fontSize: 14)),
              const SizedBox(height: 40),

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
                      controller: _fullNameController,
                      autofillHints: const [],
                      decoration: InputDecoration(
                        labelText: 'Full Name',
                        prefixIcon: const Icon(Icons.person_outline_rounded, color: Color(0xFF0052CC), size: 20),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        contentPadding: const EdgeInsets.symmetric(vertical: 16, horizontal: 16),
                      ),
                      textCapitalization: TextCapitalization.words,
                    ),

                    const SizedBox(height: 18),
                    TextField(
                      controller: _emailController,
                      autofillHints: const [],
                      decoration: InputDecoration(
                        labelText: 'Email Address',
                        hintText: 'e.g. yourname@gmail.com',
                        prefixIcon: const Icon(Icons.email_outlined, color: Color(0xFF0052CC), size: 20),
                        suffixIcon: _buildEmailSuffixIcon(),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        contentPadding: const EdgeInsets.symmetric(vertical: 16, horizontal: 16),
                      ),
                      keyboardType: TextInputType.emailAddress,
                    ),
                    _buildEmailDomainHelper(),

                    const SizedBox(height: 18),
                    TextField(
                      controller: _passwordController,
                      autofillHints: const [],
                      decoration: InputDecoration(
                        labelText: 'Password',
                        prefixIcon: const Icon(Icons.lock_outline_rounded, color: Color(0xFF0052CC), size: 20),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        contentPadding: const EdgeInsets.symmetric(vertical: 16, horizontal: 16),
                        suffixIcon: IconButton(
                          icon: Icon(_isPasswordVisible ? Icons.visibility : Icons.visibility_off, color: const Color(0xFF64748B)),
                          onPressed: () {
                            setState(() {
                              _isPasswordVisible = !_isPasswordVisible;
                            });
                          },
                        ),
                      ),
                      obscureText: !_isPasswordVisible,
                    ),
                    const SizedBox(height: 18),
                    TextField(
                      controller: _confirmPasswordController,
                      autofillHints: const [],
                      decoration: InputDecoration(
                        labelText: 'Confirm Password',
                        prefixIcon: const Icon(Icons.shield_outlined, color: Color(0xFF0052CC), size: 20),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                        contentPadding: const EdgeInsets.symmetric(vertical: 16, horizontal: 16),
                        suffixIcon: IconButton(
                          icon: Icon(_isConfirmPasswordVisible ? Icons.visibility : Icons.visibility_off, color: const Color(0xFF64748B)),
                          onPressed: () {
                            setState(() {
                              _isConfirmPasswordVisible = !_isConfirmPasswordVisible;
                            });
                          },
                        ),
                      ),
                      obscureText: !_isConfirmPasswordVisible,
                    ),
                    const SizedBox(height: 32),
                    SizedBox(
                      width: double.infinity,
                      height: 56,
                      child: ElevatedButton(
                        onPressed: _isLoading ? null : _register,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF00875A), // Medical Green for Register
                          foregroundColor: Colors.white,
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                          elevation: 1,
                        ),
                        child: _isLoading 
                          ? const CircularProgressIndicator(color: Colors.white) 
                          : const Text('Register', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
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
}
