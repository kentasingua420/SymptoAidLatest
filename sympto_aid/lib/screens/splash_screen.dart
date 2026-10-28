import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../constants.dart';
import 'login_screen.dart';
import 'dashboard_screen.dart';
import 'medical_profile_screen.dart';

class SplashScreen extends StatefulWidget {
  const SplashScreen({super.key});

  @override
  State<SplashScreen> createState() => _SplashScreenState();
}

class _SplashScreenState extends State<SplashScreen>
    with TickerProviderStateMixin {
  late AnimationController _iconController;
  late AnimationController _textController;
  late AnimationController _taglineController;

  late Animation<double> _iconScale;
  late Animation<double> _iconFade;
  late Animation<double> _textFade;
  late Animation<Offset> _textSlide;
  late Animation<double> _taglineFade;
  late Animation<Offset> _taglineSlide;

  @override
  void initState() {
    super.initState();

    // Icon animation controller
    _iconController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 800),
    );

    // Text animation controller
    _textController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 600),
    );

    // Tagline animation controller
    _taglineController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 600),
    );

    // Icon scale from 0.4 → 1.0 with elastic overshoot
    _iconScale = Tween<double>(begin: 0.4, end: 1.0).animate(
      CurvedAnimation(parent: _iconController, curve: Curves.elasticOut),
    );

    // Icon fade in
    _iconFade = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(
        parent: _iconController,
        curve: const Interval(0.0, 0.5, curve: Curves.easeIn),
      ),
    );

    // "SymptoAid" slide up + fade in
    _textSlide = Tween<Offset>(
      begin: const Offset(0, 0.5),
      end: Offset.zero,
    ).animate(CurvedAnimation(parent: _textController, curve: Curves.easeOut));

    _textFade = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(parent: _textController, curve: Curves.easeIn),
    );

    // Tagline slide up + fade in
    _taglineSlide = Tween<Offset>(
      begin: const Offset(0, 0.6),
      end: Offset.zero,
    ).animate(
        CurvedAnimation(parent: _taglineController, curve: Curves.easeOut));

    _taglineFade = Tween<double>(begin: 0.0, end: 1.0).animate(
      CurvedAnimation(parent: _taglineController, curve: Curves.easeIn),
    );

    _runAnimations();
  }

  Future<void> _runAnimations() async {
    // Step 1: Icon pops in
    await Future.delayed(const Duration(milliseconds: 200));
    _iconController.forward();

    // Step 2: App name slides up
    await Future.delayed(const Duration(milliseconds: 500));
    _textController.forward();

    // Step 3: Tagline slides up
    await Future.delayed(const Duration(milliseconds: 300));
    _taglineController.forward();

    // Step 4: Navigate after showing splash
    await Future.delayed(const Duration(milliseconds: 1200));
    if (!mounted) return;

    final prefs = await SharedPreferences.getInstance();
    final int? userId = prefs.getInt('user_id');
    final bool pinVerifiedSession = prefs.getBool('pin_verified_session') ?? false;

    if (!mounted) return;

    if (userId != null && pinVerifiedSession) {
      // A saved session can outlive an account when the database is reset.
      // If the server is reachable and no account exists, clear only this
      // user's local session. If the server is unavailable, preserve the
      // session so offline features continue to work.
      final accountStillExists = await _savedAccountStillExists(userId);
      if (!mounted) return;
      if (!accountStillExists) {
        await prefs.remove('user_id');
        await prefs.remove('user_name');
        await prefs.remove('chat_history_$userId');
        Navigator.of(context).pushReplacement(PageRouteBuilder(
          pageBuilder: (_, animation, __) => const LoginScreen(),
          transitionsBuilder: (_, animation, __, child) =>
              FadeTransition(opacity: animation, child: child),
          transitionDuration: const Duration(milliseconds: 500),
        ));
        return;
      }

      // Check if user has completed mandatory medical profile!
      bool? isProfileCompleted = prefs.getBool('has_completed_medical_profile_$userId');
      if (isProfileCompleted == null) {
        try {
          final profileRes = await http
              .get(Uri.parse('$backendUrl/api/medical-profile/$userId'))
              .timeout(const Duration(seconds: 3));
          if (profileRes.statusCode == 200) {
            final profileData = jsonDecode(profileRes.body);
            isProfileCompleted = profileData is Map && profileData['is_completed'] == true;
            await prefs.setBool('has_completed_medical_profile_$userId', isProfileCompleted);
          } else {
            isProfileCompleted = false;
          }
        } catch (_) {
          isProfileCompleted = false;
        }
      }

      if (isProfileCompleted != true) {
        // App was closed before completing medical profile! Prevent bypass and redirect to MedicalProfileScreen
        Navigator.of(context).pushReplacement(PageRouteBuilder(
          pageBuilder: (_, animation, __) => MedicalProfileScreen(
            isMandatorySetup: true,
            userId: userId,
          ),
          transitionsBuilder: (_, animation, __, child) =>
              FadeTransition(opacity: animation, child: child),
          transitionDuration: const Duration(milliseconds: 500),
        ));
        return;
      }

      // PIN verification happens after email/password login, not on each launch.
      // This allows an existing session to use offline features immediately.
      Navigator.of(context).pushReplacement(PageRouteBuilder(
        pageBuilder: (_, animation, __) => const DashboardScreen(),
        transitionsBuilder: (_, animation, __, child) =>
            FadeTransition(opacity: animation, child: child),
        transitionDuration: const Duration(milliseconds: 500),
      ));
      return;

      // No PIN set — force PIN setup
    } else {
      // Old or incomplete sessions cannot bypass the PIN screen.
      await prefs.remove('user_id');
      await prefs.remove('user_name');
      await prefs.remove('pin_verified_session');
      Navigator.of(context).pushReplacement(PageRouteBuilder(
        pageBuilder: (_, animation, __) => const LoginScreen(),
        transitionsBuilder: (_, animation, __, child) =>
            FadeTransition(opacity: animation, child: child),
        transitionDuration: const Duration(milliseconds: 500),
      ));
    }
  }

  Future<bool> _savedAccountStillExists(int userId) async {
    try {
      final response = await http
          .get(Uri.parse('$backendUrl/api/profile/$userId'))
          .timeout(const Duration(seconds: 4));
      return response.statusCode == 200;
    } catch (_) {
      // No connection: do not force a logout, so the offline chat remains usable.
      return true;
    }
  }

  @override
  void dispose() {
    _iconController.dispose();
    _textController.dispose();
    _taglineController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.white,
      body: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            // Animated Icon
            AnimatedBuilder(
              animation: _iconController,
              builder: (context, child) {
                return FadeTransition(
                  opacity: _iconFade,
                  child: ScaleTransition(
                    scale: _iconScale,
                    child: child,
                  ),
                );
              },
              child: Container(
                width: 120,
                height: 120,
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(28),
                  boxShadow: [
                    BoxShadow(
                      color: const Color(0xFF0052CC).withOpacity(0.12),
                      blurRadius: 30,
                      spreadRadius: 4,
                      offset: const Offset(0, 8),
                    ),
                  ],
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(28),
                  child: Image.asset(
                    'assets/logo.png',
                    fit: BoxFit.contain,
                  ),
                ),
              ),
            ),

            const SizedBox(height: 28),

            // Animated "SymptoAid" Text
            FadeTransition(
              opacity: _textFade,
              child: SlideTransition(
                position: _textSlide,
                child: const Text(
                  'SymptoAid',
                  style: TextStyle(
                    fontSize: 34,
                    fontWeight: FontWeight.w900,
                    color: Color(0xFF0A2540),
                    letterSpacing: -0.5,
                  ),
                ),
              ),
            ),

            const SizedBox(height: 8),

            // Animated tagline
            FadeTransition(
              opacity: _taglineFade,
              child: SlideTransition(
                position: _taglineSlide,
                child: const Text(
                  'Your AI Health Companion',
                  style: TextStyle(
                    fontSize: 15,
                    color: Color(0xFF6B7A99),
                    fontWeight: FontWeight.w500,
                    letterSpacing: 0.2,
                  ),
                ),
              ),
            ),

            const SizedBox(height: 60),

            // Subtle loading dots
            FadeTransition(
              opacity: _taglineFade,
              child: const _PulsingDots(),
            ),
          ],
        ),
      ),
    );
  }
}

