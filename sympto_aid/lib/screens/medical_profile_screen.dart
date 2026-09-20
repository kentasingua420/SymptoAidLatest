import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../constants.dart';
import '../widgets/user_avatar.dart';
import 'prescription_screen.dart';
import 'dashboard_screen.dart';
import 'chat_screen.dart';
import 'history_screen.dart';
import 'profile_screen.dart';
import '../widgets/skeleton_loader.dart';
import '../utils/responsive.dart';

class MedicalProfileScreen extends StatefulWidget {
  const MedicalProfileScreen({super.key});

  @override
  State<MedicalProfileScreen> createState() => _MedicalProfileScreenState();
}

class _MedicalProfileScreenState extends State<MedicalProfileScreen> {
  final _genderController = TextEditingController(); 
  final _ageController = TextEditingController();
  final _heightController = TextEditingController();
  final _heightInchesController = TextEditingController();
  final _weightController = TextEditingController();
  final _bmiController = TextEditingController();
  final _allergiesController = TextEditingController();
  final _conditionsController = TextEditingController();
  final _medicationsController = TextEditingController();
  
  bool _isLoading = true;
  bool _isSaving = false;
  String _userEmail = "";
  
  String _unitSystem = 'metric';

  void _onUserTyped() {
    if (!_isUserEditing) {
      _isUserEditing = true;
    }
  }

  @override
  void initState() {
    super.initState();
    _loadProfile();
    _heightController.addListener(_calculateBmi);
    _heightInchesController.addListener(_calculateBmi);
    _weightController.addListener(_calculateBmi);
    _genderController.addListener(_onUserTyped);
    _ageController.addListener(_onUserTyped);
    _heightController.addListener(_onUserTyped);
    _heightInchesController.addListener(_onUserTyped);
    _weightController.addListener(_onUserTyped);
    _allergiesController.addListener(_onUserTyped);
    _conditionsController.addListener(_onUserTyped);
    _medicationsController.addListener(_onUserTyped);
  }

  @override
  void dispose() {
    _genderController.removeListener(_onUserTyped);
    _ageController.removeListener(_onUserTyped);
    _heightController.removeListener(_onUserTyped);
    _heightInchesController.removeListener(_onUserTyped);
    _weightController.removeListener(_onUserTyped);
    _allergiesController.removeListener(_onUserTyped);
    _conditionsController.removeListener(_onUserTyped);
    _medicationsController.removeListener(_onUserTyped);
    _heightController.removeListener(_calculateBmi);
    _heightInchesController.removeListener(_calculateBmi);
    _weightController.removeListener(_calculateBmi);
    _genderController.dispose();
    _ageController.dispose();
    _heightController.dispose();
    _heightInchesController.dispose();
    _weightController.dispose();
    _bmiController.dispose();
    _allergiesController.dispose();
    _conditionsController.dispose();
    _medicationsController.dispose();
    super.dispose();
  }

