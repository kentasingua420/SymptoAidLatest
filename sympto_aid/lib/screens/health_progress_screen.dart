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
import '../utils/app_toast.dart';

class _TrackedSymptomItem {
  final String symptomKey;
  final String symptomName;
  final bool isDependent;
  final String personLabel;
  final String personKey;
  final String relationship;
  final String dependentName;
  final int latestLogId;
  final DateTime latestDate;
  final String dateFormatted;
  final String timeFormatted;
  final int initialSeverity;
  int currentSeverity;
  String currentTier;
  int previousSeverity;
  String previousTier;
  String checkInStatus; // 'INITIAL', 'BETTER', 'SAME', 'WORSE', 'RECOVERED'
  DateTime lastCheckInTime;
  DateTime nextCheckInDue;
  final int consultationCount;
  final String aiNotes;
  final List<String> otcMeds;
  final List<String> foodsToEat;
  final List<String> foodsToAvoid;
  final List<String> lifestyleChanges;

  _TrackedSymptomItem({
    required this.symptomKey,
    required this.symptomName,
    required this.isDependent,
    required this.personLabel,
    required this.personKey,
    required this.relationship,
    required this.dependentName,
    required this.latestLogId,
    required this.latestDate,
    required this.dateFormatted,
    required this.timeFormatted,
    required this.initialSeverity,
    required this.currentSeverity,
    required this.currentTier,
    required this.previousSeverity,
    required this.previousTier,
    required this.checkInStatus,
    required this.lastCheckInTime,
    required this.nextCheckInDue,
    required this.consultationCount,
    required this.aiNotes,
    required this.otcMeds,
    required this.foodsToEat,
    required this.foodsToAvoid,
    required this.lifestyleChanges,
  });

  bool get isRecovered => checkInStatus == 'RECOVERED' || currentSeverity == 0;

  /// True when a running check-in timer ('INITIAL', 'BETTER', 'SAME', 'WORSE') has finished counting down to 00:00:00.
  bool get isTimerFinished {
    if (isRecovered || checkInStatus == 'EARLY_CHECKIN') return false;
    return !DateTime.now().isBefore(nextCheckInDue);
  }

  /// True when the system should show the 4 check-in choices ("How is your symptom now?").
  /// Automatically waits for the initial 4h/24h timer to finish unless the user taps Early Check-In.
  bool get isQuestionActive {
    if (isRecovered) return false;
    if (checkInStatus == 'EARLY_CHECKIN') return true;
    return !DateTime.now().isBefore(nextCheckInDue);
  }

  bool get isCheckInDue => isQuestionActive;
}

class HealthProgressScreen extends StatefulWidget {
  const HealthProgressScreen({super.key});

  static Duration checkInIntervalForTier(String tier, int severity) =>
      _HealthProgressScreenState._getCheckInIntervalForTier(tier, severity);

  static Map<String, dynamic> parsePatientAndRawSymptom(String rawSymptoms) =>
      _HealthProgressScreenState._parsePatientAndRawSymptom(rawSymptoms);

  static String cleanSymptomDisplay(String raw, {String aiResponse = ''}) =>
      _HealthProgressScreenState._cleanSymptomDisplay(raw, aiResponse: aiResponse);

  @override
  State<HealthProgressScreen> createState() => _HealthProgressScreenState();
}

class _HealthProgressScreenState extends State<HealthProgressScreen> {
  bool _isLoading = true;
  String _userName = 'Patient';
  String _weekLabel = '';

  // Active tracked symptoms
  List<_TrackedSymptomItem> _activeSymptoms = [];
  Map<String, dynamic> _savedSymptomStates = {};

  // 7-day weekly activity data
  List<Map<String, dynamic>> _weekDays = [];
  Map<String, int> _counts = {'GREEN': 0, 'YELLOW': 0, 'RED': 0, 'TOTAL': 0};

  Timer? _checkInRefreshTimer;

