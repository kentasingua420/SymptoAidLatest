import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import '../constants.dart';
import '../models/chat_message.dart';
import 'chat_screen.dart';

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

  // Recent consultation logs
  List<Map<String, dynamic>> _recentLogs = [];

  @override
  void initState() {
    super.initState();
    _loadData();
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
    setState(() => _isLoading = true);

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

      final res = await http.get(Uri.parse('$backendUrl/api/history/$userId'));
      List<dynamic> history = [];

      if (res.statusCode == 200) {
        final parsed = jsonDecode(res.body) as Map<String, dynamic>?;
        history = parsed != null ? List.from(parsed['history'] ?? []) : [];
      }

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

            bool shouldUpdate = false;
            if (currentTier == 'NONE') {
              shouldUpdate = true;
            } else if (currentTier == 'GREEN' && (tier.contains('YELLOW') || tier.contains('RED'))) {
              shouldUpdate = true;
            } else if (currentTier == 'YELLOW' && tier.contains('RED')) {
              shouldUpdate = true;
            }

            if (shouldUpdate) {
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

      // 2. Second priority: if any list is empty, scan up to 5 recent logs
      if (otcSet.isEmpty || eatSet.isEmpty || avoidSet.isEmpty || lifeSet.isEmpty) {
        for (final entry in parsedRecentLogs.take(5)) {
          if (otcSet.isEmpty) extractFromListOrString(entry['otc_medications'], otcSet);
          if (eatSet.isEmpty) extractFromListOrString(entry['foods_to_eat'], eatSet);
          if (avoidSet.isEmpty) extractFromListOrString(entry['foods_to_avoid'], avoidSet);
          if (lifeSet.isEmpty) extractFromListOrString(entry['lifestyle_changes'], lifeSet);
        }
      }

      // 3. Third priority: local chat history cache fallback
      if (otcSet.isEmpty || eatSet.isEmpty || avoidSet.isEmpty || lifeSet.isEmpty) {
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
          _recentLogs = parsedRecentLogs.take(5).toList();
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  // Helper to render readable, multi-line medication cards
  Widget _buildMedicationCard(String med, {bool isCompact = false}) {
    final hasColon = med.contains(':');
    final drugName = hasColon ? med.split(':').first.trim() : med.trim();
    final drugInstructions = hasColon ? med.substring(med.indexOf(':') + 1).trim() : '';

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: EdgeInsets.symmetric(horizontal: 14, vertical: isCompact ? 10 : 12),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFFBBF7D0)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.02),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            margin: const EdgeInsets.only(top: 2),
            padding: const EdgeInsets.all(6),
            decoration: BoxDecoration(
              color: const Color(0xFFDCFCE7),
              borderRadius: BorderRadius.circular(8),
            ),
            child: const Icon(
              Icons.medication_rounded,
              size: 18,
              color: Color(0xFF16A34A),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  drugName,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.bold,
                    color: Color(0xFF0A2540),
                  ),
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
      builder: (ctx) => Container(
        padding: const EdgeInsets.all(24),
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
    );
  }

  void _showConsultationDetailSheet(Map<String, dynamic> log) {
    final tier = (log['triage_tier'] ?? 'UNKNOWN').toString().toUpperCase();
    final color = _getTierColor(tier);
    final symptoms = log['symptoms']?.toString() ?? 'Medical Check';
    final notes = log['ai_response']?.toString() ?? '';
    final createdAt = log['created_at']?.toString() ?? '';
    final severity = log['severity_score'] is int
        ? log['severity_score']
        : (int.tryParse(log['severity_score']?.toString() ?? '0') ?? 0);

    List<String> parseList(dynamic raw) {
      if (raw is List) return raw.map((e) => e.toString()).toList();
      if (raw is String && raw.isNotEmpty) {
        try {
          final d = jsonDecode(raw);
          if (d is List) return d.map((e) => e.toString()).toList();
        } catch (_) {}
        return [raw];
      }
      return [];
    }

    final otc = parseList(log['otc_medications']);
    final eat = parseList(log['foods_to_eat']);
    final avoid = parseList(log['foods_to_avoid']);
    final life = parseList(log['lifestyle_changes']);

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => DraggableScrollableSheet(
        initialChildSize: 0.75,
        minChildSize: 0.4,
        maxChildSize: 0.95,
        builder: (_, scrollController) => Container(
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
          ),
          child: Column(
            children: [
              const SizedBox(height: 12),
              Container(
                width: 44,
                height: 4,
                decoration: BoxDecoration(color: Colors.grey.shade300, borderRadius: BorderRadius.circular(2)),
              ),
              Expanded(
                child: ListView(
                  controller: scrollController,
                  padding: const EdgeInsets.all(24),
                  children: [
                    Row(
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                          decoration: BoxDecoration(
                            color: _getTierBgColor(tier),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: color.withOpacity(0.3)),
                          ),
                          child: Text(_getTierLabel(tier), style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: color)),
                        ),
                        const Spacer(),
                        Text(createdAt, style: TextStyle(fontSize: 13, color: Colors.grey.shade600)),
                      ],
                    ),
                    const SizedBox(height: 16),
                    Text(symptoms, style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
                    if (severity > 0) ...[
                      const SizedBox(height: 8),
                      Text('Severity Rating: $severity / 10', style: TextStyle(fontWeight: FontWeight.w600, color: color, fontSize: 14)),
                    ],
                    const SizedBox(height: 18),
                    const Text('Clinical Advice', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.all(14),
                      decoration: BoxDecoration(
                        color: const Color(0xFFF8FAFC),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: const Color(0xFFE2E8F0)),
                      ),
                      child: Text(notes.isNotEmpty ? notes : 'No detailed notes recorded.', style: const TextStyle(fontSize: 14, color: Color(0xFF334155), height: 1.5)),
                    ),
                    if (otc.isNotEmpty) ...[
                      const SizedBox(height: 18),
                      const Row(
                        children: [
                          Icon(Icons.medication_rounded, size: 20, color: Color(0xFF0A2540)),
                          SizedBox(width: 8),
                          Text('Suggested Medications', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
                        ],
                      ),
                      const SizedBox(height: 10),
                      for (final m in otc) _buildMedicationCard(m, isCompact: true),
                    ],
                    if (eat.isNotEmpty || avoid.isNotEmpty) ...[
                      const SizedBox(height: 18),
                      const Row(
                        children: [
                          Icon(Icons.restaurant_menu_rounded, size: 20, color: Color(0xFF0A2540)),
                          SizedBox(width: 8),
                          Text('Dietary Guidance', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
                        ],
                      ),
                      const SizedBox(height: 8),
                      if (eat.isNotEmpty) ...[
                        const Text('Recommended Foods:', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: Color(0xFF16A34A))),
                        const SizedBox(height: 6),
                        for (final f in eat)
                          Padding(
                            padding: const EdgeInsets.only(left: 4, bottom: 6),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('• ', style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF16A34A), fontSize: 14)),
                                Expanded(child: Text(f, style: const TextStyle(fontSize: 13, color: Color(0xFF475569), height: 1.4))),
                              ],
                            ),
                          ),
                      ],
                      if (avoid.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        const Text('Foods to Avoid:', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: Color(0xFFDC2626))),
                        const SizedBox(height: 6),
                        for (final a in avoid)
                          Padding(
                            padding: const EdgeInsets.only(left: 4, bottom: 6),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const Text('• ', style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFFDC2626), fontSize: 14)),
                                Expanded(child: Text(a, style: const TextStyle(fontSize: 13, color: Color(0xFF475569), height: 1.4))),
                              ],
                            ),
                          ),
                      ],
                    ],
                    if (life.isNotEmpty) ...[
                      const SizedBox(height: 18),
                      const Row(
                        children: [
                          Icon(Icons.spa_rounded, size: 20, color: Color(0xFF0A2540)),
                          SizedBox(width: 8),
                          Text('Lifestyle Tips', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
                        ],
                      ),
                      const SizedBox(height: 8),
                      for (final l in life)
                        Padding(
                          padding: const EdgeInsets.only(left: 4, bottom: 6),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text('• ', style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF0A2540), fontSize: 14)),
                              Expanded(child: Text(l, style: const TextStyle(fontSize: 13, color: Color(0xFF475569), height: 1.4))),
                            ],
                          ),
                        ),
                    ],
                    const SizedBox(height: 24),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildUnifiedStatusHero() {
    final color = _getTierColor(_lastLogTier);
    final bgColor = _getTierBgColor(_lastLogTier);

    String statusTitle;
    String statusSubtitle;

    if (_lastLogTier == 'GREEN') {
      statusTitle = 'Low Clinical Risk';
      statusSubtitle = 'Your latest check indicates a stable, manageable condition. Continue your routine care and hydration.';
    } else if (_lastLogTier == 'YELLOW') {
      statusTitle = 'Moderate Caution';
      statusSubtitle = 'Your recent report shows mild-to-moderate symptoms. Follow the suggested care plan and monitor closely.';
    } else if (_lastLogTier == 'RED') {
      statusTitle = 'Attention Advised';
      statusSubtitle = 'High severity or critical symptoms detected. Please consult a qualified physician or healthcare clinic immediately.';
    } else {
      statusTitle = 'No Check-In Recorded';
      statusSubtitle = 'You have not completed any symptom checks recently. Start a check-in to track your wellness.';
    }

    String dateWithTime = _lastLogDate;
    if (_lastLogTime.isNotEmpty && _lastLogDate != 'No recent checks') {
      dateWithTime = '$_lastLogDate at $_lastLogTime';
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
                    _lastLogTier == 'GREEN' ? Icons.check_circle_rounded : (_lastLogTier == 'YELLOW' ? Icons.warning_amber_rounded : Icons.health_and_safety_rounded),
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
                        _lastLogDate != 'No recent checks' ? 'Last evaluated on $dateWithTime' : 'No recorded checks',
                        style: TextStyle(fontSize: 12, color: Colors.grey.shade700),
                      ),
                    ],
                  ),
                ),
                if (_lastLogSeverity > 0)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                    decoration: BoxDecoration(
                      color: Colors.white,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: color.withOpacity(0.3)),
                    ),
                    child: Column(
                      children: [
                        const Text('SEVERITY', style: TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: Color(0xFF64748B))),
                        Text('$_lastLogSeverity/10', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: color)),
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
                          'Latest Symptom: "$_lastLogSymptoms"',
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
                if (_lastLogNotes.isNotEmpty) ...[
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

  Widget _buildRecentCheckInsSection() {
    if (_recentLogs.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text('Recent Symptom Checks', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
        const SizedBox(height: 4),
        const Text('Your latest consultations and risk ratings.', style: TextStyle(fontSize: 12, color: Color(0xFF64748B))),
        const SizedBox(height: 14),
        ListView.separated(
          shrinkWrap: true,
          physics: const NeverScrollableScrollPhysics(),
          itemCount: _recentLogs.length,
          separatorBuilder: (context, index) => const SizedBox(height: 10),
          itemBuilder: (ctx, i) {
            final log = _recentLogs[i];
            final tier = (log['triage_tier'] ?? 'UNKNOWN').toString().toUpperCase();
            final color = _getTierColor(tier);
            final symptoms = log['symptoms']?.toString() ?? 'Symptom Check';
            final createdAt = log['created_at']?.toString() ?? '';
            final severity = log['severity_score'] is int
                ? log['severity_score']
                : (int.tryParse(log['severity_score']?.toString() ?? '0') ?? 0);

            return InkWell(
              onTap: () => _showConsultationDetailSheet(log),
              borderRadius: BorderRadius.circular(16),
              child: Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: const Color(0xFFE2E8F0)),
                  boxShadow: [
                    BoxShadow(color: Colors.black.withOpacity(0.02), blurRadius: 8, offset: const Offset(0, 2)),
                  ],
                ),
                child: Row(
                  children: [
                    Container(
                      width: 10,
                      height: 42,
                      decoration: BoxDecoration(
                        color: color,
                        borderRadius: BorderRadius.circular(5),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            symptoms,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 14, color: Color(0xFF0A2540)),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            createdAt,
                            style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: _getTierBgColor(tier),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            tier.contains('GREEN') ? 'SAFE' : (tier.contains('YELLOW') ? 'WARN' : 'CRIT'),
                            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 11, color: color),
                          ),
                        ),
                        if (severity > 0) ...[
                          const SizedBox(height: 3),
                          Text('$severity/10', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Colors.grey.shade600)),
                        ],
                      ],
                    ),
                    const SizedBox(width: 4),
                    const Icon(Icons.chevron_right_rounded, color: Color(0xFF94A3B8), size: 20),
                  ],
                ),
              ),
            );
          },
        ),
      ],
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
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _loadData,
              color: const Color(0xFF0A2540),
              child: SingleChildScrollView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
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

                    // 2. 7-Day Activity & Matrix
                    _buildWeekTracker(),
                    const SizedBox(height: 20),

                    // 3. Active Care & Guidance (OTC Meds, Diet, Lifestyle)
                    _buildCarePlanSection(),
                    const SizedBox(height: 20),

                    // 4. Recent Check-Ins Timeline
                    _buildRecentCheckInsSection(),
                    const SizedBox(height: 100), // Generous bottom space so floating button never covers content
                  ],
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
