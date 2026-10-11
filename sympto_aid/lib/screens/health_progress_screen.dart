import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import '../constants.dart';
import '../models/chat_message.dart';
import '../services/notification_service.dart';
import '../services/medication_safety_service.dart';
import 'chat_screen.dart';
import 'history_screen.dart';
import '../widgets/skeleton_loader.dart';
import '../utils/responsive.dart';

class HealthProgressScreen extends StatefulWidget {
  const HealthProgressScreen({super.key});

  @override
  State<HealthProgressScreen> createState() => _HealthProgressScreenState();
}

class _HealthProgressScreenState extends State<HealthProgressScreen> {
  bool _isLoading = true;
  String _userName = 'Patient';
  String _weekLabel = '';

  // Latest log data
  String _lastLogTier = 'UNKNOWN';
  String _lastLogDate = 'No recent checks';
  String _lastLogTime = '';
  String _lastLogSymptoms = '';
  String _lastLogNotes = '';
  int _lastLogSeverity = 0;

  // Care plan recommendations
  List<String> _otcMeds = [];
  List<String> _foodsToEat = [];
  List<String> _foodsToAvoid = [];
  List<String> _lifestyleChanges = [];

  // 7-day tracker data
  List<Map<String, dynamic>> _weekDays = [];
  Map<String, int> _counts = {'GREEN': 0, 'YELLOW': 0, 'RED': 0, 'TOTAL': 0};

  // Smart Pill & Recovery Tracker State
  Timer? _countdownTicker;
  String? _activeTrackerDrug;
  int _trackerDoseNumber = 0;
  int _trackerMaxDoses = 4;
  int _trackerIntervalMinutes = 240; // 4 hours safe interval
  DateTime? _trackerDoseStartTime;
  DateTime? _trackerNextDoseTime;
  String _countdownDisplay = '00:00:00';
  double _countdownProgress = 1.0;
  String _trackerStatus = 'IDLE'; // 'IDLE', 'COUNTDOWN', 'CHECKIN_DUE', 'RESOLVED', 'ESCALATE'

  // Recovery verdict from check-in (persisted to SharedPreferences)
  String _recoveryVerdict = ''; // '', 'BETTER', 'WORSE', 'PERSIST'
  DateTime? _recoveryVerdictTime;
  String _recoveryDrug = ''; // which drug was taken when verdict was recorded

  @override
  void initState() {
    super.initState();
    _initScreenData();
  }

  Future<void> _initScreenData() async {
    // 1. Await tracker state loading first so active medication timer is restored immediately
    await _loadTrackerState();
    // 2. Then load 7-day calendar and medical history without race conditions
    if (mounted) {
      await _loadData();
    }
  }

  @override
  void dispose() {
    _countdownTicker?.cancel();
    super.dispose();
  }

  String _formatTimeOnly(DateTime dt) {
    final hour = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final minute = dt.minute.toString().padLeft(2, '0');
    final ampm = dt.hour >= 12 ? 'PM' : 'AM';
    return '$hour:$minute $ampm';
  }

  Future<void> _loadTrackerState() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final int? userId = prefs.getInt('user_id');
      final prefix = 'med_tracker_${userId ?? 0}_';

      final drug = prefs.getString('${prefix}drug');
      final dose = prefs.getInt('${prefix}dose') ?? 0;
      final interval = prefs.getInt('${prefix}interval') ?? 240;
      final maxDoses = prefs.getInt('${prefix}max_doses');
      final startTimeStr = prefs.getString('${prefix}start_time');
      final status = prefs.getString('${prefix}status') ?? 'IDLE';

      // Always load recovery verdict (persists even after tracker is dismissed)
      final verdict = prefs.getString('${prefix}recovery_verdict') ?? '';
      final verdictTimeStr = prefs.getString('${prefix}recovery_verdict_time');
      final verdictDrug = prefs.getString('${prefix}recovery_drug') ?? '';
      _recoveryVerdict = verdict;
      _recoveryDrug = verdictDrug;
      _recoveryVerdictTime = verdictTimeStr != null ? DateTime.tryParse(verdictTimeStr) : null;

      if (drug == null || status == 'IDLE') {
        if (mounted) {
          setState(() {
            _activeTrackerDrug = null;
            _trackerDoseNumber = 0;
            _trackerStatus = 'IDLE';
          });
        }
        return;
      }

      _activeTrackerDrug = drug;
      _trackerDoseNumber = dose;
      _trackerIntervalMinutes = interval;
      if (maxDoses != null) {
        _trackerMaxDoses = maxDoses;
      } else {
        _trackerMaxDoses = MedicationSafetyService.getMedicationInfo(drug).maxDoses;
      }

      if (startTimeStr != null) {
        _trackerDoseStartTime = DateTime.tryParse(startTimeStr);
        if (_trackerDoseStartTime != null) {
          _trackerNextDoseTime = _trackerDoseStartTime!.add(Duration(minutes: interval));
        }
      }

      if (status == 'RESOLVED') {
        _trackerStatus = 'RESOLVED';
      } else if (status == 'ESCALATE') {
        _trackerStatus = 'ESCALATE';
      } else if (_trackerNextDoseTime != null) {
        final now = DateTime.now();
        if (now.isAfter(_trackerNextDoseTime!)) {
          _countdownDisplay = '00:00:00';
          _countdownProgress = 1.0;
          _trackerStatus = (_trackerDoseNumber >= _trackerMaxDoses) ? 'ESCALATE' : 'CHECKIN_DUE';
          await _saveTrackerState();
        } else {
          _trackerStatus = 'COUNTDOWN';
          _startCountdownTicker();
        }
      } else {
        _trackerStatus = status;
      }

