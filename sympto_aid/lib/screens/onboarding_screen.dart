import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../utils/responsive.dart';
import 'dashboard_screen.dart';
import 'medical_profile_screen.dart';

class OnboardingScreen extends StatefulWidget {
  final int? userId;
  final bool isReplay;

  const OnboardingScreen({
    super.key,
    this.userId,
    this.isReplay = false,
  });

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  final PageController _pageController = PageController();
  int _currentPage = 0;

  final List<OnboardingStep> _steps = [
    // ── STEP 1: MEDICAL PROFILE ──────────────────────────────────────────────
    OnboardingStep(
      stepNumber: 1,
      targetName: "Medical Profile",
      dashboardButtonLabel: "Update Medical Profile",
      dashboardButtonIcon: Icons.medical_information_outlined,
      dashboardButtonColor: Color(0xFF00875A),
      themeColor: Color(0xFF00875A),
      headline: "1. Update Medical Profile",
      description:
          "Filling up your Medical Profile (gender, age, height, weight, allergies, chronic conditions, and medications) helps the AI personalize diagnosis and prevent unsafe drug recommendations.",
      previewType: PreviewType.medicalProfile,
    ),

    // ── STEP 2: SYMPTOM CHECKER (CHAT) ──────────────────────────────────────
    OnboardingStep(
      stepNumber: 2,
      targetName: "Symptom Checker",
      dashboardButtonLabel: "Start Symptom Check",
      dashboardButtonIcon: Icons.assignment_turned_in_outlined,
      dashboardButtonColor: Color(0xFF0052CC),
      themeColor: Color(0xFF0052CC),
      headline: "2. AI Symptom Checker Chat",
      description:
          "Chat directly with the AI assistant to describe your symptoms in English, Tagalog, or Bisaya. Answer quick clarifying questions and get instant triage severity ratings.",
      previewType: PreviewType.symptomChecker,
    ),

    // ── STEP 3: MEDICAL HISTORY ──────────────────────────────────────────────
    OnboardingStep(
      stepNumber: 3,
      targetName: "Medical History",
      dashboardButtonLabel: "Medical History & Past Checks",
      dashboardButtonIcon: Icons.history_edu_rounded,
      dashboardButtonColor: Color(0xFF6554C0),
      themeColor: Color(0xFF6554C0),
      headline: "3. Review Medical History",
      description:
          "Review all your past AI consultations and symptom logs. Read full treatment details including recommended OTC medications, dietary advice, and lifestyle changes.",
      previewType: PreviewType.medicalHistory,
    ),

    // ── STEP 4: HEALTH TRACK ────────────────────────────────────────────────
    OnboardingStep(
      stepNumber: 4,
      targetName: "Health Track",
      dashboardButtonLabel: "Health Track (Clinical Overview)",
      dashboardButtonIcon: Icons.insights_rounded,
      dashboardButtonColor: Color(0xFF0284C7),
      themeColor: Color(0xFF0284C7),
      headline: "4. My Health Progress & Track",
      description:
          "Track your clinical status overview and monitor your 7-day health trends, week-at-a-glance logs, and recovery progress over time.",
      previewType: PreviewType.healthTrack,
    ),
  ];

  Future<void> _completeOnboarding() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool('has_seen_onboarding', true);
    if (widget.userId != null) {
      await prefs.setBool('has_seen_onboarding_${widget.userId}', true);
    }

    if (!mounted) return;

