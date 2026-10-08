import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../constants.dart';
import '../widgets/user_avatar.dart';
import 'settings_screen.dart';
import 'dashboard_screen.dart';
import '../services/saved_profiles_service.dart';
import 'chat_screen.dart';
import 'history_screen.dart';
import 'medical_profile_screen.dart';
import '../widgets/skeleton_loader.dart';
import '../utils/responsive.dart';

class ProfileScreen extends StatefulWidget {
  const ProfileScreen({super.key});

  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends State<ProfileScreen> {
  final _fullNameController = TextEditingController();
  final _emailController = TextEditingController();
  
  bool _isLoading = true;
  bool _isSaving = false;
  String _userEmail = "";

  bool _isUserEditing = false;

  void _onUserTyped() {
    if (!_isUserEditing) {
      _isUserEditing = true;
    }
  }

  @override
  void initState() {
    super.initState();
    _fullNameController.addListener(_onUserTyped);
    _emailController.addListener(_onUserTyped);
    _loadProfile();
  }

  @override
  void dispose() {
    _fullNameController.removeListener(_onUserTyped);
    _emailController.removeListener(_onUserTyped);
    _fullNameController.dispose();
    _emailController.dispose();
    super.dispose();
  }

  int? _userId;

  Future<void> _loadProfile() async {
    final prefs = await SharedPreferences.getInstance();
    _userId = prefs.getInt('user_id');
    final int? userId = _userId;
    
    final cachedEmail = prefs.getString('user_email') ?? "";
    final cachedName = prefs.getString('user_name') ?? "";

    setState(() {
      _userEmail = cachedEmail;
      if (cachedName.isNotEmpty && cachedName != "Patient") {
        _fullNameController.text = cachedName;
      }
      if (cachedEmail.isNotEmpty) {
        _emailController.text = cachedEmail;
      }
    });

    if (userId == null) {
      if (mounted) setState(() => _isLoading = false);
      return;
    }

    // --- 1. INSTANT LOCAL CACHE LOAD (0ms) ---
    final cachedDataStr = prefs.getString('cached_user_profile_$userId');
    if (cachedDataStr != null) {
      try {
        final profile = jsonDecode(cachedDataStr);
        if (profile is Map<String, dynamic>) {
          setState(() {
            _fullNameController.text = profile['full_name'] == "Unknown Patient" ? "" : (profile['full_name'] ?? "");
            _emailController.text = profile['email'] ?? cachedEmail;
            _isLoading = false;
          });
        }
      } catch (_) {}
    } else if (cachedName.isNotEmpty && cachedName != "Patient") {
      // Pre-fill from SharedPreferences immediately
      setState(() => _isLoading = false);
    }

    // --- 2. SILENT BACKGROUND REFRESH ---
    try {
      final response = await http.get(Uri.parse('$backendUrl/api/profile/$userId'));
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        final profile = data['profile'];
        if (profile is Map<String, dynamic>) {
          await prefs.setString('cached_user_profile_$userId', jsonEncode(profile));
          if (profile['full_name'] != null && profile['full_name'] != "Unknown Patient") {
            await prefs.setString('user_name', profile['full_name']);
            final userEmail = prefs.getString('user_email') ?? (profile['email'] ?? '');
            if (userEmail.isNotEmpty) {
              await SavedProfilesService.updateProfileName(userEmail, profile['full_name']);
            }
          }
          if (!_isUserEditing && mounted) {
            setState(() {
              _fullNameController.text = profile['full_name'] == "Unknown Patient" ? "" : (profile['full_name'] ?? "");
              _emailController.text = profile['email'] ?? "Unknown";
              _isLoading = false;
            });
          }
        }
      }
    } catch (e) {
      if (mounted && _isLoading) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Failed to load profile.')));
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _confirmAndSaveProfile() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(Icons.person_outline_rounded, color: Color(0xFF0052CC), size: 24),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                'Update Profile?',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18, color: Color(0xFF0A2540)),
              ),
            ),
          ],
        ),
        content: const Text(
          'Are you sure you want to update your profile? Your updated profile details will be saved securely.',
          style: TextStyle(fontSize: 14, color: Color(0xFF475569), height: 1.45),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel', style: TextStyle(color: Color(0xFF64748B), fontWeight: FontWeight.w600)),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF00875A),
              foregroundColor: Colors.white,
              elevation: 0,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            child: const Text('Yes, Update', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      _saveProfile();
    }
  }

  Future<void> _saveProfile() async {
    setState(() => _isSaving = true);
    final prefs = await SharedPreferences.getInstance();
    final int? userId = prefs.getInt('user_id');

    if (userId == null) return;

    try {
      final response = await http.post(
        Uri.parse('$backendUrl/api/update-user-profile'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'user_id': userId,
          'email': _emailController.text.isEmpty ? "Unknown" : _emailController.text,
          'full_name': _fullNameController.text.isEmpty ? "Unknown Patient" : _fullNameController.text,
          'phone_number': 'Not specified',
        }),
      );

      if (response.statusCode == 200) {
        _isUserEditing = false;
        final updatedMap = {
          'full_name': _fullNameController.text.isEmpty ? "Unknown Patient" : _fullNameController.text,
          'email': _emailController.text.isEmpty ? "Unknown" : _emailController.text,
        };
        await prefs.setString('cached_user_profile_$userId', jsonEncode(updatedMap));
        if (_fullNameController.text.isNotEmpty) {
          await prefs.setString('user_name', _fullNameController.text);
          final emailToUpdate = _emailController.text.isNotEmpty 
              ? _emailController.text 
              : (prefs.getString('user_email') ?? '');
          if (emailToUpdate.isNotEmpty) {
            await SavedProfilesService.updateProfileName(emailToUpdate, _fullNameController.text);
          }
        }
        if (_emailController.text.isNotEmpty) {
          await prefs.setString('user_email', _emailController.text);
        }

        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Profile saved securely!'),
          backgroundColor: Color(0xFF00875A), 
        ));
        Navigator.pop(context); 
      }
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Failed to save profile.'), backgroundColor: Colors.red));
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF5F8FC), 
      appBar: AppBar(
        title: const Text('Profile', style: TextStyle(fontWeight: FontWeight.w900, color: Color(0xFF0A2540))),
        backgroundColor: const Color(0xFFF5F8FC),
        elevation: 0,
        iconTheme: const IconThemeData(color: Color(0xFF0A2540)),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 16.0),
            child: UserAvatar(
              email: _userEmail,
              name: _fullNameController.text.isNotEmpty ? _fullNameController.text : null,
              radius: 20,
              backgroundColor: const Color(0xFF0052CC),
              foregroundColor: Colors.white,
              fontWeight: FontWeight.bold,
            ),
          )
        ],
      ),
      bottomNavigationBar: BottomNavigationBar(
        type: BottomNavigationBarType.fixed,
        currentIndex: 4,
        selectedItemColor: const Color(0xFF0052CC),
        unselectedItemColor: Colors.grey,
        onTap: (index) {
          if (index == 0) {
            if (Navigator.canPop(context)) {
              Navigator.popUntil(context, (route) => route.isFirst);
            } else {
              Navigator.pushReplacement(
                context,
                MaterialPageRoute(builder: (context) => const DashboardScreen()),
              );
            }
          } else if (index == 1) {
            Navigator.pushReplacement(
              context,
              MaterialPageRoute(builder: (context) => const ChatScreen()),
            );
          } else if (index == 2) {
            Navigator.pushReplacement(
              context,
              MaterialPageRoute(builder: (context) => const HistoryScreen()),
            );
          } else if (index == 3) {
            Navigator.pushReplacement(
              context,
              MaterialPageRoute(builder: (context) => const MedicalProfileScreen()),
            );
          }
        },
        items: const [
          BottomNavigationBarItem(icon: Icon(Icons.home), label: 'Home'),
          BottomNavigationBarItem(icon: Icon(Icons.chat_bubble_outline), label: 'Chat'),
          BottomNavigationBarItem(icon: Icon(Icons.access_time), label: 'History'),
          BottomNavigationBarItem(icon: Icon(Icons.medical_information_outlined), label: 'Medical'),
          BottomNavigationBarItem(icon: Icon(Icons.person), label: 'Profile'),
        ],
      ),
      body: _isLoading
          ? const ProfileSkeleton()
          : ResponsiveCenter(
              maxWidth: 600,
              child: SingleChildScrollView(
                padding: EdgeInsets.all(Responsive.horizontalPadding(context)),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Update your records.', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900, color: Color(0xFF0A2540))),
                  const SizedBox(height: 16),
                  
                  Container(
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      color: const Color(0xFFE8F5E9), 
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: Colors.green.shade200),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.shield_outlined, color: Colors.green.shade700, size: 24),
                        const SizedBox(width: 12),
                        Expanded(
                          child: RichText(
                            text: TextSpan(
                              style: TextStyle(color: Colors.green.shade900, fontSize: 13, height: 1.5),
                              children: const [
                                TextSpan(text: 'Updating your '),
                                TextSpan(text: 'profile information', style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF00875A))),
                                TextSpan(text: ' ensures that your records are kept accurate and up-to-date.'),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 28),

                  // --- NEW FIELDS ---
                  _buildInputLabel('Email Address'),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 20.0),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFFD9E5FF)),
                        boxShadow: [
                          BoxShadow(color: Colors.black.withOpacity(0.02), blurRadius: 8, offset: const Offset(0, 2)),
                        ],
                      ),
                      child: Row(
                        children: [
                          Icon(Icons.email_outlined, color: Colors.blueGrey.shade600, size: 22),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              _emailController.text,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 14, color: Color(0xFF0A2540)),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(
                              color: const Color(0xFFE8F5FF),
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: const Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(Icons.verified_rounded, size: 14, color: Color(0xFF0052CC)),
                                SizedBox(width: 4),
                                Text('Verified', style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Color(0xFF0052CC))),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),

                  _buildInputLabel('Full Name'),
                  _buildTextField(
                    controller: _fullNameController,
                    hintText: 'e.g. John Doe',
                    icon: Icons.badge_outlined,
                    iconColor: Colors.blue.shade600,
                  ),


                  
                  const SizedBox(height: 16),
                  
                  SizedBox(
                    width: double.infinity,
                    height: 50,
                    child: OutlinedButton.icon(
                      onPressed: () {
                        Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsScreen()))
                            .then((_) => _loadProfile());
                      },
                      icon: const Icon(Icons.settings, size: 20),
                      label: const Text('Settings', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFF0A2540),
                        side: const BorderSide(color: Color(0xFF0A2540), width: 1.5),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                      ),
                    ),
                  ),

                  const SizedBox(height: 32),

                  SizedBox(
                    width: double.infinity,
                    height: 56,
                    child: ElevatedButton(
                      onPressed: _isSaving ? null : _confirmAndSaveProfile,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF00875A), 
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                        elevation: 1,
                      ),
                      child: _isSaving
                          ? const CircularProgressIndicator(color: Colors.white)
                          : const Text('Save', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                    ),
                  ),
                  const SizedBox(height: 20),
                ],
              ),
            ),
          ),
    );
  }

  Widget _buildInputLabel(String label) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8.0, left: 4.0),
      child: Text(
        label,
        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Color(0xFF0A2540)),
      ),
    );
  }

  Widget _buildTextField({
    required TextEditingController controller,
    required String hintText,
    required IconData icon,
    required Color iconColor,
    TextInputType keyboardType = TextInputType.text,
    bool enabled = true,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 20.0),
      child: Container(
        decoration: BoxDecoration(
          color: enabled ? Colors.white : Colors.grey.shade100,
          borderRadius: BorderRadius.circular(12),
          boxShadow: enabled ? [
            BoxShadow(color: Colors.black.withOpacity(0.02), blurRadius: 8, offset: const Offset(0, 2))
          ] : null,
        ),
        child: TextField(
          controller: controller,
          keyboardType: keyboardType,
          enabled: enabled,
          decoration: InputDecoration(
            hintText: hintText,
            hintStyle: TextStyle(color: Colors.grey.shade400, fontSize: 14),
            prefixIcon: Icon(icon, color: iconColor, size: 22),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: Colors.grey.shade200),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: Colors.grey.shade200),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: Color(0xFF0052CC), width: 1.5), 
            ),
            contentPadding: const EdgeInsets.symmetric(vertical: 16),
          ),
        ),
      ),
    );
  }
}
