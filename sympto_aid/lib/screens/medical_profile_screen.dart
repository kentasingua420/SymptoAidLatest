import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
import '../utils/app_toast.dart';

class MedicalProfileScreen extends StatefulWidget {
  final bool isMandatorySetup;
  final int? userId;

  const MedicalProfileScreen({
    super.key,
    this.isMandatorySetup = false,
    this.userId,
  });

  @override
  State<MedicalProfileScreen> createState() => _MedicalProfileScreenState();
}

class _MedicalProfileScreenState extends State<MedicalProfileScreen> {
  // Clinical Profile: Biological Sex, Maternal Status, Civil Status, Religion, Location (PH)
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
  String? _selectedGender; // 'Male' or 'Female'
  String _pregnancyStatus = 'None'; // 'None', 'Pregnant', 'Breastfeeding', 'Both'
  String _civilStatus = 'Not specified';
  String _religion = 'Not specified';
  final _locationController = TextEditingController();
  String? _selectedRegion;
  String? _selectedCity;
  String? _ageErrorText;

  void _onUserTyped() {
    if (!_isUserEditing) {
      _isUserEditing = true;
    }
  }

  void _onAgeChanged(String value) {
    _onUserTyped();
    final trimmed = value.trim();
    if (trimmed.isEmpty) {
      setState(() => _ageErrorText = null);
      return;
    }
    final parsed = int.tryParse(trimmed);
    if (parsed == null) {
      setState(() => _ageErrorText = 'Please enter a valid age');
      return;
    }
    if (parsed > 100) {
      _ageController.text = '100';
      _ageController.selection = TextSelection.fromPosition(
        const TextPosition(offset: 3),
      );
      setState(() => _ageErrorText = 'Age limit is 100 years');
      Future.delayed(const Duration(seconds: 2), () {
        if (mounted && _ageErrorText == 'Age limit is 100 years') {
          setState(() => _ageErrorText = null);
        }
      });
    } else if (parsed < 1) {
      setState(() => _ageErrorText = 'Age must be at least 1 year');
    } else {
      setState(() => _ageErrorText = null);
    }
  }