    if (widget.isReplay) {
      Navigator.pop(context);
    } else {
      final bool isProfileCompleted = prefs.getBool('has_completed_medical_profile_${widget.userId}') ?? false;
      if (!isProfileCompleted) {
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
  }

  void _nextPage() {
    if (_currentPage < _steps.length - 1) {
      _pageController.nextPage(
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeInOut,
      );
    } else {
      _completeOnboarding();
    }
  }

  void _previousPage() {
    if (_currentPage > 0) {
      _pageController.previousPage(
        duration: const Duration(milliseconds: 320),
        curve: Curves.easeInOut,
      );
    }
  }

  @override
  void dispose() {
    _pageController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isLastPage = _currentPage == _steps.length - 1;
    final currentStep = _steps[_currentPage];

    return Scaffold(
      backgroundColor: const Color(0xFFF4F7FB),
      appBar: AppBar(
        backgroundColor: const Color(0xFFF4F7FB),
        elevation: 0,
        leading: widget.isReplay
            ? IconButton(
                icon: const Icon(Icons.close_rounded, color: Color(0xFF0A2540)),
                onPressed: () => Navigator.pop(context),
              )
            : (_currentPage > 0
                ? IconButton(
                    icon: const Icon(Icons.arrow_back_ios_new_rounded, size: 18, color: Color(0xFF0A2540)),
                    onPressed: _previousPage,
                  )
                : null),
        title: Text(
          'App Walkthrough (${_currentPage + 1}/${_steps.length})',
          style: const TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w800,
            color: Color(0xFF0A2540),
          ),
        ),
        centerTitle: true,
        actions: [
          if (!isLastPage)
            TextButton(
              onPressed: _completeOnboarding,
              child: const Text(
                'Skip',
                style: TextStyle(
                  color: Color(0xFF6B778C),
                  fontWeight: FontWeight.w700,
                  fontSize: 14,
                ),
              ),
            ),
          const SizedBox(width: 8),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            // Swipeable step content
            Expanded(
              child: PageView.builder(
                controller: _pageController,
                itemCount: _steps.length,
                onPageChanged: (index) => setState(() => _currentPage = index),
                itemBuilder: (context, index) {
                  return _buildStepBody(_steps[index]);
                },
              ),
            ),

            // Bottom Navigation Controls
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
              decoration: const BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.only(
                  topLeft: Radius.circular(24),
                  topRight: Radius.circular(24),
                ),
                boxShadow: [
                  BoxShadow(
                    color: Color(0x0A000000),
                    blurRadius: 16,
                    offset: Offset(0, -4),
                  ),
                ],
              ),
              child: ResponsiveCenter(
                maxWidth: 650,
                padding: EdgeInsets.zero,
                child: Row(
                  children: [
                    // Progress Dots
                    Row(
                      children: List.generate(
                        _steps.length,
                        (index) => AnimatedContainer(
                          duration: const Duration(milliseconds: 300),
                          margin: const EdgeInsets.only(right: 6),
                          height: 8,
                          width: _currentPage == index ? 24 : 8,
                          decoration: BoxDecoration(
                            color: _currentPage == index
                                ? currentStep.themeColor
                                : const Color(0xFFDFE1E6),
                            borderRadius: BorderRadius.circular(4),
                          ),
                        ),
                      ),
                    ),
                    const Spacer(),

                    // Action Button
                    ElevatedButton(
                      onPressed: _nextPage,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: currentStep.themeColor,
                        foregroundColor: Colors.white,
                        elevation: 0,
                        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 13),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            isLastPage ? (widget.isReplay ? 'Done' : 'Get Started') : 'Next',
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Icon(
                            isLastPage ? Icons.check_circle_outline_rounded : Icons.arrow_forward_rounded,
                            size: 18,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStepBody(OnboardingStep step) {
    return SingleChildScrollView(
      padding: EdgeInsets.symmetric(
        horizontal: Responsive.horizontalPadding(context),
        vertical: 12,
      ),
      child: ResponsiveCenter(
        maxWidth: 650,
        padding: EdgeInsets.zero,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
          // 1. Dashboard Pointer & Target Button Card
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: step.themeColor.withValues(alpha: 0.35), width: 1.5),
              boxShadow: [
                BoxShadow(
                  color: step.themeColor.withValues(alpha: 0.08),
                  blurRadius: 10,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Column(
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.touch_app_rounded, size: 16, color: step.themeColor),
                    const SizedBox(width: 6),
                    Text(
                      'Tap on Dashboard',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.bold,
                        color: step.themeColor,
                        letterSpacing: 0.5,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                // Simulated Dashboard Button
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  decoration: BoxDecoration(
                    color: step.dashboardButtonColor,
                    borderRadius: BorderRadius.circular(12),
                    boxShadow: [
                      BoxShadow(
                        color: step.dashboardButtonColor.withValues(alpha: 0.3),
                        blurRadius: 8,
                        offset: const Offset(0, 3),
                      ),
                    ],
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(step.dashboardButtonIcon, color: Colors.white, size: 20),
                      const SizedBox(width: 10),
                      Flexible(
                        child: Text(
                          step.dashboardButtonLabel,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 14,
                            fontWeight: FontWeight.bold,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),

          // 2. Animated Downward Pointing Arrow
          Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Column(
                children: [
                  Icon(
                    Icons.arrow_downward_rounded,
                    color: step.themeColor,
                    size: 26,
                  ),
                  Text(
                    "Opens Screen",
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: step.themeColor,
                    ),
                  ),
                ],
              ),
            ),
          ),

          // 3. Screen Preview Device Mockup
          Container(
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(18),
              border: Border.all(color: const Color(0xFFE2E8F0)),
              boxShadow: const [
                BoxShadow(
                  color: Color(0x0C000000),
                  blurRadius: 14,
                  offset: Offset(0, 5),
                ),
              ],
            ),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(18),
              child: Column(
                children: [
                  // Mock Top App Bar
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    decoration: const BoxDecoration(
                      color: Color(0xFFF8FAFC),
                      border: Border(bottom: BorderSide(color: Color(0xFFE2E8F0))),
                    ),
                    child: Row(
                      children: [
                        const Icon(Icons.arrow_back, size: 18, color: Color(0xFF0A2540)),
                        const SizedBox(width: 8),
                        Text(
                          step.targetName,
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w800,
                            color: Color(0xFF0A2540),
                          ),
                        ),
                        const Spacer(),
                        const CircleAvatar(
                          radius: 12,
                          backgroundColor: Color(0xFF0052CC),
                          child: Icon(Icons.person, size: 14, color: Colors.white),
                        ),
                      ],
                    ),
                  ),

                  // Mock Screen Content based on type
                  Padding(
                    padding: const EdgeInsets.all(14),
                    child: _buildPreviewContent(step.previewType),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),

          // 4. Feature Description Card
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: step.themeColor.withValues(alpha: 0.08),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: step.themeColor.withValues(alpha: 0.25)),
            ),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.info_outline_rounded, color: step.themeColor, size: 20),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        step.headline,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.bold,
                          color: step.themeColor,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        step.description,
                        style: const TextStyle(
                          fontSize: 13,
                          color: Color(0xFF334155),
                          height: 1.45,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
      ),
    );
  }

  Widget _buildPreviewContent(PreviewType type) {
    switch (type) {
      // ── MOCK MEDICAL PROFILE ───────────────────────────────────────────────
      case PreviewType.medicalProfile:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              "Update your medical records.",
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Color(0xFF0A2540)),
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFFE8F5E9),
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Row(
                children: [
                  Icon(Icons.shield_outlined, color: Color(0xFF00875A), size: 16),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      "Updating medical records helps the AI personalize your triage recommendations.",
                      style: TextStyle(fontSize: 11, color: Color(0xFF00875A), height: 1.3),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFF00875A),
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Row(
                children: [
                  Icon(Icons.medication_liquid_outlined, color: Colors.white, size: 16),
                  SizedBox(width: 8),
                  Text("Doctor Prescriptions", style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.bold)),
                  Spacer(),
                  Icon(Icons.chevron_right, color: Colors.white, size: 16),
                ],
              ),
            ),
            const SizedBox(height: 10),
            _mockField(label: "Biological Sex / Gender", value: "e.g. Male, Female", icon: Icons.wc),
            const SizedBox(height: 6),
            _mockField(label: "Age", value: "e.g. 25", icon: Icons.person_outline),
          ],
        );

      // ── MOCK SYMPTOM CHECKER (CHAT) ────────────────────────────────────────
      case PreviewType.symptomChecker:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // AI Bubble
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFFF1F5F9),
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    "Hello! I'm your SymptoAid AI assistant. How can I help you today? Please describe any symptoms you are experiencing.",
                    style: TextStyle(fontSize: 12, color: Color(0xFF0A2540), height: 1.4),
                  ),
                  SizedBox(height: 6),
                  Align(
                    alignment: Alignment.bottomRight,
                    child: Text("08/16/2026 13:44", style: TextStyle(fontSize: 10, color: Colors.grey)),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            // User input bubble
            Row(
              children: [
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(20),
                      border: Border.all(color: Colors.grey.shade300),
                    ),
                    child: const Text("i have a fever", style: TextStyle(fontSize: 12, color: Colors.black87)),
                  ),
                ),
                const SizedBox(width: 8),
                const CircleAvatar(
                  radius: 16,
                  backgroundColor: Color(0xFF0052CC),
                  child: Icon(Icons.send_rounded, size: 14, color: Colors.white),
                ),
              ],
            ),
          ],
        );

      // ── MOCK MEDICAL HISTORY ───────────────────────────────────────────────
      case PreviewType.medicalHistory:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFFF8FAFC),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFE2E8F0)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: Colors.green.shade100,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text("GREEN TIER", style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Colors.green.shade800)),
                      ),
                      const Spacer(),
                      const Text("08/15/2026", style: TextStyle(fontSize: 11, color: Colors.grey)),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const Text("Symptom: Fever and headache for 2 days", style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
                  const SizedBox(height: 4),
                  const Text("AI Diagnosis & Full Treatment Record saved.", style: TextStyle(fontSize: 11, color: Colors.black54)),
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: const Color(0xFF6554C0).withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: const Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.visibility_outlined, size: 12, color: Color(0xFF6554C0)),
                        SizedBox(width: 4),
                        Text("View Full Details (OTC, Diet & Lifestyle)", style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.bold, color: Color(0xFF6554C0))),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
        );

      // ── MOCK HEALTH TRACK ──────────────────────────────────────────────────
      case PreviewType.healthTrack:
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text("My Health Progress", style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
            const SizedBox(height: 6),
            const Text("Your Week at a Glance (Clinical Status Overview)", style: TextStyle(fontSize: 11, color: Colors.grey)),
            const SizedBox(height: 8),
            Row(
              children: [
                _mockCountCard("0", "SAFE", Colors.green),
                const SizedBox(width: 8),
                _mockCountCard("0", "WARNING", Colors.amber.shade800),
                const SizedBox(width: 8),
                _mockCountCard("0", "CRITICAL", Colors.red.shade700),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              decoration: BoxDecoration(
                color: const Color(0xFFF1F5F9),
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Row(
                children: [
                  Icon(Icons.timeline_rounded, size: 14, color: Color(0xFF0284C7)),
                  SizedBox(width: 6),
                  Text("7-Day Health Trend Analysis", style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: Color(0xFF0A2540))),
                ],
              ),
            ),
          ],
        );
    }
  }

  Widget _mockField({required String label, required String value, required IconData icon}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: Color(0xFF0A2540))),
        const SizedBox(height: 3),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: const Color(0xFFF8FAFC),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: const Color(0xFFE2E8F0)),
          ),
          child: Row(
            children: [
              Icon(icon, size: 14, color: Colors.grey),
              const SizedBox(width: 6),
              Text(value, style: const TextStyle(fontSize: 11, color: Colors.grey)),
            ],
          ),
        ),
      ],
    );
  }

  Widget _mockCountCard(String count, String label, Color color) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: const Color(0xFFE2E8F0)),
        ),
        child: Column(
          children: [
            Text(count, style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: color)),
            const SizedBox(height: 2),
            Text(label, style: TextStyle(fontSize: 9, fontWeight: FontWeight.w800, color: color)),
          ],
        ),
      ),
    );
  }
}

enum PreviewType {
  medicalProfile,
  symptomChecker,
  medicalHistory,
  healthTrack,
}

class OnboardingStep {
  final int stepNumber;
  final String targetName;
  final String dashboardButtonLabel;
  final IconData dashboardButtonIcon;
  final Color dashboardButtonColor;
  final Color themeColor;
  final String headline;
  final String description;
  final PreviewType previewType;

  OnboardingStep({
    required this.stepNumber,
    required this.targetName,
    required this.dashboardButtonLabel,
    required this.dashboardButtonIcon,
    required this.dashboardButtonColor,
    required this.themeColor,
    required this.headline,
    required this.description,
    required this.previewType,
  });
}
