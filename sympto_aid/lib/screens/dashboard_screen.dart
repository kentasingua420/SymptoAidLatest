import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:marquee/marquee.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../constants.dart';
import '../widgets/user_avatar.dart';
import 'chat_screen.dart';
import 'history_screen.dart';
import 'login_screen.dart';
import 'profile_screen.dart';
import 'medical_profile_screen.dart';
import 'health_progress_screen.dart';
import '../services/app_update_service.dart';
import '../services/offline_symptom_service.dart';
import '../services/session_service.dart';
import '../services/saved_profiles_service.dart';
import '../services/notification_service.dart';
import '../utils/responsive.dart';
import '../utils/app_toast.dart';

class DashboardScreen extends StatefulWidget {
  const DashboardScreen({super.key});

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  int _selectedIndex = 0;
  String _userName = "Patient";
  String _userEmail = "";
  int? _userId;
  
  String _lastCheckDate = "Loading...";
  String _healthScore = "Loading...";
  Color _healthScoreColor = Colors.grey;
  IconData _healthScoreIcon = Icons.check_circle_rounded;
  
  List<dynamic> _activeAnnouncements = [];
  bool _hasUnreadAnnouncements = false;
  int _unreadCount = 0;
  Timer? _announcementTimer;
  Timer? _activityTimer;
  Timer? _trackerDueTimer;
  int _dueCheckInCount = 0;
  List<dynamic> _cachedActiveTimers = [];