  @override
  void initState() {
    super.initState();
    _loadProfile();
    _heightController.addListener(_calculateBmi);
    _heightInchesController.addListener(_calculateBmi);
    _weightController.addListener(_calculateBmi);
    _locationController.addListener(_onUserTyped);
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
    _locationController.removeListener(_onUserTyped);
    _locationController.dispose();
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
    final rawGender = (profile['gender'] ?? '').toString().trim();
    if (rawGender.toLowerCase() == 'male') {
      _selectedGender = 'Male';
      _genderController.text = 'Male';
      _pregnancyStatus = 'None';
    } else if (rawGender.toLowerCase() == 'female') {
      _selectedGender = 'Female';
      _genderController.text = 'Female';
      final rawPreg = (profile['pregnancy_status'] ?? 'None').toString().trim();
      if (rawPreg.toLowerCase() == 'pregnant') {
        _pregnancyStatus = 'Pregnant';
      } else if (rawPreg.toLowerCase() == 'breastfeeding') {
        _pregnancyStatus = 'Breastfeeding';
      } else if (rawPreg.toLowerCase() == 'both') {
        _pregnancyStatus = 'Both';
      } else {
        _pregnancyStatus = 'None';
      }
    } else {
      _selectedGender = null;
      _genderController.text = '';
      _pregnancyStatus = 'None';
    }

    _civilStatus = (profile['civil_status'] ?? 'Not specified').toString().trim();
    if (_civilStatus.isEmpty) _civilStatus = 'Not specified';

    _religion = (profile['religion'] ?? 'Not specified').toString().trim();
    if (_religion.isEmpty) _religion = 'Not specified';

    final rawLoc = (profile['location'] ?? 'Not specified').toString().trim();
    if (rawLoc.isNotEmpty && rawLoc != 'Not specified') {
      _locationController.text = rawLoc;
      if (rawLoc.contains(' - ')) {
        final parts = rawLoc.split(' - ');
        _selectedRegion = parts[0].trim();
        _selectedCity = parts.sublist(1).join(' - ').trim();
      } else {
        _selectedRegion = rawLoc;
        _selectedCity = null;
      }
    } else {
      _locationController.text = '';
      _selectedRegion = null;
      _selectedCity = null;
    }

    final rawAge = (profile['age'] ?? '').toString().trim();
    if (rawAge != "Not specified" && rawAge.isNotEmpty) {
      final parsedAge = int.tryParse(rawAge);
      if (parsedAge != null && parsedAge >= 1 && parsedAge <= 100) {
        _ageController.text = parsedAge.toString();
      } else if (parsedAge != null && parsedAge > 100) {
        _ageController.text = '100';
      } else {
        _ageController.text = '';
      }
    } else {
      _ageController.text = '';
    }
    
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
    final int? userId = widget.userId ?? prefs.getInt('user_id');
    if (widget.userId != null && prefs.getInt('user_id') == null) {
      await prefs.setInt('user_id', widget.userId!);
    }
    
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
            await prefs.setString('user_pregnancy_status', _pregnancyStatus);
            await prefs.setString('user_age', _ageController.text.trim());
          }
        }
      }
    } catch (e) {
      if (mounted && _isLoading) {
        AppToast.showError(context, message: 'Failed to load profile.');
      }
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  Future<void> _confirmAndSaveProfile() async {
    final ageText = _ageController.text.trim();
    if (widget.isMandatorySetup && ageText.isEmpty) {
      setState(() => _ageErrorText = 'Age is required');
      AppToast.showWarning(
        context,
        title: 'Age Required',
        message: 'Please enter your age so accurate dosages can be determined.',
      );
      return;
    }

    if (ageText.isNotEmpty) {
      final parsedAge = int.tryParse(ageText);
      if (parsedAge == null || parsedAge < 1 || parsedAge > 100) {
        setState(() => _ageErrorText = 'Please enter an age between 1 and 100');
        AppToast.showWarning(
          context,
          title: 'Invalid Age',
          message: 'Please enter a valid age between 1 and 100 years.',
        );
        return;
      }
    }

    final finalGender = _selectedGender ?? (_genderController.text.isNotEmpty ? _genderController.text : "Not specified");
    if (widget.isMandatorySetup && finalGender == 'Not specified') {
      AppToast.showWarning(
        context,
        title: 'Biological Sex Required',
        message: 'Please select Male or Female for clinical dosage safety.',
      );
      return;
    }

    if (widget.isMandatorySetup && (_selectedRegion == null || _selectedRegion!.isEmpty)) {
      AppToast.showWarning(
        context,
        title: 'Location Required',
        message: 'Please select your Philippine region and city/province.',
      );
      return;
    }

    if (widget.isMandatorySetup) {
      _saveProfile();
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(Icons.health_and_safety_rounded, color: Color(0xFF00875A), size: 24),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                'Update Medical Profile?',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18, color: Color(0xFF0A2540)),
              ),
            ),
          ],
        ),
        content: const Text(
          'Are you sure you want to update your medical profile? These details help SymptoAid provide accurate clinical insights and medication guidance.',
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
    final ageText = _ageController.text.trim();
    if (ageText.isNotEmpty) {
      final parsedAge = int.tryParse(ageText);
      if (parsedAge == null || parsedAge < 1 || parsedAge > 100) {
        setState(() => _ageErrorText = 'Please enter an age between 1 and 100');
        AppToast.showWarning(
          context,
          title: 'Invalid Age',
          message: 'Please enter a valid age between 1 and 100 years.',
        );
        return;
      }
    }

    setState(() => _isSaving = true);
    final prefs = await SharedPreferences.getInstance();
    final int? userId = prefs.getInt('user_id');

    if (userId == null) return;

    final finalGender = _selectedGender ?? (_genderController.text.isNotEmpty ? _genderController.text : "Not specified");
    final finalPregnancy = finalGender == 'Female' ? _pregnancyStatus : 'None';
    final finalAge = _ageController.text.trim().isEmpty ? "Not specified" : _ageController.text.trim();

    try {
      final response = await http.post(
        Uri.parse('$backendUrl/api/update-medical-profile'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'user_id': userId,
          'gender': finalGender,
          'pregnancy_status': finalPregnancy,
          'religion': _religion.isEmpty ? 'Not specified' : _religion,
          'civil_status': _civilStatus.isEmpty ? 'Not specified' : _civilStatus,
          'location': _locationController.text.trim().isEmpty ? 'Not specified' : _locationController.text.trim(),
          'age': finalAge,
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
        final finalRel = _religion.isEmpty ? 'Not specified' : _religion;
        final finalCiv = _civilStatus.isEmpty ? 'Not specified' : _civilStatus;
        String resolvedLoc = "Not specified";
        if (_selectedRegion != null && _selectedRegion!.isNotEmpty) {
          if (_selectedCity != null && _selectedCity!.isNotEmpty) {
            resolvedLoc = '$_selectedRegion - $_selectedCity';
          } else {
            resolvedLoc = _selectedRegion!;
          }
        } else if (_selectedCity != null && _selectedCity!.isNotEmpty) {
          resolvedLoc = _selectedCity!;
        }
        final finalLoc = resolvedLoc;

        final savedMap = {
          'gender': finalGender,
          'pregnancy_status': finalPregnancy,
          'religion': finalRel,
          'civil_status': finalCiv,
          'location': finalLoc,
          'age': finalAge,
          'height': _unitSystem == 'metric' 
              ? (_heightController.text.isEmpty ? "Not specified" : "${_heightController.text} cm")
              : (_heightController.text.isEmpty && _heightInchesController.text.isEmpty ? "Not practical" : "${_heightController.text.isEmpty ? '0' : _heightController.text} ft ${_heightInchesController.text.isEmpty ? '0' : _heightInchesController.text} in"),
          'weight': _weightController.text.isEmpty ? "Not specified" : "${_weightController.text} ${_unitSystem == 'metric' ? 'kg' : 'lbs'}",
          'bmi': _bmiController.text.isEmpty ? "Not specified" : _bmiController.text,
          'allergies': _allergiesController.text.isEmpty ? "None" : _allergiesController.text,
          'chronic_condition': _conditionsController.text.isEmpty ? "None" : _conditionsController.text,
          'current_medications': _medicationsController.text.isEmpty ? "None" : _medicationsController.text,
        };
        await prefs.setString('cached_medical_profile_$userId', jsonEncode(savedMap));
        await prefs.setString('user_pregnancy_status', finalPregnancy);
        await prefs.setString('user_religion', finalRel);
        await prefs.setString('user_civil_status', finalCiv);
        await prefs.setString('user_location', finalLoc);
        await prefs.setString('user_age', finalAge);
        await prefs.setBool('has_completed_medical_profile_$userId', true);

        if (!mounted) return;
        if (widget.isMandatorySetup) {
          AppToast.showSuccess(
            context,
            title: 'Welcome to SymptoAid!',
            message: 'Medical profile saved securely.',
          );
          Navigator.pushReplacement(
            context,
            MaterialPageRoute(builder: (_) => const DashboardScreen()),
          );
        } else {
          AppToast.showSuccess(
            context,
            title: 'Profile Saved',
            message: 'Medical Profile saved securely!',
          );
          Navigator.pop(context); 
        } 
      } else {
        final err = jsonDecode(response.body);
        if (mounted) {
          AppToast.showError(
            context,
            title: 'Save Failed',
            message: err['detail'] ?? 'Failed to save profile.',
          );
        }
      }
    } catch (e) {
      if (mounted) {
        AppToast.showError(
          context,
          title: 'Save Failed',
          message: 'Failed to save profile.',
        );
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  Future<void> _showExitConfirmationDialog() async {
    final shouldExit = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(Icons.shield_outlined, color: Color(0xFF0052CC), size: 24),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                'Exit SymptoAid?',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18, color: Color(0xFF0A2540)),
              ),
            ),
          ],
        ),
        content: const Text(
          'A baseline medical profile is required for your clinical safety before using SymptoAid.\n\nAre you sure you want to exit for now? You can resume anytime when you open the app again.',
          style: TextStyle(fontSize: 14, color: Color(0xFF475569), height: 1.45),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Stay & Complete', style: TextStyle(color: Color(0xFF0052CC), fontWeight: FontWeight.bold)),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFE53935),
              foregroundColor: Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            child: const Text('Exit App', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
    if (shouldExit == true) {
      SystemNavigator.pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !widget.isMandatorySetup,
      onPopInvokedWithResult: (didPop, result) {
        if (didPop) return;
        _showExitConfirmationDialog();
      },
      child: Scaffold(
        backgroundColor: const Color(0xFFF5F8FC), 
        appBar: AppBar(
          automaticallyImplyLeading: !widget.isMandatorySetup,
          title: Text(
            widget.isMandatorySetup ? 'Patient Intake' : 'Medical Profile',
            style: const TextStyle(fontWeight: FontWeight.w900, color: Color(0xFF0A2540)),
          ),
          backgroundColor: const Color(0xFFF5F8FC),
          elevation: 0,
          iconTheme: const IconThemeData(color: Color(0xFF0A2540)),
          actions: [
            if (widget.isMandatorySetup)
              IconButton(
                icon: const Icon(Icons.exit_to_app_rounded, color: Color(0xFF64748B)),
                tooltip: 'Exit App',
                onPressed: _showExitConfirmationDialog,
              )
            else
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
        bottomNavigationBar: widget.isMandatorySetup
            ? null
            : BottomNavigationBar(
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
                      Text(
                        widget.isMandatorySetup ? 'Patient Baseline Medical Intake' : 'Update your medical records.',
                        style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w900, color: Color(0xFF0A2540)),
                      ),
                      const SizedBox(height: 16),
                      widget.isMandatorySetup
                          ? Container(
                              padding: const EdgeInsets.all(16),
                              decoration: BoxDecoration(
                                color: const Color(0xFFE8F5E9),
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(color: Colors.green.shade300, width: 1.5),
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.all(6),
                                    decoration: BoxDecoration(
                                      color: Colors.green.shade100,
                                      shape: BoxShape.circle,
                                    ),
                                    child: Icon(Icons.verified_user_rounded, color: Colors.green.shade800, size: 22),
                                  ),
                                  const SizedBox(width: 12),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        const Text(
                                          'Required Clinical Intake',
                                          style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: Color(0xFF0A2540)),
                                        ),
                                        const SizedBox(height: 4),
                                        Text(
                                          'To ensure accurate dosages, safe OTC recommendations, and personalized care, please complete your baseline profile before entering SymptoAid.',
                                          style: TextStyle(color: Colors.green.shade900, fontSize: 13, height: 1.45),
                                        ),
                                      ],
                                    ),
                                  ),
                                ],
                              ),
                            )
                          : Container(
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
                        boxShadow: [BoxShadow(color: Colors.teal.withValues(alpha: 0.25), blurRadius: 8, offset: const Offset(0, 4))],
                      ),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.25),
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
                  Padding(
                    padding: const EdgeInsets.only(bottom: 20.0),
                    child: Row(
                      children: [
                        _buildGenderOption(
                          label: 'Male',
                          icon: Icons.male_rounded,
                          isSelected: _selectedGender == 'Male',
                          activeColor: const Color(0xFF0052CC),
                          onTap: () {
                            setState(() {
                              _selectedGender = 'Male';
                              _genderController.text = 'Male';
                              _pregnancyStatus = 'None';
                            });
                          },
                        ),
                        const SizedBox(width: 12),
                        _buildGenderOption(
                          label: 'Female',
                          icon: Icons.female_rounded,
                          isSelected: _selectedGender == 'Female',
                          activeColor: const Color(0xFFE91E63),
                          onTap: () {
                            setState(() {
                              _selectedGender = 'Female';
                              _genderController.text = 'Female';
                            });
                          },
                        ),
                      ],
                    ),
                  ),

                  if (_selectedGender == 'Female') ...[
                    _buildInputLabel('Maternal Health Status (Optional)'),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 20.0),
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF8FAFC),
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: const Color(0xFFE2E8F0)),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.02),
                              blurRadius: 6,
                              offset: const Offset(0, 2),
                            ),
                          ],
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Container(
                                  padding: const EdgeInsets.all(6),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFFCE7F3),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: const Icon(
                                    Icons.health_and_safety_outlined,
                                    color: Color(0xFFBE185D),
                                    size: 18,
                                  ),
                                ),
                                const SizedBox(width: 10),
                                const Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        'Pregnancy & Nursing Status',
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 13,
                                          color: Color(0xFF0F172A),
                                        ),
                                      ),
                                      SizedBox(height: 2),
                                      Text(
                                        'Personalizes medication safety and OTC filtering',
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: Color(0xFF64748B),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 14),
                            Row(
                              children: [
                                _buildMaternalOption(
                                  label: 'Not Applicable',
                                  value: 'None',
                                ),
                                const SizedBox(width: 10),
                                _buildMaternalOption(
                                  label: 'Pregnant',
                                  value: 'Pregnant',
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            Row(
                              children: [
                                _buildMaternalOption(
                                  label: 'Breastfeeding',
                                  value: 'Breastfeeding',
                                ),
                                const SizedBox(width: 10),
                                _buildMaternalOption(
                                  label: 'Both',
                                  value: 'Both',
                                ),
                              ],
                            ),
                            if (_pregnancyStatus != 'None') ...[
                              const SizedBox(height: 14),
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFFFF1F2),
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(color: const Color(0xFFFECDD3)),
                                ),
                                child: const Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Padding(
                                      padding: EdgeInsets.only(top: 1.0),
                                      child: Icon(Icons.shield_outlined, color: Color(0xFFBE185D), size: 16),
                                    ),
                                    SizedBox(width: 8),
                                    Expanded(
                                      child: Text(
                                        'Maternal safety filtering is active. High-risk remedies (NSAIDs & oral decongestants) are restricted with physician consult notes.',
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          height: 1.35,
                                          color: Color(0xFF9F1239),
                                          fontWeight: FontWeight.w500,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ],

                  // --- Civil Status ---
                  _buildInputLabel('Civil / Marital Status'),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 20.0),
                    child: _buildCivilStatusSelector(),
                  ),

                  // --- Religion & Cultural Dietary ---
                  _buildInputLabel('Religion & Dietary Preference'),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 20.0),
                    child: _buildReligionCard(),
                  ),

                  // --- Location (Philippines Only) ---
                  _buildInputLabel('Location (Philippines Only)'),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 20.0),
                    child: _buildLocationCard(),
                  ),

                  _buildInputLabel('Age (1 – 100)'),
                  _buildTextField(
                    controller: _ageController,
                    hintText: 'Enter age between 1 and 100',
                    icon: Icons.cake_outlined,
                    iconColor: Colors.blue.shade600,
                    keyboardType: TextInputType.number,
                    inputFormatters: [
                      FilteringTextInputFormatter.digitsOnly,
                      LengthLimitingTextInputFormatter(3),
                    ],
                    errorText: _ageErrorText,
                    onChanged: (val) {
                      _onAgeChanged(val);
                      setState(() {});
                    },
                  ),
                  _buildAgeCategoryBadge(),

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
                      onPressed: _isSaving ? null : _confirmAndSaveProfile,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF00875A), 
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                        elevation: 1,
                      ),
                      child: _isSaving
                          ? const CircularProgressIndicator(color: Colors.white)
                          : Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  widget.isMandatorySetup ? 'Complete & Enter SymptoAid' : 'Save Medical Data',
                                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                                ),
                                if (widget.isMandatorySetup) ...[
                                  const SizedBox(width: 8),
                                  const Icon(Icons.arrow_forward_rounded, size: 20, color: Colors.white),
                                ],
                              ],
                            ),
                    ),
                  ),
                  const SizedBox(height: 20),
                ],
              ),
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

  Widget _buildGenderOption({
    required String label,
    required IconData icon,
    required bool isSelected,
    required Color activeColor,
    required VoidCallback onTap,
  }) {
    return Expanded(
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(12),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 200),
            padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 16),
            decoration: BoxDecoration(
              color: isSelected ? activeColor.withValues(alpha: 0.08) : Colors.white,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(
                color: isSelected ? activeColor : Colors.grey.shade300,
                width: isSelected ? 2.0 : 1.0,
              ),
              boxShadow: [
                BoxShadow(
                  color: isSelected
                      ? activeColor.withValues(alpha: 0.12)
                      : Colors.black.withValues(alpha: 0.02),
                  blurRadius: 6,
                  offset: const Offset(0, 2),
                ),
              ],
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  icon,
                  color: isSelected ? activeColor : Colors.grey.shade600,
                  size: 24,
                ),
                const SizedBox(width: 8),
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: isSelected ? FontWeight.bold : FontWeight.w600,
                    color: isSelected ? activeColor : Colors.grey.shade800,
                  ),
                ),
                if (isSelected) ...[
                  const SizedBox(width: 6),
                  Icon(
                    Icons.check_circle,
                    size: 16,
                    color: activeColor,
                  ),
                ],
              ],
            ),
          ),
        ),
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
    List<TextInputFormatter>? inputFormatters,
    String? errorText,
    ValueChanged<String>? onChanged,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 20.0),
      child: Container(
        decoration: BoxDecoration(
          color: readOnly ? Colors.grey.shade50 : Colors.white,
          borderRadius: BorderRadius.circular(12),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: 0.02),
              blurRadius: 8,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: TextField(
          controller: controller,
          keyboardType: keyboardType,
          readOnly: readOnly,
          inputFormatters: inputFormatters,
          onChanged: onChanged,
          decoration: InputDecoration(
            hintText: hintText,
            errorText: errorText,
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
            errorBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: Colors.red, width: 1.2),
            ),
            focusedErrorBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: Colors.red, width: 1.5),
            ),
            contentPadding: const EdgeInsets.symmetric(vertical: 16),
          ),
        ),
      ),
    );
  }

  Widget _buildMaternalOption({required String label, required String value}) {
    final isSelected = _pregnancyStatus == value;
    const activeColor = Color(0xFFBE185D);
    const activeBgColor = Color(0xFFFDF2F8);

    return Expanded(
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: () {
            setState(() {
              _pregnancyStatus = value;
            });
          },
          borderRadius: BorderRadius.circular(10),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
            decoration: BoxDecoration(
              color: isSelected ? activeBgColor : Colors.white,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: isSelected ? activeColor : const Color(0xFFCBD5E1),
                width: isSelected ? 1.6 : 1.0,
              ),
              boxShadow: isSelected
                  ? [
                      BoxShadow(
                        color: activeColor.withValues(alpha: 0.12),
                        blurRadius: 4,
                        offset: const Offset(0, 2),
                      ),
                    ]
                  : [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.02),
                        blurRadius: 3,
                        offset: const Offset(0, 1),
                      ),
                    ],
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (isSelected) ...[
                  const Icon(
                    Icons.check_circle_rounded,
                    size: 15,
                    color: activeColor,
                  ),
                  const SizedBox(width: 6),
                ],
                Flexible(
                  child: Text(
                    label,
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: isSelected ? FontWeight.bold : FontWeight.w600,
                      color: isSelected ? activeColor : const Color(0xFF334155),
                      letterSpacing: 0.1,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildAgeCategoryBadge() {
    final ageText = _ageController.text.trim();
    final age = int.tryParse(ageText);
    if (age == null || age < 1 || age >= 12) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.only(top: 4.0, bottom: 16.0, left: 4.0),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: const Color(0xFFFFF7ED),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: const Color(0xFFFDBA74),
          ),
        ),
        child: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.child_care_rounded,
              size: 16,
              color: Color(0xFFC2410C),
            ),
            SizedBox(width: 6),
            Flexible(
              child: Text(
                'Pediatric Mode (< 12 yrs): OTC will recommend kid formulations & syrups',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFFC2410C),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // --- PHILIPPINE REGIONS LIST ---
  static const List<Map<String, String>> _philippineRegions = [
    {'name': 'Metro Manila (NCR)', 'desc': 'Manila, Quezon City, Makati, Taguig, Pasig, Caloocan'},
    {'name': 'Central Luzon (Region III)', 'desc': 'Bulacan, Pampanga, Bataan, Tarlac, Nueva Ecija, Zambales'},
    {'name': 'CALABARZON (Region IV-A)', 'desc': 'Cavite, Laguna, Batangas, Rizal, Quezon'},
    {'name': 'Central Visayas (Region VII)', 'desc': 'Cebu, Bohol, Negros Oriental, Siquijor'},
    {'name': 'Western Visayas (Region VI)', 'desc': 'Iloilo, Negros Occidental, Capiz, Aklan, Antique, Guimaras'},
    {'name': 'Davao Region (Region XI)', 'desc': 'Davao City, Davao del Sur, Davao del Norte, Davao de Oro'},
    {'name': 'Northern Mindanao (Region X)', 'desc': 'Cagayan de Oro, Bukidnon, Misamis Oriental, Lanao del Norte'},
    {'name': 'Ilocos Region (Region I)', 'desc': 'Pangasinan, La Union, Ilocos Norte, Ilocos Sur'},
    {'name': 'Cagayan Valley (Region II)', 'desc': 'Isabela, Cagayan, Nueva Vizcaya, Quirino, Batanes'},
    {'name': 'Bicol Region (Region V)', 'desc': 'Albay, Camarines Sur, Camarines Norte, Sorsogon, Masbate, Catanduanes'},
    {'name': 'Eastern Visayas (Region VIII)', 'desc': 'Leyte, Samar, Eastern Samar, Northern Samar, Southern Leyte, Biliran'},
    {'name': 'Zamboanga Peninsula (Region IX)', 'desc': 'Zamboanga City, Zamboanga del Sur, Zamboanga del Norte, Sibugay'},
    {'name': 'SOCCSKSARGEN (Region XII)', 'desc': 'General Santos, South Cotabato, Cotabato, Sultan Kudarat, Sarangani'},
    {'name': 'Caraga (Region XIII)', 'desc': 'Butuan, Surigao del Norte, Surigao del Sur, Agusan del Norte/Sur'},
    {'name': 'MIMAROPA (Region IV-B)', 'desc': 'Palawan, Oriental Mindoro, Occidental Mindoro, Marinduque, Romblon'},
    {'name': 'Cordillera (CAR)', 'desc': 'Baguio City, Benguet, Mountain Province, Abra, Ifugao, Kalinga, Apayao'},
    {'name': 'Bangsamoro (BARMM)', 'desc': 'Cotabato City, Maguindanao, Lanao del Sur, Basilan, Sulu, Tawi-Tawi'},
  ];

  static const List<Map<String, dynamic>> _religionOptions = [
    {'name': 'Roman Catholic', 'icon': Icons.church_outlined},
    {'name': 'Islam (Muslim)', 'icon': Icons.mosque_outlined, 'note': 'Halal-compliant diet & gelatin-free remedies active'},
    {'name': 'Christian / Protestant', 'icon': Icons.menu_book_outlined},
    {'name': 'Iglesia ni Cristo (INC)', 'icon': Icons.account_balance_outlined},
    {'name': 'Seventh-day Adventist', 'icon': Icons.eco_outlined, 'note': 'Vegetarian-friendly & pork/shellfish-free diet active'},
    {'name': 'Born Again', 'icon': Icons.volunteer_activism_outlined},
    {'name': 'Jehovah\'s Witness', 'icon': Icons.auto_stories_outlined},
    {'name': 'Other / Prefer not to say', 'icon': Icons.more_horiz_outlined},
  ];

  static const List<Map<String, dynamic>> _civilStatusOptions = [
    {'name': 'Single', 'icon': Icons.person_outline},
    {'name': 'Married', 'icon': Icons.favorite_border_rounded},
    {'name': 'Solo Parent', 'icon': Icons.family_restroom_outlined},
    {'name': 'Widowed', 'icon': Icons.elderly_outlined},
    {'name': 'Separated', 'icon': Icons.heart_broken_outlined},
  ];

  Widget _buildCivilStatusSelector() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.badge_outlined, color: Color(0xFF0052CC), size: 18),
              SizedBox(width: 8),
              Text(
                'Select Civil Status',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF0F172A)),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: _civilStatusOptions.map((opt) {
              final String name = opt['name'];
              final IconData icon = opt['icon'];
              final isSelected = _civilStatus == name;
              return InkWell(
                onTap: () {
                  _onUserTyped();
                  setState(() => _civilStatus = name);
                },
                borderRadius: BorderRadius.circular(10),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 150),
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(
                    color: isSelected ? const Color(0xFFEBF3FF) : Colors.white,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: isSelected ? const Color(0xFF0052CC) : const Color(0xFFCBD5E1),
                      width: isSelected ? 1.6 : 1.0,
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(icon, size: 16, color: isSelected ? const Color(0xFF0052CC) : const Color(0xFF64748B)),
                      const SizedBox(width: 6),
                      Text(
                        name,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                          color: isSelected ? const Color(0xFF0052CC) : const Color(0xFF334155),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }).toList(),
          ),
        ],
      ),
    );
  }

  Widget _buildReligionCard() {
    final bool isMuslim = _religion.toLowerCase().contains('muslim') || _religion.toLowerCase().contains('islam');
    final bool isAdventist = _religion.toLowerCase().contains('adventist');

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            onTap: _showReligionPickerSheet,
            borderRadius: BorderRadius.circular(10),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFCBD5E1)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.menu_book_outlined, color: Color(0xFF0052CC), size: 20),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _religion.isEmpty || _religion == 'Not specified' ? 'Select Religion / Faith' : _religion,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: _religion != 'Not specified' ? FontWeight.w600 : FontWeight.normal,
                        color: _religion != 'Not specified' ? const Color(0xFF0F172A) : const Color(0xFF94A3B8),
                      ),
                    ),
                  ),
                  const Icon(Icons.arrow_drop_down, color: Color(0xFF64748B)),
                ],
              ),
            ),
          ),
          if (isMuslim) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: const Color(0xFFF0FDF4),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFFBBF7D0)),
              ),
              child: const Row(
                children: [
                  Text('🕌', style: TextStyle(fontSize: 16)),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Strict Halal Dietary Compliance: AI restricts pork/pork broths and prioritizes halal-certified nutrition & gelatin-free remedies.',
                      style: TextStyle(fontSize: 11.5, color: Color(0xFF166534), fontWeight: FontWeight.w500),
                    ),
                  ),
                ],
              ),
            ),
          ] else if (isAdventist) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              decoration: BoxDecoration(
                color: const Color(0xFFF0FDF4),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFFBBF7D0)),
              ),
              child: const Row(
                children: [
                  Text('🌱', style: TextStyle(fontSize: 16)),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Vegetarian & Clean Diet Compliance: AI tailors vegetarian-friendly and pork/shellfish-free dietary recovery tips.',
                      style: TextStyle(fontSize: 11.5, color: Color(0xFF166534), fontWeight: FontWeight.w500),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  void _showReligionPickerSheet() {
    showModalBottomSheet(
      context: context,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      backgroundColor: Colors.white,
      builder: (ctx) {
        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                margin: const EdgeInsets.only(top: 10, bottom: 8),
                width: 40,
                height: 4,
                decoration: BoxDecoration(color: Colors.grey.shade300, borderRadius: BorderRadius.circular(2)),
              ),
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                child: Row(
                  children: [
                    Icon(Icons.menu_book_outlined, color: Color(0xFF0052CC), size: 20),
                    SizedBox(width: 8),
                    Text('Select Religion / Faith', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                  ],
                ),
              ),
              const Divider(height: 1),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: _religionOptions.map((opt) {
                    final String name = opt['name'];
                    final IconData icon = opt['icon'];
                    final isSelected = _religion == name;
                    return ListTile(
                      leading: Icon(icon, color: isSelected ? const Color(0xFF0052CC) : const Color(0xFF64748B)),
                      title: Text(
                        name,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: isSelected ? FontWeight.bold : FontWeight.w500,
                          color: isSelected ? const Color(0xFF0052CC) : const Color(0xFF1E293B),
                        ),
                      ),
                      trailing: isSelected ? const Icon(Icons.check_circle, color: Color(0xFF0052CC), size: 20) : null,
                      onTap: () {
                        _onUserTyped();
                        setState(() => _religion = name);
                        Navigator.pop(ctx);
                      },
                    );
                  }).toList(),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

    // --- 17 PHILIPPINE REGIONS & PROVINCES/CITIES MAPPING ---
  static const Map<String, List<String>> _regionCities = {
    'Central Visayas (Region VII)': [
      'Cebu City',
      'Mandaue City',
      'Lapu-Lapu City',
      'Talisay City (Cebu)',
      'Toledo City',
      'Danao City',
      'City of Naga (Cebu)',
      'Carcar City',
      'Bogo City',
      'Cebu Province (Other Municipalities)',
      'Bohol (Tagbilaran City)',
      'Bohol (Panglao / Municipalities)',
      'Negros Oriental (Dumaguete City)',
      'Negros Oriental (Bais / Tanjay)',
      'Siquijor',
    ],
    'Metro Manila (NCR)': [
      'Manila City',
      'Quezon City',
      'Caloocan City',
      'Makati City',
      'Taguig City (BGC)',
      'Pasig City',
      'Mandaluyong City',
      'Marikina City',
      'Parañaque City',
      'Las Piñas City',
      'Muntinlupa City',
      'Valenzuela City',
      'Malabon City',
      'Navotas City',
      'Pasay City',
      'San Juan City',
      'Pateros',
    ],
    'CALABARZON (Region IV-A)': [
      'Cavite (Bacoor City)',
      'Cavite (Dasmariñas City)',
      'Cavite (Imus City)',
      'Cavite (Tagaytay City)',
      'Cavite (General Trias / Cavite City)',
      'Laguna (Calamba City)',
      'Laguna (Santa Rosa City)',
      'Laguna (Biñan City)',
      'Laguna (San Pedro / Cabuyao)',
      'Laguna (San Pablo City)',
      'Batangas (Batangas City)',
      'Batangas (Lipa City)',
      'Batangas (Tanauan / Sto. Tomas)',
      'Rizal (Antipolo City)',
      'Rizal (Cainta / Taytay / San Mateo)',
      'Quezon (Lucena City)',
      'Quezon (Tayabas / Province)',
    ],
    'Central Luzon (Region III)': [
      'Bulacan (San Jose del Monte)',
      'Bulacan (Malolos City)',
      'Bulacan (Meycauayan City)',
      'Bulacan (Marilao / Santa Maria)',
      'Pampanga (Angeles City)',
      'Pampanga (San Fernando City)',
      'Pampanga (Mabalacat City)',
      'Bataan (Balanga City)',
      'Nueva Ecija (Cabanatuan City)',
      'Nueva Ecija (Gapan / Palayan / San Jose)',
      'Tarlac (Tarlac City)',
      'Zambales (Olongapo City)',
      'Zambales (Subic / Province)',
      'Aurora (Baler / Province)',
    ],
    'Western Visayas (Region VI)': [
      'Iloilo City',
      'Iloilo (Passi City / Province)',
      'Negros Occidental (Bacolod City)',
      'Negros Occidental (Talisay / Silay / Bago)',
      'Capiz (Roxas City)',
      'Aklan (Kalibo / Boracay)',
      'Antique (San Jose de Buenavista)',
      'Guimaras (Jordan)',
    ],
    'Davao Region (Region XI)': [
      'Davao City',
      'Davao del Norte (Tagum City)',
      'Davao del Norte (Panabo City / Samal Island)',
      'Davao del Sur (Digos City)',
      'Davao Oriental (Mati City)',
      'Davao de Oro (Nabunturan)',
      'Davao Occidental (Malita)',
    ],
    'Northern Mindanao (Region X)': [
      'Cagayan de Oro City',
      'Misamis Oriental (Gingoog City)',
      'Bukidnon (Malaybalay City)',
      'Bukidnon (Valencia City)',
      'Lanao del Norte (Iligan City)',
      'Misamis Occidental (Ozamiz City)',
      'Misamis Occidental (Oroquieta / Tangub)',
      'Camiguin (Mambajao)',
    ],
    'Ilocos Region (Region I)': [
      'Pangasinan (Dagupan City)',
      'Pangasinan (San Carlos City)',
      'Pangasinan (Urdaneta City / Alaminos)',
      'La Union (San Fernando City)',
      'Ilocos Norte (Laoag City / Batac)',
      'Ilocos Sur (Vigan City / Candon)',
    ],
    'Cagayan Valley (Region II)': [
      'Isabela (Santiago City)',
      'Isabela (Ilagan City / Cauayan)',
      'Cagayan (Tuguegarao City)',
      'Nueva Vizcaya (Bayombong)',
      'Quirino (Cabarroguis)',
      'Batanes (Basco)',
    ],
    'Bicol Region (Region V)': [
      'Albay (Legazpi City)',
      'Albay (Ligao / Tabaco City)',
      'Camarines Sur (Naga City)',
      'Camarines Sur (Iriga City)',
      'Camarines Norte (Daet)',
      'Sorsogon (Sorsogon City)',
      'Masbate (Masbate City)',
      'Catanduanes (Virac)',
    ],
    'Eastern Visayas (Region VIII)': [
      'Leyte (Tacloban City)',
      'Leyte (Ormoc City / Baybay)',
      'Southern Leyte (Maasin City)',
      'Samar (Catbalogan City / Calbayog)',
      'Eastern Samar (Borongan City / Guiuan)',
      'Northern Samar (Catarman)',
      'Biliran (Naval)',
    ],
    'Zamboanga Peninsula (Region IX)': [
      'Zamboanga City',
      'Zamboanga del Sur (Pagadian City)',
      'Zamboanga del Norte (Dipolog City)',
      'Zamboanga del Norte (Dapitan City)',
      'Zamboanga Sibugay (Ipil)',
      'Isabela City (Basilan)',
    ],
    'SOCCSKSARGEN (Region XII)': [
      'General Santos City',
      'South Cotabato (Koronadal City)',
      'Cotabato Province (Kidapawan City)',
      'Sultan Kudarat (Tacurong City / Isulan)',
      'Sarangani (Alabel)',
    ],
    'Caraga (Region XIII)': [
      'Butuan City',
      'Agusan del Norte (Cabadbaran City)',
      'Agusan del Sur (Bayugan City)',
      'Surigao del Norte (Surigao City / Siargao)',
      'Surigao del Sur (Bislig City / Tandag)',
      'Dinagat Islands (San Jose)',
    ],
    'MIMAROPA (Region IV-B)': [
      'Palawan (Puerto Princesa City)',
      'Palawan (El Nido / Coron / Province)',
      'Oriental Mindoro (Calapan City)',
      'Occidental Mindoro (San Jose / Mamburao)',
      'Marinduque (Boac)',
      'Romblon (Romblon / Odiongan)',
    ],
    'Cordillera (CAR)': [
      'Baguio City',
      'Benguet (La Trinidad)',
      'Mountain Province (Bontoc / Sagada)',
      'Abra (Bangued)',
      'Ifugao (Lagawe / Banaue)',
      'Kalinga (Tabuk City)',
      'Apayao (Kabugao)',
    ],
    'Bangsamoro (BARMM)': [
      'Cotabato City',
      'Maguindanao del Norte',
      'Maguindanao del Sur',
      'Lanao del Sur (Marawi City)',
      'Basilan (Lamitan City)',
      'Sulu (Jolo)',
      'Tawi-Tawi (Bongao)',
    ],
  };

  Widget _buildLocationCard() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFF8FAFC),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(color: const Color(0xFFEFF6FF), borderRadius: BorderRadius.circular(8)),
                child: const Text('🇵🇭', style: TextStyle(fontSize: 16)),
              ),
              const SizedBox(width: 10),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Philippines Only', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: Color(0xFF0F172A))),
                    Text('Localizes endemic disease vigilance (Dengue, Leptospirosis)', style: TextStyle(fontSize: 11, color: Color(0xFF64748B))),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),

          // 1. Region Picker
          InkWell(
            onTap: _showPhilippineRegionPickerSheet,
            borderRadius: BorderRadius.circular(10),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: _selectedRegion != null ? const Color(0xFF0052CC) : const Color(0xFFCBD5E1),
                  width: _selectedRegion != null ? 1.5 : 1.0,
                ),
              ),
              child: Row(
                children: [
                  const Icon(Icons.map_outlined, color: Color(0xFF0052CC), size: 20),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _selectedRegion ?? '1. Select Philippine Region',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: _selectedRegion != null ? FontWeight.w600 : FontWeight.normal,
                        color: _selectedRegion != null ? const Color(0xFF0F172A) : const Color(0xFF94A3B8),
                      ),
                    ),
                  ),
                  const Icon(Icons.arrow_drop_down, color: Color(0xFF64748B)),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),

          // 2. Province / City Picker (Dynamic nested selection: e.g. Region 7 -> Bohol, Mandaue, Lapu-Lapu, Cebu City)
          InkWell(
            onTap: () {
              if (_selectedRegion == null) {
                AppToast.showWarning(
                  context,
                  title: 'Select Region First',
                  message: 'Please choose your Philippine Region above first.',
                );
                _showPhilippineRegionPickerSheet();
              } else {
                _showCityPickerSheet();
              }
            },
            borderRadius: BorderRadius.circular(10),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: _selectedCity != null ? const Color(0xFF0052CC) : const Color(0xFFCBD5E1),
                  width: _selectedCity != null ? 1.5 : 1.0,
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.location_city_outlined,
                    color: _selectedCity != null ? const Color(0xFF0052CC) : const Color(0xFF64748B),
                    size: 20,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      _selectedCity ?? (_selectedRegion != null ? '2. Select Province / City in $_selectedRegion' : '2. Select Province / City (Choose Region first)'),
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: _selectedCity != null ? FontWeight.w600 : FontWeight.normal,
                        color: _selectedCity != null ? const Color(0xFF0F172A) : const Color(0xFF94A3B8),
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const Icon(Icons.arrow_drop_down, color: Color(0xFF64748B)),
                ],
              ),
            ),
          ),

          if (_selectedRegion != null && _selectedCity != null) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFFEFF6FF),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: const Color(0xFFBFDBFE)),
              ),
              child: Row(
                children: [
                  const Icon(Icons.check_circle_outline, color: Color(0xFF1D4ED8), size: 16),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Location Set: $_selectedCity, $_selectedRegion',
                      style: const TextStyle(fontSize: 11.5, color: Color(0xFF1E40AF), fontWeight: FontWeight.w600),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  void _showPhilippineRegionPickerSheet() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      backgroundColor: Colors.white,
      builder: (ctx) {
        String searchQuery = '';
        return StatefulBuilder(
          builder: (context, setSheetState) {
            final filtered = _philippineRegions.where((reg) {
              final q = searchQuery.toLowerCase();
              return reg['name']!.toLowerCase().contains(q) || reg['desc']!.toLowerCase().contains(q);
            }).toList();

            return DraggableScrollableSheet(
              initialChildSize: 0.75,
              maxChildSize: 0.92,
              minChildSize: 0.5,
              expand: false,
              builder: (context, scrollController) {
                return SafeArea(
                  child: Column(
                    children: [
                      Container(
                        margin: const EdgeInsets.only(top: 10, bottom: 8),
                        width: 40,
                        height: 4,
                        decoration: BoxDecoration(color: Colors.grey.shade300, borderRadius: BorderRadius.circular(2)),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                        child: Row(
                          children: [
                            const Text('🇵🇭', style: TextStyle(fontSize: 18)),
                            const SizedBox(width: 8),
                            const Text('Select Philippine Region', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16)),
                            const Spacer(),
                            IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
                          ],
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                        child: TextField(
                          decoration: InputDecoration(
                            hintText: 'Search region (e.g. Region 7, Central Visayas, NCR)',
                            prefixIcon: const Icon(Icons.search, size: 20),
                            filled: true,
                            fillColor: const Color(0xFFF1F5F9),
                            contentPadding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
                          ),
                          onChanged: (val) => setSheetState(() => searchQuery = val),
                        ),
                      ),
                      const SizedBox(height: 6),
                      const Divider(height: 1),
                      Expanded(
                        child: ListView.separated(
                          controller: scrollController,
                          itemCount: filtered.length,
                          separatorBuilder: (context, index) => const Divider(height: 1),
                          itemBuilder: (context, index) {
                            final reg = filtered[index];
                            final String rName = reg['name']!;
                            final String rDesc = reg['desc']!;
                            final isSel = _selectedRegion == rName;
                            return ListTile(
                              leading: Icon(Icons.map_outlined, color: isSel ? const Color(0xFF0052CC) : const Color(0xFF64748B)),
                              title: Text(
                                rName,
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: isSel ? FontWeight.bold : FontWeight.w600,
                                  color: isSel ? const Color(0xFF0052CC) : const Color(0xFF0F172A),
                                ),
                              ),
                              subtitle: Text(rDesc, style: TextStyle(fontSize: 11.5, color: Colors.grey.shade600)),
                              trailing: isSel ? const Icon(Icons.check_circle, color: Color(0xFF0052CC), size: 20) : null,
                              onTap: () {
                                _onUserTyped();
                                setState(() {
                                  _selectedRegion = rName;
                                  _selectedCity = null; // Reset province/city when changing region
                                  _locationController.text = rName;
                                });
                                Navigator.pop(ctx);

                                // Prompt city picker immediately for smooth UX
                                Future.delayed(const Duration(milliseconds: 250), () {
                                  if (mounted) _showCityPickerSheet();
                                });
                              },
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  void _showCityPickerSheet() {
    if (_selectedRegion == null) return;
    final List<String> cities = _regionCities[_selectedRegion] ?? [
      'Provincial Capital / City Center',
      'Other Municipalities',
    ];

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      backgroundColor: Colors.white,
      builder: (ctx) {
        String citySearch = '';
        return StatefulBuilder(
          builder: (context, setSheetState) {
            final filteredCities = cities.where((c) {
              return c.toLowerCase().contains(citySearch.toLowerCase());
            }).toList();

            return DraggableScrollableSheet(
              initialChildSize: 0.72,
              maxChildSize: 0.92,
              minChildSize: 0.45,
              expand: false,
              builder: (context, scrollController) {
                return SafeArea(
                  child: Column(
                    children: [
                      Container(
                        margin: const EdgeInsets.only(top: 10, bottom: 8),
                        width: 40,
                        height: 4,
                        decoration: BoxDecoration(color: Colors.grey.shade300, borderRadius: BorderRadius.circular(2)),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                        child: Row(
                          children: [
                            const Icon(Icons.location_city_outlined, color: Color(0xFF0052CC), size: 20),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Select Province / City in $_selectedRegion',
                                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 15),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            IconButton(icon: const Icon(Icons.close), onPressed: () => Navigator.pop(ctx)),
                          ],
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                        child: TextField(
                          decoration: InputDecoration(
                            hintText: 'Search city or province (e.g. Mandaue, Bohol, Lapu-Lapu)...',
                            prefixIcon: const Icon(Icons.search, size: 20),
                            filled: true,
                            fillColor: const Color(0xFFF1F5F9),
                            contentPadding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
                          ),
                          onChanged: (val) => setSheetState(() => citySearch = val),
                        ),
                      ),
                      const SizedBox(height: 6),
                      const Divider(height: 1),
                      Expanded(
                        child: ListView.separated(
                          controller: scrollController,
                          itemCount: filteredCities.length + 1,
                          separatorBuilder: (context, index) => const Divider(height: 1),
                          itemBuilder: (context, index) {
                            if (index == filteredCities.length) {
                              return ListTile(
                                leading: const Icon(Icons.edit_note_rounded, color: Color(0xFF00875A)),
                                title: const Text(
                                  'Other / Type Custom Municipality...',
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                    color: Color(0xFF00875A),
                                  ),
                                ),
                                subtitle: Text('Enter a municipality in $_selectedRegion not listed above', style: const TextStyle(fontSize: 11)),
                                onTap: () {
                                  Navigator.pop(ctx);
                                  _promptCustomCityDialog();
                                },
                              );
                            }
                            final String cityName = filteredCities[index];
                            final bool isSel = _selectedCity == cityName;
                            return ListTile(
                              leading: Icon(
                                Icons.apartment_rounded,
                                color: isSel ? const Color(0xFF0052CC) : const Color(0xFF64748B),
                                size: 20,
                              ),
                              title: Text(
                                cityName,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: isSel ? FontWeight.bold : FontWeight.w500,
                                  color: isSel ? const Color(0xFF0052CC) : const Color(0xFF0F172A),
                                ),
                              ),
                              trailing: isSel ? const Icon(Icons.check_circle, color: Color(0xFF0052CC), size: 20) : null,
                              onTap: () {
                                _onUserTyped();
                                setState(() {
                                  _selectedCity = cityName;
                                  _locationController.text = '$_selectedRegion - $_selectedCity';
                                });
                                Navigator.pop(ctx);
                              },
                            );
                          },
                        ),
                      ),
                    ],
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  void _promptCustomCityDialog() {
    final customCtrl = TextEditingController();
    showDialog(
      context: context,
      builder: (dlgCtx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Text(
          'City / Municipality in $_selectedRegion',
          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
        ),
        content: TextField(
          controller: customCtrl,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: 'e.g. Consolacion, Minglanilla, Panglao',
            border: OutlineInputBorder(),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dlgCtx),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () {
              final text = customCtrl.text.trim();
              if (text.isNotEmpty) {
                _onUserTyped();
                setState(() {
                  _selectedCity = text;
                  _locationController.text = '$_selectedRegion - $_selectedCity';
                });
              }
              Navigator.pop(dlgCtx);
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF0052CC),
              foregroundColor: Colors.white,
            ),
            child: const Text('Select'),
          ),
        ],
      ),
    );
  }
}
