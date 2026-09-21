import 'dart:io';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:image_picker/image_picker.dart';
import '../constants.dart';
import '../services/app_update_service.dart';
import '../utils/responsive.dart';
import 'login_screen.dart';
import 'pin_screen.dart';
import 'onboarding_screen.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  int? _userId;

  @override
  void initState() {
    super.initState();
    _loadUserId();
  }

  Future<void> _loadUserId() async {
    final prefs = await SharedPreferences.getInstance();
    setState(() {
      _userId = prefs.getInt('user_id');
    });
  }

  String _safeExtractError(dynamic body, String defaultMsg) {
    try {
      final decoded = body is String ? jsonDecode(body) : body;
      if (decoded is Map) {
        final detail = decoded['detail'];
        if (detail is String) return detail;
        if (detail is List && detail.isNotEmpty) {
          final first = detail.first;
          if (first is Map && first['msg'] != null) {
            return first['msg'].toString();
          }
          return detail.toString();
        }
        final msg = decoded['message'];
        if (msg is String) return msg;
      }
    } catch (_) {}
    return defaultMsg;
  }

  void _showChangePasswordDialog() {
    final currentPasswordController = TextEditingController();
    final newPasswordController = TextEditingController();
    final confirmPasswordController = TextEditingController();
    final verificationCodeController = TextEditingController();
    bool isSaving = false;
    bool codeSent = false;
    bool passwordChanged = false;
    bool isResending = false;
    int resendSecondsLeft = 0;
    String verificationEmail = '';
    String errorMessage = '';
    bool obscureCurrent = true;
    bool obscureNewPasswords = true;

    showDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setStateDialog) {
            Future<void> startResendCooldown() async {
              for (var seconds = 30; seconds > 0; seconds--) {
                if (!context.mounted) return;
                setStateDialog(() => resendSecondsLeft = seconds);
                await Future.delayed(const Duration(seconds: 1));
              }
              if (context.mounted) setStateDialog(() => resendSecondsLeft = 0);
            }

            return AlertDialog(
              insetPadding: const EdgeInsets.symmetric(
                horizontal: 20,
                vertical: 16,
              ),
              scrollable: true,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              title: const Text(
                'Change Password',
                style: TextStyle(
                  fontWeight: FontWeight.bold,
                  color: Color(0xFF0A2540),
                ),
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextField(
                    controller: currentPasswordController,
                    obscureText: obscureCurrent,
                    decoration: InputDecoration(
                      labelText: 'Current Password',
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      suffixIcon: IconButton(
                        icon: Icon(
                          obscureCurrent
                              ? Icons.visibility_off
                              : Icons.visibility,
                          color: Colors.grey,
                        ),
                        onPressed: () => setStateDialog(
                          () => obscureCurrent = !obscureCurrent,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: newPasswordController,
                    obscureText: obscureNewPasswords,
                    decoration: InputDecoration(
                      labelText: 'New Password',
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      suffixIcon: IconButton(
                        icon: Icon(
                          obscureNewPasswords
                              ? Icons.visibility_off
                              : Icons.visibility,
                          color: Colors.grey,
                        ),
                        onPressed: () => setStateDialog(
                          () => obscureNewPasswords = !obscureNewPasswords,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: confirmPasswordController,
                    obscureText: obscureNewPasswords,
                    decoration: InputDecoration(
                      labelText: 'Confirm New Password',
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                  ),
                  if (codeSent) ...[
                    const SizedBox(height: 12),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: const Color(0xFFEAF2FF),
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        'Verification code sent to $verificationEmail',
                        style: const TextStyle(
                          fontSize: 12.5,
                          color: Color(0xFF0052CC),
                          height: 1.35,
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: verificationCodeController,
                      keyboardType: TextInputType.number,
                      maxLength: 6,
                      decoration: InputDecoration(
                        labelText: 'Email verification code',
                        counterText: '',
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        prefixIcon: const Icon(Icons.verified_outlined),
                      ),
                    ),
                    const SizedBox(height: 4),
                    TextButton(
                      onPressed: isResending || resendSecondsLeft > 0
                          ? null
                          : () async {
                              setStateDialog(() => isResending = true);
                              try {
                                final response = await http.post(
                                  Uri.parse(
                                    '$backendUrl/api/send-verification-code?check_existing=false',
                                  ),
                                  headers: {'Content-Type': 'application/json'},
                                  body: jsonEncode({
                                    'email': verificationEmail,
                                  }),
                                );
                                if (!context.mounted) return;
                                if (response.statusCode == 200) {
                                  setStateDialog(() {
                                    isResending = false;
                                    verificationCodeController.clear();
                                  });
                                  startResendCooldown();
                                } else {
                                  final data = jsonDecode(response.body);
                                  setStateDialog(() {
                                    isResending = false;
                                    errorMessage =
                                        data['detail'] ??
                                        'Failed to resend code.';
                                  });
                                }
                              } catch (_) {
                                if (context.mounted) {
                                  setStateDialog(() {
                                    isResending = false;
                                    errorMessage = 'Cannot connect to server.';
                                  });
                                }
                              }
                            },
                      child: Text(
                        isResending
                            ? 'Sending code...'
                            : resendSecondsLeft > 0
                            ? 'Resend code in ${resendSecondsLeft}s'
                            : 'Resend code',
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ),
                  ],
                  if (errorMessage.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Text(
                      errorMessage,
                      style: const TextStyle(color: Colors.red, fontSize: 13),
                    ),
                  ],
                ],
              ),
              actions: [
                TextButton(
                  onPressed: isSaving ? null : () => Navigator.pop(context),
                  child: const Text(
                    'Cancel',
                    style: TextStyle(color: Colors.grey),
                  ),
                ),
                ElevatedButton(
                  onPressed: isSaving
                      ? null
                      : () async {
                          if (currentPasswordController.text.isEmpty ||
                              newPasswordController.text.isEmpty ||
                              confirmPasswordController.text.isEmpty) {
                            setStateDialog(
                              () => errorMessage = 'Please fill all fields',
                            );
                            return;
                          }
                          if (newPasswordController.text !=
                              confirmPasswordController.text) {
                            setStateDialog(
                              () => errorMessage = 'New passwords do not match',
                            );
                            return;
                          }
                          if (codeSent &&
                              verificationCodeController.text.trim().length !=
                                  6) {
                            setStateDialog(
                              () => errorMessage =
                                  'Enter the 6-digit verification code.',
                            );
                            return;
                          }

                          final prefs = await SharedPreferences.getInstance();
                          final effectiveUserId = _userId ?? prefs.getInt('user_id');
                          if (effectiveUserId == null) {
                            setStateDialog(
                              () => errorMessage = 'User session not found. Please log in again.',
                            );
                            return;
                          }

                          setStateDialog(() {
                            isSaving = true;
                            errorMessage = '';
                          });

                          try {
                            if (!codeSent) {
                              final passwordCheckResponse = await http
                                  .post(
                                    Uri.parse(
                                      '$backendUrl/api/verify-current-password',
                                    ),
                                    headers: {
                                      'Content-Type': 'application/json',
                                    },
                                    body: jsonEncode({
                                      'user_id': effectiveUserId,
                                      'current_password':
                                          currentPasswordController.text,
                                      'new_password':
                                          newPasswordController.text,
                                    }),
                                  )
                                  .timeout(const Duration(seconds: 45));
                              if (passwordCheckResponse.statusCode != 200) {
                                setStateDialog(
                                  () => errorMessage = _safeExtractError(
                                    passwordCheckResponse.body,
                                    'Incorrect current password.',
                                  ),
                                );
                                return;
                              }

                              final profileResponse = await http.get(
                                Uri.parse('$backendUrl/api/profile/$effectiveUserId'),
                              ).timeout(const Duration(seconds: 45));
                              if (profileResponse.statusCode != 200) {
                                setStateDialog(
                                  () => errorMessage = _safeExtractError(
                                    profileResponse.body,
                                    'Unable to get your email address.',
                                  ),
                                );
                                return;
                              }
                              final profileData = jsonDecode(
                                profileResponse.body,
                              );
                              final email =
                                  (profileData['profile']?['email'] ?? '')
                                      .toString()
                                      .trim();
                              if (email.isEmpty) {
                                setStateDialog(
                                  () => errorMessage = 'No email associated with account.',
                                );
                                return;
                              }
                              final sendResponse = await http
                                  .post(
                                    Uri.parse(
                                      '$backendUrl/api/send-verification-code?check_existing=false',
                                    ),
                                    headers: {
                                      'Content-Type': 'application/json',
                                    },
                                    body: jsonEncode({'email': email}),
                                  )
                                  .timeout(const Duration(seconds: 45));
                              if (sendResponse.statusCode == 200) {
                                setStateDialog(() {
                                  codeSent = true;
                                  verificationEmail = email;
                                  isSaving = false;
                                });
                                startResendCooldown();
                                return;
                              }
                              setStateDialog(
                                () => errorMessage = _safeExtractError(
                                  sendResponse.body,
                                  'Failed to send verification code.',
                                ),
                              );
                              return;
                            }

                            final response = await http
                                .post(
                                  Uri.parse('$backendUrl/api/change-password'),
                                  headers: {'Content-Type': 'application/json'},
                                  body: jsonEncode({
                                    'user_id': effectiveUserId,
                                    'current_password':
                                        currentPasswordController.text,
                                    'new_password': newPasswordController.text,
                                    'verification_code':
                                        verificationCodeController.text.trim(),
                                  }),
                                )
                                .timeout(const Duration(seconds: 45));

                            if (response.statusCode == 200) {
                              if (!mounted) return;
                              passwordChanged = true;
                              Navigator.pop(context);
                              ScaffoldMessenger.of(this.context).showSnackBar(
                                const SnackBar(
                                  content: Text(
                                    'Password changed successfully!',
                                    style: TextStyle(color: Colors.white),
                                  ),
                                  backgroundColor: Color(0xFF00875A),
                                ),
                              );
                            } else {
                              setStateDialog(
                                () => errorMessage = _safeExtractError(
                                  response.body,
                                  'Failed to change password',
                                ),
                              );
                            }
                          } catch (e) {
                            setStateDialog(
                              () => errorMessage = 'Cannot connect to server ($e)',
                            );
                          } finally {
                            if (mounted && !passwordChanged) {
                              setStateDialog(() => isSaving = false);
                            }
                          }
                        },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF0052CC),
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  child: isSaving
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            color: Colors.white,
                            strokeWidth: 2,
                          ),
                        )
                      : Text(codeSent ? 'Verify & Save' : 'Verify & Send Code'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  void _showChangePinDialog() {
    final currentPinController = TextEditingController();
    bool isVerifying = false;
    String errorMessage = '';
    bool openedNewPinScreen = false;

    showDialog(
      context: context,
      builder: (dialogContext) {
        return StatefulBuilder(
          builder: (context, setStateDialog) {
            return AlertDialog(
              backgroundColor: Colors.white,
              surfaceTintColor: Colors.transparent,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              title: const Row(
                children: [
                  Icon(Icons.pin_outlined, color: Color(0xFF0052CC)),
                  SizedBox(width: 10),
                  Text(
                    'Change PIN',
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 18,
                      color: Color(0xFF0A2540),
                    ),
                  ),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Enter your current 4-digit PIN to continue. Your PIN will not change unless you finish setting a new one.',
                    style: TextStyle(
                      fontSize: 14,
                      color: Colors.black54,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 16),
                  if (errorMessage.isNotEmpty) ...[
                    Text(
                      errorMessage,
                      style: const TextStyle(color: Colors.red, fontSize: 13),
                    ),
                    const SizedBox(height: 8),
                  ],
                  TextField(
                    controller: currentPinController,
                    obscureText: true,
                    keyboardType: TextInputType.number,
                    maxLength: 4,
                    decoration: InputDecoration(
                      hintText: 'Current PIN',
                      counterText: '',
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                        borderSide: const BorderSide(
                          color: Color(0xFF0052CC),
                          width: 2,
                        ),
                      ),
                      filled: true,
                      fillColor: Colors.grey.shade50,
                    ),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: isVerifying
                      ? null
                      : () => Navigator.pop(dialogContext),
                  child: const Text('Cancel'),
                ),
                ElevatedButton(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF0052CC),
                    foregroundColor: Colors.white,
                  ),
                  onPressed: isVerifying
                      ? null
                      : () async {
                          if (currentPinController.text.length != 4) {
                            setStateDialog(
                              () => errorMessage =
                                  'Enter your 4-digit current PIN.',
                            );
                            return;
                          }

                          setStateDialog(() {
                            isVerifying = true;
                            errorMessage = '';
                          });
                          try {
                            final response = await http.post(
                              Uri.parse('$backendUrl/api/pin/verify'),
                              headers: {'Content-Type': 'application/json'},
                              body: jsonEncode({
                                'user_id': _userId,
                                'pin': currentPinController.text,
                              }),
                            );
                            if (!mounted) return;
                            if (response.statusCode != 200) {
                              setStateDialog(
                                () => errorMessage =
                                    'Incorrect PIN. Please try again.',
                              );
                              return;
                            }

                            openedNewPinScreen = true;
                            Navigator.pop(dialogContext);
                            final pinChanged = await Navigator.of(this.context)
                                .push<bool>(
                                  MaterialPageRoute(
                                    builder: (_) => PinScreen(
                                      mode: 'change',
                                      userId: _userId ?? 0,
                                    ),
                                  ),
                                );
                            if (mounted && pinChanged == true) {
                              ScaffoldMessenger.of(this.context).showSnackBar(
                                const SnackBar(
                                  content: Text(
                                    'Your PIN has been changed successfully.',
                                  ),
                                  backgroundColor: Color(0xFF0052CC),
                                ),
                              );
                            }
                          } catch (_) {
                            if (mounted) {
                              setStateDialog(
                                () => errorMessage =
                                    'Cannot connect to server. Please try again.',
                              );
                            }
                          } finally {
                            if (mounted && !openedNewPinScreen) {
                              setStateDialog(() => isVerifying = false);
                            }
                          }
                        },
                  child: isVerifying
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(
                            color: Colors.white,
                            strokeWidth: 2,
                          ),
                        )
                      : const Text('Continue'),
                ),
              ],
            );
          },
        );
      },
    );
  }

  void _showChangeEmailDialog() {
    final oldEmailController = TextEditingController();
    final oldCodeController = TextEditingController();
    final newEmailController = TextEditingController();
    final newCodeController = TextEditingController();
    int step = 0;
    bool isLoading = false;
    String message = '';

    showDialog(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setStateDialog) => AlertDialog(
          backgroundColor: Colors.white,
          surfaceTintColor: Colors.transparent,
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 20,
            vertical: 16,
          ),
          scrollable: true,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
          ),
          title: const Row(
            children: [
              Icon(Icons.alternate_email_rounded, color: Color(0xFF0052CC)),
              SizedBox(width: 10),
              Text(
                'Change Email',
                style: TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 18,
                  color: Color(0xFF0A2540),
                ),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                step == 0
                    ? 'For your security, first verify the email currently linked to your account.'
                    : step == 1
                    ? 'Enter the 6-digit code sent to your current email address.'
                    : step == 2
                    ? 'Current email verified. Enter the new email address you want to use.'
                    : 'Enter the 6-digit code sent to your new email address.',
                style: const TextStyle(
                  fontSize: 14,
                  color: Colors.black54,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 16),
              if (step == 0 || step == 1) ...[
                TextField(
                  controller: oldEmailController,
                  enabled: step == 0 && !isLoading,
                  keyboardType: TextInputType.emailAddress,
                  decoration: InputDecoration(
                    labelText: 'Current email address',
                    prefixIcon: const Icon(Icons.email_outlined),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
                if (step == 1) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEAF2FF),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      'Verification code sent to ${oldEmailController.text.trim()}',
                      style: const TextStyle(
                        fontSize: 12.5,
                        color: Color(0xFF0052CC),
                        height: 1.35,
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: oldCodeController,
                    enabled: !isLoading,
                    keyboardType: TextInputType.number,
                    maxLength: 6,
                    decoration: InputDecoration(
                      labelText: 'Current email verification code',
                      counterText: '',
                      prefixIcon: const Icon(Icons.verified_outlined),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                  ),
                ],
              ] else ...[
                TextField(
                  controller: newEmailController,
                  enabled: step == 2 && !isLoading,
                  keyboardType: TextInputType.emailAddress,
                  decoration: InputDecoration(
                    labelText: 'New email address',
                    prefixIcon: const Icon(Icons.email_outlined),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                ),
                if (step == 3) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEAF2FF),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      'Verification code sent to ${newEmailController.text.trim()}',
                      style: const TextStyle(
                        fontSize: 12.5,
                        color: Color(0xFF0052CC),
                        height: 1.35,
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: newCodeController,
                    enabled: !isLoading,
                    keyboardType: TextInputType.number,
                    maxLength: 6,
                    decoration: InputDecoration(
                      labelText: 'Verification code',
                      counterText: '',
                      prefixIcon: const Icon(Icons.verified_outlined),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                  ),
                ],
              ],
              if (message.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  message,
                  style: const TextStyle(fontSize: 13, color: Colors.red),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: isLoading ? null : () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF0052CC),
                foregroundColor: Colors.white,
              ),
              onPressed: isLoading
                  ? null
                  : () async {
                      final oldEmail = oldEmailController.text
                          .trim()
                          .toLowerCase();
                      final newEmail = newEmailController.text
                          .trim()
                          .toLowerCase();
                      final code = step == 1
                          ? oldCodeController.text.trim()
                          : newCodeController.text.trim();
                      final emailToValidate = step < 2 ? oldEmail : newEmail;
                      if ((step == 0 || step == 2) &&
                          !emailToValidate.contains('@')) {
                        setStateDialog(
                          () => message = 'Enter a valid email address.',
                        );
                        return;
                      }
                      if ((step == 1 || step == 3) && code.length != 6) {
                        setStateDialog(
                          () =>
                              message = 'Enter the 6-digit verification code.',
                        );
                        return;
                      }
                      if (step == 2 && newEmail == oldEmail) {
                        setStateDialog(
                          () => message =
                              'Your new email must be different from your current email.',
                        );
                        return;
                      }

                      setStateDialog(() {
                        isLoading = true;
                        message = '';
                      });
                      try {
                        http.Response response;
                        if (step == 0) {
                          final profileResponse = await http.get(
                            Uri.parse('$backendUrl/api/profile/$_userId'),
                          );
                          if (profileResponse.statusCode != 200) {
                            throw Exception(
                              'Unable to confirm your current email.',
                            );
                          }
                          final profileResponseData = jsonDecode(
                            profileResponse.body,
                          );
                          final profile = profileResponseData['profile'] ?? {};
                          if ((profile['email'] ?? '')
                                  .toString()
                                  .trim()
                                  .toLowerCase() !=
                              oldEmail) {
                            setStateDialog(() {
                              isLoading = false;
                              message =
                                  'Enter the email currently linked to this account.';
                            });
                            return;
                          }
                          response = await http.post(
                            Uri.parse('$backendUrl/api/send-verification-code?check_existing=false'),
                            headers: {'Content-Type': 'application/json'},
                            body: jsonEncode({'email': oldEmail}),
                          );
                        } else if (step == 1) {
                          response = await http.post(
                            Uri.parse(
                              '$backendUrl/api/verify-current-email-for-change',
                            ),
                            headers: {'Content-Type': 'application/json'},
                            body: jsonEncode({
                              'user_id': _userId,
                              'old_email': oldEmail,
                              'code': code,
                            }),
                          );
                        } else if (step == 2) {
                          response = await http.post(
                            Uri.parse('$backendUrl/api/send-verification-code'),
                            headers: {'Content-Type': 'application/json'},
                            body: jsonEncode({'email': newEmail}),
                          );
                        } else {
                          response = await http.post(
                            Uri.parse('$backendUrl/api/change-email'),
                            headers: {'Content-Type': 'application/json'},
                            body: jsonEncode({
                              'user_id': _userId,
                              'new_email': newEmail,
                              'code': code,
                            }),
                          );
                        }
                        if (!dialogContext.mounted) return;
                        if (response.statusCode != 200) {
                          final data = jsonDecode(response.body);
                          setStateDialog(() {
                            isLoading = false;
                            message =
                                data['detail'] ?? 'Unable to change email.';
                          });
                          return;
                        }
                        if (step < 3) {
                          setStateDialog(() {
                            step++;
                            isLoading = false;
                          });
                          return;
                        }
                        Navigator.pop(dialogContext);
                        if (mounted) {
                          ScaffoldMessenger.of(this.context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                'Email address changed successfully.',
                              ),
                              backgroundColor: Color(0xFF0052CC),
                            ),
                          );
                        }
                      } catch (_) {
                        if (dialogContext.mounted) {
                          setStateDialog(() {
                            isLoading = false;
                            message =
                                'Cannot connect to server. Please try again.';
                          });
                        }
                      }
                    },
              child: isLoading
                  ? const SizedBox(
                      width: 18,
                      height: 18,
                      child: CircularProgressIndicator(
                        color: Colors.white,
                        strokeWidth: 2,
                      ),
                    )
                  : Text(
                      step == 0 || step == 2
                          ? 'Send Code'
                          : step == 1
                          ? 'Verify Email'
                          : 'Verify & Change',
                    ),
            ),
          ],
        ),
      ),
    );
  }

  void _showRemovePinDialog() {
    final currentPinController = TextEditingController();
    bool isSaving = false;
    String errorMessage = '';

    showDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setStateDialog) {
            return AlertDialog(
              backgroundColor: Colors.white,
              surfaceTintColor: Colors.transparent,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              title: const Text(
                'Remove PIN',
                style: TextStyle(
                  fontWeight: FontWeight.w800,
                  fontSize: 18,
                  color: Color(0xFF0A2540),
                ),
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Enter your current PIN to remove it.',
                    style: TextStyle(fontSize: 14, color: Colors.black54),
                  ),
                  const SizedBox(height: 16),
                  if (errorMessage.isNotEmpty) ...[
                    Text(
                      errorMessage,
                      style: const TextStyle(color: Colors.red, fontSize: 13),
                    ),
                    const SizedBox(height: 8),
                  ],
                  TextField(
                    controller: currentPinController,
                    obscureText: true,
                    keyboardType: TextInputType.number,
                    maxLength: 4,
                    decoration: InputDecoration(
                      hintText: '4-digit PIN',
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                        borderSide: BorderSide(color: Colors.grey.shade300),
                      ),
                      focusedBorder: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(12),
                        borderSide: const BorderSide(
                          color: Color(0xFF0052CC),
                          width: 2,
                        ),
                      ),
                      filled: true,
                      fillColor: Colors.grey.shade50,
                      contentPadding: const EdgeInsets.all(16),
                    ),
                  ),
                ],
              ),
              actionsPadding: const EdgeInsets.only(right: 16, bottom: 16),
              actions: [
                TextButton(
                  onPressed: isSaving ? null : () => Navigator.pop(context),
                  child: Text(
                    'Cancel',
                    style: TextStyle(
                      color: Colors.grey.shade600,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                ElevatedButton(
                  onPressed: isSaving
                      ? null
                      : () async {
                          if (currentPinController.text.length != 4) {
                            setStateDialog(
                              () => errorMessage = 'PIN must be 4 digits',
                            );
                            return;
                          }
                          setStateDialog(() {
                            isSaving = true;
                            errorMessage = '';
                          });

                          try {
                            final response = await http.post(
                              Uri.parse('$backendUrl/api/pin/remove'),
                              headers: {'Content-Type': 'application/json'},
                              body: jsonEncode({
                                'user_id': _userId,
                                'pin': '',
                                'current_pin': currentPinController.text,
                              }),
                            );

                            if (response.statusCode == 200) {
                              if (!mounted) return;
                              Navigator.pop(context);
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text(
                                    'PIN removed successfully!',
                                    style: TextStyle(color: Colors.white),
                                  ),
                                  backgroundColor: Colors.red,
                                ),
                              );
                            } else {
                              final errorData = jsonDecode(response.body);
                              setStateDialog(
                                () => errorMessage =
                                    errorData['detail'] ??
                                    'Failed to remove PIN',
                              );
                            }
                          } catch (e) {
                            setStateDialog(
                              () => errorMessage = 'Cannot connect to server',
                            );
                          } finally {
                            setStateDialog(() => isSaving = false);
                          }
                        },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.red.shade600,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  child: isSaving
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            color: Colors.white,
                            strokeWidth: 2,
                          ),
                        )
                      : const Text(
                          'Remove',
                          style: TextStyle(fontWeight: FontWeight.bold),
                        ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  void _showReportBugDialog() {
    final bugController = TextEditingController();
    bool isSubmitting = false;
    File? selectedImage;
    final ImagePicker picker = ImagePicker();

    showDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setStateDialog) {
            return AlertDialog(
              backgroundColor: Colors.white,
              surfaceTintColor: Colors.transparent,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
              ),
              title: const Row(
                children: [
                  Icon(Icons.bug_report, color: Color(0xFF0052CC), size: 24),
                  SizedBox(width: 12),
                  Text(
                    'Report Issue',
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 18,
                      color: Color(0xFF0A2540),
                    ),
                  ),
                ],
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text(
                      'Found an issue? Let us know so we can fix it!',
                      style: TextStyle(fontSize: 14, color: Colors.black54),
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      controller: bugController,
                      maxLines: 4,
                      decoration: InputDecoration(
                        hintText: 'Describe the issue here...',
                        hintStyle: TextStyle(
                          color: Colors.grey.shade500,
                          fontSize: 14,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide(color: Colors.grey.shade300),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: const BorderSide(
                            color: Color(0xFF0052CC),
                            width: 2,
                          ),
                        ),
                        filled: true,
                        fillColor: Colors.grey.shade50,
                        contentPadding: const EdgeInsets.all(16),
                      ),
                    ),
                    const SizedBox(height: 12),
                    if (selectedImage != null) ...[
                      ClipRRect(
                        borderRadius: BorderRadius.circular(8),
                        child: Image.file(
                          selectedImage!,
                          height: 120,
                          fit: BoxFit.cover,
                        ),
                      ),
                      const SizedBox(height: 8),
                    ],
                    OutlinedButton.icon(
                      onPressed: () async {
                        final XFile? image = await picker.pickImage(
                          source: ImageSource.gallery,
                        );
                        if (image != null) {
                          setStateDialog(() {
                            selectedImage = File(image.path);
                          });
                        }
                      },
                      icon: const Icon(Icons.image, size: 18),
                      label: Text(
                        selectedImage == null ? 'Attach Image' : 'Change Image',
                      ),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.blue.shade700,
                        side: BorderSide(color: Colors.blue.shade200),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              actionsPadding: const EdgeInsets.only(right: 16, bottom: 16),
              actions: [
                TextButton(
                  onPressed: isSubmitting ? null : () => Navigator.pop(context),
                  child: Text(
                    'Cancel',
                    style: TextStyle(
                      color: Colors.grey.shade600,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                ElevatedButton(
                  onPressed: isSubmitting
                      ? null
                      : () async {
                          if (bugController.text.trim().isEmpty) return;
                          setStateDialog(() => isSubmitting = true);

                          try {
                            final prefs = await SharedPreferences.getInstance();
                            final int? userId = prefs.getInt('user_id');

                            var request = http.MultipartRequest(
                              'POST',
                              Uri.parse('$backendUrl/api/bugs'),
                            );
                            request.fields['user_id'] = userId.toString();
                            request.fields['description'] = bugController.text
                                .trim();

                            if (selectedImage != null) {
                              request.files.add(
                                await http.MultipartFile.fromPath(
                                  'image',
                                  selectedImage!.path,
                                ),
                              );
                            }

                            final response = await request.send();

                            if (!mounted) return;
                            Navigator.pop(context);

                            if (response.statusCode == 200) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text(
                                    'Issue reported successfully! Thank you.',
                                  ),
                                  backgroundColor: Colors.green,
                                ),
                              );
                            } else {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text('Failed to report issue.'),
                                  backgroundColor: Colors.red,
                                ),
                              );
                            }
                          } catch (e) {
                            if (!mounted) return;
                            Navigator.pop(context);
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('Cannot connect to server.'),
                                backgroundColor: Colors.red,
                              ),
                            );
                          }
                        },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF0052CC),
                    foregroundColor: Colors.white,
                    elevation: 0,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 24,
                      vertical: 12,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                  child: isSubmitting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(
                            color: Colors.white,
                            strokeWidth: 2,
                          ),
                        )
                      : const Text(
                          'Submit',
                          style: TextStyle(fontWeight: FontWeight.bold),
                        ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  void _showDeleteAccountDialog() {
    bool isLoading = false;
    showDialog(
      context: context,
      builder: (context) {
        return StatefulBuilder(
          builder: (context, setStateDialog) {
            return AlertDialog(
              backgroundColor: Colors.white,
              surfaceTintColor: Colors.transparent,
              insetPadding: const EdgeInsets.symmetric(horizontal: 24),
              titlePadding: const EdgeInsets.fromLTRB(24, 24, 24, 0),
              contentPadding: const EdgeInsets.fromLTRB(24, 16, 24, 8),
              actionsPadding: const EdgeInsets.fromLTRB(24, 8, 24, 20),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(24),
              ),
              title: const Row(
                children: [
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: Color(0xFFFFECEC),
                      shape: BoxShape.circle,
                    ),
                    child: Padding(
                      padding: EdgeInsets.all(8),
                      child: Icon(
                        Icons.warning_amber_rounded,
                        color: Color(0xFFD92D20),
                        size: 20,
                      ),
                    ),
                  ),
                  SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Delete your account',
                      style: TextStyle(
                        fontWeight: FontWeight.w800,
                        fontSize: 19,
                        color: Color(0xFF0A2540),
                      ),
                    ),
                  ),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'Your account will be scheduled for permanent deletion in 15 days. You can cancel it by logging in before then.',
                    style: TextStyle(
                      fontSize: 13,
                      color: Color(0xFF5B6675),
                      height: 1.45,
                    ),
                  ),
                  const SizedBox(height: 16),

                  // Permanent Deletion (15 Days)
                  InkWell(
                    onTap: isLoading
                        ? null
                        : () async {
                            // Confirmation alert before 15-day delete
                            final confirm = await showDialog<bool>(
                              context: context,
                              builder: (ctx) => AlertDialog(
                                backgroundColor: Colors.white,
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(16),
                                ),
                                title: const Text(
                                  'Schedule Deletion?',
                                  style: TextStyle(
                                    fontWeight: FontWeight.bold,
                                    fontSize: 16,
                                  ),
                                ),
                                content: const Text(
                                  'Your account will be scheduled for permanent deletion in 15 days. You will be logged out.',
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(ctx, false),
                                    child: const Text('Cancel'),
                                  ),
                                  ElevatedButton(
                                    style: ElevatedButton.styleFrom(
                                      backgroundColor: Colors.red.shade600,
                                      foregroundColor: Colors.white,
                                    ),
                                    onPressed: () => Navigator.pop(ctx, true),
                                    child: const Text('Yes, Schedule Delete'),
                                  ),
                                ],
                              ),
                            );
                            if (confirm != true) return;

                            setStateDialog(() => isLoading = true);
                            try {
                              final prefs =
                                  await SharedPreferences.getInstance();
                              final int? userId = prefs.getInt('user_id');
                              final response = await http.post(
                                Uri.parse(
                                  '$backendUrl/api/user/request-delete',
                                ),
                                headers: {'Content-Type': 'application/json'},
                                body: jsonEncode({'user_id': userId}),
                              );
                              if (response.statusCode == 200) {
                                await prefs.clear();
                                if (!mounted) return;
                                Navigator.of(context).pop();
                                await showDialog<void>(
                                  context: this.context,
                                  barrierDismissible: false,
                                  builder: (dialogContext) => AlertDialog(
                                    backgroundColor: Colors.white,
                                    shape: RoundedRectangleBorder(
                                      borderRadius: BorderRadius.circular(20),
                                    ),
                                    title: const Row(
                                      children: [
                                        Icon(
                                          Icons.info_outline_rounded,
                                          color: Color(0xFF0052CC),
                                        ),
                                        SizedBox(width: 10),
                                        Expanded(
                                          child: Text('Deletion scheduled'),
                                        ),
                                      ],
                                    ),
                                    content: const Text(
                                      'Your account is scheduled for permanent deletion in 15 days. You have been logged out. Log in before then if you need to cancel the deletion.',
                                      style: TextStyle(height: 1.45),
                                    ),
                                    actions: [
                                      ElevatedButton(
                                        style: ElevatedButton.styleFrom(
                                          backgroundColor: const Color(
                                            0xFF0052CC,
                                          ),
                                          foregroundColor: Colors.white,
                                        ),
                                        onPressed: () =>
                                            Navigator.of(dialogContext).pop(),
                                        child: const Text('Continue to login'),
                                      ),
                                    ],
                                  ),
                                );
                                if (!mounted) return;
                                Navigator.of(this.context).pushAndRemoveUntil(
                                  MaterialPageRoute(
                                    builder: (_) => const LoginScreen(),
                                  ),
                                  (route) => false,
                                );
                              } else {
                                if (!mounted) return;
                                Navigator.of(context).pop();
                                ScaffoldMessenger.of(this.context).showSnackBar(
                                  const SnackBar(
                                    content: Text(
                                      'Failed to schedule deletion.',
                                    ),
                                    backgroundColor: Colors.red,
                                  ),
                                );
                              }
                            } catch (e) {
                              if (!mounted) return;
                              Navigator.of(context).pop();
                              ScaffoldMessenger.of(this.context).showSnackBar(
                                const SnackBar(
                                  content: Text('Cannot connect to server.'),
                                  backgroundColor: Colors.red,
                                ),
                              );
                            }
                          },
                    borderRadius: BorderRadius.circular(12),
                    child: Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFFF5F5),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFFFECACA)),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 42,
                            height: 42,
                            decoration: const BoxDecoration(
                              color: Color(0xFFFFE4E6),
                              shape: BoxShape.circle,
                            ),
                            child: const Icon(
                              Icons.delete_outline_rounded,
                              color: Color(0xFFD92D20),
                              size: 22,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'Schedule account deletion',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w700,
                                    fontSize: 14,
                                    color: Color(0xFF991B1B),
                                  ),
                                ),
                                const SizedBox(height: 4),
                                const Text(
                                  'This starts a 15-day deletion period.',
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    color: Color(0xFFB42318),
                                    height: 1.3,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const Icon(
                            Icons.arrow_forward_ios_rounded,
                            color: Color(0xFFD92D20),
                            size: 16,
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
              actions: [
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: const Color(0xFF344054),
                      side: const BorderSide(color: Color(0xFFD0D5DD)),
                      padding: const EdgeInsets.symmetric(vertical: 12),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ),
                    onPressed: isLoading ? null : () => Navigator.pop(context),
                    child: const Text(
                      'Keep my account',
                      style: TextStyle(fontWeight: FontWeight.w700),
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF4F7FF),
      appBar: AppBar(
        title: const Text(
          'Settings',
          style: TextStyle(
            fontWeight: FontWeight.w900,
            color: Color(0xFF0A2540),
          ),
        ),
        backgroundColor: Colors.white,
        elevation: 0,
        centerTitle: true,
        iconTheme: const IconThemeData(color: Color(0xFF0052CC)),
      ),
      body: SingleChildScrollView(
        padding: EdgeInsets.symmetric(
          horizontal: Responsive.horizontalPadding(context),
          vertical: 24,
        ),
        child: ResponsiveCenter(
          maxWidth: 600,
          padding: EdgeInsets.zero,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
            const Text(
              'Security',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
                color: Color(0xFF0A2540),
              ),
            ),
            const SizedBox(height: 16),
            _buildSettingsItem(
              title: 'Change Password',
              icon: Icons.lock_outline,
              onTap: _showChangePasswordDialog,
            ),
            const SizedBox(height: 12),
            _buildSettingsItem(
              title: 'Change Email',
              icon: Icons.alternate_email_rounded,
              onTap: _showChangeEmailDialog,
            ),
            const SizedBox(height: 12),
            _buildSettingsItem(
              title: 'Change PIN',
              icon: Icons.pin_outlined,
              onTap: _showChangePinDialog,
            ),
            const SizedBox(height: 32),

            const Text(
              'Support',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
                color: Color(0xFF0A2540),
              ),
            ),
            const SizedBox(height: 16),
            _buildSettingsItem(
              title: 'App Walkthrough & Guide',
              icon: Icons.menu_book_rounded,
              onTap: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(
                    builder: (_) => OnboardingScreen(
                      userId: _userId,
                      isReplay: true,
                    ),
                  ),
                );
              },
            ),
            const SizedBox(height: 12),
            _buildSettingsItem(
              title: 'Report Issue',
              icon: Icons.bug_report_outlined,
              onTap: _showReportBugDialog,
            ),
            const SizedBox(height: 12),
            _buildSettingsItem(
              title: 'Delete Account',
              icon: Icons.person_remove_outlined,
              onTap: _showDeleteAccountDialog,
              isDestructive: true,
            ),
            const SizedBox(height: 32),

            const Text(
              'About & Updates',
              style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.bold,
                color: Color(0xFF0A2540),
              ),
            ),
            const SizedBox(height: 16),
            _buildSettingsItem(
              title: 'Check for Updates',
              icon: Icons.system_update_rounded,
              onTap: () {
                AppUpdateService.checkForUpdate(context, silent: false);
              },
            ),
          ],
        ),
        ),
      ),
    );
  }

  Widget _buildSettingsItem({
    required String title,
    required IconData icon,
    required VoidCallback onTap,
    bool isDestructive = false,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.02),
            blurRadius: 10,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(16),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
            child: Row(
              children: [
                Icon(
                  icon,
                  color: isDestructive
                      ? Colors.red.shade400
                      : const Color(0xFF0052CC),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: isDestructive
                          ? Colors.red.shade600
                          : const Color(0xFF0A2540),
                    ),
                  ),
                ),
                Icon(Icons.chevron_right, color: Colors.grey.shade400),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