  void _calculateBmi() {
    try {
      double heightM = 0;
      double weightKg = 0;
      
      if (_unitSystem == 'metric') {
        double heightCm = double.tryParse(_heightController.text.replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
        heightM = heightCm / 100;
        weightKg = double.tryParse(_weightController.text.replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
      } else {
        // US Customary
        double feet = double.tryParse(_heightController.text.replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
        double inches = double.tryParse(_heightInchesController.text.replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
        heightM = ((feet * 12) + inches) * 0.0254;
        
        double weightLbs = double.tryParse(_weightController.text.replaceAll(RegExp(r'[^0-9.]'), '')) ?? 0;
        weightKg = weightLbs * 0.453592;
      }
      
      if (heightM > 0 && weightKg > 0) {
        double bmi = weightKg / (heightM * heightM);
        
        String category = "";
        if (bmi < 18.5) {
          category = "Underweight";
        } else if (bmi >= 18.5 && bmi < 25.0) {
          category = "Normal Weight";
        } else if (bmi >= 25.0 && bmi < 30.0) {
          category = "Overweight";
        } else {
          category = "Obese";
        }
        
        _bmiController.text = "${bmi.toStringAsFixed(1)} ($category)";
      } else {
        _bmiController.text = "";
      }
    } catch (e) {
      // Ignore parse errors
    }
  }

  bool _isUserEditing = false;

  void _populateFromProfileMap(Map<String, dynamic> profile) {
    _genderController.text = profile['gender'] == "Not specified" ? "" : (profile['gender'] ?? "");
    _ageController.text = profile['age'] == "Not specified" ? "" : (profile['age'] ?? "");
    
    String hText = profile['height'] ?? "Not specified";
    if (hText != "Not specified" && hText.isNotEmpty) {
      if (hText.contains('ft') || hText.contains('in')) {
        _unitSystem = 'us';
        List<String> parts = hText.split('ft');
        _heightController.text = parts[0].trim();
        if (parts.length > 1) {
          _heightInchesController.text = parts[1].replaceAll('in', '').trim();
        }
      } else {
        _unitSystem = 'metric';
        _heightController.text = hText.replaceAll('cm', '').trim();
      }
    }
    
    String wText = profile['weight'] ?? "Not specified";
    if (wText != "Not specified" && wText.isNotEmpty) {
      if (wText.contains('lb')) {
        _unitSystem = 'us';
        _weightController.text = wText.replaceAll('lbs', '').replaceAll('lb', '').trim();
      } else {
        _unitSystem = 'metric';
        _weightController.text = wText.replaceAll('kg', '').trim();
      }
    }

    _bmiController.text = profile['bmi'] == "Not specified" ? "" : (profile['bmi'] ?? "");
    _allergiesController.text = profile['allergies'] == "None" ? "" : (profile['allergies'] ?? "");
    _conditionsController.text = profile['chronic_condition'] == "None" ? "" : (profile['chronic_condition'] ?? "");
    _medicationsController.text = profile['current_medications'] == "None" ? "" : (profile['current_medications'] ?? "");
  }

  Future<void> _loadProfile() async {
    final prefs = await SharedPreferences.getInstance();
    final int? userId = prefs.getInt('user_id');
    
    setState(() {
      _userEmail = prefs.getString('user_email') ?? "";
    });

    if (userId == null) return;

    // --- 1. INSTANT LOCAL CACHE LOAD (0ms) ---
    final cachedStr = prefs.getString('cached_medical_profile_$userId');
    if (cachedStr != null) {
      try {
        final cachedData = jsonDecode(cachedStr);
        if (cachedData is Map<String, dynamic>) {
          setState(() {
            _populateFromProfileMap(cachedData);
            _isLoading = false;
          });
        }
      } catch (_) {}
    }

    // --- 2. SILENT BACKGROUND REFRESH ---
    try {
      final response = await http.get(Uri.parse('$backendUrl/api/profile/$userId'));
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        final profile = data['profile'];
        if (profile is Map<String, dynamic>) {
          await prefs.setString('cached_medical_profile_$userId', jsonEncode(profile));
          if (!_isUserEditing && mounted) {
            setState(() {
              _populateFromProfileMap(profile);
              _isLoading = false;
            });
          }
        }
      }
    } catch (e) {
      if (mounted && _isLoading) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Failed to load profile.')));
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _saveProfile() async {
    setState(() => _isSaving = true);
    final prefs = await SharedPreferences.getInstance();
    final int? userId = prefs.getInt('user_id');

    if (userId == null) return;

    try {
      final response = await http.post(
        Uri.parse('$backendUrl/api/update-medical-profile'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'user_id': userId,
          'gender': _genderController.text.isEmpty ? "Not specified" : _genderController.text,
          'age': _ageController.text.isEmpty ? "Not specified" : _ageController.text,
          'height': _unitSystem == 'metric' 
              ? (_heightController.text.isEmpty ? "Not specified" : "${_heightController.text} cm")
              : (_heightController.text.isEmpty && _heightInchesController.text.isEmpty ? "Not specified" : "${_heightController.text.isEmpty ? '0' : _heightController.text} ft ${_heightInchesController.text.isEmpty ? '0' : _heightInchesController.text} in"),
          'weight': _weightController.text.isEmpty ? "Not specified" : "${_weightController.text} ${_unitSystem == 'metric' ? 'kg' : 'lbs'}",
          'bmi': _bmiController.text.isEmpty ? "Not specified" : _bmiController.text,
          'allergies': _allergiesController.text.isEmpty ? "None" : _allergiesController.text,
          'chronic_condition': _conditionsController.text.isEmpty ? "None" : _conditionsController.text,
          'current_medications': _medicationsController.text.isEmpty ? "None" : _medicationsController.text,
        }),
      );

      if (response.statusCode == 200) {
        _isUserEditing = false;
        final savedMap = {
          'gender': _genderController.text.isEmpty ? "Not specified" : _genderController.text,
          'age': _ageController.text.isEmpty ? "Not specified" : _ageController.text,
          'height': _unitSystem == 'metric' 
              ? (_heightController.text.isEmpty ? "Not specified" : "${_heightController.text} cm")
              : (_heightController.text.isEmpty && _heightInchesController.text.isEmpty ? "Not specified" : "${_heightController.text.isEmpty ? '0' : _heightController.text} ft ${_heightInchesController.text.isEmpty ? '0' : _heightInchesController.text} in"),
          'weight': _weightController.text.isEmpty ? "Not specified" : "${_weightController.text} ${_unitSystem == 'metric' ? 'kg' : 'lbs'}",
          'bmi': _bmiController.text.isEmpty ? "Not specified" : _bmiController.text,
          'allergies': _allergiesController.text.isEmpty ? "None" : _allergiesController.text,
          'chronic_condition': _conditionsController.text.isEmpty ? "None" : _conditionsController.text,
          'current_medications': _medicationsController.text.isEmpty ? "None" : _medicationsController.text,
        };
        await prefs.setString('cached_medical_profile_$userId', jsonEncode(savedMap));

        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Medical Profile saved securely!'),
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
        title: const Text('Medical Profile', style: TextStyle(fontWeight: FontWeight.w900, color: Color(0xFF0A2540))),
        backgroundColor: const Color(0xFFF5F8FC),
        elevation: 0,
        iconTheme: const IconThemeData(color: Color(0xFF0A2540)),
        actions: [
          Padding(
            padding: const EdgeInsets.only(right: 16.0),
            child: UserAvatar(
              email: _userEmail,
              name: null,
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
        currentIndex: 3,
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
          } else if (index == 4) {
            Navigator.pushReplacement(
              context,
              MaterialPageRoute(builder: (context) => const ProfileScreen()),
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
          ? const MedicalProfileSkeleton()
          : ResponsiveCenter(
              maxWidth: 600,
              child: SingleChildScrollView(
                padding: EdgeInsets.all(Responsive.horizontalPadding(context)),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Update your medical records.', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900, color: Color(0xFF0A2540))),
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
                                TextSpan(text: 'medical records', style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF00875A))),
                                TextSpan(text: ' can help the AI to personalize your triage recommendations.'),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 28),

                  // --- Prescription Button ---
                  GestureDetector(
                    onTap: () {
                      Navigator.push(context, MaterialPageRoute(builder: (context) => const PrescriptionScreen()));
                    },
                    child: Container(
                      width: double.infinity,
                      margin: const EdgeInsets.only(bottom: 20),
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          colors: [Colors.teal.shade600, Colors.teal.shade400],
                          begin: Alignment.centerLeft,
                          end: Alignment.centerRight,
                        ),
                        borderRadius: BorderRadius.circular(12),
                        boxShadow: [BoxShadow(color: Colors.teal.withOpacity(0.25), blurRadius: 8, offset: const Offset(0, 4))],
                      ),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                            decoration: BoxDecoration(
                              color: Colors.white.withOpacity(0.25),
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: const Text('Rx', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w900, fontSize: 15, letterSpacing: 1.5)),
                          ),
                          const SizedBox(width: 12),
                          const Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('Doctor Prescriptions', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 15)),
                                Text('View & add your prescriptions', style: TextStyle(color: Colors.white70, fontSize: 12)),
                              ],
                            ),
                          ),
                          const Icon(Icons.arrow_forward_ios, color: Colors.white70, size: 16),
                        ],
                      ),
                    ),
                  ),

                  _buildInputLabel('Biological Sex / Gender'),
                  _buildTextField(
                    controller: _genderController,
                    hintText: 'e.g. Male, Female',
                    icon: Icons.wc_outlined,
                    iconColor: Colors.purple.shade600,
                  ),

                  _buildInputLabel('Age'),
                  _buildTextField(
                    controller: _ageController,
                    hintText: 'e.g. 25',
                    icon: Icons.person_outline,
                    iconColor: Colors.grey.shade600,
                    keyboardType: TextInputType.number,
                  ),

                  Wrap(
                    alignment: WrapAlignment.start,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 16,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Radio<String>(
                            value: 'us',
                            groupValue: _unitSystem,
                            activeColor: const Color(0xFF0052CC),
                            onChanged: (String? value) {
                              setState(() {
                                _unitSystem = value!;
                                _heightController.clear();
                                _heightInchesController.clear();
                                _weightController.clear();
                                _calculateBmi();
                              });
                            },
                          ),
                          const Text('US Customary Units', style: TextStyle(fontWeight: FontWeight.w600)),
                        ],
                      ),
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Radio<String>(
                            value: 'metric',
                            groupValue: _unitSystem,
                            activeColor: const Color(0xFF0052CC),
                            onChanged: (String? value) {
                              setState(() {
                                _unitSystem = value!;
                                _heightController.clear();
                                _heightInchesController.clear();
                                _weightController.clear();
                                _calculateBmi();
                              });
                            },
                          ),
                          const Text('Metric Units', style: TextStyle(fontWeight: FontWeight.w600)),
                        ],
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),

                  _buildInputLabel('Height'),
                  if (_unitSystem == 'metric')
                    _buildTextField(
                      controller: _heightController,
                      hintText: 'e.g. 175',
                      icon: Icons.height_outlined,
                      iconColor: Colors.grey.shade600,
                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      suffixIcon: const Padding(
                        padding: EdgeInsets.only(top: 14.0, right: 14.0),
                        child: Text('centimeters (cm)', style: TextStyle(fontWeight: FontWeight.bold, color: Colors.grey)),
                      ),
                    )
                  else
                    Row(
                      children: [
                        Expanded(
                          child: _buildTextField(
                            controller: _heightController,
                            hintText: 'e.g. 5',
                            icon: Icons.height_outlined,
                            iconColor: Colors.grey.shade600,
                            keyboardType: const TextInputType.numberWithOptions(decimal: true),
                            suffixIcon: const Padding(
                              padding: EdgeInsets.only(top: 14.0, right: 14.0),
                              child: Text('feet (ft)', style: TextStyle(fontWeight: FontWeight.bold, color: Colors.grey)),
                            ),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: _buildTextField(
                            controller: _heightInchesController,
                            hintText: 'e.g. 9',
                            icon: Icons.height_outlined,
                            iconColor: Colors.grey.shade600,
                            keyboardType: const TextInputType.numberWithOptions(decimal: true),
                            suffixIcon: const Padding(
                              padding: EdgeInsets.only(top: 14.0, right: 14.0),
                              child: Text('inches (in)', style: TextStyle(fontWeight: FontWeight.bold, color: Colors.grey)),
                            ),
                          ),
                        ),
                      ],
                    ),

                  _buildInputLabel('Weight'),
                  _buildTextField(
                    controller: _weightController,
                    hintText: _unitSystem == 'metric' ? 'e.g. 70' : 'e.g. 150',
                    icon: Icons.monitor_weight_outlined,
                    iconColor: Colors.grey.shade600,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    suffixIcon: Padding(
                      padding: const EdgeInsets.only(top: 14.0, right: 14.0),
                      child: Text(_unitSystem == 'metric' ? 'kilograms (kg)' : 'pounds (lbs)', style: const TextStyle(fontWeight: FontWeight.bold, color: Colors.grey)),
                    ),
                  ),

                  _buildInputLabel('BMI (Auto-calculated)'),
                  _buildTextField(
                    controller: _bmiController,
                    hintText: 'Calculated automatically',
                    icon: Icons.calculate_outlined,
                    iconColor: Colors.grey.shade600,
                    keyboardType: TextInputType.number,
                    readOnly: true,
                  ),

                  _buildInputLabel('Known Allergies'),
                  _buildTextField(
                    controller: _allergiesController,
                    hintText: 'e.g. Penicillin, Peanuts',
                    icon: Icons.warning_amber_rounded,
                    iconColor: Colors.red.shade700, 
                  ),

                  _buildInputLabel('Chronic Conditions'),
                  _buildTextField(
                    controller: _conditionsController,
                    hintText: 'e.g. Asthma, Hypertension',
                    icon: Icons.favorite_border,
                    iconColor: Colors.blue.shade700, 
                  ),

                  _buildInputLabel('Current Medications'),
                  _buildTextField(
                    controller: _medicationsController,
                    hintText: 'e.g. Losartan 50mg',
                    icon: Icons.medication_outlined,
                    iconColor: Colors.orange.shade700, 
                  ),
                  
                  const SizedBox(height: 32),

                  SizedBox(
                    width: double.infinity,
                    height: 56,
                    child: ElevatedButton(
                      onPressed: _isSaving ? null : _saveProfile,
                      child: _isSaving
                          ? const CircularProgressIndicator(color: Colors.white)
                          : const Text('Save Medical Data', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF00875A), 
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                        elevation: 1,
                      ),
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
    bool readOnly = false,
    Widget? suffixIcon,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 20.0),
      child: Container(
        decoration: BoxDecoration(
          color: readOnly ? Colors.grey.shade50 : Colors.white,
          borderRadius: BorderRadius.circular(12),
          boxShadow: [
            BoxShadow(color: Colors.black.withOpacity(0.02), blurRadius: 8, offset: const Offset(0, 2))
          ],
        ),
        child: TextField(
          controller: controller,
          keyboardType: keyboardType,
          readOnly: readOnly,
          decoration: InputDecoration(
            hintText: hintText,
            hintStyle: TextStyle(color: Colors.grey.shade400, fontSize: 14),
            prefixIcon: Icon(icon, color: iconColor, size: 22),
            suffixIcon: suffixIcon,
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