// Animated water-wave dots loader
class _PulsingDots extends StatefulWidget {
  const _PulsingDots();

  @override
  State<_PulsingDots> createState() => _PulsingDotsState();
}

class _PulsingDotsState extends State<_PulsingDots>
    with TickerProviderStateMixin {
  late List<AnimationController> _controllers;
  late List<Animation<double>> _animations;

  @override
  void initState() {
    super.initState();
    _controllers = List.generate(
      3,
      (i) => AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 600),
      ),
    );
    _animations = _controllers
        .map((c) => Tween<double>(begin: 0.4, end: 1.0).animate(
              CurvedAnimation(parent: c, curve: Curves.easeInOut),
            ))
        .toList();

    // Stagger the dots to create a travelling wave.
    for (int i = 0; i < 3; i++) {
      Future.delayed(Duration(milliseconds: i * 200), () {
        if (mounted) {
          _controllers[i].repeat(reverse: true);
        }
      });
    }
  }

  @override
  void dispose() {
    for (final c in _controllers) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: List.generate(3, (i) {
        return AnimatedBuilder(
          animation: _animations[i],
          builder: (context, child) {
            final waveValue = _animations[i].value;
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: Transform.translate(
                offset: Offset(0, 5 - (waveValue * 13)),
                child: Transform.scale(
                  scale: 0.8 + (waveValue * 0.25),
                  child: Opacity(
                    opacity: 0.45 + (waveValue * 0.55),
                    child: Container(
                      width: 8,
                      height: 8,
                      decoration: BoxDecoration(
                        color: const Color(0xFF0052CC),
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: const Color(0xFF0052CC).withOpacity(0.18),
                            blurRadius: 6,
                            spreadRadius: 1,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      }),
    );
  }
}
