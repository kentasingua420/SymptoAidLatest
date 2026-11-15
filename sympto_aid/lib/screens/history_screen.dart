import 'dart:io';
import 'package:path_provider/path_provider.dart';
import 'package:open_file/open_file.dart';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../constants.dart';
import 'chat_screen.dart';
import '../widgets/skeleton_loader.dart';
import '../utils/responsive.dart';
import '../utils/app_toast.dart';

class HistoryScreen extends StatefulWidget {
  const HistoryScreen({super.key});

  @override
  State<HistoryScreen> createState() => _HistoryScreenState();
}

class _HistoryScreenState extends State<HistoryScreen> {
  static const MethodChannel _browserChannel = MethodChannel('com.example.sympto_aid/browser');
  List<dynamic> _historyLogs = [];
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _fetchHistory();
  }

  Future<void> _fetchHistory() async {
    final prefs = await SharedPreferences.getInstance();
    final int? userId = prefs.getInt('user_id');

    if (userId == null) return;

    final hiddenIds = prefs.getStringList('hidden_history_ids_$userId') ?? [];

    // --- 1. INSTANT LOCAL CACHE LOAD (0ms) ---
    final cachedHistoryStr = prefs.getString('cached_history_$userId');
    if (cachedHistoryStr != null) {
      try {
        final data = jsonDecode(cachedHistoryStr);
        final List<dynamic> allLogs = data['history'] ?? [];
        final filteredLogs = allLogs.where((log) {
          final idStr = log['id']?.toString() ?? '';
          if (hiddenIds.contains(idStr)) return false;
          if (log is Map) {
            final tier = (log['triage_tier'] ?? '').toString().toUpperCase().trim();
            if (tier == 'MONITOR') return false;
            final aiResp = (log['ai_response'] ?? '').toString().toLowerCase();
            final otc = (log['otc_medications'] ?? '').toString().trim();
            final bool noOtc = otc.isEmpty || otc == '[]';
            if (noOtc &&
                (aiResp.contains('questions below') ||
                    aiResp.contains('clarifying question') ||
                    aiResp.contains('quick questions') ||
                    aiResp.contains('mga pangutana sa ubos') ||
                    aiResp.contains('katanungan sa ibaba'))) {
              return false;
            }
          }
          return true;
        }).toList();

        if (mounted) {
          setState(() {
            _historyLogs = filteredLogs;
            _isLoading = false;
          });
        }
      } catch (e) {
        debugPrint('Error parsing cached history: $e');
      }
    }

    // --- 2. SILENT BACKGROUND REFRESH ---
    try {
      final response = await http.get(Uri.parse('$backendUrl/api/history/$userId'));
      if (response.statusCode == 200) {
        await prefs.setString('cached_history_$userId', response.body);
        final data = jsonDecode(response.body);
        final List<dynamic> allLogs = data['history'] ?? [];
        final filteredLogs = allLogs.where((log) {
          final idStr = log['id']?.toString() ?? '';
          if (hiddenIds.contains(idStr)) return false;
          if (log is Map) {
            final tier = (log['triage_tier'] ?? '').toString().toUpperCase().trim();
            if (tier == 'MONITOR') return false;
            final aiResp = (log['ai_response'] ?? '').toString().toLowerCase();
            final otc = (log['otc_medications'] ?? '').toString().trim();
            final bool noOtc = otc.isEmpty || otc == '[]';
            if (noOtc &&
                (aiResp.contains('questions below') ||
                    aiResp.contains('clarifying question') ||
                    aiResp.contains('quick questions') ||
                    aiResp.contains('mga pangutana sa ubos') ||
                    aiResp.contains('katanungan sa ibaba'))) {
              return false;
            }
          }
          return true;
        }).toList();

        if (mounted) {
          setState(() {
            _historyLogs = filteredLogs;
            _isLoading = false;
          });
        }
      } else {
        if (mounted && _historyLogs.isEmpty) {
          setState(() => _isLoading = false);
        }
      }
    } catch (e) {
      if (mounted) {
        setState(() => _isLoading = false);
        if (_historyLogs.isEmpty) {
          AppToast.showError(context, message: 'Failed to load history.');
        }
      }
    }
  }

  Future<void> _confirmDeleteLog(Map<String, dynamic> log, int index) async {
    var symptom = log['symptoms']?.toString() ?? 'consultation';
    if (symptom.contains('\n')) {
      symptom = symptom.split('\n').first.trim();
    }
    final logId = log['id'];
    if (logId == null) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        title: Row(
          children: [
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: const Color(0xFFFEF2F2),
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Icon(Icons.delete_outline_rounded, color: Color(0xFFDC2626), size: 24),
            ),
            const SizedBox(width: 12),
            const Text(
              'Delete Record',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18, color: Color(0xFF0A2540)),
            ),
          ],
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Are you sure you want to remove "$symptom" from your Medical History view?',
              style: const TextStyle(fontSize: 14, color: Colors.black87, height: 1.4),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: const Color(0xFFF0FDF4),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFFBBF7D0)),
              ),
              child: Row(
                children: const [
                  Icon(Icons.shield_outlined, color: Color(0xFF16A34A), size: 20),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Your AI health profile and clinical memory will be safely preserved.',
                      style: TextStyle(fontSize: 11.5, color: Color(0xFF15803D), fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel', style: TextStyle(color: Colors.grey, fontWeight: FontWeight.w600)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFDC2626),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              elevation: 0,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Delete', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );

    if (confirmed == true && mounted) {
      // Optimistic removal from UI
      setState(() {
        _historyLogs.removeAt(index);
      });

      AppToast.showInfo(
        context,
        message: 'Consultation removed from Medical History.',
      );

      // Save locally to SharedPreferences & push to backend
      try {
        final prefs = await SharedPreferences.getInstance();
        final int? userId = prefs.getInt('user_id');
        if (userId != null) {
          final hiddenIds = prefs.getStringList('hidden_history_ids_$userId') ?? [];
          final idStr = logId.toString();
          if (!hiddenIds.contains(idStr)) {
            hiddenIds.add(idStr);
            await prefs.setStringList('hidden_history_ids_$userId', hiddenIds);
          }

          // Update cached history immediately
          final cachedHistoryStr = prefs.getString('cached_history_$userId');
          if (cachedHistoryStr != null) {
            try {
              final cachedData = jsonDecode(cachedHistoryStr);
              final List<dynamic> allLogs = List.from(cachedData['history'] ?? []);
              allLogs.removeWhere((l) => (l['id']?.toString() ?? '') == idStr);
              cachedData['history'] = allLogs;
              await prefs.setString('cached_history_$userId', jsonEncode(cachedData));
            } catch (_) {}
          }

          // Backend hide sync
          await http.post(
            Uri.parse('$backendUrl/api/history/hide/$logId'),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({'user_id': userId}),
          );
        }
      } catch (e) {
        debugPrint('Failed to sync hide log with backend: $e');
      }
    }
  }

  Future<void> _downloadMedicalReport(int logId) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final int? userId = prefs.getInt('user_id');

      if (userId == null) throw Exception("User ID not found");

      // Single-consultation prescription PDF URL
      final url = Uri.parse('$backendUrl/api/export-report/$userId?log_id=$logId');

      // On Android, open the system browser chooser so the user's chosen browser
      // automatically downloads the PDF directly to the phone's Downloads folder.
      if (Platform.isAndroid) {
        try {
          await _browserChannel.invokeMethod('openUrlInBrowserChooser', {
            'url': url.toString(),
          });
          return;
        } on MissingPluginException {
          // Fall back to direct HTTP download + viewer below if native channel is unavailable
        }
      }

      final response = await http.get(url);

      if (response.statusCode == 200) {
        final directory = await getApplicationDocumentsDirectory();
        final filePath = '${directory.path}/SymptoAid_Report_${userId}_$logId.pdf';

        final file = File(filePath);
        await file.writeAsBytes(response.bodyBytes);

        await OpenFile.open(filePath);
      } else {
        if (mounted) {
          AppToast.showError(
            context,
            title: 'Download Failed',
            message: 'Failed to download prescription PDF from server.',
          );
        }
      }
    } catch (e) {
      if (mounted) {
        AppToast.showError(
          context,
          title: 'Download Error',
          message: 'Error downloading report: $e',
        );
      }
    }
  }

  Color _getTierColor(String tier) {
    switch (tier.toUpperCase()) {
      case 'RED': return Colors.red.shade600;
      case 'YELLOW': return Colors.amber.shade600;
      case 'GREEN': return Colors.green.shade600;
      default: return Colors.grey.shade600;
    }
  }

  Widget _buildLegendItem(String label, String meaning, Color color) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.circle, size: 14, color: color),
        const SizedBox(width: 6),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: color)),
            Text(meaning, style: const TextStyle(fontSize: 10, color: Colors.grey)),
          ],
        ),
      ],
    );
  }

  String _formatHistoryTimestamp(Map<String, dynamic> log) {
    final now = DateTime.now();
    DateTime? dt;
    if (log['created_at_raw'] != null) {
      dt = DateTime.tryParse(log['created_at_raw'].toString())?.toLocal();
    }
    if (dt != null) {
      if (dt.isAfter(now.add(const Duration(minutes: 10)))) {
        dt = dt.subtract(const Duration(hours: 8));
      }
      final y = dt.year.toString().padLeft(4, '0');
      final m = dt.month.toString().padLeft(2, '0');
      final d = dt.day.toString().padLeft(2, '0');
      int h = dt.hour;
      final min = dt.minute.toString().padLeft(2, '0');
      final period = h >= 12 ? 'PM' : 'AM';
      h = h % 12;
      if (h == 0) h = 12;
      final hStr = h.toString().padLeft(2, '0');
      return '$y-$m-$d - $hStr:$min $period';
    }
    return log['created_at']?.toString() ?? '';
  }

  List<String> _extractList(dynamic value) {
    if (value == null) return [];
    if (value is List) {
      return value.map((e) => e.toString().trim()).where((e) => e.isNotEmpty).toList();
    }
    if (value is String) {
      final trimmed = value.trim();
      if (trimmed.isEmpty || trimmed == '[]' || trimmed == 'null') return [];
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is List) {
          return decoded.map((e) => e.toString().trim()).where((e) => e.isNotEmpty).toList();
        }
      } catch (_) {
        return [trimmed];
      }
    }
    return [];
  }

  void _showFullDetailsModal(BuildContext context, Map<String, dynamic> log) {
    final otcMeds = _extractList(log['otc_medications']);
    final foodsToEat = _extractList(log['foods_to_eat']);
    final foodsToAvoid = _extractList(log['foods_to_avoid']);
    final lifestyleChanges = _extractList(log['lifestyle_changes']);
    final tier = (log['triage_tier'] ?? 'GREEN').toString();
    final tierColor = _getTierColor(tier);
    final severityScore = log['severity_score'] != null ? log['severity_score'].toString() : null;
    final int? logId = log['id'] is int ? log['id'] as int : int.tryParse(log['id']?.toString() ?? '');

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        bool isDownloadingPdf = false;
        return StatefulBuilder(
          builder: (modalCtx, setModalState) {
            return Container(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.88,
          ),
          decoration: const BoxDecoration(
            color: Color(0xFFF8FAFC),
            borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // Drag Handle
              const SizedBox(height: 12),
              Container(
                width: 44,
                height: 5,
                decoration: BoxDecoration(
                  color: Colors.grey.shade300,
                  borderRadius: BorderRadius.circular(10),
                ),
              ),
              const SizedBox(height: 12),

              // Modal Header
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text(
                            'Consultation Details',
                            style: TextStyle(
                              fontSize: 18,
                              fontWeight: FontWeight.w800,
                              color: Color(0xFF0A2540),
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            _formatHistoryTimestamp(log),
                            style: TextStyle(
                              fontSize: 12,
                              color: Colors.grey.shade600,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ],
                      ),
                    ),
                    // Triage & Severity Pills
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (severityScore != null && severityScore != '0')
                          Container(
                            margin: const EdgeInsets.only(right: 6),
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            decoration: BoxDecoration(
                              color: Colors.blueGrey.shade50,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: Colors.blueGrey.shade200, width: 0.8),
                            ),
                            child: Text(
                              'Score: $severityScore/10',
                              style: TextStyle(
                                color: Colors.blueGrey.shade800,
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                          ),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                          decoration: BoxDecoration(
                            color: tierColor.withOpacity(0.12),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: tierColor.withOpacity(0.3), width: 1),
                          ),
                          child: Text(
                            tier,
                            style: TextStyle(
                              color: tierColor,
                              fontSize: 11,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      icon: const Icon(Icons.close, color: Color(0xFF0A2540), size: 20),
                      onPressed: () => Navigator.pop(ctx),
                      splashRadius: 20,
                    ),
                  ],
                ),
              ),
              const Divider(height: 16),

              // Scrollable Body
              Flexible(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
                  children: [
                    // 1. Reported Symptoms
                    _buildSectionContainer(
                      title: 'Reported Symptoms',
                      icon: Icons.chat_bubble_outline,
                      iconColor: const Color(0xFF0066FF),
                      child: Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF1F5F9),
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(color: const Color(0xFFE2E8F0)),
                        ),
                        child: Text(
                          '"${log['symptoms'] ?? ''}"',
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            fontStyle: FontStyle.italic,
                            color: Color(0xFF0A2540),
                            height: 1.4,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),

                    // 2. Full AI Diagnosis
                    _buildSectionContainer(
                      title: 'AI Clinical Assessment',
                      icon: Icons.health_and_safety_outlined,
                      iconColor: const Color(0xFF0052CC),
                      child: Text(
                        log['ai_response']?.toString() ?? 'No assessment recorded.',
                        style: TextStyle(
                          fontSize: 14,
                          color: Colors.grey.shade800,
                          height: 1.5,
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),

                    // 3. OTC Medications
                    _buildRecommendationCard(
                      title: 'Over-the-Counter Medications',
                      icon: Icons.medication_liquid_outlined,
                      iconColor: const Color(0xFF2563EB),
                      items: otcMeds,
                      emptyMessage: 'No specific OTC medications advised for this entry.',
                      badgeColor: const Color(0xFFDBEAFE),
                      itemIcon: Icons.circle,
                      itemIconColor: const Color(0xFF2563EB),
                    ),
                    const SizedBox(height: 16),

                    // 4. Foods to Eat
                    _buildRecommendationCard(
                      title: 'Recommended Foods & Hydration',
                      icon: Icons.restaurant_outlined,
                      iconColor: const Color(0xFF16A34A),
                      items: foodsToEat,
                      emptyMessage: 'No specific food recommendations recorded.',
                      badgeColor: const Color(0xFFDCFCE7),
                      itemIcon: Icons.check_circle_outline,
                      itemIconColor: const Color(0xFF16A34A),
                    ),
                    const SizedBox(height: 16),

                    // 5. Foods to Avoid
                    _buildRecommendationCard(
                      title: 'Foods & Drinks to Avoid',
                      icon: Icons.no_food_outlined,
                      iconColor: const Color(0xFFDC2626),
                      items: foodsToAvoid,
                      emptyMessage: 'No dietary restrictions recorded.',
                      badgeColor: const Color(0xFFFEE2E2),
                      itemIcon: Icons.remove_circle_outline,
                      itemIconColor: const Color(0xFFDC2626),
                    ),
                    const SizedBox(height: 16),

                    // 6. Lifestyle & Home Care
                    _buildRecommendationCard(
                      title: 'Lifestyle & Home Care Tips',
                      icon: Icons.self_improvement_outlined,
                      iconColor: const Color(0xFFD97706),
                      items: lifestyleChanges,
                      emptyMessage: 'General rest and self-monitoring advised.',
                      badgeColor: const Color(0xFFFEF3C7),
                      itemIcon: Icons.lightbulb_outline,
                      itemIconColor: const Color(0xFFD97706),
                    ),
                  ],
                ),
              ),
              Container(
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
                decoration: const BoxDecoration(
                  color: Colors.white,
                  border: Border(
                    top: BorderSide(color: Color(0xFFE2E8F0)),
                  ),
                ),
                child: SafeArea(
                  top: false,
                  child: SizedBox(
                    width: double.infinity,
                    child: ElevatedButton.icon(
                      onPressed: (isDownloadingPdf || logId == null)
                          ? null
                          : () async {
                              setModalState(() => isDownloadingPdf = true);
                              await _downloadMedicalReport(logId);
                              if (modalCtx.mounted) {
                                setModalState(() => isDownloadingPdf = false);
                              }
                            },
                      icon: isDownloadingPdf
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(color: Colors.white, strokeWidth: 2),
                            )
                          : const Icon(Icons.picture_as_pdf_rounded, size: 20),
                      label: Text(
                        isDownloadingPdf ? 'Generating PDF...' : 'Download Prescription PDF',
                        style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                      ),
                      style: ElevatedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        backgroundColor: const Color(0xFF0A2540),
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
          },
        );
      },
    );
  }

  Widget _buildSectionContainer({
    required String title,
    required IconData icon,
    required Color iconColor,
    required Widget child,
  }) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.02),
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
              Icon(icon, size: 18, color: iconColor),
              const SizedBox(width: 8),
              Text(
                title,
                style: const TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF0A2540),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }

  Widget _buildRecommendationCard({
    required String title,
    required IconData icon,
    required Color iconColor,
    required List<String> items,
    required String emptyMessage,
    required Color badgeColor,
    required IconData itemIcon,
    required Color itemIconColor,
  }) {
    final hasItems = items.isNotEmpty;

    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFFE2E8F0)),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.02),
            blurRadius: 6,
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
              Expanded(
                child: Row(
                  children: [
                    Icon(icon, size: 18, color: iconColor),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        title,
                        style: const TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF0A2540),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              if (hasItems)
                Container(
                  margin: const EdgeInsets.only(left: 8),
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: badgeColor,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    '${items.length}',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.bold,
                      color: iconColor,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          if (hasItems)
            Column(
              children: items.map((item) {
                return Padding(
                  padding: const EdgeInsets.only(bottom: 8.0),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 3.0),
                        child: Icon(itemIcon, size: 14, color: itemIconColor),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          item,
                          style: TextStyle(
                            fontSize: 13.5,
                            color: Colors.grey.shade800,
                            height: 1.35,
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              }).toList(),
            )
          else
            Text(
              emptyMessage,
              style: TextStyle(
                fontSize: 13,
                fontStyle: FontStyle.italic,
                color: Colors.grey.shade500,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildEmptyState() {
    return RefreshIndicator(
      onRefresh: _fetchHistory,
      color: const Color(0xFF0052CC),
      child: ResponsiveCenter(
        maxWidth: 600,
        child: LayoutBuilder(
          builder: (context, constraints) {
            return SingleChildScrollView(
              physics: const AlwaysScrollableScrollPhysics(),
              child: ConstrainedBox(
                constraints: BoxConstraints(minHeight: constraints.maxHeight),
                child: Center(
                  child: Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: Responsive.horizontalPadding(context),
                      vertical: 32.0,
                    ),
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        MedicalHistoryEmptyIllustration(
                          size: Responsive.isCompact(context) ? 175 : 210,
                        ),
                      const SizedBox(height: 28),
                      const Text(
                        'History is empty',
                        style: TextStyle(
                          fontSize: 24,
                          fontWeight: FontWeight.w800,
                          color: Color(0xFF0A2540),
                          letterSpacing: -0.5,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16.0),
                        child: Text(
                          'Please check your symptoms to start\nrecording your medical history',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 14.5,
                            color: Colors.grey.shade600,
                            height: 1.45,
                            fontWeight: FontWeight.w400,
                          ),
                        ),
                      ),
                      const SizedBox(height: 34),
                      SizedBox(
                        width: 220,
                        height: 52,
                        child: ElevatedButton(
                          onPressed: () {
                            Navigator.push(
                              context,
                              MaterialPageRoute(builder: (context) => const ChatScreen()),
                            ).then((_) => _fetchHistory());
                          },
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF0052CC),
                            foregroundColor: Colors.white,
                            elevation: 8,
                            shadowColor: const Color(0xFF0052CC).withValues(alpha: 0.4),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(26),
                            ),
                          ),
                          child: const Text(
                            'Check Symptoms',
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              color: Colors.white,
                              letterSpacing: 0.3,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF5F8FC),
      appBar: AppBar(
        title: const Text('Medical History', style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF0A2540))),
        backgroundColor: const Color(0xFFF5F8FC),
        elevation: 0,
        iconTheme: const IconThemeData(color: Color(0xFF0A2540)),
      ),
      body: _isLoading
          ? const MedicalHistorySkeleton()
          : _historyLogs.isEmpty
              ? _buildEmptyState()
              : ResponsiveCenter(
                  maxWidth: 720,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                    // --- THE UX LEGEND ---
                    Container(
                      margin: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                      decoration: BoxDecoration(
                        color: Colors.white,
                        borderRadius: BorderRadius.circular(12),
                        boxShadow: [
                          BoxShadow(color: Colors.black.withOpacity(0.04), blurRadius: 10, offset: const Offset(0, 4))
                        ],
                      ),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          _buildLegendItem('GREEN', 'Self-Care', Colors.green.shade600),
                          _buildLegendItem('YELLOW', 'Consultation', Colors.amber.shade600),
                          _buildLegendItem('RED', 'Urgent/ER', Colors.red.shade600),
                        ],
                      ),
                    ),
                    // -------------------------

                    // The History List
                    Expanded(
                      child: ListView.builder(
                        padding: const EdgeInsets.all(16),
                        itemCount: _historyLogs.length,
                        itemBuilder: (context, index) {
                          final log = Map<String, dynamic>.from(_historyLogs[index]);
                          final tier = (log['triage_tier'] ?? 'GREEN').toString();

                          return Container(
                            margin: const EdgeInsets.only(bottom: 16),
                            decoration: BoxDecoration(
                              color: Colors.white,
                              borderRadius: BorderRadius.circular(16),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withOpacity(0.04),
                                  blurRadius: 10,
                                  offset: const Offset(0, 4),
                                )
                              ],
                            ),
                            child: Material(
                              color: Colors.transparent,
                              borderRadius: BorderRadius.circular(16),
                              child: InkWell(
                                borderRadius: BorderRadius.circular(16),
                                onLongPress: () => _confirmDeleteLog(log, index),
                                child: Padding(
                                  padding: const EdgeInsets.all(20),
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                                        children: [
                                          Text(
                                            _formatHistoryTimestamp(log),
                                            style: TextStyle(
                                              color: Colors.grey.shade600,
                                              fontSize: 12,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                          Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Container(
                                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                                                decoration: BoxDecoration(
                                                  color: _getTierColor(tier).withOpacity(0.1),
                                                  borderRadius: BorderRadius.circular(20),
                                                ),
                                                child: Text(
                                                  tier,
                                                  style: TextStyle(
                                                    color: _getTierColor(tier),
                                                    fontSize: 12,
                                                    fontWeight: FontWeight.bold,
                                                  ),
                                                ),
                                              ),
                                              const SizedBox(width: 8),
                                              GestureDetector(
                                                onTap: () => _confirmDeleteLog(log, index),
                                                child: Container(
                                                  padding: const EdgeInsets.all(4),
                                                  decoration: BoxDecoration(
                                                    color: Colors.grey.shade100,
                                                    shape: BoxShape.circle,
                                                  ),
                                                  child: const Icon(
                                                    Icons.delete_outline_rounded,
                                                    size: 16,
                                                    color: Color(0xFF94A3B8),
                                                  ),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ],
                                      ),
                                      const Divider(height: 24),
                                      const Text('Reported Symptom:', style: TextStyle(fontSize: 12, color: Colors.grey)),
                                      const SizedBox(height: 4),
                                      Text(
                                        '"${log['symptoms'] ?? ''}"',
                                        style: const TextStyle(
                                          fontSize: 15,
                                          fontWeight: FontWeight.bold,
                                          color: Color(0xFF0A2540),
                                          fontStyle: FontStyle.italic,
                                        ),
                                      ),
                                      const SizedBox(height: 16),
                                      const Text('AI Diagnosis:', style: TextStyle(fontSize: 12, color: Colors.grey)),
                                      const SizedBox(height: 4),
                                      Text(
                                        log['ai_response']?.toString() ?? '',
                                        style: TextStyle(
                                          fontSize: 14,
                                          color: Colors.grey.shade800,
                                          height: 1.4,
                                        ),
                                        maxLines: 4,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      const SizedBox(height: 14),

                                      // View Full Chat Details Button
                                      InkWell(
                                        onTap: () => _showFullDetailsModal(context, log),
                                        borderRadius: BorderRadius.circular(10),
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 14),
                                          decoration: BoxDecoration(
                                            color: const Color(0xFFF1F5F9),
                                            borderRadius: BorderRadius.circular(10),
                                            border: Border.all(color: const Color(0xFFE2E8F0)),
                                          ),
                                          child: Row(
                                            mainAxisAlignment: MainAxisAlignment.center,
                                            children: const [
                                              Icon(Icons.medical_information_outlined, size: 16, color: Color(0xFF0052CC)),
                                              SizedBox(width: 8),
                                              Expanded(
                                                child: Text(
                                                  'View Full Details (OTC, Diet & Lifestyle)',
                                                  style: TextStyle(
                                                    fontSize: 12.5,
                                                    fontWeight: FontWeight.bold,
                                                    color: Color(0xFF0052CC),
                                                  ),
                                                  textAlign: TextAlign.center,
                                                  maxLines: 1,
                                                  overflow: TextOverflow.ellipsis,
                                                ),
                                              ),
                                              SizedBox(width: 4),
                                              Icon(Icons.chevron_right, size: 16, color: Color(0xFF0052CC)),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
    );
  }
}

// ---------------------------------------------------------------------------
// Medical History Empty State Illustration (Custom Vector Art)
// ---------------------------------------------------------------------------
class MedicalHistoryEmptyIllustration extends StatelessWidget {
  final double size;
  const MedicalHistoryEmptyIllustration({super.key, this.size = 210});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _MedicalEmptyPainter(),
      ),
    );
  }
}

class _MedicalEmptyPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / 200.0;
    canvas.save();
    canvas.scale(scale, scale);

    final darkOutline = Paint()
      ..color = const Color(0xFF0A2540)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.8
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final primaryBlueFill = Paint()
      ..color = const Color(0xFF0052CC)
      ..style = PaintingStyle.fill;

    final softBlueFill = Paint()
      ..color = const Color(0xFF60A5FA)
      ..style = PaintingStyle.fill;

    final cyanAccentFill = Paint()
      ..color = const Color(0xFF38BDF8)
      ..style = PaintingStyle.fill;

    final lightGreyFill = Paint()
      ..color = const Color(0xFFE2E8F0)
      ..style = PaintingStyle.fill;

    final whiteFill = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.fill;

    // 1. Ground baseline
    const baselineY = 172.0;
    canvas.drawLine(const Offset(32, baselineY), const Offset(168, baselineY), darkOutline);

    // 2. Wheels / Stand under clipboard
    canvas.drawCircle(const Offset(68, baselineY - 4), 6.5, softBlueFill);
    canvas.drawCircle(const Offset(68, baselineY - 4), 6.5, darkOutline);
    canvas.drawCircle(const Offset(132, baselineY - 4), 6.5, softBlueFill);
    canvas.drawCircle(const Offset(132, baselineY - 4), 6.5, darkOutline);

    // 3. Main Medical Clipboard Body (Medical Sky Blue)
    final boardRect = RRect.fromRectAndRadius(
      const Rect.fromLTWH(50, 48, 100, 114),
      const Radius.circular(16),
    );
    canvas.drawRRect(boardRect, softBlueFill);
    canvas.drawRRect(boardRect, darkOutline);

    // 4. White Medical Record Paper Sheet
    final paperRect = RRect.fromRectAndRadius(
      const Rect.fromLTWH(62, 62, 76, 92),
      const Radius.circular(10),
    );
    canvas.drawRRect(paperRect, whiteFill);
    final paperBorder = Paint()
      ..color = const Color(0xFFCBD5E1)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8;
    canvas.drawRRect(paperRect, paperBorder);

    // Medical Cross Icon at top left of paper
    final crossPaint = Paint()
      ..color = const Color(0xFF0052CC)
      ..style = PaintingStyle.fill;
    canvas.drawRRect(
      RRect.fromRectAndRadius(const Rect.fromLTWH(71, 74, 12, 4), const Radius.circular(2)),
      crossPaint,
    );
    canvas.drawRRect(
      RRect.fromRectAndRadius(const Rect.fromLTWH(75, 70, 4, 12), const Radius.circular(2)),
      crossPaint,
    );

    // Document header line
    final docHeaderPaint = Paint()
      ..color = const Color(0xFF94A3B8)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(const Offset(89, 76), const Offset(126, 76), docHeaderPaint);

    // Document content placeholder lines
    final docLinePaint = Paint()
      ..color = const Color(0xFFE2E8F0)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(const Offset(72, 94), const Offset(126, 94), docLinePaint);
    canvas.drawLine(const Offset(72, 106), const Offset(126, 106), docLinePaint);
    canvas.drawLine(const Offset(72, 118), const Offset(118, 118), docLinePaint);
    canvas.drawLine(const Offset(72, 130), const Offset(102, 130), docLinePaint);

    // 5. Metallic Clip on top of clipboard
    final clipRect = RRect.fromRectAndRadius(
      const Rect.fromLTWH(76, 40, 48, 16),
      const Radius.circular(6),
    );
    canvas.drawRRect(clipRect, lightGreyFill);
    canvas.drawRRect(clipRect, darkOutline);

    final clipHole = RRect.fromRectAndRadius(
      const Rect.fromLTWH(88, 44, 24, 6),
      const Radius.circular(3),
    );
    canvas.drawRRect(clipHole, whiteFill);
    canvas.drawRRect(
      clipHole,
      Paint()
        ..color = const Color(0xFF0A2540)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8,
    );

    // 6. Royal Blue "0" Badge (sitting on top-right of clipboard)
    const badgeCenter = Offset(144, 48);
    const badgeRadius = 21.0;
    canvas.drawCircle(badgeCenter, badgeRadius, primaryBlueFill);
    canvas.drawCircle(badgeCenter, badgeRadius, darkOutline);

    // Draw white "0" inside badge
    final textPainter = TextPainter(
      text: const TextSpan(
        text: '0',
        style: TextStyle(
          color: Colors.white,
          fontSize: 22,
          fontWeight: FontWeight.w900,
        ),
      ),
      textDirection: TextDirection.ltr,
    );
    textPainter.layout();
    textPainter.paint(
      canvas,
      Offset(badgeCenter.dx - (textPainter.width / 2), badgeCenter.dy - (textPainter.height / 2)),
    );

    // 7. Floating Geometric Accents in Blue & Slate
    // Shape A: Floating tilted rounded square (top-left)
    canvas.save();
    canvas.translate(50, 22);
    canvas.rotate(-0.28);
    final squareRect = RRect.fromRectAndRadius(
      const Rect.fromLTWH(-12, -12, 24, 24),
      const Radius.circular(6),
    );
    canvas.drawRRect(squareRect, lightGreyFill);
    canvas.drawRRect(squareRect, darkOutline);
    canvas.restore();

    // Shape B: Floating tilted cyan triangle (top-center)
    canvas.save();
    canvas.translate(102, 16);
    canvas.rotate(0.18);
    final triPath = Path()
      ..moveTo(0, -11)
      ..lineTo(11, 9)
      ..lineTo(-11, 9)
      ..close();
    canvas.drawPath(triPath, cyanAccentFill);
    canvas.drawPath(triPath, darkOutline);
    canvas.restore();

    // Shape C: Floating tilted sky-blue accent (top-right)
    canvas.save();
    canvas.translate(166, 32);
    canvas.rotate(0.45);
    final tri2Path = Path()
      ..moveTo(0, -9)
      ..lineTo(9, 8)
      ..lineTo(-9, 8)
      ..close();
    canvas.drawPath(tri2Path, softBlueFill);
    canvas.drawPath(tri2Path, darkOutline);
    canvas.restore();

    // Shape D: Small medical sparkle / plus on left
    final plusPaint = Paint()
      ..color = const Color(0xFF0052CC)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(const Offset(32, 76), const Offset(40, 76), plusPaint);
    canvas.drawLine(const Offset(36, 72), const Offset(36, 80), plusPaint);

    // Shape E: Small decorative circle on right
    canvas.drawCircle(const Offset(170, 84), 4.5, cyanAccentFill);
    canvas.drawCircle(const Offset(170, 84), 4.5, darkOutline);

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}