      if (mounted) setState(() {});
    } catch (e) {
      debugPrint('Error loading tracker state: $e');
    }
  }

  Future<void> _saveTrackerState() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final int? userId = prefs.getInt('user_id');
      final prefix = 'med_tracker_${userId ?? 0}_';

      if (_activeTrackerDrug == null || _trackerStatus == 'IDLE') {
        await prefs.remove('${prefix}drug');
        await prefs.remove('${prefix}dose');
        await prefs.remove('${prefix}interval');
        await prefs.remove('${prefix}max_doses');
        await prefs.remove('${prefix}start_time');
        await prefs.setString('${prefix}status', 'IDLE');
      } else {
        await prefs.setString('${prefix}drug', _activeTrackerDrug!);
        await prefs.setInt('${prefix}dose', _trackerDoseNumber);
        await prefs.setInt('${prefix}interval', _trackerIntervalMinutes);
        await prefs.setInt('${prefix}max_doses', _trackerMaxDoses);
        if (_trackerDoseStartTime != null) {
          await prefs.setString('${prefix}start_time', _trackerDoseStartTime!.toIso8601String());
        }
        await prefs.setString('${prefix}status', _trackerStatus);
      }

      // Always persist recovery verdict (survives tracker reset)
      await prefs.setString('${prefix}recovery_verdict', _recoveryVerdict);
      await prefs.setString('${prefix}recovery_drug', _recoveryDrug);
      if (_recoveryVerdictTime != null) {
        await prefs.setString('${prefix}recovery_verdict_time', _recoveryVerdictTime!.toIso8601String());
      }
    } catch (e) {
      debugPrint('Error saving tracker state: $e');
    }
  }

  Future<void> _resetTracker({bool resolved = false}) async {
    _countdownTicker?.cancel();
    NotificationService.cancelAllDoseReminders();
    _activeTrackerDrug = null;
    _trackerDoseNumber = 0;
    _trackerDoseStartTime = null;
    _trackerNextDoseTime = null;
    _trackerStatus = resolved ? 'RESOLVED' : 'IDLE';
    await _saveTrackerState();
    if (mounted) setState(() {});
  }



  void _startCountdownTicker() {
    _countdownTicker?.cancel();
    if (_trackerNextDoseTime == null) return;

    void updateTick() {
      if (!mounted || _trackerNextDoseTime == null) return;
      final now = DateTime.now();
      final remaining = _trackerNextDoseTime!.difference(now);

      if (remaining.inSeconds <= 0) {
        _countdownTicker?.cancel();
        _countdownDisplay = '00:00:00';
        _countdownProgress = 1.0;
        if (_trackerDoseNumber >= _trackerMaxDoses) {
          _trackerStatus = 'ESCALATE';
        } else {
          _trackerStatus = 'CHECKIN_DUE';
        }
        _saveTrackerState();
        setState(() {});

        // Fire instant heads-up alarm notification & chime
        NotificationService.showDoseCompletionNotification(
          drugName: _activeTrackerDrug ?? 'Medication',
          doseNumber: _trackerDoseNumber > 0 ? _trackerDoseNumber : 1,
        );

        // Auto-present Recovery Check-In dialog if currently viewing screen
        if (mounted && ModalRoute.of(context)?.isCurrent == true) {
          _showRecoveryCheckInDialog();
        }
      } else {
        final hours = remaining.inHours;
        final minutes = remaining.inMinutes % 60;
        final seconds = remaining.inSeconds % 60;
        _countdownDisplay =
            '${hours.toString().padLeft(2, '0')}:${minutes.toString().padLeft(2, '0')}:${seconds.toString().padLeft(2, '0')}';
        final totalSeconds = _trackerIntervalMinutes * 60;
        final elapsed = totalSeconds - remaining.inSeconds;
        _countdownProgress = (elapsed / totalSeconds).clamp(0.0, 1.0);
        setState(() {});
      }
    }

    updateTick();
    _countdownTicker = Timer.periodic(const Duration(seconds: 1), (timer) {
      updateTick();
    });
  }


  static String _cleanSymptomDisplay(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return 'Routine check';

    String sanitizeAnswer(String ans) {
      var s = ans.trim();
      s = s.replaceFirst(RegExp(r'^(?:no[,.\s]+(?:only|just)\s+|only\s+|just\s+|no\s+only\s+)', caseSensitive: false), '');
      s = s.replaceFirst(RegExp(r'^(?:i have |i feel |feeling |i am |having )\s*', caseSensitive: false), '');
      return s.trim();
    }

    const known = [
      MapEntry('toothache', 'Toothache'),
      MapEntry('tooth pain', 'Toothache'),
      MapEntry('dental', 'Toothache / Dental Pain'),
      MapEntry('ngipin', 'Toothache'),
      MapEntry('pimple', 'Pimples / Acne'),
      MapEntry('pimples', 'Pimples / Acne'),
      MapEntry('acne', 'Acne / Breakouts'),
      MapEntry('breakout', 'Acne / Breakouts'),
      MapEntry('skincare', 'Skin Breakouts'),
      MapEntry('skin', 'Skin Concern'),
      MapEntry('rash', 'Skin Rash'),
      MapEntry('itch', 'Itching / Pruritus'),
      MapEntry('allergy', 'Allergy'),
      MapEntry('lbm', 'Loose Stools (LBM)'),
      MapEntry('dry cough', 'Dry cough'),
      MapEntry('productive cough', 'Productive cough'),
      MapEntry('cough', 'Cough'),
      MapEntry('vomit', 'Vomiting'),
      MapEntry('nausea', 'Nausea'),
      MapEntry('fever and fatigue', 'Fever & Fatigue'),
      MapEntry('fever', 'Fever'),
      MapEntry('headache', 'Headache'),
      MapEntry('migraine', 'Migraine'),
      MapEntry('sore throat', 'Sore throat'),
      MapEntry('throat pain', 'Sore throat'),
      MapEntry('fatigue', 'Fatigue'),
      MapEntry('diarrhea', 'Diarrhea'),
      MapEntry('stomach pain', 'Stomach pain'),
      MapEntry('abdominal pain', 'Abdominal pain'),
      MapEntry('runny nose', 'Runny nose'),
      MapEntry('colds', 'Colds'),
      MapEntry('body aches', 'Body aches'),
      MapEntry('dizziness', 'Dizziness'),
      MapEntry('chest pain', 'Chest pain'),
      MapEntry('shortness of breath', 'Shortness of breath'),
      MapEntry('acid reflux', 'Acid reflux'),
    ];

    final lines = text.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();

    // If multi-line clarifying question log
    if (lines.length > 1 || text.contains('?:') || text.contains('?')) {
      // 1. Check if user wrote 'no only X' or specific answer matching a symptom
      for (final line in lines) {
        if (line.contains(':')) {
          final ans = line.split(':').sublist(1).join(':').trim();
          final cleanedAns = sanitizeAnswer(ans).toLowerCase();
          for (final entry in known) {
            if (cleanedAns.contains(entry.key)) {
              return entry.value;
            }
          }
        }
      }

      // 2. Check Question 1 for the main symptom
      final q1 = lines.isNotEmpty ? lines.first.split(':').first.toLowerCase() : text.toLowerCase();
      for (final entry in known) {
        if (q1.contains(entry.key)) {
          // Check if any answer specifies a subtype (e.g. Dry cough)
          for (final line in lines) {
            if (line.contains(':')) {
              final ans = line.split(':').sublist(1).join(':').trim().toLowerCase();
              for (final sub in known) {
                if (ans.contains(sub.key) && ans.length < 30) {
                  return sub.value;
                }
              }
            }
          }
          return entry.value;
        }
      }

      // 3. Fallback scan all text for known symptoms
      final lowerAll = text.toLowerCase();
      for (final entry in known) {
        if (lowerAll.contains(entry.key)) {
          return entry.value;
        }
      }
    }

    // Single line / direct input
    var cleaned = sanitizeAnswer(text);
    if (cleaned.contains(':')) {
      cleaned = sanitizeAnswer(cleaned.split(':').sublist(1).join(':'));
    }

    final lowerCleaned = cleaned.toLowerCase();
    for (final entry in known) {
      if (lowerCleaned.contains(entry.key)) {
        return entry.value;
      }
    }

    if (lowerCleaned == 'yes' || lowerCleaned == 'no' || lowerCleaned == 'none' || lowerCleaned == 'n/a') {
      return 'Routine check';
    }

    return cleaned.isNotEmpty ? (cleaned[0].toUpperCase() + cleaned.substring(1)) : 'Routine check';
  }

  static String _cleanDrugName(String raw) {
    var cleaned = raw.trim();
    if (cleaned.contains(':')) {
      cleaned = cleaned.split(':').first.trim();
    }
    // If there's no colon but dosage directions follow, extract just the medicine & strength
    final lower = cleaned.toLowerCase();
    final splitKeywords = [
      ' every ',
      ' as needed',
      ' taken ',
      ' take ',
      ' once ',
      ' twice ',
      ' 1 tablet',
      ' 2 tablets',
      ' 1 cap',
      ' 2 caps',
      ' for fever',
      ' for pain',
    ];
    for (final kw in splitKeywords) {
      final idx = lower.indexOf(kw);
      if (idx != -1) {
        cleaned = cleaned.substring(0, idx).trim();
        break;
      }
    }
    // Clean trailing punctuation
    cleaned = cleaned.replaceAll(RegExp(r'[,.;\-]+$'), '').trim();
    return MedicationSafetyService.extractCleanName(raw);
  }

  void _logDoseTaken(String drugName, {String? instructions}) async {
    final cleanName = _cleanDrugName(drugName);
    final medInfo = MedicationSafetyService.getMedicationInfo(drugName, fullInstructions: instructions);

    if (_activeTrackerDrug != cleanName || _trackerStatus == 'IDLE' || _trackerStatus == 'RESOLVED') {
      _activeTrackerDrug = cleanName;
      _trackerDoseNumber = 1;
    } else {
      _trackerDoseNumber += 1;
    }

    _trackerIntervalMinutes = medInfo.intervalMinutes;
    _trackerMaxDoses = medInfo.maxDoses;
    _trackerDoseStartTime = DateTime.now();
    _trackerNextDoseTime = _trackerDoseStartTime!.add(Duration(minutes: _trackerIntervalMinutes));
    _trackerStatus = 'COUNTDOWN';

    final initHours = _trackerIntervalMinutes ~/ 60;
    final initMins = _trackerIntervalMinutes % 60;
    _countdownDisplay = '${initHours.toString().padLeft(2, '0')}:${initMins.toString().padLeft(2, '0')}:00';
    _countdownProgress = 0.0;

    // Reset previous recovery verdict since a new active medication cycle is started
    _recoveryVerdict = '';
    _recoveryVerdictTime = null;
    _recoveryDrug = '';

    await _saveTrackerState();
    _startCountdownTicker();

    // Schedule native background notification with sound (5-minute warning + completion)
    await NotificationService.requestPermissions();
    await NotificationService.scheduleBothDoseReminders(
      drugName: _activeTrackerDrug!,
      doseNumber: _trackerDoseNumber,
      scheduledTime: _trackerNextDoseTime!,
      intervalMinutes: _trackerIntervalMinutes,
    );

    if (!mounted) return;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        behavior: SnackBarBehavior.floating,
        margin: EdgeInsets.only(
          left: 16,
          right: 16,
          bottom: MediaQuery.of(context).padding.bottom + 16,
        ),
        duration: const Duration(seconds: 4),
        content: Container(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
          decoration: BoxDecoration(
            color: const Color(0xFF0F5132),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: const Color(0xFF4ADE80).withValues(alpha: 0.35), width: 1.2),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.22),
                blurRadius: 18,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xFF22C55E).withValues(alpha: 0.25),
                  shape: BoxShape.circle,
                ),
                child: const Icon(Icons.check_circle_rounded, color: Color(0xFF4ADE80), size: 22),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          'Dose #$_trackerDoseNumber Recorded',
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 14,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                          decoration: BoxDecoration(
                            color: const Color(0xFF22C55E).withValues(alpha: 0.25),
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            initHours > 0 ? '${initHours}h Timer' : '${initMins}m Timer',
                            style: const TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Color(0xFF86EFAC)),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '$_activeTrackerDrug • 5-min alert active',
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFFD1FAE5),
                        height: 1.3,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _confirmSwitchTracker(String newDrug, {String? instructions}) {
    final interaction = MedicationSafetyService.checkInteraction(
      activeDrug: _activeTrackerDrug ?? '',
      candidateDrug: newDrug,
    );

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(
          children: [
            Icon(
              interaction.isDangerousOverdose
                  ? Icons.warning_rounded
                  : (interaction.type == RemedyInteractionType.safeComplementary
                      ? Icons.verified_user_rounded
                      : Icons.swap_horiz_rounded),
              color: interaction.isDangerousOverdose
                  ? const Color(0xFFDC2626)
                  : (interaction.type == RemedyInteractionType.safeComplementary
                      ? const Color(0xFF16A34A)
                      : const Color(0xFF0052CC)),
              size: 22,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                interaction.isDangerousOverdose
                    ? 'Overdose Risk Alert'
                    : (interaction.type == RemedyInteractionType.safeComplementary
                        ? 'Safe Soothing Remedy'
                        : 'Switch Active Tracker?'),
                style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 17, color: Color(0xFF0A2540)),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'A dose tracker is currently running for "$_activeTrackerDrug". Do you want to stop it and start Dose #1 for "$newDrug"?',
              style: const TextStyle(fontSize: 13.5, color: Color(0xFF475569), height: 1.4),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(11),
              decoration: BoxDecoration(
                color: interaction.isDangerousOverdose
                    ? const Color(0xFFFEF2F2)
                    : (interaction.type == RemedyInteractionType.safeComplementary
                        ? const Color(0xFFF0FDF4)
                        : const Color(0xFFFFFBEB)),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: interaction.isDangerousOverdose
                      ? const Color(0xFFFCA5A5)
                      : (interaction.type == RemedyInteractionType.safeComplementary
                          ? const Color(0xFFBBF7D0)
                          : const Color(0xFFFDE68A)),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    interaction.isDangerousOverdose
                        ? Icons.warning_amber_rounded
                        : (interaction.type == RemedyInteractionType.safeComplementary
                            ? Icons.check_circle_outline_rounded
                            : Icons.info_outline_rounded),
                    color: interaction.isDangerousOverdose
                        ? const Color(0xFFDC2626)
                        : (interaction.type == RemedyInteractionType.safeComplementary
                            ? const Color(0xFF16A34A)
                            : const Color(0xFFD97706)),
                    size: 18,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      interaction.message,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: interaction.isDangerousOverdose
                            ? const Color(0xFF991B1B)
                            : (interaction.type == RemedyInteractionType.safeComplementary
                                ? const Color(0xFF166534)
                                : const Color(0xFF92400E)),
                        height: 1.35,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel', style: TextStyle(color: Color(0xFF64748B))),
          ),
          if (interaction.type == RemedyInteractionType.safeComplementary)
            TextButton(
              onPressed: () {
                Navigator.pop(ctx);
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text('Safe relief noted. Your $_activeTrackerDrug timer remains active!'),
                    backgroundColor: const Color(0xFF16A34A),
                    behavior: SnackBarBehavior.floating,
                  ),
                );
              },
              child: const Text('Keep Active Timer', style: TextStyle(color: Color(0xFF16A34A), fontWeight: FontWeight.bold)),
            ),
          ElevatedButton(
            onPressed: () {
              Navigator.pop(ctx);
              _logDoseTaken(newDrug, instructions: instructions);
            },
            style: ElevatedButton.styleFrom(
              backgroundColor: interaction.isDangerousOverdose ? const Color(0xFFDC2626) : const Color(0xFF0A2540),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            ),
            child: Text(interaction.isDangerousOverdose ? 'I Understand, Switch' : 'Switch Tracker'),
          ),
        ],
      ),
    );
  }

  void _showTrackerOptionsMenu() {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      useSafeArea: true,
      builder: (ctx) => SafeArea(
        top: false,
        child: Container(
          padding: EdgeInsets.only(
            left: 24,
            right: 24,
            top: 24,
            bottom: MediaQuery.of(ctx).padding.bottom + 28,
          ),
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Center(
                child: Container(
                  width: 44,
                  height: 4,
                  decoration: BoxDecoration(color: Colors.grey.shade300, borderRadius: BorderRadius.circular(2)),
                ),
              ),
              const SizedBox(height: 18),
              ListTile(
                leading: Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(color: const Color(0xFFFEE2E2), borderRadius: BorderRadius.circular(8)),
                  child: const Icon(Icons.restart_alt_rounded, color: Color(0xFFDC2626)),
                ),
                title: const Text('Reset / Stop Tracker', style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFFDC2626))),
                subtitle: const Text('Clear active dose tracker and cancel alarms.'),
                onTap: () {
                  Navigator.pop(ctx);
                  _resetTracker();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showRecoveryCheckInDialog() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      useSafeArea: true,
      builder: (ctx) => SafeArea(
        top: false,
        child: Container(
          padding: EdgeInsets.only(
            left: 24,
            right: 24,
            top: 20,
            bottom: MediaQuery.of(ctx).padding.bottom + 24,
          ),
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 44,
                height: 4,
                decoration: BoxDecoration(color: Colors.grey.shade300, borderRadius: BorderRadius.circular(2)),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFEF3C7),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Icon(Icons.health_and_safety_rounded, color: Color(0xFFD97706), size: 24),
                ),
                const SizedBox(width: 12),
                const Expanded(
                  child: Text(
                    'Recovery Check-In',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: Color(0xFF0A2540)),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Builder(
              builder: (context) {
                final intervalStr = _trackerIntervalMinutes >= 60
                    ? '${_trackerIntervalMinutes ~/ 60} hour${_trackerIntervalMinutes ~/ 60 > 1 ? 's' : ''}'
                    : '$_trackerIntervalMinutes minutes';
                return Text(
                  'It has been $intervalStr since Dose #$_trackerDoseNumber of ${_activeTrackerDrug ?? 'your medication'}. How are you feeling now?',
                  style: const TextStyle(fontSize: 14, color: Color(0xFF475569), height: 1.45),
                );
              },
            ),
            const SizedBox(height: 20),

            _buildCheckInOptionTile(
              icon: Icons.sentiment_very_satisfied_rounded,
              iconColor: const Color(0xFF16A34A),
              bgColor: const Color(0xFFDCFCE7),
              borderColor: const Color(0xFFBBF7D0),
              title: 'I feel much better / Recovered! 🎉',
              subtitle: 'Fever or pain has subsided. Symptoms are resolved.',
              onTap: () {
                Navigator.pop(ctx);
                _handleRecoveryResolved();
              },
            ),
            const SizedBox(height: 12),

            _buildCheckInOptionTile(
              icon: Icons.sentiment_neutral_rounded,
              iconColor: const Color(0xFFD97706),
              bgColor: const Color(0xFFFEF3C7),
              borderColor: const Color(0xFFFDE68A),
              title: 'Still experiencing symptoms',
              subtitle: 'Recovery is ongoing; symptoms remain noticeable.',
              onTap: () {
                Navigator.pop(ctx);
                _handleSymptomsPersist();
              },
            ),
            const SizedBox(height: 12),

            _buildCheckInOptionTile(
              icon: Icons.sentiment_very_dissatisfied_rounded,
              iconColor: const Color(0xFFDC2626),
              bgColor: const Color(0xFFFEE2E2),
              borderColor: const Color(0xFFFECACA),
              title: 'I feel worse',
              subtitle: 'Symptoms have intensified or become more severe.',
              onTap: () {
                Navigator.pop(ctx);
                _handleSymptomsWorse();
              },
            ),
            const SizedBox(height: 20),
          ],
        ),
      ),
    ),
  );
}

  Widget _buildCheckInOptionTile({
    required IconData icon,
    required Color iconColor,
    required Color bgColor,
    required Color borderColor,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(16),
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: borderColor, width: 1.2),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: const BoxDecoration(
                color: Colors.white,
                shape: BoxShape.circle,
              ),
              child: Icon(icon, color: iconColor, size: 22),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold, color: Color(0xFF0A2540)),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    style: const TextStyle(fontSize: 12, color: Color(0xFF475569), height: 1.35),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 6),
            const Icon(Icons.arrow_forward_ios_rounded, size: 14, color: Color(0xFF94A3B8)),
          ],
        ),
      ),
    );
  }

  void _handleRecoveryResolved() {
    final drug = _activeTrackerDrug ?? 'medication';
    // Record the recovery verdict BEFORE resetting tracker
    _recoveryVerdict = 'BETTER';
    _recoveryVerdictTime = DateTime.now();
    _recoveryDrug = drug;
    _resetTracker(resolved: true);

    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(Icons.celebration_rounded, color: Color(0xFF16A34A), size: 26),
            SizedBox(width: 10),
            Expanded(
              child: Text('Great Progress! 🎉', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18, color: Color(0xFF0A2540))),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'We are so glad to hear you are feeling better!',
              style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14, color: Color(0xFF0A2540)),
            ),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFFF0FDF4),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFBBF7D0)),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.info_outline_rounded, size: 18, color: Color(0xFF16A34A)),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '⚠️ Clinical Rule: Over-the-counter medications like $drug are taken only as-needed (PRN). Stop taking further doses now that your symptoms are relieved.',
                      style: const TextStyle(fontSize: 12, color: Color(0xFF166534), height: 1.4),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              'Continue getting plenty of rest and drinking fluids. If symptoms return, you can log a new check-in anytime.',
              style: TextStyle(fontSize: 13, color: Color(0xFF475569), height: 1.4),
            ),
          ],
        ),
        actions: [
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF16A34A),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            ),
            child: const Text('Understood, Thanks!'),
          ),
        ],
      ),
    );
  }

  void _handleSymptomsPersist() {
    _recoveryVerdict = 'PERSIST';
    _recoveryVerdictTime = DateTime.now();
    _recoveryDrug = _activeTrackerDrug ?? 'medication';
    _saveTrackerState();
    if (_trackerDoseNumber >= _trackerMaxDoses) {
      _trackerStatus = 'ESCALATE';
      _saveTrackerState();
      setState(() {});
      _showEscalationDialog();
    } else {
      final nextDose = _trackerDoseNumber + 1;
      final drug = _activeTrackerDrug ?? 'medication';
      final intervalStr = _trackerIntervalMinutes >= 60
          ? '${_trackerIntervalMinutes ~/ 60}-hour'
          : '$_trackerIntervalMinutes-minute';

      showDialog(
        context: context,
        builder: (ctx) => AlertDialog(
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          title: const Row(
            children: [
              Icon(Icons.healing_rounded, color: Color(0xFFD97706), size: 24),
              SizedBox(width: 10),
              Expanded(
                child: Text('Healing Takes Time', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18, color: Color(0xFF0A2540))),
              ),
            ],
          ),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'It is normal for recovery to take a little time.',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Color(0xFF0A2540)),
              ),
              const SizedBox(height: 10),
              Text(
                'Since the $intervalStr safety interval has passed, you may safely take Dose #$nextDose of $drug now.',
                style: const TextStyle(fontSize: 13, color: Color(0xFF475569), height: 1.4),
              ),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFFFEF3C7),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFFFDE68A)),
                ),
                child: const Row(
                  children: [
                    Icon(Icons.water_drop_rounded, size: 16, color: Color(0xFFD97706)),
                    SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        'Remember to drink a full glass of water with your dose.',
                        style: TextStyle(fontSize: 12, color: Color(0xFF92400E)),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.pop(ctx);
                setState(() {});
              },
              child: const Text('Take Later', style: TextStyle(color: Color(0xFF64748B))),
            ),
            ElevatedButton.icon(
              onPressed: () {
                Navigator.pop(ctx);
                _logDoseTaken(drug);
              },
              icon: const Icon(Icons.medication_rounded, size: 16),
              label: Text('Mark Dose #$nextDose Taken'),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF0A2540),
                foregroundColor: Colors.white,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
          ],
        ),
      );
    }
  }

  void _handleSymptomsWorse() {
    _recoveryVerdict = 'WORSE';
    _recoveryVerdictTime = DateTime.now();
    _recoveryDrug = _activeTrackerDrug ?? 'medication';
    _trackerStatus = 'ESCALATE';
    _saveTrackerState();
    setState(() {});
    _showEscalationDialog();
  }

  void _showEscalationDialog() {
    final drug = _activeTrackerDrug ?? 'medication';
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(22)),
        title: const Row(
          children: [
            Icon(Icons.local_hospital_rounded, color: Color(0xFFDC2626), size: 26),
            SizedBox(width: 10),
            Expanded(
              child: Text(
                'Clinic Consultation Advised',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18, color: Color(0xFFDC2626)),
              ),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFFFEE2E2),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFFECACA)),
              ),
              child: Text(
                'You have taken $_trackerDoseNumber doses of $drug over multiple hours without improvement, or your symptoms have intensified.',
                style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Color(0xFF991B1B), height: 1.4),
              ),
            ),
            const SizedBox(height: 14),
            const Text(
              'Over-the-counter medications provide temporary symptomatic relief. When symptoms persist, further self-medication is not recommended without a doctor\'s evaluation.',
              style: TextStyle(fontSize: 13, color: Color(0xFF475569), height: 1.45),
            ),
            const SizedBox(height: 12),
            const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.pin_drop_rounded, size: 18, color: Color(0xFF0A2540)),
                SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Please visit your nearest Barangay Health Station, Rural Health Unit (RHU), or outpatient clinic for a physical examination.',
                    style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: Color(0xFF0A2540), height: 1.4),
                  ),
                ),
              ],
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.pop(ctx);
              _resetTracker();
            },
            child: const Text('Reset Tracker', style: TextStyle(color: Color(0xFF64748B))),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFDC2626),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            ),
            child: const Text('I Understand'),
          ),
        ],
      ),
    );
  }

  Widget _buildActiveTrackerCard() {
    if (_trackerStatus == 'IDLE' || _activeTrackerDrug == null) {
      if (_otcMeds.isEmpty) return const SizedBox.shrink();
      final sampleMed = _otcMeds.first.split(':').first.trim();
      return Container(
        width: double.infinity,
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: const Color(0xFFF0FDF4),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: const Color(0xFFBBF7D0)),
        ),
        child: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFFDCFCE7),
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Icon(Icons.alarm_add_rounded, color: Color(0xFF16A34A), size: 24),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Smart Pill & Recovery Tracker', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: Color(0xFF0A2540))),
                  const SizedBox(height: 2),
                  Text('Tap "Start Dose #1 Timer" on $sampleMed below to safely pace doses and track recovery.', style: const TextStyle(fontSize: 12, color: Color(0xFF475569), height: 1.35)),
                ],
              ),
            ),
          ],
        ),
      );
    }

    Color headerBg;
    Color headerText;
    IconData headerIcon;
    String statusBadge;

    if (_trackerStatus == 'COUNTDOWN') {
      headerBg = const Color(0xFF0A2540);
      headerText = Colors.white;
      headerIcon = Icons.timer_rounded;
      statusBadge = 'Dose $_trackerDoseNumber of $_trackerMaxDoses • In Progress';
    } else if (_trackerStatus == 'CHECKIN_DUE') {
      headerBg = const Color(0xFFD97706);
      headerText = Colors.white;
      headerIcon = Icons.notifications_active_rounded;
      statusBadge = 'Dose $_trackerDoseNumber of $_trackerMaxDoses • Check-In Due';
    } else if (_trackerStatus == 'ESCALATE') {
      headerBg = const Color(0xFFDC2626);
      headerText = Colors.white;
      headerIcon = Icons.local_hospital_rounded;
      statusBadge = 'Clinical Checkup Recommended';
    } else {
      headerBg = const Color(0xFF16A34A);
      headerText = Colors.white;
      headerIcon = Icons.check_circle_rounded;
      statusBadge = 'Resolved / Recovered';
    }

    final nextTimeStr = _trackerNextDoseTime != null ? _formatTimeOnly(_trackerNextDoseTime!) : '';

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: _trackerStatus == 'COUNTDOWN'
              ? const Color(0xFF38BDF8).withOpacity(0.4)
              : (_trackerStatus == 'CHECKIN_DUE' ? const Color(0xFFFDE68A) : (_trackerStatus == 'ESCALATE' ? const Color(0xFFFECACA) : const Color(0xFFBBF7D0))),
          width: 1.5,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.04),
            blurRadius: 14,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Header Bar
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
            decoration: BoxDecoration(
              color: headerBg,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(18)),
            ),
            child: Row(
              children: [
                Icon(headerIcon, color: headerText, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _activeTrackerDrug ?? (_recoveryDrug.isNotEmpty ? _recoveryDrug : 'Medication Tracker'),
                        style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: headerText),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      Text(
                        statusBadge,
                        style: TextStyle(fontSize: 11, color: headerText.withOpacity(0.85), fontWeight: FontWeight.w500),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  icon: Icon(Icons.more_horiz_rounded, color: headerText, size: 22),
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(),
                  tooltip: 'Tracker Options',
                  onPressed: _showTrackerOptionsMenu,
                ),
              ],
            ),
          ),

          // Body Content
          Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_trackerStatus == 'COUNTDOWN') ...[
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('TIME UNTIL NEXT DOSE', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Color(0xFF64748B), letterSpacing: 0.8)),
                          const SizedBox(height: 2),
                          Text(
                            _countdownDisplay,
                            style: const TextStyle(
                              fontSize: 28,
                              fontWeight: FontWeight.bold,
                              letterSpacing: 2,
                              color: Color(0xFF0A2540),
                            ),
                          ),
                        ],
                      ),
                      if (nextTimeStr.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 6),
                          child: Text(
                            'Ready at $nextTimeStr',
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Color(0xFF0284C7)),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(4),
                    child: LinearProgressIndicator(
                      value: _countdownProgress,
                      minHeight: 6,
                      backgroundColor: const Color(0xFFE2E8F0),
                      valueColor: const AlwaysStoppedAnimation<Color>(Color(0xFF0284C7)),
                    ),
                  ),
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFFFBEB),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(color: const Color(0xFFFDE68A)),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(Icons.shield_rounded, size: 16, color: Color(0xFFD97706)),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            'Anti-Overdose Safety Lock active. Next dose is locked until the safe ${_trackerIntervalMinutes >= 60 ? '${_trackerIntervalMinutes ~/ 60}-hour' : '$_trackerIntervalMinutes-minute'} window completes. Do NOT take conflicting pills at the same time.',
                            style: const TextStyle(fontSize: 11.5, color: Color(0xFF92400E), height: 1.35, fontWeight: FontWeight.w500),
                          ),
                        ),
                      ],
                    ),
                  ),
                ] else if (_trackerStatus == 'CHECKIN_DUE') ...[
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(color: const Color(0xFFFEF3C7), borderRadius: BorderRadius.circular(10)),
                        child: const Icon(Icons.check_circle_outline_rounded, color: Color(0xFFD97706), size: 22),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${_trackerIntervalMinutes >= 60 ? '${_trackerIntervalMinutes ~/ 60}-Hour' : '$_trackerIntervalMinutes-Minute'} Safe Interval Completed',
                              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Color(0xFF0A2540)),
                            ),
                            const SizedBox(height: 2),
                            const Text('Please complete a quick check-in before taking any further dose.', style: TextStyle(fontSize: 12, color: Color(0xFF64748B))),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton.icon(
                      onPressed: _showRecoveryCheckInDialog,
                      icon: const Icon(Icons.health_and_safety_rounded, size: 18),
                      label: const Text('🩺 Recovery Check-In: How do you feel?', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFFD97706),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                    ),
                  ),
                ] else if (_trackerStatus == 'ESCALATE') ...[
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFEE2E2),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: const Color(0xFFFECACA)),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(Icons.emergency_rounded, color: Color(0xFFDC2626), size: 20),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'Multiple doses taken ($_trackerDoseNumber/$_trackerMaxDoses) without improvement. Professional consultation recommended.',
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Color(0xFF991B1B), height: 1.35),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: ElevatedButton.icon(
                      onPressed: _showEscalationDialog,
                      icon: const Icon(Icons.local_hospital_rounded, size: 18),
                      label: const Text('🏥 View Clinic Guidance', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFFDC2626),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                    ),
                  ),
                  Center(
                    child: TextButton(
                      onPressed: () => _resetTracker(),
                      child: const Text('Reset Tracker', style: TextStyle(fontSize: 12, color: Color(0xFF64748B))),
                    ),
                  ),
                ] else if (_trackerStatus == 'RESOLVED') ...[
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFFDCFCE7),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: const Color(0xFFBBF7D0)),
                    ),
                    child: const Row(
                      children: [
                        Icon(Icons.celebration_rounded, color: Color(0xFF16A34A), size: 22),
                        SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'Symptom episode marked as resolved! Further OTC medication stopped.',
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: Color(0xFF166534), height: 1.35),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: () => _resetTracker(),
                      icon: const Icon(Icons.done_all_rounded, size: 16),
                      label: const Text('Dismiss & Clear Tracker', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold)),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: const Color(0xFF16A34A),
                        side: const BorderSide(color: Color(0xFF16A34A)),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _formatReadableDate(DateTime date) {
    const monthNames = [
      'January', 'February', 'March', 'April', 'May', 'June',
      'July', 'August', 'September', 'October', 'November', 'December'
    ];
    return '${monthNames[date.month - 1]} ${date.day}, ${date.year}';
  }

  String _formatWeekLabel(DateTime start, DateTime end) {
    const monthNames = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
    ];
    final startMonth = monthNames[start.month - 1];
    final endMonth = monthNames[end.month - 1];
    if (start.month == end.month) {
      return '$startMonth ${start.day} - ${end.day}, ${end.year}';
    }
    return '$startMonth ${start.day} - $endMonth ${end.day}, ${end.year}';
  }

  Color _getTierColor(String tier) {
    final upper = tier.toUpperCase();
    if (upper.contains('GREEN')) return const Color(0xFF16A34A);
    if (upper.contains('YELLOW')) return const Color(0xFFD97706);
    if (upper.contains('RED')) return const Color(0xFFDC2626);
    return const Color(0xFF64748B);
  }

  Color _getTierBgColor(String tier) {
    final upper = tier.toUpperCase();
    if (upper.contains('GREEN')) return const Color(0xFFDCFCE7);
    if (upper.contains('YELLOW')) return const Color(0xFFFEF3C7);
    if (upper.contains('RED')) return const Color(0xFFFEE2E2);
    return const Color(0xFFF1F5F9);
  }

  String _getTierLabel(String tier) {
    final upper = tier.toUpperCase();
    if (upper.contains('GREEN')) return 'Safe / Stable';
    if (upper.contains('YELLOW')) return 'Warning Level';
    if (upper.contains('RED')) return 'High Attention';
    return 'Status Unknown';
  }

  Future<void> _loadData() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final int? userId = prefs.getInt('user_id');
      final displayName = prefs.getString('user_name') ?? prefs.getString('user_email') ?? 'Patient';

      if (mounted) {
        setState(() {
          _userName = displayName;
        });
      }

      if (userId == null) {
        if (mounted) setState(() => _isLoading = false);
        return;
      }

      // --- 1. INSTANT LOCAL CACHE LOAD (0ms) ---
      final cachedHistoryStr = prefs.getString('cached_history_$userId');
      if (cachedHistoryStr != null) {
        try {
          final parsed = jsonDecode(cachedHistoryStr) as Map<String, dynamic>?;
          final cachedHistory = parsed != null ? List.from(parsed['history'] ?? []) : [];
          _processHistoryData(cachedHistory, prefs, userId);
        } catch (_) {}
      }

      // --- 2. SILENT BACKGROUND REFRESH ---
      try {
        final res = await http.get(Uri.parse('$backendUrl/api/history/$userId'));
        if (res.statusCode == 200) {
          await prefs.setString('cached_history_$userId', res.body);
          final parsed = jsonDecode(res.body) as Map<String, dynamic>?;
          final freshHistory = parsed != null ? List.from(parsed['history'] ?? []) : [];
          _processHistoryData(freshHistory, prefs, userId);
        } else {
          if (mounted && _weekDays.isEmpty) {
            setState(() => _isLoading = false);
          }
        }
      } catch (_) {
        if (mounted && _isLoading) {
          setState(() => _isLoading = false);
        }
      }
    } catch (_) {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  void _processHistoryData(List<dynamic> history, SharedPreferences prefs, int userId) {
    // ── Process Week at a Glance ──
    final now = DateTime.now();
    final weekStart = now.subtract(Duration(days: now.weekday - 1));
    final weekEnd = weekStart.add(const Duration(days: 6));
    final weekDaysList = <Map<String, dynamic>>[];
    const dayNames = ['MON', 'TUE', 'WED', 'THU', 'FRI', 'SAT', 'SUN'];

    final counts = {'GREEN': 0, 'YELLOW': 0, 'RED': 0, 'TOTAL': 0};

    for (int i = 0; i < 7; i++) {
      final dayDate = weekStart.add(Duration(days: i));
      weekDaysList.add({
        'dayName': dayNames[i],
        'dayNumber': dayDate.day,
        'date': dayDate,
        'tier': 'NONE',
        'hasCheck': false,
        'symptoms': '',
        'severity': 0,
        'notes': '',
      });
    }

    DateTime? latestDate;
    Map<String, dynamic>? latestEntry;
    final parsedRecentLogs = <Map<String, dynamic>>[];

    for (final raw in history) {
      final entry = Map<String, dynamic>.from(raw);
      DateTime? entryDate;
      if (entry['created_at_raw'] != null) {
        entryDate = DateTime.tryParse(entry['created_at_raw'].toString());
      }
      if (entryDate == null && entry['created_at'] != null) {
        final datePart = entry['created_at'].toString().split(' - ')[0];
        entryDate = DateTime.tryParse(datePart);
      }
      if (entryDate == null) continue;

      entry['parsedDate'] = entryDate;
      parsedRecentLogs.add(entry);

      if (latestDate == null || entryDate.isAfter(latestDate)) {
        latestDate = entryDate;
        latestEntry = entry;
      }

      // Check if within current week
      final entryDayOnly = DateTime(entryDate.year, entryDate.month, entryDate.day);
      final startDayOnly = DateTime(weekStart.year, weekStart.month, weekStart.day);
      final endDayOnly = DateTime(weekEnd.year, weekEnd.month, weekEnd.day);

      if (!entryDayOnly.isBefore(startDayOnly) && !entryDayOnly.isAfter(endDayOnly)) {
        final dayIdx = entryDate.weekday - 1;
        if (dayIdx >= 0 && dayIdx < 7) {
          final tier = (entry['triage_tier'] ?? '').toString().toUpperCase();
          final currentTier = weekDaysList[dayIdx]['tier'] as String;

          if (currentTier == 'NONE') {
            // First time encountering this day = NEWEST check of that day (history is sorted newest first)
            String normalizedTier = 'GREEN';
            if (tier.contains('RED')) {
              normalizedTier = 'RED';
            } else if (tier.contains('YELLOW')) {
              normalizedTier = 'YELLOW';
            }

            weekDaysList[dayIdx]['tier'] = normalizedTier;
            weekDaysList[dayIdx]['hasCheck'] = true;
            weekDaysList[dayIdx]['symptoms'] = entry['symptoms']?.toString() ?? 'Routine check';
            weekDaysList[dayIdx]['severity'] = entry['severity_score'] is int ? entry['severity_score'] : (int.tryParse(entry['severity_score']?.toString() ?? '0') ?? 0);
            weekDaysList[dayIdx]['notes'] = entry['ai_response']?.toString() ?? '';
          } else {
            // If an earlier check on the same day had a more critical triage tier (RED > YELLOW > GREEN),
            // escalate the tier badge safely without losing the latest consultation's symptoms!
            if (currentTier == 'GREEN' && (tier.contains('YELLOW') || tier.contains('RED'))) {
              weekDaysList[dayIdx]['tier'] = tier.contains('RED') ? 'RED' : 'YELLOW';
            } else if (currentTier == 'YELLOW' && tier.contains('RED')) {
              weekDaysList[dayIdx]['tier'] = 'RED';
            }
          }
        }
      }
    }

    // Tally weekly stats
    for (final day in weekDaysList) {
      final tier = day['tier'] as String;
      if (tier == 'GREEN') counts['GREEN'] = counts['GREEN']! + 1;
      if (tier == 'YELLOW') counts['YELLOW'] = counts['YELLOW']! + 1;
      if (tier == 'RED') counts['RED'] = counts['RED']! + 1;
      if (day['hasCheck'] == true) counts['TOTAL'] = counts['TOTAL']! + 1;
    }

    // ── Process Latest Log Details ──
    String lastLogTier = 'UNKNOWN';
    String lastLogDateStr = 'No recent checks';
    String lastLogTimeStr = '';
    String lastLogSymptoms = '';
    String lastLogNotes = '';
    int lastLogSeverity = 0;

    if (latestEntry != null && latestDate != null) {
      lastLogTier = (latestEntry['triage_tier'] ?? 'UNKNOWN').toString().toUpperCase();
      lastLogDateStr = _formatReadableDate(latestDate);
      if (latestEntry['created_at'] != null && latestEntry['created_at'].toString().contains(' - ')) {
        lastLogTimeStr = latestEntry['created_at'].toString().split(' - ').last;
      }
      lastLogSymptoms = latestEntry['symptoms']?.toString() ?? '';
      lastLogNotes = latestEntry['ai_response']?.toString() ?? '';
      lastLogSeverity = latestEntry['severity_score'] is int 
          ? latestEntry['severity_score'] 
          : (int.tryParse(latestEntry['severity_score']?.toString() ?? '0') ?? 0);

      // If a newer consultation occurred after an old recovery verdict was recorded,
      // dismiss the stale recovery card as long as user is not actively counting down a pill.
      if (_recoveryVerdict.isNotEmpty && _recoveryVerdictTime != null && latestDate.isAfter(_recoveryVerdictTime!)) {
        if (_trackerStatus != 'COUNTDOWN' && _trackerStatus != 'CHECKIN_DUE') {
          _recoveryVerdict = '';
          _recoveryVerdictTime = null;
          _recoveryDrug = '';
          if (_trackerStatus == 'RESOLVED' || _trackerStatus == 'ESCALATE') {
            _trackerStatus = 'IDLE';
            _activeTrackerDrug = null;
          }
          _saveTrackerState();
        }
      }
    }

    // ── Process Recommendations (Direct DB with Smart Aggregate Fallback) ──
    final otcSet = <String>{};
    final eatSet = <String>{};
    final avoidSet = <String>{};
    final lifeSet = <String>{};

    void extractFromListOrString(dynamic source, Set<String> target) {
      if (source == null) return;
      if (source is List) {
        for (final item in source) {
          final str = item.toString().trim();
          if (str.isNotEmpty) target.add(str);
        }
      } else if (source is String && source.trim().isNotEmpty) {
        try {
          final decoded = jsonDecode(source);
          if (decoded is List) {
            for (final item in decoded) {
              final s = item.toString().trim();
              if (s.isNotEmpty) target.add(s);
            }
            return;
          }
        } catch (_) {}
        target.add(source.trim());
      }
    }

    // 1. First priority: from latest log
    if (latestEntry != null) {
      extractFromListOrString(latestEntry['otc_medications'], otcSet);
      extractFromListOrString(latestEntry['foods_to_eat'], eatSet);
      extractFromListOrString(latestEntry['foods_to_avoid'], avoidSet);
      extractFromListOrString(latestEntry['lifestyle_changes'], lifeSet);
    }

    // 2. Second priority: only fallback if the latest log was a legacy entry with ZERO recommendations
    final bool latestHadRecs = (latestEntry != null &&
        ((latestEntry['otc_medications'] is List && (latestEntry['otc_medications'] as List).isNotEmpty) ||
         (latestEntry['foods_to_eat'] is List && (latestEntry['foods_to_eat'] as List).isNotEmpty) ||
         (latestEntry['foods_to_avoid'] is List && (latestEntry['foods_to_avoid'] as List).isNotEmpty) ||
         (latestEntry['lifestyle_changes'] is List && (latestEntry['lifestyle_changes'] as List).isNotEmpty)));

    if (!latestHadRecs && otcSet.isEmpty && eatSet.isEmpty && avoidSet.isEmpty && lifeSet.isEmpty) {
      for (final entry in parsedRecentLogs.take(5)) {
        if (otcSet.isEmpty) extractFromListOrString(entry['otc_medications'], otcSet);
        if (eatSet.isEmpty) extractFromListOrString(entry['foods_to_eat'], eatSet);
        if (avoidSet.isEmpty) extractFromListOrString(entry['foods_to_avoid'], avoidSet);
        if (lifeSet.isEmpty) extractFromListOrString(entry['lifestyle_changes'], lifeSet);
        if (otcSet.isNotEmpty || eatSet.isNotEmpty) break;
      }
    }

    // 3. Third priority: local chat history cache fallback if completely empty
    if (!latestHadRecs && otcSet.isEmpty && eatSet.isEmpty && avoidSet.isEmpty && lifeSet.isEmpty) {
      final String? savedChat = prefs.getString('chat_history_$userId');
      if (savedChat != null) {
        try {
          final List<dynamic> decodedChat = jsonDecode(savedChat);
          final assistantMessages = decodedChat
              .map((item) => ChatMessage.fromJson(Map<String, dynamic>.from(item)))
              .where((msg) => !msg.isUser)
              .take(3)
              .toList();

          for (final msg in assistantMessages) {
            if (otcSet.isEmpty) otcSet.addAll(msg.otcMeds);
            if (eatSet.isEmpty) eatSet.addAll(msg.foodsToEat);
            if (avoidSet.isEmpty) avoidSet.addAll(msg.foodsToAvoid);
            if (lifeSet.isEmpty) lifeSet.addAll(msg.lifestyleChanges);
          }
        } catch (_) {}
      }
    }

    if (mounted) {
      setState(() {
        _isLoading = false;
        _weekLabel = _formatWeekLabel(weekStart, weekEnd);
        _weekDays = weekDaysList;
        _counts = counts;
        _lastLogTier = lastLogTier;
        _lastLogDate = lastLogDateStr;
        _lastLogTime = lastLogTimeStr;
        _lastLogSymptoms = lastLogSymptoms;
        _lastLogNotes = lastLogNotes;
        _lastLogSeverity = lastLogSeverity;
        _otcMeds = otcSet.toList();
        _foodsToEat = eatSet.toList();
        _foodsToAvoid = avoidSet.toList();
        _lifestyleChanges = lifeSet.toList();
      });
    }
  }

  // Helper to render readable, multi-line medication cards
  Widget _buildMedicationCard(String med, {bool isCompact = false}) {
    final trimmed = med.trim();
    final isSafetyNote = trimmed.startsWith('⚠️') || 
                         trimmed.toLowerCase().startsWith('note:') || 
                         trimmed.toLowerCase().startsWith('important:');
    if (isSafetyNote) {
      return Container(
        margin: const EdgeInsets.only(bottom: 10),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: const Color(0xFFFFF7ED),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: const Color(0xFFFED7AA), width: 1.2),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Icon(Icons.info_outline_rounded, color: Color(0xFFC2410C), size: 18),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                trimmed,
                style: const TextStyle(
                  color: Color(0xFF9A3412),
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  height: 1.35,
                ),
              ),
            ),
          ],
        ),
      );
    }

    final hasDash = med.contains(' — ');
    final hasColon = med.contains(':');
    String drugName;
    String drugInstructions;

    if (hasDash) {
      drugName = med.split(' — ').first.trim();
      drugInstructions = med.substring(med.indexOf(' — ') + 3).trim();
    } else if (hasColon) {
      drugName = med.split(':').first.trim();
      drugInstructions = med.substring(med.indexOf(':') + 1).trim();
    } else {
      drugName = _cleanDrugName(med);
      if (drugName.length < med.trim().length) {
        drugInstructions = med
            .trim()
            .substring(drugName.length)
            .replaceAll(RegExp(r'^[,\s\-:]+'), '')
            .trim();
      } else {
        drugInstructions = '';
      }
    }

    final medInfo = MedicationSafetyService.getMedicationInfo(
      drugName,
      fullInstructions: drugInstructions,
    );

    final bool isThisDrugActive = _activeTrackerDrug != null &&
        (_activeTrackerDrug!.toLowerCase() == drugName.toLowerCase() ||
            drugName.toLowerCase().contains(_activeTrackerDrug!.toLowerCase()) ||
            _activeTrackerDrug!.toLowerCase().contains(drugName.toLowerCase()));

    final bool hasActiveTracker = _trackerStatus != 'IDLE' &&
        _trackerStatus != 'RESOLVED' &&
        _activeTrackerDrug != null &&
        _activeTrackerDrug!.isNotEmpty;

    final InteractionCheckResult? interaction = (hasActiveTracker && !isThisDrugActive)
        ? MedicationSafetyService.checkInteraction(
            activeDrug: _activeTrackerDrug!,
            candidateDrug: drugName,
          )
        : null;

    IconData formatIcon;
    Color formatIconColor;
    Color formatBgColor;
    String formatBadge;

    if (isThisDrugActive) {
      formatIcon = Icons.medication_rounded;
      formatIconColor = const Color(0xFF0284C7);
      formatBgColor = const Color(0xFFE0F2FE);
      formatBadge = 'Active';
    } else if (medInfo.isSoothingComplementary) {
      switch (medInfo.format) {
        case RemedyFormat.lozenge:
          formatIcon = Icons.bubble_chart_rounded;
          formatBadge = 'Throat Lozenge';
          break;
        case RemedyFormat.sprayOrGargle:
          formatIcon = Icons.air_rounded;
          formatBadge = 'Nasal / Oral Wash';
          break;
        case RemedyFormat.topicalRub:
          formatIcon = Icons.spa_rounded;
          formatBadge = 'Topical Balm / Rub';
          break;
        case RemedyFormat.hydrationSalt:
          formatIcon = Icons.local_drink_rounded;
          formatBadge = 'Hydration / ORS';
          break;
        case RemedyFormat.naturalRemedy:
          formatIcon = Icons.eco_rounded;
          formatBadge = 'Home Remedy';
          break;
        default:
          formatIcon = Icons.healing_rounded;
          formatBadge = 'Soothing Relief';
      }
      formatIconColor = const Color(0xFF16A34A);
      formatBgColor = const Color(0xFFDCFCE7);
    } else if (medInfo.format == RemedyFormat.soothingLiquid) {
      formatIcon = Icons.liquor_rounded;
      formatIconColor = const Color(0xFF0D9488);
      formatBgColor = const Color(0xFFCCFBF1);
      formatBadge = 'Liquid Suspension';
    } else {
      formatIcon = Icons.medication_rounded;
      formatIconColor = const Color(0xFF0052CC);
      formatBgColor = const Color(0xFFEFF6FF);
      formatBadge = 'Oral Medication';
    }

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 10),
      padding: EdgeInsets.symmetric(horizontal: 14, vertical: isCompact ? 10 : 14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: isThisDrugActive ? const Color(0xFF0284C7) : const Color(0xFFBBF7D0),
          width: isThisDrugActive ? 1.5 : 1,
        ),
        boxShadow: [
          BoxShadow(
            color: isThisDrugActive ? const Color(0xFF0284C7).withOpacity(0.08) : Colors.black.withOpacity(0.02),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                margin: const EdgeInsets.only(top: 2),
                padding: const EdgeInsets.all(6),
                decoration: BoxDecoration(
                  color: formatBgColor,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  formatIcon,
                  size: 18,
                  color: formatIconColor,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            drugName,
                            style: const TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.bold,
                              color: Color(0xFF0A2540),
                            ),
                          ),
                        ),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: formatBgColor,
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Text(
                            formatBadge,
                            style: TextStyle(
                              fontSize: 9.5,
                              fontWeight: FontWeight.w600,
                              color: formatIconColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                    if (drugInstructions.isNotEmpty) ...[
                      const SizedBox(height: 4),
                      Text(
                        drugInstructions,
                        style: const TextStyle(
                          fontSize: 13,
                          color: Color(0xFF334155),
                          height: 1.4,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
          if (!isCompact) ...[
            const SizedBox(height: 10),
            const Divider(height: 1, color: Color(0xFFF1F5F9)),
            if (interaction != null) ...[
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                decoration: BoxDecoration(
                  color: interaction.isDangerousOverdose
                      ? const Color(0xFFFEF2F2)
                      : (interaction.type == RemedyInteractionType.safeComplementary
                          ? const Color(0xFFF0FDF4)
                          : (interaction.type == RemedyInteractionType.alternativeOption
                              ? const Color(0xFFFFFBEB)
                              : const Color(0xFFF0F9FF))),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: interaction.isDangerousOverdose
                        ? const Color(0xFFFCA5A5)
                        : (interaction.type == RemedyInteractionType.safeComplementary
                            ? const Color(0xFFBBF7D0)
                            : (interaction.type == RemedyInteractionType.alternativeOption
                                ? const Color(0xFFFDE68A)
                                : const Color(0xFFBAE6FD))),
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      interaction.isDangerousOverdose
                          ? Icons.warning_amber_rounded
                          : (interaction.type == RemedyInteractionType.safeComplementary
                              ? Icons.check_circle_outline_rounded
                              : (interaction.type == RemedyInteractionType.alternativeOption
                                  ? Icons.swap_calls_rounded
                                  : Icons.info_outline_rounded)),
                      size: 15,
                      color: interaction.isDangerousOverdose
                          ? const Color(0xFFDC2626)
                          : (interaction.type == RemedyInteractionType.safeComplementary
                              ? const Color(0xFF16A34A)
                              : (interaction.type == RemedyInteractionType.alternativeOption
                                  ? const Color(0xFFD97706)
                                  : const Color(0xFF0284C7))),
                    ),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        interaction.message,
                        style: TextStyle(
                          fontSize: 11,
                          color: interaction.isDangerousOverdose
                              ? const Color(0xFF991B1B)
                              : (interaction.type == RemedyInteractionType.safeComplementary
                                  ? const Color(0xFF166534)
                                  : (interaction.type == RemedyInteractionType.alternativeOption
                                      ? const Color(0xFF92400E)
                                      : const Color(0xFF0369A1))),
                          fontWeight: FontWeight.w600,
                          height: 1.3,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 6),
            ] else ...[
              const SizedBox(height: 8),
            ],
            SizedBox(
              width: double.infinity,
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                runSpacing: 6,
                children: [
                  if (isThisDrugActive && _trackerStatus != 'IDLE')
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                      decoration: BoxDecoration(
                        color: _trackerStatus == 'COUNTDOWN'
                            ? const Color(0xFFE0F2FE)
                            : (_trackerStatus == 'CHECKIN_DUE' ? const Color(0xFFFEF3C7) : const Color(0xFFFEE2E2)),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            _trackerStatus == 'COUNTDOWN' ? Icons.hourglass_top_rounded : Icons.info_outline_rounded,
                            size: 14,
                            color: _trackerStatus == 'COUNTDOWN'
                                ? const Color(0xFF0284C7)
                                : (_trackerStatus == 'CHECKIN_DUE' ? const Color(0xFFD97706) : const Color(0xFFDC2626)),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            _trackerStatus == 'COUNTDOWN'
                                ? 'Dose $_trackerDoseNumber Active'
                                : (_trackerStatus == 'CHECKIN_DUE' ? 'Check-In Due' : 'Consult Clinic'),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.bold,
                              color: _trackerStatus == 'COUNTDOWN'
                                  ? const Color(0xFF0284C7)
                                  : (_trackerStatus == 'CHECKIN_DUE' ? const Color(0xFFD97706) : const Color(0xFFDC2626)),
                            ),
                          ),
                        ],
                      ),
                    )
                  else
                    ElevatedButton.icon(
                      onPressed: () {
                        if (_activeTrackerDrug != null && _trackerStatus != 'IDLE' && !isThisDrugActive) {
                          _confirmSwitchTracker(drugName, instructions: drugInstructions);
                        } else {
                          _logDoseTaken(drugName, instructions: drugInstructions);
                        }
                      },
                      icon: Icon(
                        medInfo.isSoothingComplementary ? Icons.spa_rounded : Icons.alarm_add_rounded,
                        size: 14,
                      ),
                      label: Text(
                        _trackerStatus == 'IDLE' || _activeTrackerDrug == null
                            ? (medInfo.isSoothingComplementary ? 'Use Soothing Remedy' : 'Start Dose #1 Timer')
                            : (medInfo.isSoothingComplementary ? 'Use Soothing Remedy' : 'Switch to this Med'),
                        style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.bold),
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: medInfo.isSoothingComplementary
                            ? const Color(0xFF059669)
                            : const Color(0xFF0A2540),
                        foregroundColor: Colors.white,
                        elevation: 0,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                        visualDensity: VisualDensity.compact,
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                      ),
                    ),
                  Text(
                    medInfo.intervalLabel,
                    style: const TextStyle(fontSize: 11, color: Color(0xFF64748B), fontWeight: FontWeight.w600),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  void _showDayDetailsModal(Map<String, dynamic> day) {
    final bool hasCheck = day['hasCheck'] == true;
    final String dayName = day['dayName'];
    final DateTime date = day['date'];
    final dateStr = _formatReadableDate(date);

    if (!hasCheck) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('No symptom checks logged on $dayName, $dateStr.'),
          duration: const Duration(seconds: 2),
          behavior: SnackBarBehavior.floating,
        ),
      );
      return;
    }

    final tier = day['tier'] as String;
    final color = _getTierColor(tier);
    final symptoms = day['symptoms'] as String;
    final int severity = day['severity'] as int;
    final notes = day['notes'] as String;

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (ctx) => SafeArea(
        top: false,
        child: Container(
          padding: EdgeInsets.only(
            left: 24,
            right: 24,
            top: 24,
            bottom: MediaQuery.of(ctx).padding.bottom + 24,
          ),
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
          ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(
                width: 44,
                height: 4,
                decoration: BoxDecoration(color: Colors.grey.shade300, borderRadius: BorderRadius.circular(2)),
              ),
            ),
            const SizedBox(height: 18),
            Row(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                  decoration: BoxDecoration(
                    color: _getTierBgColor(tier),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: color.withOpacity(0.3)),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(width: 8, height: 8, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
                      const SizedBox(width: 6),
                      Text(_getTierLabel(tier), style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: color)),
                    ],
                  ),
                ),
                const Spacer(),
                Text(dateStr, style: TextStyle(fontSize: 13, color: Colors.grey.shade600, fontWeight: FontWeight.w500)),
              ],
            ),
            const SizedBox(height: 16),
            Text(
              symptoms.isNotEmpty ? symptoms : 'Symptom Check-In',
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: Color(0xFF0A2540)),
            ),
            if (severity > 0) ...[
              const SizedBox(height: 8),
              Row(
                children: [
                  const Text('Reported Severity: ', style: TextStyle(fontSize: 14, color: Color(0xFF64748B))),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(color: color.withOpacity(0.12), borderRadius: BorderRadius.circular(6)),
                    child: Text('$severity / 10', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13, color: color)),
                  ),
                ],
              ),
            ],
            if (notes.isNotEmpty) ...[
              const SizedBox(height: 14),
              const Text('Clinical Assessment:', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
              const SizedBox(height: 6),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: const Color(0xFFF8FAFC),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: const Color(0xFFE2E8F0)),
                ),
                child: Text(notes, style: const TextStyle(fontSize: 13, color: Color(0xFF334155), height: 1.4)),
              ),
            ],
            const SizedBox(height: 20),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: () => Navigator.pop(ctx),
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF0A2540),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
                ),
                child: const Text('Close', style: TextStyle(fontWeight: FontWeight.bold)),
              ),
            ),
          ],
        ),
      ),
    ),
  );
  }

  Widget _buildUnifiedStatusHero() {
    // ── Determine dynamic health status based on recovery verdict & tracker ──
    Color color;
    Color bgColor;
    IconData statusIcon;
    String statusTitle;
    String statusSubtitle;
    String dateLabel;
    int displaySeverity;
    String? severityLabel; // optional override for severity badge text

    final bool isLatestGreen = _lastLogTier.contains('GREEN');
    final bool hasActiveTracker = (_trackerStatus == 'COUNTDOWN' || _trackerStatus == 'CHECKIN_DUE' || _trackerStatus == 'ESCALATE') && _activeTrackerDrug != null;
    final bool hasVerdict = _recoveryVerdict.isNotEmpty;

    if (hasActiveTracker && _trackerStatus == 'COUNTDOWN') {
      // ── TRACKER ACTIVE: PILL TIMER RUNNING (TOP PRIORITY) ──
      color = const Color(0xFF0284C7);
      bgColor = const Color(0xFFE0F2FE);
      statusIcon = Icons.medication_rounded;
      statusTitle = 'Under Active Treatment 💊';
      final drug = _activeTrackerDrug ?? 'medication';
      statusSubtitle = 'Currently monitoring $drug (Dose $_trackerDoseNumber of $_trackerMaxDoses). Anti-overdose safety interval in progress.';
      displaySeverity = _lastLogSeverity;
      severityLabel = null;
      dateLabel = _lastLogDate != 'No recent checks'
          ? 'Symptom check on $_lastLogDate${_lastLogTime.isNotEmpty ? " at $_lastLogTime" : ""}'
          : 'Treatment started';
    } else if (hasActiveTracker && _trackerStatus == 'CHECKIN_DUE') {
      // ── TRACKER ACTIVE: CHECK-IN DUE ──
      color = const Color(0xFFD97706);
      bgColor = const Color(0xFFFEF3C7);
      statusIcon = Icons.notifications_active_rounded;
      statusTitle = 'Check-In Due ⏰';
      statusSubtitle = 'The safe interval has completed. Please do a recovery check-in below to update your health status.';
      displaySeverity = _lastLogSeverity;
      severityLabel = null;
      dateLabel = 'Waiting for recovery check-in';
    } else if (hasActiveTracker && _trackerStatus == 'ESCALATE' && !isLatestGreen) {
      // ── TRACKER: ESCALATION ──
      color = const Color(0xFFDC2626);
      bgColor = const Color(0xFFFEE2E2);
      statusIcon = Icons.local_hospital_rounded;
      statusTitle = 'Clinic Consultation Advised 🏥';
      statusSubtitle = 'Multiple doses taken without improvement. Professional medical evaluation is recommended.';
      displaySeverity = _lastLogSeverity > 0 ? _lastLogSeverity : 7;
      severityLabel = null;
      dateLabel = 'Professional help recommended';
    } else if (hasVerdict && _recoveryVerdict == 'BETTER') {
      // ── USER REPORTED OR AI CONFIRMED: GETTING BETTER / RECOVERED ──
      color = const Color(0xFF16A34A);
      bgColor = const Color(0xFFDCFCE7);
      statusIcon = Icons.celebration_rounded;
      statusTitle = 'Getting Better 🎉';
      final drug = _recoveryDrug.isNotEmpty ? _recoveryDrug : 'medication';
      statusSubtitle = 'Symptoms have subsided after taking $drug. Recovery confirmed — no further medication needed. Continue resting and staying hydrated.';
      displaySeverity = 0;
      severityLabel = 'Resolved';
      dateLabel = _recoveryVerdictTime != null
          ? 'Recovery confirmed on ${_formatReadableDate(_recoveryVerdictTime!)} at ${_formatTimeOnly(_recoveryVerdictTime!)}'
          : (_lastLogDate != 'No recent checks' ? 'Evaluated on $_lastLogDate${_lastLogTime.isNotEmpty ? " at $_lastLogTime" : ""}' : 'Recovery confirmed');
    } else if (hasVerdict && _recoveryVerdict == 'WORSE') {
      // ── USER REPORTED: SYMPTOMS WORSE ──
      color = const Color(0xFFDC2626);
      bgColor = const Color(0xFFFEE2E2);
      statusIcon = Icons.warning_rounded;
      statusTitle = 'Symptoms Intensified 🚨';
      final drug = _recoveryDrug.isNotEmpty ? _recoveryDrug : 'medication';
      statusSubtitle = 'Reported worsening symptoms after $drug. Over-the-counter relief was insufficient — please consult a healthcare professional or visit your nearest clinic.';
      displaySeverity = _lastLogSeverity > 0 ? _lastLogSeverity : 7;
      severityLabel = null;
      dateLabel = _recoveryVerdictTime != null
          ? 'Reported on ${_formatReadableDate(_recoveryVerdictTime!)} at ${_formatTimeOnly(_recoveryVerdictTime!)}'
          : 'Reported recently';
    } else if (hasVerdict && _recoveryVerdict == 'PERSIST') {
      // ── USER REPORTED: STILL EXPERIENCING SYMPTOMS ──
      color = const Color(0xFFD97706);
      bgColor = const Color(0xFFFEF3C7);
      statusIcon = Icons.healing_rounded;
      statusTitle = 'Recovery In Progress';
      final drug = _recoveryDrug.isNotEmpty ? _recoveryDrug : 'medication';
      statusSubtitle = 'Symptoms remain after taking $drug. Healing takes time — continue your care plan and monitor closely.';
      displaySeverity = _lastLogSeverity > 0 ? _lastLogSeverity : 4;
      severityLabel = null;
      dateLabel = _recoveryVerdictTime != null
          ? 'Updated on ${_formatReadableDate(_recoveryVerdictTime!)} at ${_formatTimeOnly(_recoveryVerdictTime!)}'
          : 'Updated recently';
    } else {
      // ── FALLBACK: ORIGINAL AI TRIAGE TIER ──
      color = _getTierColor(_lastLogTier);
      bgColor = _getTierBgColor(_lastLogTier);

      if (_lastLogTier == 'GREEN') {
        statusIcon = Icons.check_circle_rounded;
        statusTitle = 'Low Clinical Risk';
        statusSubtitle = 'Your latest check indicates a stable, manageable condition. Continue your routine care and hydration.';
      } else if (_lastLogTier == 'YELLOW') {
        statusIcon = Icons.warning_amber_rounded;
        statusTitle = 'Moderate Caution';
        statusSubtitle = 'Your recent report shows mild-to-moderate symptoms. Follow the suggested care plan and monitor closely.';
      } else if (_lastLogTier == 'RED') {
        statusIcon = Icons.health_and_safety_rounded;
        statusTitle = 'Attention Advised';
        statusSubtitle = 'High severity or critical symptoms detected. Please consult a qualified physician or healthcare clinic immediately.';
      } else {
        statusIcon = Icons.health_and_safety_rounded;
        statusTitle = 'No Check-In Recorded';
        statusSubtitle = 'You have not completed any symptom checks recently. Start a check-in to track your wellness.';
      }

      displaySeverity = _lastLogSeverity;
      severityLabel = null;
      dateLabel = _lastLogDate != 'No recent checks'
          ? 'Last evaluated on $_lastLogDate${_lastLogTime.isNotEmpty ? " at $_lastLogTime" : ""}'
          : 'No recorded checks';
    }

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: color.withOpacity(0.25), width: 1.5),
        boxShadow: [
          BoxShadow(
            color: color.withOpacity(0.08),
            blurRadius: 16,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
            decoration: BoxDecoration(
              color: bgColor,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(18)),
            ),
            child: Row(
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(color: Colors.white, shape: BoxShape.circle, boxShadow: [
                    BoxShadow(color: color.withOpacity(0.2), blurRadius: 6, offset: const Offset(0, 2))
                  ]),
                  child: Icon(
                    statusIcon,
                    color: color,
                    size: 24,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        statusTitle,
                        style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: color),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        dateLabel,
                        style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
                      ),
                    ],
                  ),
                ),
                if (displaySeverity > 0 || severityLabel != null)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: color.withOpacity(0.3)),
                    ),
                    child: Column(
                      children: [
                        Text(
                          severityLabel != null ? 'STATUS' : 'SEVERITY',
                          style: const TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: Color(0xFF64748B)),
                        ),
                        Text(
                          severityLabel ?? '$displaySeverity/10',
                          style: TextStyle(fontSize: severityLabel != null ? 11 : 14, fontWeight: FontWeight.bold, color: color),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (_lastLogSymptoms.isNotEmpty) ...[
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Icon(Icons.bubble_chart_rounded, size: 18, color: Color(0xFF64748B)),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          'Latest Symptom: "${_cleanSymptomDisplay(_lastLogSymptoms)}"',
                          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Color(0xFF0A2540)),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                ],
                Text(
                  statusSubtitle,
                  style: const TextStyle(fontSize: 13, color: Color(0xFF475569), height: 1.45),
                ),
                if (_lastLogNotes.isNotEmpty && !hasVerdict && !hasActiveTracker) ...[
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF8FAFC),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: const Color(0xFFE2E8F0)),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(Icons.tips_and_updates_rounded, size: 16, color: Color(0xFF3B82F6)),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(
                            _lastLogNotes,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 12, color: Color(0xFF334155), height: 1.4),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWeekTracker() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: [
          BoxShadow(color: Colors.black.withOpacity(0.02), blurRadius: 10, offset: const Offset(0, 4)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              const Text('Weekly Activity', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
              Text(_weekLabel, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: Color(0xFF64748B))),
            ],
          ),
          const SizedBox(height: 6),
          const Text('Tap any day to review recorded symptoms and triage details.', style: TextStyle(fontSize: 12, color: Color(0xFF94A3B8))),
          const SizedBox(height: 18),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: _weekDays.map((day) {
              final String dayName = day['dayName'];
              final int dayNumber = day['dayNumber'];
              final String tier = day['tier'];
              final bool hasCheck = day['hasCheck'] == true;
              final Color dotColor = _getTierColor(tier);

              return InkWell(
                onTap: () => _showDayDetailsModal(day),
                borderRadius: BorderRadius.circular(14),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                  decoration: BoxDecoration(
                    color: hasCheck ? _getTierBgColor(tier) : const Color(0xFFF8FAFC),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: hasCheck ? dotColor.withOpacity(0.4) : const Color(0xFFE2E8F0),
                      width: hasCheck ? 1.5 : 1,
                    ),
                  ),
                  child: Column(
                    children: [
                      Text(dayName, style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: hasCheck ? dotColor : const Color(0xFF94A3B8))),
                      const SizedBox(height: 4),
                      Text('$dayNumber', style: TextStyle(fontSize: 13, fontWeight: FontWeight.bold, color: hasCheck ? const Color(0xFF0A2540) : const Color(0xFF64748B))),
                      const SizedBox(height: 8),
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          color: hasCheck ? dotColor : Colors.grey.shade300,
                          shape: BoxShape.circle,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }).toList(),
          ),
          const SizedBox(height: 16),
          const Divider(height: 1, color: Color(0xFFF1F5F9)),
          const SizedBox(height: 14),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              _buildStatChip('Safe', '${_counts['GREEN']}', const Color(0xFF16A34A), const Color(0xFFDCFCE7)),
              _buildStatChip('Warning', '${_counts['YELLOW']}', const Color(0xFFD97706), const Color(0xFFFEF3C7)),
              _buildStatChip('Critical', '${_counts['RED']}', const Color(0xFFDC2626), const Color(0xFFFEE2E2)),
              _buildStatChip('Total Logs', '${_counts['TOTAL']}', const Color(0xFF0A2540), const Color(0xFFF1F5F9)),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildStatChip(String label, String value, Color textCol, Color bgCol) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(color: bgCol, borderRadius: BorderRadius.circular(10)),
      child: Column(
        children: [
          Text(value, style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: textCol)),
          Text(label, style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: textCol)),
        ],
      ),
    );
  }

  Widget _buildCarePlanSection() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: [
          BoxShadow(color: Colors.black.withOpacity(0.02), blurRadius: 10, offset: const Offset(0, 4)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Row(
            children: [
              Icon(Icons.medical_services_outlined, size: 22, color: Color(0xFF0A2540)),
              SizedBox(width: 10),
              Text('Active Care & Guidance', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
            ],
          ),
          const SizedBox(height: 4),
          const Text('Tailored recommendations compiled from your clinical check-ins.', style: TextStyle(fontSize: 12, color: Color(0xFF64748B))),
          const SizedBox(height: 18),

          // 1. OTC Medications (Card-based, fully readable, no truncated text)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: const Color(0xFFF0FDF4),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: const Color(0xFFBBF7D0)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(
                  children: [
                    Icon(Icons.medication_rounded, size: 18, color: Color(0xFF16A34A)),
                    SizedBox(width: 8),
                    Text('Recommended OTC Medications', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: Color(0xFF16A34A))),
                  ],
                ),
                const SizedBox(height: 10),
                if (_trackerStatus != 'IDLE' && _trackerStatus != 'RESOLVED' && _activeTrackerDrug != null && _activeTrackerDrug!.isNotEmpty) ...[
                  Builder(
                    builder: (context) {
                      final dangerousList = <String>[];
                      for (final m in _otcMeds) {
                        final check = MedicationSafetyService.checkInteraction(
                          activeDrug: _activeTrackerDrug!,
                          candidateDrug: m,
                        );
                        if (check.isDangerousOverdose) {
                          dangerousList.add(MedicationSafetyService.extractCleanName(m));
                        }
                      }

                      if (dangerousList.isNotEmpty) {
                        return Container(
                          margin: const EdgeInsets.only(bottom: 12),
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: const Color(0xFFFEF2F2),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: const Color(0xFFFCA5A5), width: 1.2),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                padding: const EdgeInsets.all(6),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFFEE2E2),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: const Icon(Icons.warning_amber_rounded, color: Color(0xFFDC2626), size: 20),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    const Text(
                                      'Multi-Pill Overdose Warning',
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.bold,
                                        color: Color(0xFF991B1B),
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    RichText(
                                      text: TextSpan(
                                        style: const TextStyle(fontSize: 12, color: Color(0xFF7F1D1D), height: 1.35),
                                        children: [
                                          const TextSpan(text: 'You currently have an active dose of '),
                                          TextSpan(
                                            text: '$_activeTrackerDrug',
                                            style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF991B1B)),
                                          ),
                                          const TextSpan(
                                            text: ' in progress. Do NOT take with other remedies containing overlapping ingredients (like ',
                                          ),
                                          TextSpan(
                                            text: dangerousList.toSet().join(', '),
                                            style: const TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF991B1B)),
                                          ),
                                          const TextSpan(
                                            text: ') to avoid an accidental overdose.',
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                        );
                      }

                      return Container(
                        margin: const EdgeInsets.only(bottom: 12),
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF0FDF4),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFBBF7D0), width: 1.2),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              padding: const EdgeInsets.all(6),
                              decoration: BoxDecoration(
                                color: const Color(0xFFDCFCE7),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: const Icon(Icons.check_circle_outline_rounded, color: Color(0xFF16A34A), size: 20),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'Active Tracker: $_activeTrackerDrug',
                                    style: const TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.bold,
                                      color: Color(0xFF166534),
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  const Text(
                                    'Gentle soothing remedies (lozenges, saline sprays, fluids) can be safely taken alongside your medicine. For alternative pills, choose one or wait for your active window to finish.',
                                    style: TextStyle(fontSize: 11.5, color: Color(0xFF15803D), height: 1.35),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ],
                if (_otcMeds.isNotEmpty) ...[
                  for (final med in _otcMeds) _buildMedicationCard(med),
                ] else ...[
                  const Text('No specific OTC medications required based on your latest check.', style: TextStyle(fontSize: 13, color: Color(0xFF475569))),
                ],
              ],
            ),
          ),
          const SizedBox(height: 14),

          // 2. Dietary Guidelines
          Container(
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
                    Icon(Icons.restaurant_rounded, size: 18, color: Color(0xFF0A2540)),
                    SizedBox(width: 8),
                    Text('Dietary Adjustments', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: Color(0xFF0A2540))),
                  ],
                ),
                const SizedBox(height: 10),
                if (_foodsToEat.isNotEmpty) ...[
                  const Text('Recommended Foods to Consume:', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Color(0xFF16A34A))),
                  const SizedBox(height: 6),
                  for (final item in _foodsToEat)
                    Padding(
                      padding: const EdgeInsets.only(left: 4, bottom: 6),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('• ', style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF16A34A), fontSize: 14)),
                          Expanded(
                            child: Text(item, style: const TextStyle(fontSize: 13, color: Color(0xFF334155), height: 1.4)),
                          ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 4),
                ],
                if (_foodsToAvoid.isNotEmpty) ...[
                  const Text('Foods / Substances to Avoid:', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12, color: Color(0xFFDC2626))),
                  const SizedBox(height: 6),
                  for (final item in _foodsToAvoid)
                    Padding(
                      padding: const EdgeInsets.only(left: 4, bottom: 6),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('• ', style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFFDC2626), fontSize: 14)),
                          Expanded(
                            child: Text(item, style: const TextStyle(fontSize: 13, color: Color(0xFF334155), height: 1.4)),
                          ),
                        ],
                      ),
                    ),
                ],
                if (_foodsToEat.isEmpty && _foodsToAvoid.isEmpty) ...[
                  const Text('No dietary adjustments active. Chat with SymptoAid if experiencing digestion or diet issues.', style: TextStyle(fontSize: 13, color: Color(0xFF64748B))),
                ],
              ],
            ),
          ),
          const SizedBox(height: 14),

          // 3. Lifestyle Changes
          Container(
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
                    Icon(Icons.self_improvement_rounded, size: 18, color: Color(0xFF0A2540)),
                    SizedBox(width: 8),
                    Text('Lifestyle & Home Care Tips', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: Color(0xFF0A2540))),
                  ],
                ),
                const SizedBox(height: 10),
                if (_lifestyleChanges.isNotEmpty) ...[
                  for (final item in _lifestyleChanges)
                    Padding(
                      padding: const EdgeInsets.only(left: 4, bottom: 6),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('• ', style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF0A2540), fontSize: 14)),
                          Expanded(
                            child: Text(item, style: const TextStyle(fontSize: 13, color: Color(0xFF334155), height: 1.4)),
                          ),
                        ],
                      ),
                    ),
                ] else ...[
                  const Text('Get adequate rest and stay well hydrated. Check in whenever symptoms change.', style: TextStyle(fontSize: 13, color: Color(0xFF64748B))),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMedicalHistoryShortcut() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.03),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFFEFF6FF),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Icon(Icons.folder_shared_rounded, color: Color(0xFF0052CC), size: 22),
              ),
              const SizedBox(width: 12),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Medical History & Records',
                      style: TextStyle(fontWeight: FontWeight.bold, fontSize: 15, color: Color(0xFF0A2540)),
                    ),
                    SizedBox(height: 2),
                    Text(
                      'Past AI diagnoses, prescriptions & PDF reports.',
                      style: TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          SizedBox(
            width: double.infinity,
            child: ElevatedButton.icon(
              onPressed: () {
                Navigator.push(
                  context,
                  MaterialPageRoute(builder: (_) => const HistoryScreen()),
                ).then((_) => _loadData());
              },
              icon: const Icon(Icons.history_rounded, size: 18),
              label: const Text('View Full Medical History', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13)),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF0052CC),
                foregroundColor: Colors.white,
                elevation: 0,
                padding: const EdgeInsets.symmetric(vertical: 12),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      appBar: AppBar(
        title: const Text('My Health Track', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
        elevation: 0,
        backgroundColor: Colors.white,
        foregroundColor: const Color(0xFF0A2540),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh_rounded),
            tooltip: 'Refresh',
            onPressed: _loadData,
          ),
        ],
      ),
      body: _isLoading
          ? const HealthTrackSkeleton()
          : RefreshIndicator(
              onRefresh: _loadData,
              color: const Color(0xFF0A2540),
              child: ResponsiveCenter(
                maxWidth: 720,
                child: SingleChildScrollView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: EdgeInsets.symmetric(
                    horizontal: Responsive.horizontalPadding(context),
                    vertical: 20,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Hi $_userName! 👋', style: const TextStyle(fontSize: 26, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
                    const SizedBox(height: 4),
                    const Text('Monitor your symptoms, clinical risk, and care plan.', style: TextStyle(fontSize: 14, color: Color(0xFF64748B))),
                    const SizedBox(height: 18),

                    // 1. Unified Status Card
                    _buildUnifiedStatusHero(),
                    const SizedBox(height: 20),

                    // Smart Pill & Recovery Tracker ("Pill Timer")
                    if (_trackerStatus != 'IDLE' || _otcMeds.isNotEmpty) ...[
                      _buildActiveTrackerCard(),
                      const SizedBox(height: 20),
                    ],

                    // 2. 7-Day Activity & Matrix
                    _buildWeekTracker(),
                    const SizedBox(height: 20),

                    // 3. Active Care & Guidance (OTC Meds, Diet, Lifestyle)
                    _buildCarePlanSection(),
                    const SizedBox(height: 20),

                    // 4. Medical History & Archives Shortcut
                    _buildMedicalHistoryShortcut(),
                    const SizedBox(height: 100), // Generous bottom space so floating button never covers content
                  ],
                ),
              ),
            ),
          ),
      floatingActionButton: FloatingActionButton(
        onPressed: () {
          Navigator.push(
            context,
            MaterialPageRoute(builder: (context) => const ChatScreen()),
          ).then((_) => _loadData());
        },
        backgroundColor: const Color(0xFF0A2540),
        foregroundColor: Colors.white,
        tooltip: 'New Symptom Check',
        elevation: 4,
        child: const Icon(Icons.add_comment_rounded, size: 24),
      ),
    );
  }
}