  @override
  void initState() {
    super.initState();
    _loadDashboardData();
    // Start active single-session monitoring
    SessionService.startMonitoring();
    // Check for app updates right on the dashboard, or open Health Track if launched from notification
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        AppUpdateService.checkForUpdate(context, silent: true);
        if (NotificationService.consumePendingHealthTrackLaunch()) {
          Navigator.push(
            context,
            MaterialPageRoute(builder: (context) => const HealthProgressScreen()),
          ).then((_) => _loadDashboardData());
        }
      }
    });
    // Auto-check for new announcements every 30 seconds
    _announcementTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      _checkAnnouncements();
    });
    _activityTimer = Timer.periodic(const Duration(minutes: 5), (_) {
      _recordActivity();
    });
    _trackerDueTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      _recalculateDueCheckIns();
    });
  }

  @override
  void dispose() {
    SessionService.stopMonitoring();
    _announcementTimer?.cancel();
    _activityTimer?.cancel();
    _trackerDueTimer?.cancel();
    super.dispose();
  }

  void _recalculateDueCheckIns() {
    final now = DateTime.now();
    int due = 0;
    for (final val in _cachedActiveTimers) {
      if (val is Map) {
        final status = val['status']?.toString() ?? '';
        if (status == 'INITIAL' || status == 'BETTER' || status == 'SAME' || status == 'WORSE') {
          final int? nextDueMs = (val['nextCheckInDueMs'] as num?)?.toInt();
          if (nextDueMs != null) {
            final nextDue = DateTime.fromMillisecondsSinceEpoch(nextDueMs);
            if (!now.isBefore(nextDue)) {
              due++;
            }
          }
        }
      }
    }
    if (due != _dueCheckInCount && mounted) {
      setState(() {
        _dueCheckInCount = due;
      });
    }
  }

  Future<void> _recordActivity() async {
    // Heartbeat endpoint removed; no-op.
  }

  // --- NEW: Fetch Name AND Recent History ---
  Future<void> _loadDashboardData() async {
    final prefs = await SharedPreferences.getInstance();
    _userId = prefs.getInt('user_id');
    final int? userId = _userId;
    
    if (mounted) {
      setState(() {
        _userName = prefs.getString('user_name') ?? "Patient";
        _userEmail = prefs.getString('user_email') ?? "";
      });
      if (_userEmail.isNotEmpty && _userName.isNotEmpty && _userName != "Patient") {
        SavedProfilesService.updateProfileName(_userEmail, _userName);
      }
    }

    if (userId == null) return;

    bool? isProfileCompleted = prefs.getBool('has_completed_medical_profile_$userId');
    if (isProfileCompleted == null) {
      try {
        final profileRes = await http
            .get(Uri.parse('$backendUrl/api/medical-profile/$userId'))
            .timeout(const Duration(seconds: 4));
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
      if (mounted) {
        Navigator.pushReplacement(
          context,
          MaterialPageRoute(
            builder: (_) => MedicalProfileScreen(
              isMandatorySetup: true,
              userId: userId,
            ),
          ),
        );
      }
      return;
    }

    _recordActivity();
    AppUpdateService.checkForUpdate(context, silent: true);
    OfflineSymptomService.loadCachedLibrary().then((_) {
      OfflineSymptomService.syncLibrary(backendUrl);
    });

    // Read local active recovery check-in if present
    final prefix = 'med_tracker_${userId}_';
    final rawActiveTimers = prefs.getString('${prefix}active_timers');
    if (rawActiveTimers != null && rawActiveTimers.isNotEmpty) {
      try {
        final decodedTimers = jsonDecode(rawActiveTimers);
        if (decodedTimers is List) {
          _cachedActiveTimers = decodedTimers;
        } else {
          _cachedActiveTimers = [];
        }
      } catch (_) {
        _cachedActiveTimers = [];
      }
    } else {
      _cachedActiveTimers = [];
    }
    _recalculateDueCheckIns();
    final recoveryVerdict = prefs.getString('${prefix}recovery_verdict') ?? '';
    final recoveryVerdictTimeStr = prefs.getString('${prefix}recovery_verdict_time');
    DateTime? verdictTime;
    if (recoveryVerdictTimeStr != null) {
      verdictTime = DateTime.tryParse(recoveryVerdictTimeStr);
    }

    try {
      // Call the history endpoint we built earlier
      final response = await http.get(Uri.parse('$backendUrl/api/history/$userId'));
      
      if (response.statusCode == 200) {
        final data = jsonDecode(response.body);
        final List history = data['history'] ?? [];
        
        DateTime? latestLogDate;
        if (history.isNotEmpty) {
          final first = history[0];
          if (first['created_at_raw'] != null) {
            latestLogDate = DateTime.tryParse(first['created_at_raw'].toString())?.toLocal();
          }
          if (latestLogDate == null && first['created_at'] != null) {
            final datePart = first['created_at'].toString().split(' - ')[0];
            latestLogDate = DateTime.tryParse(datePart);
          }
        }

        bool hasActiveRecovery = recoveryVerdict.isNotEmpty;
        // If a new AI consultation log exists that is NEWER than the recovery verdict, the new consultation takes precedence
        if (hasActiveRecovery && verdictTime != null && latestLogDate != null) {
          if (latestLogDate.isAfter(verdictTime)) {
            hasActiveRecovery = false;
          }
        }

        if (mounted) {
          setState(() {
            if (hasActiveRecovery) {
              if (recoveryVerdict == 'BETTER') {
                _healthScore = 'GREEN';
                _healthScoreColor = const Color(0xFF16A34A);
                _healthScoreIcon = Icons.check_circle_rounded;
              } else if (recoveryVerdict == 'WORSE') {
                _healthScore = 'RED';
                _healthScoreColor = const Color(0xFFDC2626);
                _healthScoreIcon = Icons.warning_rounded;
              } else if (recoveryVerdict == 'PERSIST') {
                _healthScore = 'YELLOW';
                _healthScoreColor = const Color(0xFFD97706);
                _healthScoreIcon = Icons.warning_amber_rounded;
              }
              if (verdictTime != null) {
                const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
                final dayStr = verdictTime.day < 10 ? '0${verdictTime.day}' : '${verdictTime.day}';
                _lastCheckDate = '${months[verdictTime.month - 1]} $dayStr, ${verdictTime.year}';
              }
            } else if (history.isNotEmpty) {
              // Grab the most recent log (the first item in the list)
              var recentLog = history[0];
              
              // Split the date string to just show "Jun 06, 2026" instead of the exact time
              _lastCheckDate = recentLog['created_at'].split(' - ')[0]; 
              
              // Update the Health Score based on the triage tier
              final rawTier = (recentLog['triage_tier'] ?? 'UNKNOWN').toString().toUpperCase();
              _healthScore = rawTier;
              _healthScoreColor = _getTierColor(_healthScore);
              if (rawTier.contains('GREEN')) {
                _healthScoreIcon = Icons.check_circle_rounded;
              } else if (rawTier.contains('RED')) {
                _healthScoreIcon = Icons.warning_rounded;
              } else {
                _healthScoreIcon = Icons.warning_amber_rounded;
              }
            } else {
              _lastCheckDate = "No checks yet";
              _healthScore = "Unknown";
              _healthScoreColor = Colors.grey;
              _healthScoreIcon = Icons.help_outline_rounded;
            }
          });
        }
      }

      // Fetch Global Announcements
      final announcementResponse = await http.get(Uri.parse('$backendUrl/api/announcement'));
      if (announcementResponse.statusCode == 200) {
        final annData = jsonDecode(announcementResponse.body);
        final List<dynamic> fetchedAnns = annData['announcements'] ?? [];
        
        final prefs = await SharedPreferences.getInstance();
        final List<String> readAnnouncements = prefs.getStringList('read_announcements_v2') ?? [];
        final List<String> clearedAnnouncements = prefs.getStringList('cleared_announcements') ?? [];
        
        final List<dynamic> visibleAnns = fetchedAnns.where((ann) => !clearedAnnouncements.contains(ann['id'].toString())).toList();
        
        bool hasUnread = false;
        int unreadCount = 0;
        for (var ann in visibleAnns) {
          if (!readAnnouncements.contains(ann['id'].toString())) {
            hasUnread = true;
            unreadCount++;
          }
        }

        if (mounted) {
          setState(() {
            _activeAnnouncements = visibleAnns;
            _hasUnreadAnnouncements = hasUnread;
            _unreadCount = unreadCount;
          });
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _lastCheckDate = "Connection error";
          _healthScore = "Error";
        });
      }
    }
  }

  // Lightweight check just for announcements (runs on timer)
  Future<void> _checkAnnouncements() async {
    try {
      final announcementResponse = await http.get(Uri.parse('$backendUrl/api/announcement'));
      if (announcementResponse.statusCode == 200) {
        final annData = jsonDecode(announcementResponse.body);
        final List<dynamic> fetchedAnns = annData['announcements'] ?? [];
        
        final prefs = await SharedPreferences.getInstance();
        final List<String> readAnnouncements = prefs.getStringList('read_announcements_v2') ?? [];
        final List<String> clearedAnnouncements = prefs.getStringList('cleared_announcements') ?? [];
        
        final List<dynamic> visibleAnns = fetchedAnns.where((ann) => !clearedAnnouncements.contains(ann['id'].toString())).toList();
        
        bool hasUnread = false;
        int unreadCount = 0;
        for (var ann in visibleAnns) {
          if (!readAnnouncements.contains(ann['id'].toString())) {
            hasUnread = true;
            unreadCount++;
          }
        }

        if (mounted) {
          setState(() {
            _activeAnnouncements = visibleAnns;
            _hasUnreadAnnouncements = hasUnread;
            _unreadCount = unreadCount;
          });
        }
      }
    } catch (_) {}
  }

  Color _getTierColor(String tier) {
    switch (tier.toUpperCase()) {
      case 'RED': return Colors.red.shade600;
      case 'YELLOW': return Colors.amber.shade600;
      case 'GREEN': return const Color(0xFF00875A); 
      default: return Colors.grey.shade600;
    }
  }

  Future<void> _openAnnouncementsDialog() async {
    // Always fetch fresh announcements from server
    try {
      final response = await http.get(Uri.parse('$backendUrl/api/announcement'));
      if (response.statusCode == 200) {
        final annData = jsonDecode(response.body);
        final List<dynamic> freshAnns = annData['announcements'] ?? [];
        final prefs = await SharedPreferences.getInstance();
        final List<String> clearedAnnouncements = prefs.getStringList('cleared_announcements') ?? [];
        final List<dynamic> visibleAnns = freshAnns.where((ann) => !clearedAnnouncements.contains(ann['id'].toString())).toList();
        setState(() {
          _activeAnnouncements = visibleAnns;
        });
      }
    } catch (_) {}

    if (_activeAnnouncements.isNotEmpty) {
      // Mark all as read
      final prefs = await SharedPreferences.getInstance();
      final List<String> readAnnouncements = prefs.getStringList('read_announcements_v2') ?? [];
      for (var ann in _activeAnnouncements) {
        final idStr = ann['id'].toString();
        if (!readAnnouncements.contains(idStr)) {
          readAnnouncements.add(idStr);
        }
      }
      await prefs.setStringList('read_announcements_v2', readAnnouncements);
      
      setState(() {
        _hasUnreadAnnouncements = false;
        _unreadCount = 0;
      });

      if (!mounted) return;
      showDialog(
        context: context,
        builder: (context) => AlertDialog(
          backgroundColor: Colors.white,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          contentPadding: const EdgeInsets.fromLTRB(20, 16, 20, 16),
          titlePadding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
          actionsPadding: const EdgeInsets.fromLTRB(20, 0, 20, 18),
          title: Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: const Color(0xFFEFF6FF),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFBFDBFE)),
                ),
                child: const Icon(Icons.campaign_rounded, color: Color(0xFF0052CC), size: 22),
              ),
              const SizedBox(width: 12),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      "Announcements",
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF0F172A),
                        letterSpacing: -0.3,
                      ),
                    ),
                    SizedBox(height: 1),
                    Text(
                      "System notices & health updates",
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w400,
                        color: Color(0xFF64748B),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: double.maxFinite,
            height: 340,
            child: ListView.builder(
              physics: const BouncingScrollPhysics(),
              shrinkWrap: true,
              itemCount: _activeAnnouncements.length,
              itemBuilder: (context, index) {
                final ann = _activeAnnouncements[index];
                final dateStr = ann['created_at'] != null ? ann['created_at'].toString().split('T')[0] : '';
                final annType = (ann['type'] ?? 'feature').toString().toLowerCase();

                Color badgeBg = const Color(0xFFEFF6FF);
                Color badgeBorder = const Color(0xFFBFDBFE);
                Color badgeTextColor = const Color(0xFF1D4ED8);
                String badgeText = '🚀 Feature Update';

                if (annType == 'maintenance') {
                  badgeBg = const Color(0xFFFFF7ED);
                  badgeBorder = const Color(0xFFFED7AA);
                  badgeTextColor = const Color(0xFFC2410C);
                  badgeText = '⚠ Maintenance';
                } else if (annType == 'offline_symptom' || annType == 'symptom' || annType == 'offline') {
                  badgeBg = const Color(0xFFECFDF5);
                  badgeBorder = const Color(0xFFA7F3D0);
                  badgeTextColor = const Color(0xFF047857);
                  badgeText = '🌿 Offline Library';
                } else if (annType == 'other' || annType == 'others' || annType == 'notice') {
                  badgeBg = const Color(0xFFFAF5FF);
                  badgeBorder = const Color(0xFFE9D5FF);
                  badgeTextColor = const Color(0xFF7E22CE);
                  badgeText = '📢 Notice';
                }

                return Container(
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF8FAFC),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: const Color(0xFFE2E8F0),
                      width: 1,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.02),
                        blurRadius: 4,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                            decoration: BoxDecoration(
                              color: badgeBg,
                              borderRadius: BorderRadius.circular(20),
                              border: Border.all(color: badgeBorder),
                            ),
                            child: Text(
                              badgeText,
                              style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: badgeTextColor),
                            ),
                          ),
                          if (dateStr.isNotEmpty)
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(Icons.schedule_rounded, size: 12, color: Color(0xFF94A3B8)),
                                const SizedBox(width: 3),
                                Text(
                                  dateStr,
                                  style: const TextStyle(fontSize: 11, color: Color(0xFF94A3B8), fontWeight: FontWeight.w500),
                                ),
                              ],
                            ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      Text(
                        ann['title'] ?? '',
                        style: const TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: 14.5,
                          color: Color(0xFF0F172A),
                          letterSpacing: -0.2,
                        ),
                      ),
                      const SizedBox(height: 5),
                      Text(
                        ann['message'] ?? '',
                        style: const TextStyle(
                          fontSize: 13,
                          color: Color(0xFF475569),
                          height: 1.45,
                        ),
                      ),
                      const SizedBox(height: 10),
                      const Row(
                        children: [
                          Icon(Icons.verified_user_rounded, size: 12, color: Color(0xFF0052CC)),
                          SizedBox(width: 4),
                          Text(
                            "SymptoAid Team",
                            style: TextStyle(fontSize: 11, color: Color(0xFF64748B), fontWeight: FontWeight.w600),
                          ),
                        ],
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          actions: [
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: const Color(0xFF64748B),
                      side: const BorderSide(color: Color(0xFFCBD5E1)),
                      padding: const EdgeInsets.symmetric(vertical: 11),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                    icon: const Icon(Icons.delete_sweep_outlined, size: 18),
                    label: const Text('Clear All', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5)),
                    onPressed: () async {
                      final prefs = await SharedPreferences.getInstance();
                      final List<String> cleared = prefs.getStringList('cleared_announcements') ?? [];
                      for (var ann in _activeAnnouncements) {
                        final idStr = ann['id'].toString();
                        if (!cleared.contains(idStr)) cleared.add(idStr);
                      }
                      await prefs.setStringList('cleared_announcements', cleared);
                      
                      setState(() {
                        _activeAnnouncements.clear();
                        _hasUnreadAnnouncements = false;
                        _unreadCount = 0;
                      });
                      if (mounted) Navigator.pop(context);
                    },
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF0052CC),
                      foregroundColor: Colors.white,
                      elevation: 0,
                      padding: const EdgeInsets.symmetric(vertical: 11),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                    onPressed: () => Navigator.pop(context),
                    child: const Text('Got it', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13.5)),
                  ),
                ),
              ],
            ),
          ],
        ),
      );
    } else {
      if (!mounted) return;
      AppToast.showInfo(context, message: 'No active announcements.');
    }
  }

  Future<void> _logout() async {
    final bool? confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Confirm Logout'),
        content: const Text('Are you sure you want to logout?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Logout', style: TextStyle(color: Colors.red)),
          ),
        ],
      ),
    );

    if (confirm != true) return;

    await SessionService.notifyManualLogout(_userId);
    final prefs = await SharedPreferences.getInstance();

    final email = prefs.getString('user_email') ?? _userEmail;
    final name = prefs.getString('user_name') ?? _userName;
    if (email.isNotEmpty) {
      await SavedProfilesService.saveProfile(email: email, name: name);
    }

    await prefs.remove('user_id');
    await prefs.remove('user_name');
    await prefs.remove('session_token');
    await prefs.remove('pin_verified_session');
    if (!mounted) return;
    Navigator.pushReplacement(context, MaterialPageRoute(builder: (context) => const LoginScreen()));
  }

  void _onItemTapped(int index) {
    if (index == 1) {
      Navigator.push(context, MaterialPageRoute(builder: (context) => const ChatScreen())).then((_) => _loadDashboardData());
    } else if (index == 2) {
      Navigator.push(context, MaterialPageRoute(builder: (context) => const HistoryScreen())).then((_) => _loadDashboardData());
    } else if (index == 3) {
      Navigator.push(context, MaterialPageRoute(builder: (context) => const MedicalProfileScreen())).then((_) => _loadDashboardData());
    } else if (index == 4) {
      Navigator.push(context, MaterialPageRoute(builder: (context) => const ProfileScreen())).then((_) => _loadDashboardData());
    } else {
      setState(() {
        _selectedIndex = index;
      });
    }
  }

  Widget _buildTriageLegendItem(String label, String meaning, Color color) {
    return FittedBox(
      fit: BoxFit.scaleDown,
      alignment: Alignment.centerLeft,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.circle, size: 11, color: color),
          const SizedBox(width: 5),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.bold,
                  color: color,
                ),
              ),
              Text(
                meaning,
                style: TextStyle(
                  fontSize: 9.5,
                  color: Colors.grey.shade600,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF5F8FC), 
      
      bottomNavigationBar: BottomNavigationBar(
        type: BottomNavigationBarType.fixed,
        currentIndex: _selectedIndex,
        selectedItemColor: const Color(0xFF0052CC),
        unselectedItemColor: Colors.grey,
        onTap: _onItemTapped,
        items: const [
          BottomNavigationBarItem(icon: Icon(Icons.home), label: 'Home'),
          BottomNavigationBarItem(icon: Icon(Icons.chat_bubble_outline), label: 'Chat'),
          BottomNavigationBarItem(icon: Icon(Icons.access_time), label: 'History'),
          BottomNavigationBarItem(icon: Icon(Icons.medical_information_outlined), label: 'Medical'),
          BottomNavigationBarItem(icon: Icon(Icons.person_outline), label: 'Profile'),
        ],
      ),
      
      body: SafeArea(
        child: RefreshIndicator(
          onRefresh: _loadDashboardData,
          color: const Color(0xFF0052CC),
          child: ResponsiveCenter(
            maxWidth: 720,
            child: SingleChildScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              padding: EdgeInsets.all(Responsive.horizontalPadding(context)),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
            children: [

              Row(
                children: [
                  Material(
                    color: Colors.transparent,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(26),
                      onTap: () {
                        Navigator.push(context, MaterialPageRoute(builder: (context) => const ProfileScreen())).then((_) => _loadDashboardData());
                      },
                      child: UserAvatar(
                        email: _userEmail,
                        name: _userName,
                        radius: 26,
                      ),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('SymptoAid', style: TextStyle(fontSize: 22, fontWeight: FontWeight.w900, color: Color(0xFF0A2540))),
                        const SizedBox(height: 2),
                        SizedBox(
                          height: 20,
                          child: Marquee(
                            text: 'Welcome back, $_userName     ', 
                            style: TextStyle(fontSize: 14, color: Colors.grey.shade700),
                            scrollAxis: Axis.horizontal,
                            crossAxisAlignment: CrossAxisAlignment.start,
                            blankSpace: 40.0,
                            velocity: 30.0,
                            pauseAfterRound: const Duration(seconds: 2),
                            startPadding: 0.0,
                          ),
                        ),
                      ],
                    ),
                  ),
                  // Notification Bell Button (styled card matching design)
                  Tooltip(
                    message: _hasUnreadAnnouncements && _unreadCount > 0
                        ? '$_unreadCount new notification${_unreadCount > 1 ? 's' : ''}'
                        : 'Notifications',
                    child: Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: const Color(0xFFE2E8F0)),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withOpacity(0.04),
                            blurRadius: 6,
                            offset: const Offset(0, 2),
                          ),
                        ],
                      ),
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: _openAnnouncementsDialog,
                          child: Center(
                            child: Stack(
                              clipBehavior: Clip.none,
                              children: [
                                Icon(
                                  _hasUnreadAnnouncements
                                      ? Icons.notifications_active_outlined
                                      : Icons.notifications_outlined,
                                  color: const Color(0xFF475569),
                                  size: 22,
                                ),
                                if (_hasUnreadAnnouncements)
                                  Positioned(
                                    top: -2,
                                    right: -2,
                                    child: Container(
                                      width: 9,
                                      height: 9,
                                      decoration: BoxDecoration(
                                        color: const Color(0xFFEF4444),
                                        shape: BoxShape.circle,
                                        border: Border.all(color: Colors.white, width: 1.5),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  // Logout Button (matching card style with icon and 'Logout' text)
                  Tooltip(
                    message: 'Logout',
                    child: Container(
                      height: 44,
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: const Color(0xFFE2E8F0)),
                        boxShadow: [
                          BoxShadow(
                            color: Colors.black.withOpacity(0.04),
                            blurRadius: 6,
                            offset: const Offset(0, 2),
                          ),
                        ],
                      ),
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          borderRadius: BorderRadius.circular(14),
                          onTap: _logout,
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.logout_rounded,
                                color: Color(0xFF475569),
                                size: 20,
                              ),
                              SizedBox(width: 6),
                              Text(
                                'Logout',
                                style: TextStyle(
                                  color: Color(0xFF475569),
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 32),

              // --- IN-APP DIRECT UPDATE BANNER ---
              ValueListenableBuilder<Map<String, dynamic>?>(
                valueListenable: AppUpdateService.availableUpdateNotifier,
                builder: (context, update, _) {
                  if (update == null) return const SizedBox.shrink();
                  return Container(
                    margin: const EdgeInsets.only(bottom: 24),
                    width: double.infinity,
                    padding: const EdgeInsets.all(16),
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                        colors: [Color(0xFF0052CC), Color(0xFF0A2540)],
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                      ),
                      borderRadius: BorderRadius.circular(16),
                      boxShadow: [
                        BoxShadow(
                          color: const Color(0xFF0052CC).withOpacity(0.25),
                          blurRadius: 12,
                          offset: const Offset(0, 4),
                        ),
                      ],
                    ),
                    child: Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: Colors.white.withOpacity(0.18),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: const Icon(Icons.system_update_rounded, color: Colors.white, size: 26),
                        ),
                        const SizedBox(width: 14),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  const Text(
                                    'Update Available',
                                    style: TextStyle(
                                      color: Colors.white,
                                      fontWeight: FontWeight.bold,
                                      fontSize: 15,
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: Colors.amber.shade400,
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: Text(
                                      'v${update['version_name']}',
                                      style: const TextStyle(
                                        color: Color(0xFF0A2540),
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w900,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 3),
                              Text(
                                'A newer version is ready to install.',
                                style: TextStyle(
                                  color: Colors.white.withOpacity(0.85),
                                  fontSize: 12,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 8),
                        ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: Colors.white,
                            foregroundColor: const Color(0xFF0052CC),
                            elevation: 0,
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                          ),
                          onPressed: () => AppUpdateService.promptAvailableUpdate(context),
                          child: const Text(
                            'Update',
                            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),

              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(vertical: 32, horizontal: 24),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(20),
                  boxShadow: [
                    BoxShadow(color: Colors.black.withOpacity(0.04), blurRadius: 15, offset: const Offset(0, 5))
                  ]
                ),
                child: Column(
                  children: [
                    Container(
                      padding: const EdgeInsets.all(16),
                      decoration: BoxDecoration(
                        color: Colors.blue.shade50,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(Icons.health_and_safety, size: 40, color: Colors.blue.shade700),
                    ),
                    const SizedBox(height: 20),
                    const Text('Welcome to SymptoAid', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
                    const SizedBox(height: 12),
                    const Text(
                      'Your intelligent companion for symptom tracking and health management.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.black54, fontSize: 14, height: 1.5),
                    ),
                    const SizedBox(height: 16),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFFE2E8F0)),
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Flexible(
                            child: _buildTriageLegendItem('GREEN', 'Self-Care', Colors.green.shade600),
                          ),
                          Flexible(
                            child: _buildTriageLegendItem('YELLOW', 'Consultation', Colors.amber.shade700),
                          ),
                          Flexible(
                            child: _buildTriageLegendItem('RED', 'Urgent/ER', Colors.red.shade600),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 24),

              SizedBox(
                width: double.infinity,
                height: 56,
                child: ElevatedButton.icon(
                  onPressed: () {
                    // Added .then() so the dashboard refreshes when you come back from chatting
                    Navigator.push(context, MaterialPageRoute(builder: (context) => const ChatScreen())).then((_) => _loadDashboardData());
                  },
                  icon: const Icon(Icons.assignment_turned_in_outlined),
                  label: const Text('Start Symptom Check'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF0052CC), 
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                    textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                    elevation: 1,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              SizedBox(
                width: double.infinity,
                height: 56,
                child: ElevatedButton.icon(
                  onPressed: () {
                    Navigator.push(context, MaterialPageRoute(builder: (context) => const MedicalProfileScreen()));
                  },
                  icon: const Icon(Icons.medical_information_outlined),
                  label: const Text('Update Medical Profile'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF00875A), 
                    foregroundColor: Colors.white,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                    textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold),
                    elevation: 1,
                  ),
                ),
              ),
              const SizedBox(height: 24),

              // --- DYNAMIC DATA CARDS ---
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: Container(
                        padding: const EdgeInsets.all(20),
                        decoration: BoxDecoration(
                          color: Colors.white,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: const Color(0xFFE2E8F0), width: 1.2),
                          boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.04), blurRadius: 10, offset: const Offset(0, 4))],
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.spaceBetween,
                          children: [
                            Icon(Icons.access_time_filled, color: Colors.blue.shade600, size: 28),
                            const SizedBox(height: 16),
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('Last Check', style: TextStyle(fontSize: 13, color: Colors.grey, fontWeight: FontWeight.w500)),
                                const SizedBox(height: 4),
                                Text(_lastCheckDate, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Material(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(16),
                          onTap: () {
                            Navigator.push(context, MaterialPageRoute(builder: (context) => const HealthProgressScreen())).then((_) => _loadDashboardData());
                          },
                          child: Container(
                            padding: const EdgeInsets.all(20),
                            decoration: BoxDecoration(
                              gradient: const LinearGradient(
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                                colors: [
                                  Color(0xFFF0F7FF),
                                  Colors.white,
                                ],
                              ),
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(color: const Color(0xFF93C5FD), width: 1.5),
                              boxShadow: [
                                BoxShadow(
                                  color: const Color(0xFF0052CC).withOpacity(0.08),
                                  blurRadius: 12,
                                  offset: const Offset(0, 4),
                                ),
                              ],
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                  children: [
                                    const Icon(Icons.monitor_heart_rounded, color: Color(0xFF0052CC), size: 28),
                                    Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        if (_dueCheckInCount > 0) ...[
                                          Container(
                                            constraints: const BoxConstraints(minWidth: 22, minHeight: 22),
                                            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                                            alignment: Alignment.center,
                                            decoration: BoxDecoration(
                                              color: const Color(0xFFDC2626),
                                              borderRadius: BorderRadius.circular(11),
                                              boxShadow: [
                                                BoxShadow(
                                                  color: const Color(0xFFDC2626).withOpacity(0.35),
                                                  blurRadius: 6,
                                                  offset: const Offset(0, 2),
                                                ),
                                              ],
                                            ),
                                            child: Text(
                                              '$_dueCheckInCount',
                                              style: const TextStyle(
                                                color: Colors.white,
                                                fontSize: 11.5,
                                                fontWeight: FontWeight.w900,
                                              ),
                                            ),
                                          ),
                                          const SizedBox(width: 6),
                                        ],
                                        Container(
                                          padding: const EdgeInsets.all(5),
                                          decoration: BoxDecoration(
                                            color: const Color(0xFFDBEAFE),
                                            borderRadius: BorderRadius.circular(8),
                                          ),
                                          child: const Icon(Icons.arrow_forward_ios_rounded, color: Color(0xFF0052CC), size: 13),
                                        ),
                                      ],
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 16),
                                const Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text('Recovery & Logs', style: TextStyle(fontSize: 13, color: Colors.grey, fontWeight: FontWeight.w500)),
                                    SizedBox(height: 4),
                                    Text('Health Track', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Color(0xFF0052CC))),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 20), 
            ],
          ),
        ),
      ),
      ),
      ),
    );
  }
}
