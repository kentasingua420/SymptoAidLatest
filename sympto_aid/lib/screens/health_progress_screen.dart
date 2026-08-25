import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import '../constants.dart';
import '../models/chat_message.dart';

class HealthProgressScreen extends StatelessWidget {
  const HealthProgressScreen({super.key});

  Widget _buildDot(Color color) {
    return Container(
      width: 14,
      height: 14,
      decoration: BoxDecoration(color: color, shape: BoxShape.circle),
    );
  }

  Widget _legendItem(String label, Color color) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildDot(color),
        const SizedBox(width: 6),
        Text(label, style: const TextStyle(fontSize: 12, color: Color(0xFF4B5663))),
      ],
    );
  }

  String _formatReadableDate(DateTime date) {
    const monthNames = [
      'January', 'February', 'March', 'April', 'May', 'June',
      'July', 'August', 'September', 'October', 'November', 'December'
    ];
    final month = monthNames[date.month - 1];
    final day = date.day;
    final year = date.year;
    return '$month $day, $year';
  }

  String _formatWeekLabel(DateTime start, DateTime end) {
    const monthNames = [
      'January', 'February', 'March', 'April', 'May', 'June',
      'July', 'August', 'September', 'October', 'November', 'December'
    ];
    final startMonth = monthNames[start.month - 1];
    final endMonth = monthNames[end.month - 1];
    if (start.month == end.month) {
      return 'Week of $startMonth ${start.day} - ${end.day}, ${end.year}';
    }
    return 'Week of $startMonth ${start.day} - $endMonth ${end.day}, ${end.year}';
  }

  Widget _statBox(String emoji, String label, Color color) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 12),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(15),
          boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.04), blurRadius: 8, offset: const Offset(0, 4))],
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(emoji, style: const TextStyle(fontSize: 20)),
            const SizedBox(height: 8),
            Text(label, style: TextStyle(fontWeight: FontWeight.bold, color: color)),
          ],
        ),
      ),
    );
  }

  Future<String> _fetchName() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getString('user_name') ?? prefs.getString('user_email') ?? 'Patient';
    } catch (_) {
      return 'Patient';
    }
  }

  Future<Map<String, dynamic>> _loadStats() async {
    final result = {
      'name': 'Patient',
      'dots': <String>[], // values: 'GREEN','YELLOW','RED','NONE'
      'counts': {'GREEN': 0, 'YELLOW': 0, 'RED': 0},
      'foodsToEat': <String>[],
      'foodsToAvoid': <String>[],
      'lifestyleChanges': <String>[],
      'weekLabel': '',
      'lastLogTier': 'UNKNOWN',
      'lastLogDate': 'No recent log',
      'lastLogSymptoms': '',
      'lastLogNotes': '',
    };

    try {
      final prefs = await SharedPreferences.getInstance();
      final int? userId = prefs.getInt('user_id');
      final displayName = prefs.getString('user_name') ?? prefs.getString('user_email') ?? 'Patient';
      result['name'] = displayName;
      if (userId == null) return result;

      final res = await http.get(Uri.parse('$backendUrl/api/history/$userId'));
      if (res.statusCode != 200) return result;

      Map<String, dynamic>? parsed;
      try {
        parsed = jsonDecode(res.body) as Map<String, dynamic>?;
      } catch (_) {
        parsed = null;
      }
      final List history = parsed != null ? List.from(parsed['history'] ?? []) : [];

      final String? savedChat = prefs.getString('chat_history_$userId');
      if (savedChat != null) {
        try {
          final List<dynamic> decodedChat = jsonDecode(savedChat);
          final assistantMessages = decodedChat
              .map((item) => ChatMessage.fromJson(Map<String, dynamic>.from(item)))
              .where((message) => !message.isUser)
              .take(3)
              .toList();

          final foodsToEat = <String>{};
          final foodsToAvoid = <String>{};
          final lifestyleChanges = <String>{};

          for (final message in assistantMessages) {
            foodsToEat.addAll(message.foodsToEat);
            foodsToAvoid.addAll(message.foodsToAvoid);
            lifestyleChanges.addAll(message.lifestyleChanges);
          }

          result['foodsToEat'] = foodsToEat.toList();
          result['foodsToAvoid'] = foodsToAvoid.toList();
          result['lifestyleChanges'] = lifestyleChanges.toList();
        } catch (_) {
          // ignore parse errors, keep defaults
        }
      }

      final now = DateTime.now();
      final weekStart = now.subtract(Duration(days: now.weekday - 1));
      final weekEnd = weekStart.add(const Duration(days: 6));
      final weekDots = List<String>.filled(7, 'NONE');
      final counts = {'GREEN': 0, 'YELLOW': 0, 'RED': 0};
      DateTime? latestEntryDate;
      Map<String, dynamic>? latestEntry;

      for (final entry in history) {
        DateTime? entryDate;
        if (entry['created_at_raw'] != null) {
          entryDate = DateTime.tryParse(entry['created_at_raw'] as String);
        }
        if (entryDate == null && entry['created_at'] != null) {
          entryDate = DateTime.tryParse(entry['created_at'] as String);
        }
        if (entryDate == null) continue;

        if (latestEntryDate == null || entryDate.isAfter(latestEntryDate)) {
          latestEntryDate = entryDate;
          latestEntry = Map<String, dynamic>.from(entry);
        }

        final tier = (entry['triage_tier'] ?? '').toString().toUpperCase();

        if (entryDate.isBefore(weekStart) || entryDate.isAfter(weekEnd)) continue;

        if (tier.contains('GREEN')) {
          counts['GREEN'] = counts['GREEN']! + 1;
        } else if (tier.contains('YELLOW')) {
          counts['YELLOW'] = counts['YELLOW']! + 1;
        } else if (tier.contains('RED')) {
          counts['RED'] = counts['RED']! + 1;
        }

        final dayIndex = entryDate.weekday - 1;
        if (weekDots[dayIndex] != 'NONE') {
          continue;
        }

        if (tier.contains('GREEN')) {
          weekDots[dayIndex] = 'GREEN';
        } else if (tier.contains('YELLOW')) {
          weekDots[dayIndex] = 'YELLOW';
        } else if (tier.contains('RED')) {
          weekDots[dayIndex] = 'RED';
        }
      }

      if (latestEntry != null && latestEntryDate != null) {
        result['lastLogTier'] = (latestEntry['triage_tier'] ?? 'UNKNOWN').toString().toUpperCase();
        result['lastLogDate'] = _formatReadableDate(latestEntryDate);
        result['lastLogSymptoms'] = latestEntry['symptoms']?.toString() ?? '';
        result['lastLogNotes'] = latestEntry['ai_response']?.toString() ?? '';
      }

      result['weekLabel'] = _formatWeekLabel(weekStart, weekEnd);
      result['dots'] = weekDots;
      result['counts'] = counts;
      return result;
    } catch (_) {
      return result;
    }
  }

  @override
  Widget build(BuildContext context) {
    final statsFuture = _loadStats();

    return Scaffold(
      appBar: AppBar(
        title: const Text('My Health Progress'),
        elevation: 0,
        backgroundColor: Colors.white,
        foregroundColor: const Color(0xFF0A2540),
      ),
      body: FutureBuilder<Map<String, dynamic>>(
        future: statsFuture,
        builder: (context, snapshot) {
          final loading = snapshot.connectionState != ConnectionState.done;
          final data = (!loading && snapshot.hasData) ? snapshot.data! : null;
          final name = data != null ? data['name'] as String : 'Patient';
          final dots = data != null ? List<String>.from(data['dots'] as List) : List<String>.filled(7, 'NONE');
          final counts = {
            'GREEN': dots.where((d) => d == 'GREEN').length,
            'YELLOW': dots.where((d) => d == 'YELLOW').length,
            'RED': dots.where((d) => d == 'RED').length,
          };
          final foodsToEat = data != null ? List<String>.from(data['foodsToEat'] as List) : <String>[];
          final foodsToAvoid = data != null ? List<String>.from(data['foodsToAvoid'] as List) : <String>[];
          final lifestyleChanges = data != null ? List<String>.from(data['lifestyleChanges'] as List) : <String>[];
          final weekLabel = data != null ? (data['weekLabel'] as String) : '';
          final lastLogTier = data != null ? (data['lastLogTier'] as String) : 'UNKNOWN';
          final lastLogDate = data != null ? (data['lastLogDate'] as String) : 'No recent log';
          final lastLogSymptoms = data != null ? (data['lastLogSymptoms'] as String) : '';
          final lastLogNotes = data != null ? (data['lastLogNotes'] as String) : '';

          Color statusColor;
          String statusTitle;
          String statusMessage;
          if (lastLogTier == 'GREEN') {
            statusColor = Colors.green;
            statusTitle = 'Excellent Progress';
            statusMessage = '$name, your latest check on $lastLogDate looks stable. Keep following your care plan and stay consistent with your routine.';
          } else if (lastLogTier == 'YELLOW') {
            statusColor = Colors.amber;
            statusTitle = 'Moderate Status';
            statusMessage = '$name, your latest check on $lastLogDate indicates a warning level. Continue monitoring symptoms and maintain your recommended adjustments.';
          } else if (lastLogTier == 'RED') {
            statusColor = Colors.red;
            statusTitle = 'Critical Status';
            statusMessage = '$name, your latest check on $lastLogDate indicates concern. Follow medical advice closely and seek help if symptoms worsen.';
          } else {
            statusColor = Colors.grey;
            statusTitle = 'Status Unavailable';
            statusMessage = '$name, there is no recent log to generate a reliable trend. Please check in with your symptoms for an update.';
          }

          String intelligenceText;
          if (lastLogSymptoms.isNotEmpty) {
            intelligenceText = 'Based on your most recent log on $lastLogDate ("$lastLogSymptoms"), your condition is being monitored. Continue your prescribed lifestyle adjustments.';
          } else if (lastLogNotes.isNotEmpty) {
            intelligenceText = 'Based on your most recent entry on $lastLogDate, your condition is being monitored. Continue your prescribed lifestyle adjustments.';
          } else {
            intelligenceText = 'Based on your logs, your condition is being monitored. Continue your prescribed lifestyle adjustments.';
          }

          return SingleChildScrollView(
            padding: const EdgeInsets.all(16.0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const SizedBox(height: 6),
                Text('Hi $name! 👋', style: const TextStyle(fontSize: 28, fontWeight: FontWeight.bold)),
                const SizedBox(height: 4),
                const Text(
                  'Here is your clinical status overview.',
                  style: TextStyle(fontSize: 14, color: Colors.black54),
                ),
                const SizedBox(height: 16),

                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Colors.blue.shade50,
                    borderRadius: BorderRadius.circular(18),
                    boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.04), blurRadius: 12, offset: const Offset(0, 8))],
                  ),
                  child: Row(
                    children: [
                      Container(
                        decoration: BoxDecoration(
                          color: Colors.white,
                          shape: BoxShape.circle,
                          boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.08), blurRadius: 8, offset: const Offset(0, 4))],
                        ),
                        padding: const EdgeInsets.all(10),
                        child: const Icon(Icons.check_circle, size: 28, color: Color(0xFF1A9136)),
                      ),
                      const SizedBox(width: 14),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(statusTitle, style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: statusColor)),
                            const SizedBox(height: 8),
                            Text(
                              statusMessage,
                              style: TextStyle(fontSize: 14, color: Colors.grey.shade700),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 24),
                const Text('Your Week at a Glance', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: Color(0xFF4B5663))),
                const SizedBox(height: 4),
                Text(
                  data != null ? data['weekLabel'] as String : '',
                  style: const TextStyle(fontSize: 13, color: Color(0xFF6B778E)),
                ),
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 14),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(18),
                    boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.03), blurRadius: 10, offset: const Offset(0, 6))],
                  ),
                  child: Column(
                    children: [
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: const [
                          Text('MON', style: TextStyle(fontSize: 12, color: Color(0xFF8B9BA5), fontWeight: FontWeight.bold)),
                          Text('TUE', style: TextStyle(fontSize: 12, color: Color(0xFF8B9BA5), fontWeight: FontWeight.bold)),
                          Text('WED', style: TextStyle(fontSize: 12, color: Color(0xFF8B9BA5), fontWeight: FontWeight.bold)),
                          Text('THU', style: TextStyle(fontSize: 12, color: Color(0xFF8B9BA5), fontWeight: FontWeight.bold)),
                          Text('FRI', style: TextStyle(fontSize: 12, color: Color(0xFF8B9BA5), fontWeight: FontWeight.bold)),
                          Text('SAT', style: TextStyle(fontSize: 12, color: Color(0xFF8B9BA5), fontWeight: FontWeight.bold)),
                          Text('SUN', style: TextStyle(fontSize: 12, color: Color(0xFF8B9BA5), fontWeight: FontWeight.bold)),
                        ],
                      ),
                      const SizedBox(height: 12),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: dots.map((d) {
                          switch (d) {
                            case 'GREEN':
                              return _buildDot(Colors.green);
                            case 'YELLOW':
                              return _buildDot(Colors.amber);
                            case 'RED':
                              return _buildDot(Colors.red);
                            default:
                              return _buildDot(Colors.grey.shade300);
                          }
                        }).toList(),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceAround,
                  children: [
                    _legendItem('Safe', Colors.green),
                    _legendItem('Warning', Colors.amber),
                    _legendItem('Critical', Colors.red),
                    _legendItem('No check', Colors.grey.shade300),
                  ],
                ),

                const SizedBox(height: 20),
                Row(
                  children: [
                    _statBox('${counts['GREEN']}', 'SAFE', Colors.green),
                    const SizedBox(width: 12),
                    _statBox('${counts['YELLOW']}', 'WARNING', Colors.amber),
                    const SizedBox(width: 12),
                    _statBox('${counts['RED']}', 'CRITICAL', Colors.red),
                  ],
                ),

                const SizedBox(height: 24),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Colors.blue.shade50,
                    borderRadius: BorderRadius.circular(18),
                    boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.03), blurRadius: 12, offset: const Offset(0, 8))],
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            decoration: BoxDecoration(
                              color: statusColor.withOpacity(0.15),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            padding: const EdgeInsets.all(10),
                            child: Icon(Icons.psychology, size: 24, color: statusColor),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(statusTitle, style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: statusColor)),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                            decoration: BoxDecoration(
                              color: statusColor.withOpacity(0.15),
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: const Text('7-DAY TREND', style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      Text(
                        statusMessage,
                        style: TextStyle(fontSize: 14, color: const Color(0xFF4B5663), height: 1.5),
                      ),
                      const SizedBox(height: 10),
                      Text(
                        intelligenceText,
                        style: const TextStyle(fontSize: 14, color: Color(0xFF4B5663), height: 1.5),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 24),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(18),
                    boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.03), blurRadius: 10, offset: const Offset(0, 6))],
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Row(
                        children: [
                          Icon(Icons.restaurant_menu, size: 24, color: Color(0xFF0A2540)),
                          SizedBox(width: 10),
                          Text('Dietary Guidelines', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
                        ],
                      ),
                      const SizedBox(height: 14),
                      if (foodsToEat.isNotEmpty) ...[
                        const Text('Eat:', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
                        const SizedBox(height: 8),
                        for (final item in foodsToEat)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Text('• $item', style: const TextStyle(fontSize: 14, color: Color(0xFF4B5663))),
                          ),
                      ],
                      if (foodsToAvoid.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        const Text('Avoid:', style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
                        const SizedBox(height: 8),
                        for (final item in foodsToAvoid)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Text('• $item', style: const TextStyle(fontSize: 14, color: Color(0xFF4B5663))),
                          ),
                      ],
                      if (foodsToEat.isEmpty && foodsToAvoid.isEmpty) ...[
                        const Text('No dietary recommendations are available yet. Chat with the AI to generate personalized guidance.', style: TextStyle(fontSize: 14, color: Color(0xFF4B5663))),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(18),
                    boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.03), blurRadius: 10, offset: const Offset(0, 6))],
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Row(
                        children: [
                          Icon(Icons.self_improvement, size: 24, color: Color(0xFF0A2540)),
                          SizedBox(width: 10),
                          Text('Lifestyle Advice', style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
                        ],
                      ),
                      const SizedBox(height: 14),
                      if (lifestyleChanges.isNotEmpty) ...[
                        for (final item in lifestyleChanges)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Text('• $item', style: const TextStyle(fontSize: 14, color: Color(0xFF4B5663))),
                          ),
                      ] else ...[
                        const Text('No lifestyle advice is available yet. Ask the AI for personalized recommendations.', style: TextStyle(fontSize: 14, color: Color(0xFF4B5663))),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 24),
              ],
            ),
          );
        },
      ),
    );
  }
}