  @override
  void initState() {
    super.initState();
    _initScreenData();
    // Refresh every second so the live countdown timer ticks smoothly and unlocks at 00:00:00
    _checkInRefreshTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  Future<void> _initScreenData() async {
    unawaited(_logHealthTrackerOpened());
    await _loadData();
  }

  Future<void> _logHealthTrackerOpened() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final int? userId = prefs.getInt('user_id');
      if (userId == null) return;
      await http.post(
        Uri.parse('$backendUrl/api/user/log-activity'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'user_id': userId,
          'activity': 'Health Tracker Opened',
          'details': 'Opened My Health Track recovery progress & symptom logs',
        }),
      ).timeout(const Duration(seconds: 5));
    } catch (_) {
      // Non-blocking audit telemetry; ignore when offline
    }
  }

  @override
  void dispose() {
    _checkInRefreshTimer?.cancel();
    super.dispose();
  }

  String _formatTimeOnly(DateTime dt) {
    final hour = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final minute = dt.minute.toString().padLeft(2, '0');
    final ampm = dt.hour >= 12 ? 'PM' : 'AM';
    return '$hour:$minute $ampm';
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
    if (upper.contains('GREEN')) return 'Mild / Stable';
    if (upper.contains('YELLOW')) return 'Moderate / Monitor';
    if (upper.contains('RED')) return 'High / Needs Attention';
    return 'Monitoring';
  }

  Color _getSeverityColor(int severity, String tier) {
    if (severity == 0) return const Color(0xFF16A34A);
    final upper = tier.toUpperCase();
    if (upper.contains('RED')) return const Color(0xFFDC2626);
    if (upper.contains('YELLOW')) return const Color(0xFFD97706);
    return const Color(0xFF16A34A);
  }

  /// Option 1 Check-In Interval:
  /// - Moderate / High (`YELLOW` or `RED`): every 4 hours
  /// - Mild (`GREEN`): once a day (every 24 hours)
  static Duration _getCheckInIntervalForTier(String tier, int severity) {
    final upper = tier.toUpperCase();
    if (upper.contains('RED') || upper.contains('YELLOW')) {
      return const Duration(hours: 4);
    }
    return const Duration(hours: 24);
  }

  String _formatCheckInScheduleLabel(_TrackedSymptomItem item) {
    if (item.isRecovered) {
      return 'Fully Recovered • No further check-ins needed';
    }
    if (item.isQuestionActive) {
      return 'Check-In Ready Now';
    }
    final now = DateTime.now();
    final diff = item.nextCheckInDue.difference(now);
    final totalSecs = (diff.inMilliseconds / 1000).ceil();
    if (totalSecs >= 3600) {
      final hrs = totalSecs ~/ 3600;
      final mins = (totalSecs % 3600) ~/ 60;
      return 'Next check-in in ${hrs}h ${mins}m';
    }
    final mins = ((totalSecs / 60).ceil()).clamp(1, 59);
    return 'Next check-in in ${mins}m';
  }

  String _formatCountdownHMS(_TrackedSymptomItem item) {
    final now = DateTime.now();
    if (!now.isBefore(item.nextCheckInDue)) {
      return '00:00:00';
    }
    final diff = item.nextCheckInDue.difference(now);
    final totalSecs = (diff.inMilliseconds / 1000).ceil();
    if (totalSecs <= 0) {
      return '00:00:00';
    }
    final hrs = (totalSecs ~/ 3600).toString().padLeft(2, '0');
    final mins = ((totalSecs % 3600) ~/ 60).toString().padLeft(2, '0');
    final secs = (totalSecs % 60).toString().padLeft(2, '0');
    return '$hrs:$mins:$secs';
  }

  String _checkInStatusDisplayLabel(String status) {
    switch (status) {
      case 'RECOVERED':
        return 'Fully Recovered';
      case 'BETTER':
        return 'Getting Better';
      case 'SAME':
        return 'Still the Same';
      case 'WORSE':
        return 'Feeling Worse';
      case 'EARLY_CHECKIN':
        return 'Early Check-In';
      case 'INITIAL':
        return 'Initial Recovery Timer';
      default:
        return 'Awaiting Check-In';
    }
  }

  /// Parses `[Relationship: Name, Age, Weight] symptom text` to identify if a log is for Myself or a Dependent.
  static Map<String, dynamic> _parsePatientAndRawSymptom(String rawSymptoms) {
    var trimmed = rawSymptoms.trim();
    if (trimmed.startsWith('[') && trimmed.contains(']')) {
      final closeIdx = trimmed.indexOf(']');
      final inside = trimmed.substring(1, closeIdx).trim();
      final remainder = trimmed.substring(closeIdx + 1).trim();

      String rel = 'Dependent';
      String depName = 'Family Member';
      if (inside.contains(':')) {
        rel = inside.split(':').first.trim();
        final afterColon = inside.substring(inside.indexOf(':') + 1).trim();
        final parts = afterColon.split(',');
        if (parts.isNotEmpty && parts.first.trim().isNotEmpty) {
          depName = parts.first.trim();
        }
      } else {
        depName = inside;
      }

      final personKey = 'dep_${depName.toLowerCase()}_${rel.toLowerCase()}';
      final personLabel = (depName.toLowerCase() == 'my ${rel.toLowerCase()}' || depName.toLowerCase() == rel.toLowerCase())
          ? 'Dependent • $rel'
          : 'Dependent • $depName ($rel)';

      return {
        'isDependent': true,
        'relationship': rel,
        'dependentName': depName,
        'personKey': personKey,
        'personLabel': personLabel,
        'cleanRawSymptom': remainder,
      };
    }

    return {
      'isDependent': false,
      'relationship': 'Myself',
      'dependentName': 'Myself',
      'personKey': 'self',
      'personLabel': 'For Myself',
      'cleanRawSymptom': trimmed,
    };
  }

  static String _cleanSymptomDisplay(String raw, {String aiResponse = ''}) {
    final parsed = _parsePatientAndRawSymptom(raw);
    final text = (parsed['cleanRawSymptom'] as String).trim();

    String sanitizeAnswer(String ans) {
      var s = ans.trim();
      s = s.replaceFirst(RegExp(r'^(?:no[,.\s]+(?:only|just)\s+|only\s+|just\s+|no\s+only\s+)', caseSensitive: false), '');
      s = s.replaceFirst(RegExp(r'^(?:i have a |i have |i feel |feeling |i am |having |my child has |my mother has |my father has |he has |she has |ako ay |ako kay |akong |ako |naay |may |adunay |nakabati og |nakakaramdam ng |nakakaranas ng |nag |naa koy )\s*', caseSensitive: false), '');
      return s.trim();
    }

    const known = [
      // ── BISAYA (CEBUANO) SYMPTOMS ──
      MapEntry('gikabuhi', 'Gikabuhi'),
      MapEntry('ginakabuhi', 'Gikabuhi'),
      MapEntry('kabuhion', 'Gikabuhi'),
      MapEntry('kabuhi', 'Gikabuhi'),
      MapEntry('pitik-pitik sa tiyan', 'Gikabuhi'),
      MapEntry('labad sa ulo', 'Labad sa Ulo'),
      MapEntry('labad akong ulo', 'Labad sa Ulo'),
      MapEntry('sakit akong ulo', 'Labad sa Ulo'),
      MapEntry('sakit sa ulo', 'Labad sa Ulo'),
      MapEntry('labad ulo', 'Labad sa Ulo'),
      MapEntry('hilanat', 'Hilanat'),
      MapEntry('gihilanat', 'Hilanat'),
      MapEntry('hilanaton', 'Hilanat'),
      MapEntry('init ang lawas', 'Hilanat'),
      MapEntry('sip-on', 'Sip-on'),
      MapEntry('gisip-on', 'Sip-on'),
      MapEntry('gisipon', 'Sip-on'),
      MapEntry('kalibanga', 'Kalibanga'),
      MapEntry('gikalibanga', 'Kalibanga'),
      MapEntry('kalibangon', 'Kalibanga'),
      MapEntry('sakit akong tiyan', 'Sakit sa Tiyan'),
      MapEntry('sakit sa tiyan', 'Sakit sa Tiyan'),
      MapEntry('sakit ang tiyan', 'Sakit sa Tiyan'),
      MapEntry('kutoy ang tiyan', 'Sakit sa Tiyan'),
      MapEntry('gilipong', 'Kalipong'),
      MapEntry('kalipong', 'Kalipong'),
      MapEntry('kasukaon', 'Pagsuka'),
      MapEntry('gisuka', 'Pagsuka'),
      MapEntry('sakit sa tutunlan', 'Sakit sa Tutunlan'),
      MapEntry('sakit ang tutunlan', 'Sakit sa Tutunlan'),
      MapEntry('gikapoy', 'Kaluya / Kapoy'),
      MapEntry('kalapoy', 'Kaluya / Kapoy'),
      MapEntry('kaluya', 'Kaluya / Kapoy'),
      MapEntry('kapoy', 'Kaluya / Kapoy'),
      MapEntry('panuhot', 'Panuhot'),
      MapEntry('pasmo', 'Pasmo'),
      MapEntry('balinguyngoy', 'Balinguyngoy'),
      MapEntry('dugo sa ilong', 'Balinguyngoy'),
      MapEntry('sakit sa dughan', 'Sakit sa Dughan'),
      MapEntry('lisod iginhawa', 'Sakit sa Dughan'),
      MapEntry('kuto-kuto', 'Sakit sa Dughan'),
      MapEntry('sakit akong ngipon', 'Sakit sa Ngipon'),
      MapEntry('sakit sa ngipon', 'Sakit sa Ngipon'),
      MapEntry('ngipon', 'Sakit sa Ngipon'),
      MapEntry('sakit akong likod', 'Sakit sa Likod'),
      MapEntry('sakit sa likod', 'Sakit sa Likod'),
      MapEntry('sakit akong tiil', 'Sakit sa Tiil'),
      MapEntry('sakit sa tiil', 'Sakit sa Tiil'),
      MapEntry('tiil', 'Sakit sa Tiil'),
      MapEntry('sakit sa liog', 'Sakit sa Liog'),
      MapEntry('liog', 'Sakit sa Liog'),
      MapEntry('samad', 'Samad'),
      MapEntry('sakit sa pus-on', 'Sakit sa Pus-on'),
      MapEntry('pus-on', 'Sakit sa Pus-on'),
      MapEntry('hapdos mangihi', 'Hapdos Mangihi (UTI)'),
      MapEntry('paak sa iro', 'Paak sa Hayop'),
      MapEntry('paak sa iring', 'Paak sa Hayop'),
      MapEntry('gipaak og iro', 'Paak sa Hayop'),
      MapEntry('gipaak og iring', 'Paak sa Hayop'),
      MapEntry('katol sa panit', 'Katol sa Panit'),
      MapEntry('nangatol', 'Katol sa Panit'),

      // ── TAGALOG (FILIPINO) SYMPTOMS ──
      MapEntry('sakit ng ulo', 'Sakit ng Ulo'),
      MapEntry('masakit ang ulo', 'Sakit ng Ulo'),
      MapEntry('kirot ng ulo', 'Sakit ng Ulo'),
      MapEntry('nilalagnat', 'Lagnat'),
      MapEntry('lagnat', 'Lagnat'),
      MapEntry('sinisipon', 'Sipon'),
      MapEntry('sipon', 'Sipon'),
      MapEntry('inuubo', 'Ubo'),
      MapEntry('ubo', 'Ubo'),
      MapEntry('pagtatae', 'Pagtatae'),
      MapEntry('nagtatae', 'Pagtatae'),
      MapEntry('nahihilo', 'Pagkahilo'),
      MapEntry('sinisikmura', 'Sinisikmura'),
      MapEntry('sikmura', 'Sinisikmura'),
      MapEntry('hapdi ng sikmura', 'Sinisikmura'),
      MapEntry('masakit ang tiyan', 'Sakit ng Tiyan'),
      MapEntry('sakit ng tiyan', 'Sakit ng Tiyan'),
      MapEntry('nagsusuka', 'Pagsusuka'),
      MapEntry('naduduwal', 'Pagduduwal'),
      MapEntry('pagduduwal', 'Pagduduwal'),
      MapEntry('suka', 'Pagsusuka'),
      MapEntry('masakit ang lalamunan', 'Sakit ng Lalamunan'),
      MapEntry('sakit ng lalamunan', 'Sakit ng Lalamunan'),
      MapEntry('nanghihina', 'Panghihina / Pagod'),
      MapEntry('pagkapagod', 'Panghihina / Pagod'),
      MapEntry('pagod', 'Panghihina / Pagod'),
      MapEntry('masakit ang likod', 'Sakit ng Likod'),
      MapEntry('sakit ng likod', 'Sakit ng Likod'),
      MapEntry('masakit ang ngipin', 'Sakit ng Ngipin'),
      MapEntry('sakit ng ngipin', 'Sakit ng Ngipin'),
      MapEntry('ngipin', 'Sakit ng Ngipin'),
      MapEntry('masakit ang dibdib', 'Sakit ng Dibdib'),
      MapEntry('sakit ng dibdib', 'Sakit ng Dibdib'),
      MapEntry('hirap huminga', 'Hirap Huminga'),
      MapEntry('masakit ang puson', 'Sakit ng Puson'),
      MapEntry('sakit ng puson', 'Sakit ng Puson'),
      MapEntry('puson', 'Sakit ng Puson'),
      MapEntry('mahapdi ang ihi', 'Hapdi Umihi (UTI)'),
      MapEntry('hapdi umihi', 'Hapdi Umihi (UTI)'),
      MapEntry('sugat', 'Sugat'),
      MapEntry('hiwa', 'Sugat / Hiwa'),
      MapEntry('gasgas', 'Sugat / Gasgas'),
      MapEntry('masakit ang paa', 'Sakit sa Paa'),
      MapEntry('sakit sa paa', 'Sakit sa Paa'),
      MapEntry('masakit ang leeg', 'Sakit ng Leeg'),
      MapEntry('sakit ng leeg', 'Sakit ng Leeg'),
      MapEntry('kagat ng aso', 'Kagat ng Aso'),
      MapEntry('kagat ng pusa', 'Kagat ng Pusa'),
      MapEntry('kalmot ng pusa', 'Kagat / Kalmot ng Pusa'),
      MapEntry('pantal', 'Pantal / Allergy'),
      MapEntry('makati ang balat', 'Pangangati ng Balat'),
      MapEntry('makati', 'Pangangati'),
      MapEntry('hilo', 'Pagkahilo'),

      // ── ENGLISH SYMPTOMS ──
      MapEntry('nosebleed', 'Nosebleed'),
      MapEntry('nose bleed', 'Nosebleed'),
      MapEntry('epistaxis', 'Nosebleed'),
      MapEntry('toothache', 'Toothache'),
      MapEntry('tooth pain', 'Toothache'),
      MapEntry('dental pain', 'Toothache'),
      MapEntry('pimple', 'Pimples / Acne'),
      MapEntry('pimples', 'Pimples / Acne'),
      MapEntry('acne', 'Pimples / Acne'),
      MapEntry('breakout', 'Pimples / Acne'),
      MapEntry('skin rash', 'Skin Rash'),
      MapEntry('rash', 'Skin Rash'),
      MapEntry('itching', 'Skin Itching'),
      MapEntry('itch', 'Skin Itching'),
      MapEntry('allergy', 'Allergy'),
      MapEntry('diarrhea', 'Diarrhea / LBM'),
      MapEntry('lbm', 'Diarrhea / LBM'),
      MapEntry('dry cough', 'Dry Cough'),
      MapEntry('productive cough', 'Productive Cough'),
      MapEntry('cough', 'Cough'),
      MapEntry('vomiting', 'Vomiting'),
      MapEntry('vomit', 'Vomiting'),
      MapEntry('nausea', 'Nausea'),
      MapEntry('fever', 'Fever'),
      MapEntry('feverish', 'Fever'),
      MapEntry('migraine', 'Migraine'),
      MapEntry('headache', 'Headache'),
      MapEntry('sore throat', 'Sore Throat'),
      MapEntry('throat pain', 'Sore Throat'),
      MapEntry('fatigue', 'Fatigue'),
      MapEntry('weakness', 'Weakness / Fatigue'),
      MapEntry('stomach pain', 'Stomach Pain'),
      MapEntry('stomach ache', 'Stomach Pain'),
      MapEntry('abdominal pain', 'Abdominal Pain'),
      MapEntry('runny nose', 'Colds / Runny Nose'),
      MapEntry('colds', 'Colds'),
      MapEntry('cold', 'Colds'),
      MapEntry('body aches', 'Body Aches'),
      MapEntry('body pain', 'Body Aches'),
      MapEntry('dizziness', 'Dizziness'),
      MapEntry('dizzy', 'Dizziness'),
      MapEntry('vertigo', 'Vertigo'),
      MapEntry('lightheaded', 'Lightheadedness'),
      MapEntry('lipong', 'Kalipong'),
      MapEntry('chest pain', 'Chest Pain'),
      MapEntry('shortness of breath', 'Shortness of Breath'),
      MapEntry('difficulty breathing', 'Difficulty Breathing'),
      MapEntry('acid reflux', 'Acid Reflux'),
      MapEntry('heartburn', 'Acid Reflux'),
      MapEntry('back pain', 'Back Pain'),
      MapEntry('ear pain', 'Ear Pain'),
      MapEntry('earache', 'Ear Pain'),
      MapEntry('eye pain', 'Eye Irritation'),
      MapEntry('sore eyes', 'Sore Eyes'),
      MapEntry('dysmenorrhea', 'Menstrual Cramps'),
      MapEntry('menstrual cramps', 'Menstrual Cramps'),
      MapEntry('period pain', 'Menstrual Cramps'),
      MapEntry('urinary pain', 'Urinary Pain / UTI'),
      MapEntry('burning urination', 'Urinary Pain / UTI'),
      MapEntry('uti', 'Urinary Pain / UTI'),
      MapEntry('constipation', 'Constipation'),
      MapEntry('animal bite', 'Animal Bite / Scratch'),
      MapEntry('dog bite', 'Dog Bite'),
      MapEntry('cat bite', 'Cat Bite'),
      MapEntry('wound', 'Wound / Cut'),
      MapEntry('cut', 'Wound / Cut'),
      MapEntry('scrape', 'Wound / Scrape'),
      MapEntry('foot pain', 'Foot / Leg Pain'),
      MapEntry('leg pain', 'Foot / Leg Pain'),
      MapEntry('sore foot', 'Foot / Leg Pain'),
      MapEntry('knee pain', 'Knee Pain'),
      MapEntry('neck pain', 'Neck / Shoulder Pain'),
      MapEntry('stiff neck', 'Neck / Shoulder Pain'),
      MapEntry('muscle pain', 'Muscle Pain'),
    ];

    if (text.isNotEmpty) {
      final lines = text.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();

      // Priority 1: Check lines.first if it represents the user's initial prompt (no question mark/colon)
      if (lines.isNotEmpty) {
        final firstLine = lines.first;
        if (!firstLine.contains('?:') && !firstLine.contains('? :') && !firstLine.contains('?')) {
          final cleanedFirst = sanitizeAnswer(firstLine).toLowerCase();
          for (final entry in known) {
            if (cleanedFirst.contains(entry.key)) {
              return entry.value;
            }
          }
          // If not in known dictionary but a clean, short initial symptom name was typed by the user
          final candidate = sanitizeAnswer(firstLine);
          if (candidate.isNotEmpty && candidate.length <= 32 && !candidate.contains(':')) {
            final words = candidate.split(RegExp(r'\s+')).map((w) => w.isNotEmpty ? (w[0].toUpperCase() + w.substring(1)) : '').join(' ');
            if (words.toLowerCase() != 'yes' && words.toLowerCase() != 'no' && words.toLowerCase() != 'none') {
              return words;
            }
          }
        }
      }

      // Priority 2: Multi-line clarifying question log
      if (lines.length > 1 || text.contains('?:') || text.contains('?')) {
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

        final q1 = lines.isNotEmpty ? lines.first.split(':').first.toLowerCase() : text.toLowerCase();
        for (final entry in known) {
          if (q1.contains(entry.key)) {
            return entry.value;
          }
        }

        final lowerAll = text.toLowerCase();
        for (final entry in known) {
          if (lowerAll.contains(entry.key)) {
            return entry.value;
          }
        }
      }

      // Priority 3: Single line / direct input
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

      // Priority 4: Try extracting from AI markdown header if user input was an answer to a question
      if (aiResponse.isNotEmpty) {
        final lowerAi = aiResponse.toLowerCase().substring(0, aiResponse.length > 220 ? 220 : aiResponse.length);
        for (final entry in known) {
          if (lowerAi.contains(entry.key)) {
            return entry.value;
          }
        }
      }

      if (lowerCleaned == 'yes' || lowerCleaned == 'no' || lowerCleaned == 'none' || lowerCleaned == 'n/a') {
        return 'General Check';
      }

      if (cleaned.length > 28) {
        cleaned = '${cleaned.substring(0, 28).trim()}...';
      }
      return cleaned.isNotEmpty ? (cleaned[0].toUpperCase() + cleaned.substring(1)) : 'General Check';
    }

    return 'General Check';
  }

  static String _cleanAiNotes(String rawNotes) {
    if (rawNotes.trim().isEmpty) return '';
    var cleaned = rawNotes
        .replaceAll(RegExp(r'\*\*(.*?)\*\*'), r'$1')
        .replaceAll(RegExp(r'#{1,4}\s*'), '')
        .trim();
    final lines = cleaned
        .split('\n')
        .map((l) => l.trim())
        .where((l) =>
            l.isNotEmpty &&
            !l.toLowerCase().contains('clinical assessment') &&
            !l.toLowerCase().contains('offline assessment'))
        .toList();
    if (lines.isEmpty) return cleaned;
    return lines.join('\n\n');
  }

  static String _cleanDrugName(String raw) {
    return MedicationSafetyService.extractCleanName(raw);
  }

  Future<void> _loadSavedSymptomStates(SharedPreferences prefs, int userId) async {
    final raw = prefs.getString('symptom_tracker_states_$userId');
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          _savedSymptomStates = Map<String, dynamic>.from(decoded);
          return;
        }
      } catch (_) {}
    }
    _savedSymptomStates = {};
  }

  Future<void> _persistSymptomStates() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final int? userId = prefs.getInt('user_id');
      if (userId == null) return;
      await prefs.setString('symptom_tracker_states_$userId', jsonEncode(_savedSymptomStates));
      await _syncDashboardOverallStatus(prefs, userId);
    } catch (_) {}
  }

  /// Syncs overall health status to SharedPreferences so DashboardScreen reflects active symptoms or full recovery.
  Future<void> _syncDashboardOverallStatus(SharedPreferences prefs, int userId) async {
    final prefix = 'med_tracker_${userId}_';
    final List<Map<String, dynamic>> activeTimers = [];
    for (final item in _activeSymptoms) {
      if (!item.isRecovered &&
          (item.checkInStatus == 'INITIAL' ||
           item.checkInStatus == 'BETTER' ||
           item.checkInStatus == 'SAME' ||
           item.checkInStatus == 'WORSE')) {
        activeTimers.add({
          'symptomKey': item.symptomKey,
          'symptomName': item.symptomName,
          'status': item.checkInStatus,
          'nextCheckInDueMs': item.nextCheckInDue.millisecondsSinceEpoch,
        });
      }
    }
    await prefs.setString('${prefix}active_timers', jsonEncode(activeTimers));

    if (_activeSymptoms.isEmpty) {
      // All symptoms resolved! Mark dashboard as GREEN / BETTER
      await prefs.setString('${prefix}recovery_verdict', 'BETTER');
      await prefs.setString('${prefix}recovery_verdict_time', DateTime.now().toIso8601String());
      await prefs.setString('${prefix}status', 'IDLE');
      return;
    }

    bool anyRed = false;
    bool anyYellow = false;
    for (final item in _activeSymptoms) {
      if (item.isRecovered) continue;
      final t = item.currentTier.toUpperCase();
      if (t.contains('RED')) {
        anyRed = true;
      } else if (t.contains('YELLOW')) {
        anyYellow = true;
      }
    }

    if (anyRed) {
      await prefs.setString('${prefix}recovery_verdict', 'WORSE');
    } else if (anyYellow) {
      await prefs.setString('${prefix}recovery_verdict', 'PERSIST');
    } else {
      await prefs.setString('${prefix}recovery_verdict', 'BETTER');
    }
    await prefs.setString('${prefix}recovery_verdict_time', DateTime.now().toIso8601String());
  }

  /// Recalculates Weekly Activity counts ('GREEN', 'YELLOW', 'RED', 'TOTAL') directly from [_activeSymptoms]
  /// so 2 Yellow symptoms clearly show Warning: 2 and Total Logs: 2.
  Map<String, int> _computeCountsFromActive(List<_TrackedSymptomItem> symptoms) {
    final c = {'GREEN': 0, 'YELLOW': 0, 'RED': 0, 'TOTAL': 0};
    for (final s in symptoms) {
      final t = s.isRecovered ? 'GREEN' : s.currentTier.toUpperCase();
      if (t.contains('RED')) {
        c['RED'] = c['RED']! + 1;
      } else if (t.contains('YELLOW')) {
        c['YELLOW'] = c['YELLOW']! + 1;
      } else {
        c['GREEN'] = c['GREEN']! + 1;
      }
      c['TOTAL'] = c['TOTAL']! + 1;
    }
    return c;
  }

  /// Handles check-in choices ('RECOVERED', 'BETTER', 'SAME', 'WORSE'), 'EARLY_CHECKIN', and 'UNDO' (when user mispresses).
  /// Note: 'RECOVERED' keeps the symptom in the tracker (0/10 • Recovered). Deletion is done via Long-Press -> Confirm Delete.
  Future<void> _handleSymptomCheckIn(_TrackedSymptomItem item, String action) async {
    final now = DateTime.now();

    if (action == 'EARLY_CHECKIN') {
      final keptSeverity = item.currentSeverity > 0 ? item.currentSeverity : item.initialSeverity;
      final keptTier = item.currentTier;

      _savedSymptomStates[item.symptomKey] = {
        'status': 'EARLY_CHECKIN',
        'symptomName': item.symptomName,
        'overrideLogId': item.latestLogId,
        'overrideSeverity': keptSeverity,
        'overrideTier': keptTier,
        'previousSeverity': keptSeverity,
        'previousTier': keptTier,
        'lastCheckInTime': now.toIso8601String(),
        'lastCheckInTimeMs': now.millisecondsSinceEpoch,
        'nextCheckInDue': now.toIso8601String(),
        'nextCheckInDueMs': now.millisecondsSinceEpoch,
      };

      setState(() {
        item.checkInStatus = 'EARLY_CHECKIN';
        item.nextCheckInDue = now;
        _counts = _computeCountsFromActive(_activeSymptoms);
      });

      await _persistSymptomStates();
      await NotificationService.cancelSymptomCheckInReminder(item.symptomKey);
      return;
    }

    if (action == 'UNDO') {
      // Restore previous severity & tier and immediately re-open the 4 choices
      final restoredSeverity = item.previousSeverity > 0 ? item.previousSeverity : item.initialSeverity;
      final restoredTier = item.previousTier.isNotEmpty ? item.previousTier : item.currentTier;

      _savedSymptomStates[item.symptomKey] = {
        'status': 'EARLY_CHECKIN',
        'symptomName': item.symptomName,
        'overrideLogId': item.latestLogId,
        'overrideSeverity': restoredSeverity,
        'overrideTier': restoredTier,
        'previousSeverity': restoredSeverity,
        'previousTier': restoredTier,
        'lastCheckInTime': now.toIso8601String(),
        'lastCheckInTimeMs': now.millisecondsSinceEpoch,
        'nextCheckInDue': now.toIso8601String(),
        'nextCheckInDueMs': now.millisecondsSinceEpoch,
      };

      setState(() {
        item.currentSeverity = restoredSeverity;
        item.currentTier = restoredTier;
        item.checkInStatus = 'EARLY_CHECKIN';
        item.nextCheckInDue = now;
        _counts = _computeCountsFromActive(_activeSymptoms);
      });

      await _persistSymptomStates();
      await NotificationService.cancelSymptomCheckInReminder(item.symptomKey);
      return;
    }

    // Save current state before applying the new choice so the user can Undo if they mispressed
    final int prevSev = item.currentSeverity > 0 ? item.currentSeverity : item.initialSeverity;
    final String prevTier = item.currentTier;

    if (action == 'RECOVERED') {
      final nextRecDue = now.add(const Duration(days: 365));
      _savedSymptomStates[item.symptomKey] = {
        'status': 'RECOVERED',
        'symptomName': item.symptomName,
        'overrideLogId': item.latestLogId,
        'overrideSeverity': 0,
        'overrideTier': 'GREEN',
        'previousSeverity': prevSev,
        'previousTier': prevTier,
        'lastCheckInTime': now.toIso8601String(),
        'lastCheckInTimeMs': now.millisecondsSinceEpoch,
        'nextCheckInDue': nextRecDue.toIso8601String(),
        'nextCheckInDueMs': nextRecDue.millisecondsSinceEpoch,
      };

      setState(() {
        item.previousSeverity = prevSev;
        item.previousTier = prevTier;
        item.currentSeverity = 0;
        item.currentTier = 'GREEN';
        item.checkInStatus = 'RECOVERED';
        item.lastCheckInTime = now;
        item.nextCheckInDue = nextRecDue;
        _counts = _computeCountsFromActive(_activeSymptoms);
      });

      await _persistSymptomStates();
      await NotificationService.cancelSymptomCheckInReminder(item.symptomKey);

      if (!mounted) return;
      AppToast.showSuccess(
        context,
        title: '${item.symptomName} Marked Recovered!',
        message: '${item.symptomName} is now 0/10 (Recovered). Hold the symptom card anytime on My Health Track if you want to delete it.',
      );
      return;
    }

    int updatedSeverity = prevSev;
    // Keep triage tier aligned with the Chat Triage ('GREEN', 'YELLOW', 'RED')
    final String updatedTier = prevTier;
    String updatedStatus = action;

    if (action == 'BETTER') {
      updatedSeverity = (prevSev - 2).clamp(1, 10);
      updatedStatus = 'BETTER';
    } else if (action == 'SAME') {
      updatedStatus = 'SAME';
    } else if (action == 'WORSE') {
      updatedSeverity = (prevSev + 2).clamp(1, 10);
      updatedStatus = 'WORSE';
    }

    final nextInterval = _getCheckInIntervalForTier(updatedTier, updatedSeverity);
    final nextDue = now.add(nextInterval);

    _savedSymptomStates[item.symptomKey] = {
      'status': updatedStatus,
      'symptomName': item.symptomName,
      'overrideLogId': item.latestLogId,
      'overrideSeverity': updatedSeverity,
      'overrideTier': updatedTier,
      'previousSeverity': prevSev,
      'previousTier': prevTier,
      'lastCheckInTime': now.toIso8601String(),
      'lastCheckInTimeMs': now.millisecondsSinceEpoch,
      'nextCheckInDue': nextDue.toIso8601String(),
      'nextCheckInDueMs': nextDue.millisecondsSinceEpoch,
    };

    setState(() {
      item.previousSeverity = prevSev;
      item.previousTier = prevTier;
      item.currentSeverity = updatedSeverity;
      item.currentTier = updatedTier;
      item.checkInStatus = updatedStatus;
      item.lastCheckInTime = now;
      item.nextCheckInDue = nextDue;
      _counts = _computeCountsFromActive(_activeSymptoms);
    });

    await _persistSymptomStates();
    await NotificationService.cancelSymptomCheckInReminder(item.symptomKey);

    // Request permissions & schedule OS background check-in notification (4h for Yellow/Red, 24h for Green)
    try {
      await NotificationService.requestPermissions();
      await NotificationService.scheduleSymptomCheckInReminder(
        symptomKey: item.symptomKey,
        symptomName: item.symptomName,
        personLabel: item.personLabel,
        scheduledTime: nextDue,
        interval: nextInterval,
      );
    } catch (_) {}

    if (!mounted) return;
    final hrs = nextInterval.inHours;
    if (action == 'BETTER') {
      AppToast.showSuccess(
        context,
        title: 'Progress Updated',
        message: 'Great news! ${item.symptomName} severity lowered to $updatedSeverity/10. Next check-in timer started ($hrs hours).',
      );
    } else if (action == 'SAME') {
      AppToast.showInfo(
        context,
        title: 'Check-In Recorded',
        message: 'Continuing care plan for ${item.symptomName}. Next check-in timer started ($hrs hours).',
      );
    } else if (action == 'WORSE') {
      _showWorseningGuidanceDialog(item);
    }
  }

  /// Long-Press (Hold) menu on a symptom card to delete it from the tracker
  void _showDeleteSymptomSheet(_TrackedSymptomItem item) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => SafeArea(
        child: Container(
          margin: const EdgeInsets.all(16),
          padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 18),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(22),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Center(
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 14),
              Text(
                item.symptomName,
                style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: Color(0xFF0A2540)),
              ),
              const SizedBox(height: 2),
              Text(
                item.personLabel,
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Color(0xFF64748B)),
              ),
              const SizedBox(height: 14),
              const Divider(height: 1, color: Color(0xFFF1F5F9)),
              const SizedBox(height: 8),
              ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 6),
                leading: Container(
                  padding: const EdgeInsets.all(9),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFEE2E2),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Icon(Icons.delete_outline_rounded, color: Color(0xFFDC2626), size: 22),
                ),
                title: const Text(
                  'Delete Symptom from Tracker',
                  style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w800, color: Color(0xFFDC2626)),
                ),
                subtitle: const Text(
                  'Remove this symptom card from My Health Track',
                  style: TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                ),
                onTap: () {
                  Navigator.pop(ctx);
                  _confirmDeleteSymptomDialog(item);
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Confirmation dialog: "Are you sure you want to delete..."
  Future<bool> _confirmDeleteSymptomDialog(_TrackedSymptomItem item) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: const Color(0xFFFEE2E2),
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Icon(Icons.delete_forever_rounded, color: Color(0xFFDC2626), size: 22),
            ),
            const SizedBox(width: 10),
            const Expanded(
              child: Text(
                'Delete Symptom?',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: Color(0xFF0A2540)),
              ),
            ),
          ],
        ),
        content: Text(
          'Are you sure you want to delete "${item.symptomName}" (${item.personLabel}) from your health tracker?',
          style: const TextStyle(fontSize: 13.5, color: Color(0xFF475569), height: 1.45),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text(
              'Cancel',
              style: TextStyle(fontWeight: FontWeight.w700, color: Color(0xFF64748B)),
            ),
          ),
          ElevatedButton.icon(
            onPressed: () => Navigator.pop(ctx, true),
            icon: const Icon(Icons.delete_outline_rounded, size: 16),
            label: const Text('Yes, Delete', style: TextStyle(fontWeight: FontWeight.w800)),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFDC2626),
              foregroundColor: Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
          ),
        ],
      ),
    );

    if (confirmed != true) return false;

    final now = DateTime.now();
    _savedSymptomStates[item.symptomKey] = {
      'status': 'DELETED',
      'resolvedLogId': item.latestLogId,
      'resolvedAt': now.toIso8601String(),
    };

    setState(() {
      _activeSymptoms.removeWhere((s) => s.symptomKey == item.symptomKey);
      _counts = _computeCountsFromActive(_activeSymptoms);
    });

    await _persistSymptomStates();
    await NotificationService.cancelSymptomCheckInReminder(item.symptomKey);

    if (mounted) {
      AppToast.showInfo(
        context,
        title: 'Symptom Deleted',
        message: '"${item.symptomName}" (${item.personLabel}) was removed from your tracker.',
      );
    }
    return true;
  }

  void _showWorseningGuidanceDialog(_TrackedSymptomItem item) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: const Color(0xFFFEE2E2),
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Icon(Icons.local_hospital_rounded, color: Color(0xFFDC2626), size: 22),
            ),
            const SizedBox(width: 10),
            const Expanded(
              child: Text(
                'Medical Attention Advised',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: Color(0xFF0A2540)),
              ),
            ),
          ],
        ),
        content: Text(
          'Since ${item.symptomName} (${item.personLabel}) is feeling worse (${item.currentSeverity}/10), home care alone may not be enough. Please consider visiting a nearby clinic or consulting a physician for an in-person checkup.',
          style: const TextStyle(fontSize: 13.5, color: Color(0xFF475569), height: 1.45),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Understood', style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
          ),
          ElevatedButton.icon(
            onPressed: () {
              Navigator.pop(ctx);
              Navigator.push(
                context,
                MaterialPageRoute(builder: (_) => const ChatScreen()),
              ).then((_) => _loadData());
            },
            icon: const Icon(Icons.chat_bubble_outline_rounded, size: 16),
            label: const Text('Re-Check in Chat', style: TextStyle(fontWeight: FontWeight.bold)),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFDC2626),
              foregroundColor: Colors.white,
              elevation: 0,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
          ),
        ],
      ),
    );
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

      await _loadSavedSymptomStates(prefs, userId);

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

  List<String> _extractStringList(dynamic source) {
    final result = <String>[];
    if (source == null) return result;
    if (source is List) {
      for (final item in source) {
        final s = item.toString().trim();
        if (s.isNotEmpty && !result.contains(s)) result.add(s);
      }
    } else if (source is String && source.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(source);
        if (decoded is List) {
          for (final item in decoded) {
            final s = item.toString().trim();
            if (s.isNotEmpty && !result.contains(s)) result.add(s);
          }
          return result;
        }
      } catch (_) {}
      result.add(source.trim());
    }
    return result;
  }

  /// Extracts the exact 1-10 slider score chosen by the user in Quick Reply (e.g., "Rate your headache pain from 1 to 10: 6").
  int? _extractUserSliderScore(String rawSymptoms) {
    if (rawSymptoms.isEmpty) return null;
    final reg = RegExp(
      r'(?:1\s*(?:to|-|–)\s*10|rate\b.*?(?:pain|severity|discomfort|itching|burning|dizziness|weakness|cramp|pressure)|how\s+severe\b|pain\s+scale)[^:\n]*:\s*(\d{1,2})\b',
      caseSensitive: false,
    );
    for (final line in rawSymptoms.split('\n')) {
      final m = reg.firstMatch(line.trim());
      if (m != null) {
        final v = int.tryParse(m.group(1) ?? '');
        if (v != null && v >= 1 && v <= 10) return v;
      }
    }
    return null;
  }

  /// Detects if a history log was merely a Step 1 clarifying-question prompt with no assessment or recommendations yet.
  bool _isStep1IntakeOnly(Map<String, dynamic> entry) {
    final rawTier = (entry['triage_tier'] ?? 'UNKNOWN').toString().toUpperCase().trim();
    if (rawTier == 'MONITOR' || rawTier == 'UNKNOWN') return true;
    final otcList = _extractStringList(entry['otc_medications']);
    final eatList = _extractStringList(entry['foods_to_eat']);
    final avoidList = _extractStringList(entry['foods_to_avoid']);
    final lifeList = _extractStringList(entry['lifestyle_changes']);
    final aiResp = (entry['ai_response'] ?? '').toString().toLowerCase();
    final int rawSev = entry['severity_score'] is int
        ? entry['severity_score']
        : (int.tryParse(entry['severity_score']?.toString() ?? '0') ?? 0);

    if (otcList.isEmpty && eatList.isEmpty && avoidList.isEmpty && lifeList.isEmpty) {
      if (rawSev == 0 ||
          aiResp.contains('questions below') ||
          aiResp.contains('clarifying question') ||
          aiResp.contains('quick questions') ||
          aiResp.contains('mga pangutana sa ubos') ||
          aiResp.contains('katanungan sa ibaba')) {
        return true;
      }
    }
    return false;
  }

  void _processHistoryData(List<dynamic> history, SharedPreferences prefs, int userId) {
    // ── 1. Process Week at a Glance ──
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

    final parsedLogs = <Map<String, dynamic>>[];

    for (final raw in history) {
      final entry = Map<String, dynamic>.from(raw);
      if (_isStep1IntakeOnly(entry)) continue;

      DateTime? entryDate;
      if (entry['created_at_raw'] != null) {
        entryDate = DateTime.tryParse(entry['created_at_raw'].toString())?.toLocal();
      }
      if (entryDate == null && entry['created_at'] != null) {
        final datePart = entry['created_at'].toString().split(' - ')[0];
        entryDate = DateTime.tryParse(datePart);
      }
      if (entryDate == null) continue;

      // Guard against +8h double-offset from local MySQL timestamps
      if (entryDate.isAfter(now.add(const Duration(minutes: 10)))) {
        entryDate = entryDate.subtract(const Duration(hours: 8));
      }

      entry['parsedDate'] = entryDate;
      parsedLogs.add(entry);

      // Populate 7-day calendar
      final entryDayOnly = DateTime(entryDate.year, entryDate.month, entryDate.day);
      final startDayOnly = DateTime(weekStart.year, weekStart.month, weekStart.day);
      final endDayOnly = DateTime(weekEnd.year, weekEnd.month, weekEnd.day);

      if (!entryDayOnly.isBefore(startDayOnly) && !entryDayOnly.isAfter(endDayOnly)) {
        final dayIdx = entryDate.weekday - 1;
        if (dayIdx >= 0 && dayIdx < 7) {
          final rawSymStr = (entry['symptoms'] ?? '').toString();
          final int? sliderVal = _extractUserSliderScore(rawSymStr);
          final int rawSevVal = sliderVal ??
              (entry['severity_score'] is int
                  ? entry['severity_score']
                  : (int.tryParse(entry['severity_score']?.toString() ?? '0') ?? 0));
          String tier = (entry['triage_tier'] ?? '').toString().toUpperCase();
          final symLower = rawSymStr.toLowerCase();
          if (tier.contains('RED') &&
              rawSevVal <= 8 &&
              symLower.contains('none, just') &&
              (symLower.contains('just started today') || symLower.contains('1 to 2 days'))) {
            tier = rawSevVal >= 4 ? 'YELLOW' : 'GREEN';
          }
          final currentTier = weekDaysList[dayIdx]['tier'] as String;

          if (currentTier == 'NONE') {
            String normalizedTier = 'GREEN';
            if (tier.contains('RED')) {
              normalizedTier = 'RED';
            } else if (tier.contains('YELLOW')) {
              normalizedTier = 'YELLOW';
            }

            weekDaysList[dayIdx]['tier'] = normalizedTier;
            weekDaysList[dayIdx]['hasCheck'] = true;
            weekDaysList[dayIdx]['symptoms'] = rawSymStr.isNotEmpty ? rawSymStr : 'Routine check';
            weekDaysList[dayIdx]['severity'] = rawSevVal;
            weekDaysList[dayIdx]['notes'] = entry['ai_response']?.toString() ?? '';
          } else {
            if (currentTier == 'GREEN' && (tier.contains('YELLOW') || tier.contains('RED'))) {
              weekDaysList[dayIdx]['tier'] = tier.contains('RED') ? 'RED' : 'YELLOW';
            } else if (currentTier == 'YELLOW' && tier.contains('RED')) {
              weekDaysList[dayIdx]['tier'] = 'RED';
            }
          }
        }
      }
    }

    for (final day in weekDaysList) {
      final tier = day['tier'] as String;
      if (tier == 'GREEN') counts['GREEN'] = counts['GREEN']! + 1;
      if (tier == 'YELLOW') counts['YELLOW'] = counts['YELLOW']! + 1;
      if (tier == 'RED') counts['RED'] = counts['RED']! + 1;
      if (day['hasCheck'] == true) counts['TOTAL'] = counts['TOTAL']! + 1;
    }

    // ── 2. Group & Merge Consultations into Per-Symptom Tracked Items ──
    // Sort oldest -> newest so when the same symptom is asked again, it merges cleanly
    // while keeping initialSeverity from the first check and updating latest details from the newest check!
    final chronologicalLogs = List<Map<String, dynamic>>.from(parsedLogs)
      ..sort((a, b) => (a['parsedDate'] as DateTime).compareTo(b['parsedDate'] as DateTime));

    final Map<String, _TrackedSymptomItem> groupedSymptoms = {};

    for (final entry in chronologicalLogs) {
      final rawSym = entry['symptoms']?.toString() ?? '';
      final aiResp = entry['ai_response']?.toString() ?? '';
      final rawTier = (entry['triage_tier'] ?? 'UNKNOWN').toString().toUpperCase();
      final int? sliderScore = _extractUserSliderScore(rawSym);
      final int dbSeverity = entry['severity_score'] is int
          ? entry['severity_score']
          : (int.tryParse(entry['severity_score']?.toString() ?? '0') ?? 0);
      final int rawSeverity = sliderScore ?? dbSeverity;
      final int logId = entry['id'] is int
          ? entry['id']
          : (int.tryParse(entry['id']?.toString() ?? '0') ?? 0);
      final DateTime entryDate = entry['parsedDate'] as DateTime;

      final otcList = _extractStringList(entry['otc_medications']);
      final eatList = _extractStringList(entry['foods_to_eat']);
      final avoidList = _extractStringList(entry['foods_to_avoid']);
      final lifeList = _extractStringList(entry['lifestyle_changes']);

      if (_isStep1IntakeOnly(entry)) continue;

      final patientInfo = _parsePatientAndRawSymptom(rawSym);
      final bool isDependent = patientInfo['isDependent'] == true;
      final String personKey = patientInfo['personKey'] as String;
      final String personLabel = patientInfo['personLabel'] as String;
      final String relationship = patientInfo['relationship'] as String;
      final String dependentName = patientInfo['dependentName'] as String;

      final String cleanName = _cleanSymptomDisplay(rawSym, aiResponse: aiResp);
      if (cleanName == 'General Check' && rawSeverity == 0 && otcList.isEmpty) continue;

      final String symptomKey = '${personKey}__${cleanName.toLowerCase()}';

      // Check if this symptom was explicitly DELETED via long-press
      final savedState = _savedSymptomStates[symptomKey];
      if (savedState is Map) {
        final status = savedState['status']?.toString() ?? '';
        final int resolvedLogId = (savedState['resolvedLogId'] as num?)?.toInt() ?? 0;
        final DateTime? resolvedAt = savedState['resolvedAt'] != null
            ? DateTime.tryParse(savedState['resolvedAt'].toString())
            : null;

        if (status == 'DELETED') {
          final bool isNewerCheck = (logId > 0 && resolvedLogId > 0 && logId > resolvedLogId) ||
              (resolvedAt != null && entryDate.isAfter(resolvedAt.add(const Duration(seconds: 5))));
          if (!isNewerCheck) {
            continue;
          } else {
            // User asked about this symptom AGAIN after deleting — clear old deleted state!
            _savedSymptomStates.remove(symptomKey);
          }
        }
      }

      // Strictly follow the Chat Triage ('RED', 'YELLOW', 'GREEN'), while correcting any legacy false RED log on benign 1-8/10 acute symptoms
      String normalizedTier = 'GREEN';
      final String rawSymLower = rawSym.toLowerCase();
      final bool isBenignAcute = rawSeverity <= 8 &&
          rawSymLower.contains('none, just') &&
          (rawSymLower.contains('just started today') || rawSymLower.contains('1 to 2 days'));

      if (isBenignAcute && rawTier.contains('RED')) {
        normalizedTier = rawSeverity >= 4 ? 'YELLOW' : 'GREEN';
      } else if (rawTier.contains('RED')) {
        normalizedTier = 'RED';
      } else if (rawTier.contains('YELLOW')) {
        normalizedTier = 'YELLOW';
      } else if (rawTier.contains('GREEN')) {
        normalizedTier = 'GREEN';
      } else if (rawSeverity >= 7) {
        normalizedTier = 'RED';
      } else if (rawSeverity >= 4) {
        normalizedTier = 'YELLOW';
      }
      final int effectiveSeverity = rawSeverity > 0
          ? rawSeverity
          : (normalizedTier == 'RED' ? 8 : (normalizedTier == 'YELLOW' ? 5 : 2));

      // Always format time from the timezone-corrected entryDate
      final String timeStr = _formatTimeOnly(entryDate);

      final existing = groupedSymptoms[symptomKey];
      final int initialSev = existing != null ? existing.initialSeverity : effectiveSeverity;
      final int count = existing != null ? (existing.consultationCount + 1) : 1;

      final defaultInterval = _getCheckInIntervalForTier(normalizedTier, effectiveSeverity);

      groupedSymptoms[symptomKey] = _TrackedSymptomItem(
        symptomKey: symptomKey,
        symptomName: cleanName,
        isDependent: isDependent,
        personLabel: personLabel,
        personKey: personKey,
        relationship: relationship,
        dependentName: dependentName,
        latestLogId: logId,
        latestDate: entryDate,
        dateFormatted: _formatReadableDate(entryDate),
        timeFormatted: timeStr,
        initialSeverity: initialSev,
        currentSeverity: effectiveSeverity,
        currentTier: normalizedTier,
        previousSeverity: effectiveSeverity,
        previousTier: normalizedTier,
        checkInStatus: 'INITIAL',
        lastCheckInTime: entryDate,
        nextCheckInDue: entryDate.add(defaultInterval),
        consultationCount: count,
        aiNotes: _cleanAiNotes(aiResp).isNotEmpty
            ? _cleanAiNotes(aiResp)
            : (existing?.aiNotes ?? ''),
        otcMeds: otcList.isNotEmpty ? otcList : (existing?.otcMeds ?? []),
        foodsToEat: eatList.isNotEmpty ? eatList : (existing?.foodsToEat ?? []),
        foodsToAvoid: avoidList.isNotEmpty ? avoidList : (existing?.foodsToAvoid ?? []),
        lifestyleChanges: lifeList.isNotEmpty ? lifeList : (existing?.lifestyleChanges ?? []),
      );
    }

    // Apply any active user check-in overrides ('RECOVERED', 'BETTER', 'SAME', 'WORSE') if no newer consultation superseded them
    for (final item in groupedSymptoms.values) {
      final savedState = _savedSymptomStates[item.symptomKey];
      if (savedState is Map) {
        final int overrideLogId = (savedState['overrideLogId'] as num?)?.toInt() ?? -1;
        final int? lastCheckMs = (savedState['lastCheckInTimeMs'] as num?)?.toInt();
        final DateTime? lastCheck = lastCheckMs != null
            ? DateTime.fromMillisecondsSinceEpoch(lastCheckMs)
            : (savedState['lastCheckInTime'] != null
                ? DateTime.tryParse(savedState['lastCheckInTime'].toString())
                : null);

        final int? nextDueMs = (savedState['nextCheckInDueMs'] as num?)?.toInt();
        final DateTime? nextDue = nextDueMs != null
            ? DateTime.fromMillisecondsSinceEpoch(nextDueMs)
            : (savedState['nextCheckInDue'] != null
                ? DateTime.tryParse(savedState['nextCheckInDue'].toString())
                : null);

        final bool hasNewerConsultation = lastCheck != null &&
            item.latestDate.isAfter(lastCheck.add(const Duration(seconds: 10)));

        if (overrideLogId == item.latestLogId || !hasNewerConsultation) {
          final String status = savedState['status']?.toString() ?? 'INITIAL';
          final int? ovSev = (savedState['overrideSeverity'] as num?)?.toInt();
          final int? prevSev = (savedState['previousSeverity'] as num?)?.toInt();

          // Keep previousTier & currentTier strictly tied to the Chat Triage (unless marked RECOVERED)
          final String chatTier = item.currentTier;
          item.previousTier = chatTier;
          if (prevSev != null) item.previousSeverity = prevSev;
          if (ovSev != null) item.currentSeverity = ovSev;
          item.currentTier = (status == 'RECOVERED' || item.currentSeverity == 0) ? 'GREEN' : chatTier;
          item.checkInStatus = status;
          if (lastCheck != null) item.lastCheckInTime = lastCheck;
          if (nextDue != null) item.nextCheckInDue = nextDue;
        } else {
          // A newer consultation superseded the old check-in timer — reset state to INITIAL
          _savedSymptomStates.remove(item.symptomKey);
        }
      }
    }
    // Remove stale non-deleted states for symptoms no longer in active tracker
    _savedSymptomStates.removeWhere((key, val) {
      if (val is Map && val['status'] == 'DELETED') return false;
      return !groupedSymptoms.containsKey(key);
    });

    // Sort active symptoms: newest first
    final activeList = groupedSymptoms.values.toList()
      ..sort((a, b) => b.latestDate.compareTo(a.latestDate));

    final activeCounts = _computeCountsFromActive(activeList);

    if (mounted) {
      setState(() {
        _isLoading = false;
        _weekLabel = _formatWeekLabel(weekStart, weekEnd);
        _weekDays = weekDaysList;
        _counts = activeCounts;
        _activeSymptoms = activeList;
      });
      _persistSymptomStates();
      // Ensure any running check-in timers have their OS notifications armed
      for (final item in activeList) {
        if (!item.isRecovered &&
            !item.isQuestionActive &&
            item.nextCheckInDue.isAfter(DateTime.now())) {
          final interval = _getCheckInIntervalForTier(item.currentTier, item.currentSeverity);
          NotificationService.scheduleSymptomCheckInReminder(
            symptomKey: item.symptomKey,
            symptomName: item.symptomName,
            personLabel: item.personLabel,
            scheduledTime: item.nextCheckInDue,
            interval: interval,
          );
        }
      }
    }
  }

  /// Detects overlapping active ingredients across multiple active symptoms for the same person.
  List<String> _findOverlappingMedicationsForPerson(String personKey) {
    final personSymptoms = _activeSymptoms.where((s) => s.personKey == personKey && s.otcMeds.isNotEmpty).toList();
    if (personSymptoms.length < 2) return [];

    final warnings = <String>[];
    for (int i = 0; i < personSymptoms.length; i++) {
      for (int j = i + 1; j < personSymptoms.length; j++) {
        final symA = personSymptoms[i];
        final symB = personSymptoms[j];
        for (final medA in symA.otcMeds) {
          for (final medB in symB.otcMeds) {
            final cleanA = _cleanDrugName(medA);
            final cleanB = _cleanDrugName(medB);
            final check = MedicationSafetyService.checkInteraction(
              activeDrug: cleanA,
              candidateDrug: cleanB,
            );
            if (check.isDangerousOverdose) {
              final pairMsg = '${symA.symptomName} ($cleanA) & ${symB.symptomName} ($cleanB)';
              if (!warnings.contains(pairMsg)) {
                warnings.add(pairMsg);
              }
            }
          }
        }
      }
    }
    return warnings;
  }

  Widget _buildMultiSymptomOverdoseBanner() {
    final allPersonKeys = _activeSymptoms.map((s) => s.personKey).toSet();
    final allOverlaps = <String>[];
    for (final pk in allPersonKeys) {
      allOverlaps.addAll(_findOverlappingMedicationsForPerson(pk));
    }

    if (allOverlaps.isEmpty) return const SizedBox.shrink();

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 18),
      padding: const EdgeInsets.all(15),
      decoration: BoxDecoration(
        color: const Color(0xFFFEF2F2),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0xFFFCA5A5), width: 1.3),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFFDC2626).withOpacity(0.06),
            blurRadius: 12,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            padding: const EdgeInsets.all(9),
            decoration: BoxDecoration(
              color: const Color(0xFFFEE2E2),
              borderRadius: BorderRadius.circular(12),
            ),
            child: const Icon(Icons.warning_amber_rounded, color: Color(0xFFDC2626), size: 22),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Multiple Symptom Medication Warning',
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w800,
                    color: Color(0xFF991B1B),
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  'Overlapping OTC medicines detected across your active symptoms: ${allOverlaps.join("; ")}. Do NOT take multiple medicines with the same active ingredient (such as Paracetamol) at the same time to prevent accidental overdose.',
                  style: const TextStyle(
                    fontSize: 12,
                    color: Color(0xFF7F1D1D),
                    height: 1.45,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLegendDot(Color color, String label) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 9,
          height: 9,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        const SizedBox(width: 5),
        Text(
          label,
          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Color(0xFF64748B)),
        ),
      ],
    );
  }

  /// Visual Severity & Recovery Chart shown inside an expanded symptom card
  Widget _buildSymptomDetailChart(_TrackedSymptomItem item) {
    final Color barColor = _getSeverityColor(item.currentSeverity, item.currentTier);
    final Color tierBg = _getTierBgColor(item.currentTier);
    final double currentRatio = item.isRecovered
        ? 0.04
        : (item.currentSeverity / 10.0).clamp(0.08, 1.0);
    final double initialRatio = (item.initialSeverity / 10.0).clamp(0.08, 1.0);
    final bool hasChanged = item.initialSeverity != item.currentSeverity;
    final bool hasImproved = item.currentSeverity < item.initialSeverity;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.02),
            blurRadius: 8,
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
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: const Color(0xFFEFF6FF),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const Icon(Icons.bar_chart_rounded, color: Color(0xFF0052CC), size: 19),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${item.symptomName} Severity Chart',
                      style: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF0A2540),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '${item.personLabel} • Checked ${item.consultationCount}x',
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF64748B),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),

          // 3 Clean Metric Boxes: Initial, Current, Triage Status
          Row(
            children: [
              Expanded(
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF8FAFC),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFFE2E8F0)),
                  ),
                  child: Column(
                    children: [
                      const FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          'INITIAL',
                          style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: Color(0xFF64748B), letterSpacing: 0.4),
                        ),
                      ),
                      const SizedBox(height: 4),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          '${item.initialSeverity}/10',
                          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w900, color: Color(0xFF0A2540)),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
                  decoration: BoxDecoration(
                    color: tierBg.withOpacity(0.55),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: barColor.withOpacity(0.35)),
                  ),
                  child: Column(
                    children: [
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          'CURRENT',
                          style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: barColor, letterSpacing: 0.4),
                        ),
                      ),
                      const SizedBox(height: 4),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          '${item.currentSeverity}/10',
                          style: TextStyle(fontSize: 15, fontWeight: FontWeight.w900, color: barColor),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Container(
                  padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
                  decoration: BoxDecoration(
                    color: tierBg.withOpacity(0.55),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: barColor.withOpacity(0.35)),
                  ),
                  child: Column(
                    children: [
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          'STATUS',
                          style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: barColor, letterSpacing: 0.4),
                        ),
                      ),
                      const SizedBox(height: 4),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          item.isRecovered
                              ? 'Recovered'
                              : (hasImproved
                                  ? 'Improving'
                                  : (item.currentTier == 'RED'
                                      ? 'High Risk'
                                      : (item.currentTier == 'YELLOW' ? 'Moderate' : 'Mild'))),
                          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w900, color: barColor),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),

          // Visual Progress Bar for Current Severity
          Row(
            children: [
              const Expanded(
                flex: 5,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    'Current Severity Level',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Color(0xFF334155)),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                flex: 6,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(
                    item.isRecovered
                        ? '0/10 (Fully Recovered)'
                        : '${item.currentSeverity}/10 (${_getTierLabel(item.currentTier)})',
                    style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: barColor),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 7),
          ClipRRect(
            borderRadius: BorderRadius.circular(10),
            child: Stack(
              children: [
                Container(
                  height: 12,
                  width: double.infinity,
                  color: const Color(0xFFF1F5F9),
                ),
                FractionallySizedBox(
                  widthFactor: currentRatio,
                  child: Container(
                    height: 12,
                    decoration: BoxDecoration(
                      color: barColor,
                      borderRadius: BorderRadius.circular(10),
                    ),
                  ),
                ),
              ],
            ),
          ),
          if (hasChanged) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                const Expanded(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      'Initial Recorded Level',
                      style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, color: Color(0xFF64748B)),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: Text(
                      'Started at ${item.initialSeverity}/10',
                      style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: Color(0xFF64748B)),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 5),
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: Stack(
                children: [
                  Container(
                    height: 7,
                    width: double.infinity,
                    color: const Color(0xFFF1F5F9),
                  ),
                  FractionallySizedBox(
                    widthFactor: initialRatio,
                    child: Container(
                      height: 7,
                      decoration: BoxDecoration(
                        color: const Color(0xFF94A3B8),
                        borderRadius: BorderRadius.circular(8),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 6),
          const Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text('0 (None)', style: TextStyle(fontSize: 10, color: Color(0xFF94A3B8), fontWeight: FontWeight.w600)),
                ),
              ),
               SizedBox(width: 4),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text('3 (Mild)', style: TextStyle(fontSize: 10, color: Color(0xFF94A3B8), fontWeight: FontWeight.w600)),
                ),
              ),
              SizedBox(width: 4),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text('6 (Mod)', style: TextStyle(fontSize: 10, color: Color(0xFF94A3B8), fontWeight: FontWeight.w600)),
                ),
              ),
              SizedBox(width: 4),
              Flexible(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text('10 (Severe)', style: TextStyle(fontSize: 10, color: Color(0xFF94A3B8), fontWeight: FontWeight.w600)),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          const Divider(height: 1, color: Color(0xFFF1F5F9)),
          const SizedBox(height: 10),
          Wrap(
            spacing: 14,
            runSpacing: 6,
            alignment: WrapAlignment.spaceBetween,
            children: [
              _buildLegendDot(const Color(0xFF16A34A), '1–3 Mild'),
              _buildLegendDot(const Color(0xFFD97706), '4–6 Moderate'),
              _buildLegendDot(const Color(0xFFDC2626), '7–10 High Risk'),
            ],
          ),
        ],
      ),
    );
  }

  /// Section rendering each active symptom as a clickable, expandable bar
  Widget _buildActiveSymptomBarsSection() {
    if (_activeSymptoms.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(Icons.healing_rounded, size: 20, color: Color(0xFF0A2540)),
            const SizedBox(width: 8),
            const Expanded(
              child: Text(
                'Active Symptoms',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: Color(0xFF0A2540)),
              ),
            ),
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: const Color(0xFFEFF6FF),
                borderRadius: BorderRadius.circular(20),
                border: Border.all(color: const Color(0xFFBFDBFE)),
              ),
              child: Text(
                '${_activeSymptoms.length} Active',
                style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: Color(0xFF0052CC)),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        const Text(
          'Tap any symptom to open its full page with the severity chart & recovery check-in. Hold (long-press) any symptom card to delete it.',
          style: TextStyle(fontSize: 12.5, color: Color(0xFF64748B)),
        ),
        const SizedBox(height: 12),
        ..._activeSymptoms.map((item) => _buildSymptomListCard(item)),
      ],
    );
  }

  /// Opens the dedicated full-screen details page for a symptom (new page, not inline expand)
  void _openSymptomDetails(_TrackedSymptomItem item) {
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => _SymptomDetailScreen(item: item, parent: this),
      ),
    ).then((_) {
      if (mounted) setState(() {});
    });
  }

  /// Compact tappable symptom card shown in My Health Track.
  /// Tapping opens a new details page; holding (long-press) opens the Delete option.
  Widget _buildSymptomListCard(_TrackedSymptomItem item) {
    final Color tierColor = _getSeverityColor(item.currentSeverity, item.currentTier);
    final Color tierBg = _getTierBgColor(item.currentTier);
    final bool checkInDue = item.isCheckInDue && !item.isRecovered;
    final double miniFill = item.isRecovered
        ? 0.04
        : (item.currentSeverity / 10.0).clamp(0.08, 1.0);
    final String levelLabel = item.isRecovered ? 'Recovered' : item.currentTier;

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: item.isRecovered ? const Color(0xFFBBF7D0) : const Color(0xFFE2E8F0),
          width: 1.2,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.03),
            blurRadius: 14,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(20),
          onTap: () => _openSymptomDetails(item),
          onLongPress: () => _confirmDeleteSymptomDialog(item),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 15),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    // Left Medical Status Icon Box
                    Container(
                      width: 46,
                      height: 46,
                      decoration: BoxDecoration(
                        color: tierBg,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: tierColor.withOpacity(0.25)),
                      ),
                      child: Icon(
                        item.isRecovered
                            ? Icons.check_circle_rounded
                            : (item.currentTier == 'RED'
                                ? Icons.warning_rounded
                                : (item.currentTier == 'YELLOW'
                                    ? Icons.monitor_heart_rounded
                                    : Icons.verified_user_rounded)),
                        color: tierColor,
                        size: 24,
                      ),
                    ),
                    const SizedBox(width: 13),

                    // Middle: Symptom Title + Person Badge underneath
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                item.symptomName,
                                style: const TextStyle(
                                  fontSize: 16.5,
                                  fontWeight: FontWeight.w800,
                                  color: Color(0xFF0A2540),
                                  letterSpacing: -0.2,
                                ),
                              ),
                              if (item.consultationCount > 1)
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF1F5F9),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    'Updated ${item.consultationCount}x',
                                    style: const TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w700,
                                      color: Color(0xFF475569),
                                    ),
                                  ),
                                ),
                            ],
                          ),
                          const SizedBox(height: 6),

                          // ── PERSON TAG UNDERNEATH SYMPTOM ("For Myself" or "Dependent • Name") ──
                          Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              _buildPersonBadge(item),
                              if (item.isRecovered)
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3.5),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFF0FDF4),
                                    borderRadius: BorderRadius.circular(7),
                                    border: Border.all(color: const Color(0xFFBBF7D0)),
                                  ),
                                  child: const Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(Icons.check_circle_rounded, size: 11, color: Color(0xFF16A34A)),
                                      SizedBox(width: 3),
                                      Text(
                                        'Recovered',
                                        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: Color(0xFF15803D)),
                                      ),
                                    ],
                                  ),
                                )
                              else if (!item.isQuestionActive)
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3.5),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFEFF6FF),
                                    borderRadius: BorderRadius.circular(7),
                                    border: Border.all(color: const Color(0xFFBFDBFE)),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      const Icon(Icons.timer_outlined, size: 11, color: Color(0xFF0052CC)),
                                      const SizedBox(width: 3),
                                      Text(
                                        _formatCountdownHMS(item),
                                        style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: Color(0xFF1D4ED8)),
                                      ),
                                    ],
                                  ),
                                )
                              else if (item.isTimerFinished)
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3.5),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFFEF2F2),
                                    borderRadius: BorderRadius.circular(7),
                                    border: Border.all(color: const Color(0xFFFECACA)),
                                  ),
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: [
                                        Container(
                                          width: 14,
                                          height: 14,
                                          alignment: Alignment.center,
                                          decoration: const BoxDecoration(
                                            color: Color(0xFFDC2626),
                                            shape: BoxShape.circle,
                                          ),
                                          child: const Text(
                                            '1',
                                            style: TextStyle(fontSize: 9, fontWeight: FontWeight.w900, color: Colors.white),
                                          ),
                                        ),
                                        const SizedBox(width: 4),
                                        const Text(
                                          'Timer Done',
                                          style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: Color(0xFFDC2626)),
                                        ),
                                      ],
                                    ),
                                  ),
                                )
                              else if (checkInDue)
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3.5),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFFEF3C7),
                                    borderRadius: BorderRadius.circular(7),
                                    border: Border.all(color: const Color(0xFFFDE68A)),
                                  ),
                                  child: const Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(Icons.notifications_active_rounded, size: 11, color: Color(0xFFD97706)),
                                      SizedBox(width: 3),
                                      Text(
                                        'Check-In Due',
                                        style: TextStyle(fontSize: 10, fontWeight: FontWeight.w800, color: Color(0xFFB45309)),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),

                    // Right: Severity Badge + "View Details >"
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4.5),
                          decoration: BoxDecoration(
                            color: tierBg,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: tierColor.withOpacity(0.35)),
                          ),
                          child: Text(
                            '${item.currentSeverity}/10 • $levelLabel',
                            style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w900,
                              color: tierColor,
                            ),
                          ),
                        ),
                        const SizedBox(height: 6),
                        const Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              'View Details',
                              style: TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFF0052CC),
                              ),
                            ),
                            SizedBox(width: 2),
                            Icon(Icons.chevron_right_rounded, size: 18, color: Color(0xFF0052CC)),
                          ],
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 12),

                // Subtle mini severity bar
                ClipRRect(
                  borderRadius: BorderRadius.circular(6),
                  child: Stack(
                    children: [
                      Container(
                        height: 5,
                        width: double.infinity,
                        color: const Color(0xFFF1F5F9),
                      ),
                      FractionallySizedBox(
                        widthFactor: miniFill,
                        child: Container(
                          height: 5,
                          decoration: BoxDecoration(
                            color: tierColor,
                            borderRadius: BorderRadius.circular(6),
                          ),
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

  /// "For Myself" / "Dependent • Name (Relation)" badge
  Widget _buildPersonBadge(_TrackedSymptomItem item) {
    final Color fg = item.isDependent ? const Color(0xFF00875A) : const Color(0xFF0052CC);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3.5),
      decoration: BoxDecoration(
        color: item.isDependent ? const Color(0xFFF0FDF4) : const Color(0xFFEFF6FF),
        borderRadius: BorderRadius.circular(7),
        border: Border.all(
          color: item.isDependent ? const Color(0xFFBBF7D0) : const Color(0xFFBFDBFE),
        ),
      ),
      child: Text.rich(
        TextSpan(
          children: [
            WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Icon(
                  item.isDependent ? Icons.family_restroom_rounded : Icons.person_rounded,
                  size: 12,
                  color: fg,
                ),
              ),
            ),
            TextSpan(
              text: item.personLabel,
              style: TextStyle(fontSize: 11, fontWeight: FontWeight.w800, color: fg),
            ),
          ],
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }

  /// Full details for one symptom (chart, check-in, assessment, OTC, diet, home care).
  /// Rendered inside the dedicated [_SymptomDetailScreen] page.
  Widget _buildSymptomDetailsBody(_TrackedSymptomItem item, void Function(String action) onAction) {
    final Color tierColor = _getSeverityColor(item.currentSeverity, item.currentTier);
    final Color tierBg = _getTierBgColor(item.currentTier);
    final bool checkInDue = item.isCheckInDue;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
                  // 1. EASY-TO-UNDERSTAND VISUAL SEVERITY CHART FOR THIS SYMPTOM
                  _buildSymptomDetailChart(item),
                  const SizedBox(height: 14),

                  // 2. SMART RECOVERY CHECK-IN CARD (Unselected 4 Choices -> Live Countdown Timer -> Re-Ask at 00:00:00 + Undo)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(15),
                    decoration: BoxDecoration(
                      color: item.isRecovered
                          ? const Color(0xFFF0FDF4)
                          : (!item.isQuestionActive
                              ? const Color(0xFFF8FAFC)
                              : (checkInDue ? const Color(0xFFFFFBEB) : Colors.white)),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: item.isRecovered
                            ? const Color(0xFF86EFAC)
                            : (!item.isQuestionActive
                                ? const Color(0xFFBFDBFE)
                                : (checkInDue ? const Color(0xFFFDE68A) : const Color(0xFFE2E8F0))),
                        width: 1.2,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (item.isRecovered) ...[
                          // STATE A: User pressed "Fully Recovered" -> stays in tracker at 0/10 + Undo option
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                padding: const EdgeInsets.all(8),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFDCFCE7),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: const Icon(
                                  Icons.check_circle_rounded,
                                  size: 20,
                                  color: Color(0xFF16A34A),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      '${item.symptomName} Marked as Fully Recovered (0/10)',
                                      style: const TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w800,
                                        color: Color(0xFF14532D),
                                      ),
                                    ),
                                    const SizedBox(height: 3),
                                    const Text(
                                      'Kept in your tracker for your records. Hold (long-press) the symptom card on My Health Track if you want to delete it.',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: Color(0xFF166534),
                                        fontWeight: FontWeight.w500,
                                        height: 1.35,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          SizedBox(
                            width: double.infinity,
                            child: OutlinedButton.icon(
                              onPressed: () => onAction('UNDO'),
                              icon: const Icon(Icons.undo_rounded, size: 16),
                              label: const FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  'Mispressed? Undo & Restore Symptom Check-In',
                                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
                                ),
                              ),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: const Color(0xFF0A2540),
                                backgroundColor: Colors.white,
                                side: const BorderSide(color: Color(0xFFCBD5E1), width: 1.2),
                                padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 10),
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
                              ),
                            ),
                          ),
                        ] else if (!item.isQuestionActive) ...[
                          // STATE B: User selected a choice ("Getting Better", "Still the Same", or "Feeling Worse")
                          // -> Show live ticking countdown timer until next check-in + Undo button
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                padding: const EdgeInsets.all(8),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFEFF6FF),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: const Icon(
                                  Icons.timer_outlined,
                                  size: 20,
                                  color: Color(0xFF0052CC),
                                ),
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      item.checkInStatus == 'INITIAL'
                                          ? 'Auto Recovery Timer Running (${item.currentTier.toUpperCase().contains("GREEN") ? "24h" : "4h"})'
                                          : 'Recorded: ${_checkInStatusDisplayLabel(item.checkInStatus)}',
                                      style: const TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w800,
                                        color: Color(0xFF0A2540),
                                      ),
                                    ),
                                    const SizedBox(height: 3),
                                    Text(
                                      item.checkInStatus == 'INITIAL'
                                          ? 'Your symptom is being tracked automatically. When the timer reaches 00:00:00, you will receive a notification asking how you feel.'
                                          : 'Once the timer reaches 00:00:00, the system will automatically ask how you feel again.',
                                      style: const TextStyle(
                                        fontSize: 11.5,
                                        color: Color(0xFF64748B),
                                        fontWeight: FontWeight.w500,
                                        height: 1.35,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          Container(
                            width: double.infinity,
                            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 14),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: const Color(0xFFBFDBFE)),
                            ),
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                const Expanded(
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    alignment: Alignment.centerLeft,
                                    child: Text(
                                      'Next Check-In Question In:',
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w700,
                                        color: Color(0xFF475569),
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                                  decoration: BoxDecoration(
                                    color: const Color(0xFFEFF6FF),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    _formatCountdownHMS(item),
                                    style: const TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w900,
                                      color: Color(0xFF0052CC),
                                      letterSpacing: 0.6,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: 10),
                          SizedBox(
                            width: double.infinity,
                            child: OutlinedButton.icon(
                              onPressed: () => onAction(
                                item.checkInStatus == 'INITIAL' ? 'EARLY_CHECKIN' : 'UNDO',
                              ),
                              icon: Icon(
                                item.checkInStatus == 'INITIAL'
                                    ? Icons.edit_calendar_rounded
                                    : Icons.undo_rounded,
                                size: 15,
                              ),
                              label: FittedBox(
                                fit: BoxFit.scaleDown,
                                child: Text(
                                  item.checkInStatus == 'INITIAL'
                                      ? 'Update Early? Check In Now'
                                      : 'Mispressed? Change Answer',
                                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700),
                                ),
                              ),
                              style: OutlinedButton.styleFrom(
                                foregroundColor: const Color(0xFF475569),
                                backgroundColor: Colors.white,
                                side: const BorderSide(color: Color(0xFFCBD5E1), width: 1.1),
                                padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 10),
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                              ),
                            ),
                          ),
                        ] else ...[
                          // STATE C: Question Active (initial check-in OR countdown timer reached 00:00:00)
                          // All 4 choices start UNSELECTED (OutlinedButtons) so nothing looks pre-selected!
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Stack(
                                clipBehavior: Clip.none,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.all(7),
                                    decoration: BoxDecoration(
                                      color: item.isTimerFinished
                                          ? const Color(0xFFFEF2F2)
                                          : (checkInDue ? const Color(0xFFFEF3C7) : const Color(0xFFF0FDF4)),
                                      borderRadius: BorderRadius.circular(9),
                                    ),
                                    child: Icon(
                                      item.isTimerFinished
                                          ? Icons.notifications_active_rounded
                                          : Icons.health_and_safety_rounded,
                                      size: 18,
                                      color: item.isTimerFinished
                                          ? const Color(0xFFDC2626)
                                          : (checkInDue ? const Color(0xFFD97706) : const Color(0xFF00875A)),
                                    ),
                                  ),
                                  if (item.isTimerFinished)
                                    Positioned(
                                      top: -4,
                                      right: -4,
                                      child: Container(
                                        width: 15,
                                        height: 15,
                                        alignment: Alignment.center,
                                        decoration: BoxDecoration(
                                          color: const Color(0xFFDC2626),
                                          shape: BoxShape.circle,
                                          border: Border.all(color: Colors.white, width: 1.5),
                                        ),
                                        child: const Text(
                                          '1',
                                          style: TextStyle(fontSize: 8.5, fontWeight: FontWeight.w900, color: Colors.white),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      item.isTimerFinished
                                          ? 'Is ${item.isDependent ? "${item.dependentName}\'s" : "your"} ${item.symptomName} better now?'
                                          : 'How is ${item.isDependent ? "${item.dependentName}\'s" : "your"} ${item.symptomName} now?',
                                      style: const TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w800,
                                        color: Color(0xFF0A2540),
                                      ),
                                    ),
                                    const SizedBox(height: 3),
                                    Text(
                                      item.isTimerFinished
                                          ? (item.checkInStatus == 'INITIAL'
                                              ? 'Auto ${item.currentTier == "GREEN" ? "24h" : "4h"} check-in timer finished! Please update how you feel.'
                                              : 'Timer finished! (Previously: ${_checkInStatusDisplayLabel(item.checkInStatus)}) • Starts a ${item.currentTier == "GREEN" ? "24h" : "4h"} timer')
                                          : 'Select an option below • Starts a ${item.currentTier == "GREEN" ? "24h" : "4h"} check-in timer',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: item.isTimerFinished ? const Color(0xFFB91C1C) : const Color(0xFF64748B),
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          Row(
                            children: [
                              Expanded(
                                child: OutlinedButton.icon(
                                  onPressed: () => onAction('RECOVERED'),
                                  icon: const Icon(Icons.check_circle_outline_rounded, size: 16),
                                  label: const FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Text('Fully Recovered', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800)),
                                  ),
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: const Color(0xFF15803D),
                                    backgroundColor: const Color(0xFFF0FDF4),
                                    side: const BorderSide(color: Color(0xFF86EFAC), width: 1.2),
                                    padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 8),
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: OutlinedButton.icon(
                                  onPressed: () => onAction('BETTER'),
                                  icon: const Icon(Icons.trending_down_rounded, size: 16),
                                  label: const FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Text('Getting Better', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w800)),
                                  ),
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: const Color(0xFF0052CC),
                                    backgroundColor: const Color(0xFFEFF6FF),
                                    side: const BorderSide(color: Color(0xFF93C5FD), width: 1.2),
                                    padding: const EdgeInsets.symmetric(vertical: 11, horizontal: 8),
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 8),
                          Row(
                            children: [
                              Expanded(
                                child: OutlinedButton.icon(
                                  onPressed: () => onAction('SAME'),
                                  icon: const Icon(Icons.horizontal_rule_rounded, size: 16),
                                  label: const FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Text('Still the Same', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                                  ),
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: const Color(0xFFB45309),
                                    backgroundColor: const Color(0xFFFFFBEB),
                                    side: const BorderSide(color: Color(0xFFFDE68A), width: 1.2),
                                    padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: OutlinedButton.icon(
                                  onPressed: () => onAction('WORSE'),
                                  icon: const Icon(Icons.trending_up_rounded, size: 16),
                                  label: const FittedBox(
                                    fit: BoxFit.scaleDown,
                                    child: Text('Feeling Worse', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                                  ),
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: const Color(0xFFDC2626),
                                    backgroundColor: const Color(0xFFFEF2F2),
                                    side: const BorderSide(color: Color(0xFFFECACA), width: 1.2),
                                    padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 8),
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),

                  // 3. CLINICAL ASSESSMENT SUMMARY (Zero Overflow + Full Text)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(15),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: const Color(0xFFE2E8F0)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              padding: const EdgeInsets.all(7),
                              decoration: BoxDecoration(
                                color: const Color(0xFFF1F5F9),
                                borderRadius: BorderRadius.circular(9),
                              ),
                              child: const Icon(Icons.assignment_outlined, size: 18, color: Color(0xFF0A2540)),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text(
                                    'Clinical Assessment',
                                    style: TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w800,
                                      color: Color(0xFF0A2540),
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    'Recorded ${item.dateFormatted} • ${item.timeFormatted}',
                                    style: const TextStyle(
                                      fontSize: 11.5,
                                      color: Color(0xFF64748B),
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 12),
                        Wrap(
                          spacing: 8,
                          runSpacing: 6,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                              decoration: BoxDecoration(
                                color: tierBg,
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                item.isRecovered
                                    ? 'Current Severity: 0/10 (Fully Recovered)'
                                    : 'Current Severity: ${item.currentSeverity}/10 (${_getTierLabel(item.currentTier)})',
                                style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w800, color: tierColor),
                              ),
                            ),
                            if (item.initialSeverity != item.currentSeverity)
                              Container(
                                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
                                decoration: BoxDecoration(
                                  color: const Color(0xFFF1F5F9),
                                  borderRadius: BorderRadius.circular(8),
                                ),
                                child: Text(
                                  'Started at ${item.initialSeverity}/10',
                                  style: const TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: Color(0xFF475569)),
                                ),
                              ),
                          ],
                        ),
                        if (item.aiNotes.isNotEmpty) ...[
                          const SizedBox(height: 12),
                          Text(
                            item.aiNotes,
                            style: const TextStyle(
                              fontSize: 13,
                              color: Color(0xFF334155),
                              height: 1.5,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),

                  // 4. RECOMMENDED OTC MEDICATIONS (No Pill Timer, Clean Safety Guidance)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(15),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF0FDF4),
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(color: const Color(0xFFBBF7D0)),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Row(
                          children: [
                            Icon(Icons.medication_rounded, size: 19, color: Color(0xFF16A34A)),
                            SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Recommended OTC Medications',
                                style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14, color: Color(0xFF166534)),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        if (item.otcMeds.length > 1)
                          Container(
                            margin: const EdgeInsets.only(bottom: 10),
                            padding: const EdgeInsets.all(10),
                            decoration: BoxDecoration(
                              color: const Color(0xFFFFFBEB),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: const Color(0xFFFDE68A)),
                            ),
                            child: const Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Icon(Icons.info_outline_rounded, size: 16, color: Color(0xFFD97706)),
                                SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    'Safety Reminder: If multiple OTC pill options are listed for the same symptom, choose only ONE oral pain/fever reliever at a time unless advised by a doctor.',
                                    style: TextStyle(fontSize: 11.5, color: Color(0xFF92400E), fontWeight: FontWeight.w600, height: 1.35),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        if (item.otcMeds.isNotEmpty)
                          ...item.otcMeds.map((med) => _buildMedicationCard(med))
                        else
                          const Text(
                            'No specific OTC medications required for this symptom. Focus on rest, hydration, and home care below.',
                            style: TextStyle(fontSize: 12.5, color: Color(0xFF475569)),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),

                  // 5. DIETARY ADJUSTMENTS & LIFESTYLE TIPS FOR THIS SYMPTOM
                  if (item.foodsToEat.isNotEmpty || item.foodsToAvoid.isNotEmpty) ...[
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(15),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: const Color(0xFFE2E8F0)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Row(
                            children: [
                              Icon(Icons.restaurant_rounded, size: 18, color: Color(0xFF0A2540)),
                              SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Dietary Adjustments',
                                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14, color: Color(0xFF0A2540)),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 12),
                          if (item.foodsToEat.isNotEmpty) ...[
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: const Color(0xFFF0FDF4),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: const Color(0xFFDCFCE7)),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Row(
                                    children: [
                                      Icon(Icons.check_circle_outline_rounded, size: 15, color: Color(0xFF16A34A)),
                                      SizedBox(width: 6),
                                      Expanded(
                                        child: Text(
                                          'Recommended Foods to Consume',
                                          style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12, color: Color(0xFF166534)),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),
                                  ...item.foodsToEat.map(
                                    (f) => Padding(
                                      padding: const EdgeInsets.only(bottom: 5),
                                      child: Row(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          const Text('• ', style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF16A34A), fontSize: 14)),
                                          Expanded(child: Text(f, style: const TextStyle(fontSize: 12.5, color: Color(0xFF334155), height: 1.4))),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            if (item.foodsToAvoid.isNotEmpty) const SizedBox(height: 10),
                          ],
                          if (item.foodsToAvoid.isNotEmpty) ...[
                            Container(
                              width: double.infinity,
                              padding: const EdgeInsets.all(12),
                              decoration: BoxDecoration(
                                color: const Color(0xFFFEF2F2),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: const Color(0xFFFEE2E2)),
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Row(
                                    children: [
                                      Icon(Icons.block_rounded, size: 15, color: Color(0xFFDC2626)),
                                      SizedBox(width: 6),
                                      Expanded(
                                        child: Text(
                                          'Foods & Substances to Avoid',
                                          style: TextStyle(fontWeight: FontWeight.w800, fontSize: 12, color: Color(0xFF991B1B)),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 8),
                                  ...item.foodsToAvoid.map(
                                    (f) => Padding(
                                      padding: const EdgeInsets.only(bottom: 5),
                                      child: Row(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          const Text('• ', style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFFDC2626), fontSize: 14)),
                                          Expanded(child: Text(f, style: const TextStyle(fontSize: 12.5, color: Color(0xFF334155), height: 1.4))),
                                        ],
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
                    const SizedBox(height: 14),
                  ],

                  if (item.lifestyleChanges.isNotEmpty) ...[
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(15),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: const Color(0xFFE2E8F0)),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Row(
                            children: [
                              Icon(Icons.self_improvement_rounded, size: 18, color: Color(0xFF0052CC)),
                              SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  'Home Care & Lifestyle Tips',
                                  style: TextStyle(fontWeight: FontWeight.w800, fontSize: 14, color: Color(0xFF0A2540)),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          ...item.lifestyleChanges.map(
                            (tip) => Padding(
                              padding: const EdgeInsets.only(bottom: 6),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Padding(
                                    padding: EdgeInsets.only(top: 3),
                                    child: Icon(Icons.check_circle_rounded, size: 14, color: Color(0xFF0052CC)),
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(child: Text(tip, style: const TextStyle(fontSize: 12.5, color: Color(0xFF334155), height: 1.4))),
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                  ],

                  // 6. AI HEALTH ASSISTANT REMINDER (Professional Doctor Consultation Notice)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEFF6FF),
                      borderRadius: BorderRadius.circular(14),
                      border: Border.all(color: const Color(0xFFBFDBFE)),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Container(
                          margin: const EdgeInsets.only(top: 1),
                          padding: const EdgeInsets.all(6),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: const Color(0xFFBFDBFE)),
                          ),
                          child: const Icon(
                            Icons.medical_services_outlined,
                            size: 16,
                            color: Color(0xFF0052CC),
                          ),
                        ),
                        const SizedBox(width: 10),
                        const Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'AI Health Assistant Reminder',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w800,
                                  color: Color(0xFF0A2540),
                                ),
                              ),
                              SizedBox(height: 3),
                              Text(
                                'I am an AI assistant providing general triage and home-care guidance. It is still best to consult a licensed doctor or healthcare professional for a proper checkup.',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: Color(0xFF334155),
                                  fontWeight: FontWeight.w500,
                                  height: 1.38,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
      ],
    );
  }

  /// Clean medication card (without Pill Timer)
  Widget _buildMedicationCard(String med) {
    final trimmed = med.trim();
    final isSafetyNote = trimmed.startsWith('⚠️') ||
        trimmed.toLowerCase().startsWith('note:') ||
        trimmed.toLowerCase().startsWith('important:');
    if (isSafetyNote) {
      return Container(
        margin: const EdgeInsets.only(bottom: 8),
        padding: const EdgeInsets.all(11),
        decoration: BoxDecoration(
          color: const Color(0xFFFFF7ED),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: const Color(0xFFFED7AA)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Icon(Icons.info_outline_rounded, color: Color(0xFFC2410C), size: 16),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                trimmed,
                style: const TextStyle(
                  color: Color(0xFF9A3412),
                  fontSize: 12,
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

    IconData formatIcon = medInfo.isSoothingComplementary
        ? Icons.healing_rounded
        : Icons.medication_rounded;
    Color formatIconColor = medInfo.isSoothingComplementary
        ? const Color(0xFF16A34A)
        : const Color(0xFF0052CC);
    Color formatBgColor = medInfo.isSoothingComplementary
        ? const Color(0xFFDCFCE7)
        : const Color(0xFFEFF6FF);
    String formatBadge = medInfo.isSoothingComplementary
        ? 'Soothing / Supportive'
        : 'OTC Medication';

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFBBF7D0)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            margin: const EdgeInsets.only(top: 2),
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: formatBgColor,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Icon(formatIcon, size: 17, color: formatIconColor),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      drugName,
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF0A2540),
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
                          fontWeight: FontWeight.w700,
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
                      fontSize: 12.5,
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
          BoxShadow(color: Colors.black.withOpacity(0.03), blurRadius: 12, offset: const Offset(0, 4)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.calendar_today_rounded, size: 17, color: Color(0xFF0052CC)),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'Weekly Activity',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: Color(0xFF0A2540)),
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Text(
                    _weekLabel,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: Color(0xFF475569)),
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          const Text(
            'Tap any day to review recorded symptoms and triage details.',
            style: TextStyle(fontSize: 12, color: Color(0xFF64748B)),
          ),
          const SizedBox(height: 16),
          Row(
            children: _weekDays.map((day) {
              final String dayName = day['dayName'];
              final int dayNumber = day['dayNumber'];
              final String tier = day['tier'];
              final bool hasCheck = day['hasCheck'] == true;
              final Color dotColor = _getTierColor(tier);

              return Expanded(
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2.5),
                  child: InkWell(
                    onTap: () => _showDayDetailsModal(day),
                    borderRadius: BorderRadius.circular(14),
                    child: Container(
                      padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 2),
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
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              dayName,
                              style: TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w800,
                                color: hasCheck ? dotColor : const Color(0xFF94A3B8),
                              ),
                            ),
                          ),
                          const SizedBox(height: 4),
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              '$dayNumber',
                              style: TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w800,
                                color: hasCheck ? const Color(0xFF0A2540) : const Color(0xFF64748B),
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                          Container(
                            width: 9,
                            height: 9,
                            decoration: BoxDecoration(
                              color: hasCheck ? dotColor : Colors.grey.shade300,
                              shape: BoxShape.circle,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              );
            }).toList(),
          ),
          const SizedBox(height: 16),
          const Divider(height: 1, color: Color(0xFFF1F5F9)),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: _buildStatChip('Safe', '${_counts['GREEN']}', const Color(0xFF16A34A), const Color(0xFFDCFCE7)),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _buildStatChip('Warning', '${_counts['YELLOW']}', const Color(0xFFD97706), const Color(0xFFFEF3C7)),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _buildStatChip('Critical', '${_counts['RED']}', const Color(0xFFDC2626), const Color(0xFFFEE2E2)),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _buildStatChip('Total Logs', '${_counts['TOTAL']}', const Color(0xFF0A2540), const Color(0xFFF1F5F9)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildStatChip(String label, String value, Color textCol, Color bgCol) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
      decoration: BoxDecoration(color: bgCol, borderRadius: BorderRadius.circular(12)),
      child: Column(
        children: [
          Text(value, style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w900, color: textCol)),
          const SizedBox(height: 2),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(label, style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: textCol)),
          ),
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
      AppToast.showInfo(
        context,
        title: 'No Data',
        message: 'No symptom checks logged on $dayName, $dateStr.',
      );
      return;
    }

    final tier = day['tier'] as String;
    final color = _getTierColor(tier);
    final rawSymptoms = day['symptoms'] as String;
    final parsed = _parsePatientAndRawSymptom(rawSymptoms);
    final cleanSym = _cleanSymptomDisplay(rawSymptoms);
    final personLabel = parsed['personLabel'] as String;
    final int severity = day['severity'] as int;
    final notes = _cleanAiNotes(day['notes'] as String);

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
              Wrap(
                spacing: 8,
                runSpacing: 6,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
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
                        Flexible(
                          child: Text(
                            _getTierLabel(tier),
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: color),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Text(dateStr, style: TextStyle(fontSize: 13, color: Colors.grey.shade600, fontWeight: FontWeight.w500)),
                ],
              ),
              const SizedBox(height: 16),
              Text(
                cleanSym,
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: Color(0xFF0A2540)),
              ),
              const SizedBox(height: 4),
              Text(
                personLabel,
                style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF0052CC)),
              ),
              if (severity > 0) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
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
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 240),
                  child: SingleChildScrollView(
                    child: Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: const Color(0xFFE2E8F0)),
                      ),
                      child: Text(notes, style: const TextStyle(fontSize: 13, color: Color(0xFF334155), height: 1.45)),
                    ),
                  ),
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
                      Text('Hi $_userName!', style: const TextStyle(fontSize: 25, fontWeight: FontWeight.w900, color: Color(0xFF0A2540))),
                      const SizedBox(height: 4),
                      const Text(
                        'Tap any active symptom to view its severity chart, care plan, and log your recovery.',
                        style: TextStyle(fontSize: 13.5, color: Color(0xFF64748B)),
                      ),
                      const SizedBox(height: 18),

                      // 1. 7-Day Weekly Activity (shown first)
                      _buildWeekTracker(),
                      const SizedBox(height: 22),

                      // Multi-Symptom Overlapping Medicine Safety Warning
                      _buildMultiSymptomOverdoseBanner(),

                      // 2. Active Symptom cards (tap opens a dedicated details page)
                      if (_activeSymptoms.isNotEmpty) ...[
                        _buildActiveSymptomBarsSection(),
                        const SizedBox(height: 10),
                      ],

                      // 3. Medical History & Archives Shortcut
                      _buildMedicalHistoryShortcut(),
                      const SizedBox(height: 100),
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

/// Dedicated full-screen page for a single tracked symptom (opened as a new page when the user taps a symptom).
class _SymptomDetailScreen extends StatefulWidget {
  final _TrackedSymptomItem item;
  final _HealthProgressScreenState parent;

  const _SymptomDetailScreen({required this.item, required this.parent});

  @override
  State<_SymptomDetailScreen> createState() => _SymptomDetailScreenState();
}

class _SymptomDetailScreenState extends State<_SymptomDetailScreen> {
  Timer? _detailSecondTimer;

  @override
  void initState() {
    super.initState();
    _detailSecondTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _detailSecondTimer?.cancel();
    super.dispose();
  }

  Future<void> _onAction(String action) async {
    await widget.parent._handleSymptomCheckIn(widget.item, action);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final parent = widget.parent;
    final Color tierColor = parent._getSeverityColor(item.currentSeverity, item.currentTier);
    final Color tierBg = parent._getTierBgColor(item.currentTier);

    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),
      appBar: AppBar(
        title: Text(
          item.symptomName,
          style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 18),
        ),
        elevation: 0,
        backgroundColor: Colors.white,
        foregroundColor: const Color(0xFF0A2540),
        surfaceTintColor: Colors.transparent,
        actions: [
          IconButton(
            icon: const Icon(Icons.delete_outline_rounded, color: Color(0xFFDC2626)),
            tooltip: 'Delete Symptom from Tracker',
            onPressed: () async {
              final deleted = await parent._confirmDeleteSymptomDialog(item);
              if (deleted && mounted) {
                Navigator.of(context).pop();
              }
            },
          ),
        ],
      ),
      body: ResponsiveCenter(
        maxWidth: 720,
        child: SingleChildScrollView(
          padding: EdgeInsets.symmetric(
            horizontal: Responsive.horizontalPadding(context),
            vertical: 18,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // ── HERO HEADER ──
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(18),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [tierBg, Colors.white],
                  ),
                  borderRadius: BorderRadius.circular(22),
                  border: Border.all(color: tierColor.withOpacity(0.3)),
                  boxShadow: [
                    BoxShadow(
                      color: tierColor.withOpacity(0.08),
                      blurRadius: 16,
                      offset: const Offset(0, 6),
                    ),
                  ],
                ),
                child: Row(
                  children: [
                    Container(
                      width: 56,
                      height: 56,
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(16),
                        border: Border.all(color: tierColor.withOpacity(0.3)),
                      ),
                      child: Icon(
                        item.currentTier == 'RED'
                            ? Icons.warning_rounded
                            : (item.currentTier == 'YELLOW'
                                ? Icons.monitor_heart_rounded
                                : Icons.verified_user_rounded),
                        color: tierColor,
                        size: 28,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.symptomName,
                            style: const TextStyle(
                              fontSize: 21,
                              fontWeight: FontWeight.w900,
                              color: Color(0xFF0A2540),
                              letterSpacing: -0.3,
                            ),
                          ),
                          const SizedBox(height: 6),
                          parent._buildPersonBadge(item),
                          const SizedBox(height: 8),
                          Text(
                            'Last checked ${item.dateFormatted} • ${item.timeFormatted}',
                            style: const TextStyle(
                              fontSize: 11.5,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFF64748B),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Column(
                      children: [
                        Text(
                          '${item.currentSeverity}',
                          style: TextStyle(
                            fontSize: 30,
                            fontWeight: FontWeight.w900,
                            color: tierColor,
                            height: 1,
                          ),
                        ),
                        const SizedBox(height: 2),
                        const Text(
                          'out of 10',
                          style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: Color(0xFF64748B)),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),

              // ── FULL DETAILS (Chart, Check-In, Assessment, OTC, Diet, Home Care) ──
              parent._buildSymptomDetailsBody(item, _onAction),
              const SizedBox(height: 40),
            ],
          ),
        ),
      ),
    );
  }
}
