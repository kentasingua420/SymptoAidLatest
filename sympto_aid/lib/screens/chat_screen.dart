import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../constants.dart';
import '../models/chat_message.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:speech_to_text/speech_to_text.dart' as stt;
import '../services/offline_symptom_service.dart';
import '../services/medication_safety_service.dart';
import '../services/notification_service.dart';
import '../utils/responsive.dart';
import '../utils/app_toast.dart';
import 'medical_profile_screen.dart';
import 'health_progress_screen.dart';
import '../widgets/nearby_care_sheet.dart';

class ChatScreen extends StatefulWidget {
  final int initialTab;
  const ChatScreen({super.key, this.initialTab = 0});
  @override
  State<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends State<ChatScreen> {
  final TextEditingController _textController = TextEditingController();
  final FocusNode _focusNode = FocusNode();
  List<Map<String, dynamic>> _symptomSuggestions = [];
  bool _suppressSuggestions = false;

  final stt.SpeechToText _speech = stt.SpeechToText();
  bool _isListening = false;
  bool _speechEnabled = false;

  int _selectedChatTab = 0; // 0 = For Myself, 1 = For Dependent / Family
  final List<ChatMessage> _selfMessages = [];
  final List<ChatMessage> _dependentMessages = [];
  List<ChatMessage> get _messages => _selectedChatTab == 0 ? _selfMessages : _dependentMessages; 
  bool _isLoading = false; 
  bool _isCancelled = false;
  http.Client? _activeStreamClient;
  ChatMessage? _activeAiMessage;
  int _activeRequestId = 0;
  final Map<int, dynamic> _quickReplyAnswers = {};
  final Map<int, TextEditingController> _otherControllers = {};
  final Set<int> _otherSelectedQuestions = {};
  bool _quickReplyDismissed = false;

  TextEditingController _getOtherController(int qId) {
    return _otherControllers.putIfAbsent(qId, () => TextEditingController());
  }

  bool _isNoneOption(String opt) {
    final lower = opt.toLowerCase().trim();
    return lower.startsWith('none') || lower.startsWith('wala');
  }

  bool _isMultiSelectQuestion(Map<String, dynamic> q) {
    final type = (q['type'] as String? ?? '').toLowerCase().trim();
    if (type == 'multi_select' || type == 'multiselect' || type == 'checkbox') {
      return true;
    }
    final text = (q['question_text'] as String? ?? q['question'] as String? ?? '').toLowerCase();
    return text.contains('accompanying symptom') ||
        text.contains('other symptom') ||
        text.contains('associated symptom') ||
        text.contains('select all') ||
        text.contains('iba pang sintomas') ||
        text.contains('ubang sintomas');
  }

  void _selectStandardOption(int qId, String opt) {
    setState(() {
      _otherSelectedQuestions.remove(qId);
      if (_quickReplyAnswers[qId] == opt) {
        _quickReplyAnswers[qId] = null;
      } else {
        _quickReplyAnswers[qId] = opt;
      }
    });
  }

  void _toggleMultiOption(int qId, String opt) {
    setState(() {
      final raw = _quickReplyAnswers[qId];
      final List<String> selected = raw is List
          ? List<String>.from(raw.map((e) => e.toString()))
          : <String>[];

      if (_isNoneOption(opt)) {
        if (selected.contains(opt)) {
          selected.remove(opt);
        } else {
          selected
            ..clear()
            ..add(opt);
          _otherSelectedQuestions.remove(qId);
        }
      } else {
        selected.removeWhere(_isNoneOption);
        if (selected.contains(opt)) {
          selected.remove(opt);
        } else {
          selected.add(opt);
        }
      }
      _quickReplyAnswers[qId] = selected;
    });
  }

  void _toggleOther(int qId, {bool isMulti = false}) {
    setState(() {
      if (isMulti) {
        if (_otherSelectedQuestions.contains(qId)) {
          _otherSelectedQuestions.remove(qId);
        } else {
          _otherSelectedQuestions.add(qId);
          final raw = _quickReplyAnswers[qId];
          if (raw is List) {
            final List<String> selected = List<String>.from(raw.map((e) => e.toString()));
            selected.removeWhere(_isNoneOption);
            _quickReplyAnswers[qId] = selected;
          }
        }
        return;
      }
      if (_otherSelectedQuestions.contains(qId)) {
        _otherSelectedQuestions.remove(qId);
        _quickReplyAnswers[qId] = null;
      } else {
        _otherSelectedQuestions.add(qId);
        final text = _getOtherController(qId).text.trim();
        _quickReplyAnswers[qId] = text.isNotEmpty ? "Other: $text" : "Other";
      }
    });
  }

  String _selectedLanguage = 'Auto Detect';
  final List<String> _languages = ['Auto Detect', 'English', 'Tagalog', 'Bisaya', 'Taglish (Tagalog & English)', 'EngBis (English & Bisaya)'];

  final String _aiMode = 'deep'; // Deep Clinical Mode (thorough reasoning)

  bool _isOffline = false;
  Timer? _offlineLibrarySyncTimer;
  Map<String, dynamic>? _activeDependent;
  Map<String, dynamic>? _rememberedDependent;

  int _dailyLimit = 20;
  int _usedToday = 0;
  int _remainingToday = 20;
  int _usagePercentage = 100;
  bool _isUsageBannerCollapsed = true;
  bool _isDependentBannerCollapsed = false;
  bool _isOfflineBannerCollapsed = false;

  @override
  void initState() {
    super.initState();
    _selectedChatTab = widget.initialTab;
    _textController.addListener(_onTextChanged);
    _loadMessages();
    _loadCachedDailyUsage();
    _initConnectivity();
    _fetchDailyUsage();
    _initSpeech();
    _loadRememberedDependent();

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _loadRememberedDependent();
      if (_selectedChatTab == 1 && _activeDependent == null && mounted) {
        _showDependentProfileSheet();
      }
      final prefs = await SharedPreferences.getInstance();
      final userId = prefs.getInt('user_id');
      if (userId != null) {
        final isComplete = prefs.getBool('has_completed_medical_profile_$userId') ?? false;
        if (!isComplete && mounted) {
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
      }
    });
  }

  @override
  void dispose() {
    _offlineLibrarySyncTimer?.cancel();
    if (_isListening) {
      _speech.stop();
    }
    _textController.removeListener(_onTextChanged);
    _textController.dispose();
    _focusNode.dispose();
    for (final c in _otherControllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _initSpeech() async {
    try {
      final available = await _speech.initialize(
        onStatus: (status) {
          if (status == 'done' || status == 'notListening') {
            if (mounted) setState(() => _isListening = false);
          }
        },
        onError: (errorNotification) {
          if (mounted) setState(() => _isListening = false);
        },
      );
      if (mounted) {
        setState(() {
          _speechEnabled = available;
        });
      }
    } catch (_) {
      if (mounted) setState(() => _speechEnabled = false);
    }
  }

  Future<void> _toggleListening() async {
    if (_isListening) {
      await _speech.stop();
      if (mounted) setState(() => _isListening = false);
      return;
    }

    if (!_speechEnabled) {
      await _initSpeech();
      if (!_speechEnabled) {
        if (mounted) {
          AppToast.showError(
            context,
            title: 'Microphone Error',
            message: 'Microphone permission or speech recognition is not available.',
          );
        }
        return;
      }
    }

    String targetLocale = 'en_US';
    try {
      final locales = await _speech.locales();
      if (_selectedLanguage == 'Tagalog' || _selectedLanguage.contains('Taglish')) {
        final match = locales.where((l) => l.localeId.toLowerCase().startsWith('fil') || l.localeId.toLowerCase().startsWith('tl')).toList();
        if (match.isNotEmpty) targetLocale = match.first.localeId;
      } else {
        final match = locales.where((l) => l.localeId.toLowerCase().startsWith('en_ph') || l.localeId.toLowerCase().startsWith('en')).toList();
        if (match.isNotEmpty) targetLocale = match.first.localeId;
      }
    } catch (_) {}

    final initialText = _textController.text;
    final prefix = initialText.trim().isNotEmpty ? '${initialText.trim()} ' : '';

    setState(() => _isListening = true);

    try {
      await _speech.listen(
        onResult: (result) {
          if (mounted) {
            setState(() {
              _textController.text = '$prefix${result.recognizedWords}';
              _textController.selection = TextSelection.fromPosition(
                TextPosition(offset: _textController.text.length),
              );
            });
          }
        },
        listenOptions: stt.SpeechListenOptions(
          partialResults: true,
          cancelOnError: true,
          listenMode: stt.ListenMode.dictation,
          localeId: targetLocale,
          listenFor: const Duration(seconds: 30),
          pauseFor: const Duration(seconds: 4),
        ),
      );
    } catch (_) {
      if (mounted) setState(() => _isListening = false);
    }
  }

  void _onTextChanged() {
    if (_suppressSuggestions) {
      _suppressSuggestions = false;
      if (mounted && _symptomSuggestions.isNotEmpty) {
        setState(() {
          _symptomSuggestions = [];
        });
      }
      return;
    }

    final matches = OfflineSymptomService.getSuggestionsForQuery(_textController.text);
    if (mounted) {
      setState(() {
        _symptomSuggestions = matches;
      });
    }
  }

  void _applySymptomSuggestion(Map<String, dynamic> item) {
    final current = _textController.text;
    final lower = current.toLowerCase().trim();

    final english = (item['english'] as String? ?? '').trim();
    final tagalog = (item['tagalog'] as String? ?? '').trim();
    final id = item['id'] as String? ?? '';

    // Check if user is typing in Tagalog
    final isTagalog = lower.startsWith('may') ||
        lower.startsWith('meron') ||
        lower.startsWith('nakakaramdam') ||
        lower.startsWith('pakiramdam') ||
        lower.startsWith('sakit ng') ||
        lower.startsWith('masakit') ||
        lower.startsWith('sumasakit');

    String chosenNoun = english;
    if (isTagalog && tagalog.isNotEmpty) {
      chosenNoun = tagalog;
    }

    String englishNoun = english.toLowerCase();
    if (id == 'colds') englishNoun = 'cold';

    String newText = '';

    // Check if input has continuation conjunction (e.g. "I have a fever and ")
    final conjunctions = [' and ', ' at ', ', ', '; '];
    String? matchedConj;
    int lastConjIdx = -1;
    for (final conj in conjunctions) {
      final idx = current.toLowerCase().lastIndexOf(conj);
      if (idx > lastConjIdx) {
        lastConjIdx = idx;
        matchedConj = conj;
      }
    }

    if (lastConjIdx != -1 && matchedConj != null) {
      final base = current.substring(0, lastConjIdx + matchedConj.length);
      final noun = (isTagalog && tagalog.isNotEmpty) ? tagalog.toLowerCase() : englishNoun;
      newText = '$base$noun';
    } else {
      const prefixes = [
        'i feel like i have a',
        'i feel like i have',
        'pakiramdam ko may',
        'nakakaramdam ng',
        'i am feeling a',
        'i am feeling',
        "i'm feeling a",
        "i'm feeling",
        'im feeling a',
        'im feeling',
        'mayroon akong',
        'mayroon akung',
        'meron akong',
        'meron akung',
        'sumasakit ang',
        'experiencing a',
        'experiencing',
        'suffering from',
        'masakit ang',
        'having an',
        'i have an',
        'having a',
        'i have a',
        'sakit ng',
        'pakiramdam ko',
        'nakakaramdam',
        'sumasakit',
        'mayroon',
        'masakit',
        'having',
        'i feel',
        'i have',
        'meron',
        'may',
      ];

      String? matchedPrefix;
      for (final p in prefixes) {
        if (lower == p || lower.startsWith('$p ')) {
          matchedPrefix = p;
          break;
        }
      }

      if (matchedPrefix != null) {
        final pLower = matchedPrefix.toLowerCase();
        if (pLower == 'i have' || pLower == 'having') {
          newText = 'I have a $englishNoun';
        } else if (pLower == 'i have a' || pLower == 'i have an' || pLower == 'having a' || pLower == 'having an') {
          newText = 'I have a $englishNoun';
        } else if (pLower == 'i feel' || pLower == 'i am feeling' || pLower == 'im feeling' || pLower == "i'm feeling") {
          newText = 'I feel like I have a $englishNoun';
        } else if (pLower == 'may' || pLower == 'meron' || pLower == 'mayroon') {
          newText = '${current.trim()} ${tagalog.isNotEmpty ? tagalog.toLowerCase() : englishNoun}';
        } else if (pLower == 'meron akong' || pLower == 'mayroon akong') {
          newText = '${current.trim()} ${tagalog.isNotEmpty ? tagalog.toLowerCase() : englishNoun}';
        } else if (pLower == 'sakit ng' || pLower == 'masakit ang' || pLower == 'sumasakit ang') {
          if (tagalog.toLowerCase().startsWith('sakit ng ')) {
            final specificPart = tagalog.substring('sakit ng '.length).toLowerCase();
            newText = '${current.trim()} $specificPart';
          } else {
            newText = '${current.trim()} ${tagalog.isNotEmpty ? tagalog.toLowerCase() : englishNoun}';
          }
        } else {
          newText = '${current.trim()} ${isTagalog && tagalog.isNotEmpty ? tagalog.toLowerCase() : englishNoun}';
        }
      } else if (current.trim().isEmpty) {
        newText = 'I have a $englishNoun';
      } else {
        final tokens = current.split(' ');
        if (tokens.isNotEmpty) {
          tokens.removeLast();
          if (tokens.isEmpty) {
            newText = chosenNoun.isNotEmpty ? '${chosenNoun[0].toUpperCase()}${chosenNoun.substring(1)}' : chosenNoun;
          } else {
            newText = '${tokens.join(' ')} ${isTagalog && tagalog.isNotEmpty ? tagalog.toLowerCase() : englishNoun}';
          }
        } else {
          newText = chosenNoun;
        }
      }
    }

    _suppressSuggestions = true;
    _textController.text = newText;
    _textController.selection = TextSelection.fromPosition(TextPosition(offset: _textController.text.length));
    _focusNode.requestFocus();
    setState(() {
      _symptomSuggestions = [];
    });
  }

  Future<void> _initConnectivity() async {
    // Load cached offline symptoms from storage
    await OfflineSymptomService.loadCachedLibrary();

    final online = await OfflineSymptomService.isOnline();
    if (mounted) setState(() => _isOffline = !online);

    // Fetch any newly published or updated offline symptoms from the server
    OfflineSymptomService.syncLibrary(backendUrl);

    // Periodically sync offline library while online so Admin edits reflect immediately
    _offlineLibrarySyncTimer?.cancel();
    _offlineLibrarySyncTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (mounted && !_isOffline) {
        OfflineSymptomService.syncLibrary(backendUrl);
      }
    });

    // Listen for connectivity changes
    OfflineSymptomService.onConnectivityChanged.listen((results) async {
      final nowOnline = results.any((r) =>
          r == ConnectivityResult.mobile ||
          r == ConnectivityResult.wifi ||
          r == ConnectivityResult.ethernet);
      if (mounted) {
        final wasOffline = _isOffline;
        setState(() {
          _isOffline = !nowOnline;
          if (!wasOffline && !nowOnline) {
            _isOfflineBannerCollapsed = false;
          }
        });
        // When coming back online, sync the offline queue & refresh offline library
        if (wasOffline && nowOnline) {
          _syncOfflineQueue();
          OfflineSymptomService.syncLibrary(backendUrl);
        }
      }
    });
  }

  Future<void> _syncOfflineQueue() async {
    final queue = await OfflineSymptomService.getPendingQueue();
    if (queue.isEmpty) return;

    if (mounted) {
      AppToast.showInfo(
        context,
        title: 'Syncing',
        message: 'Syncing offline consultations...',
      );
    }

    int synced = 0;
    for (final item in queue) {
      try {
        final res = await http.post(
          Uri.parse('$backendUrl/api/save-offline-log'),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode(item),
        );
        if (res.statusCode == 200) synced++;
      } catch (_) {
        // Will retry next time connectivity restores
      }
    }

    if (synced == queue.length) {
      await OfflineSymptomService.clearQueue();
      if (mounted) {
        AppToast.showSuccess(
          context,
          title: 'Synced to AI Memory',
          message: '$synced offline check(s) synced to AI memory!',
        );
      }
    }
  }

  Future<void> _loadCachedDailyUsage() async {
    final prefs = await SharedPreferences.getInstance();
    final int userId = prefs.getInt('user_id') ?? 0;
    if (mounted) {
      setState(() {
        _isUsageBannerCollapsed = true;
        _isDependentBannerCollapsed = prefs.getBool('is_dep_banner_collapsed_$userId') ?? false;
      });
    }

    final todayStr = DateTime.now().toIso8601String().substring(0, 10);
    final savedDate = prefs.getString('daily_usage_date_$userId');
    if (savedDate == todayStr && mounted) {
      setState(() {
        _dailyLimit = prefs.getInt('daily_usage_limit_$userId') ?? 20;
        _usedToday = prefs.getInt('daily_usage_used_$userId') ?? 0;
        _remainingToday = prefs.getInt('daily_usage_remaining_$userId') ?? 20;
        _usagePercentage = prefs.getInt('daily_usage_pct_$userId') ?? 100;
      });
    }
  }

  Future<void> _saveCachedDailyUsage(int limit, int used, int remaining, int pct) async {
    final prefs = await SharedPreferences.getInstance();
    final int userId = prefs.getInt('user_id') ?? 0;
    final todayStr = DateTime.now().toIso8601String().substring(0, 10);
    await prefs.setString('daily_usage_date_$userId', todayStr);
    await prefs.setInt('daily_usage_limit_$userId', limit);
    await prefs.setInt('daily_usage_used_$userId', used);
    await prefs.setInt('daily_usage_remaining_$userId', remaining);
    await prefs.setInt('daily_usage_pct_$userId', pct);
  }

  Future<void> _toggleUsageBanner() async {
    final prefs = await SharedPreferences.getInstance();
    final int userId = prefs.getInt('user_id') ?? 0;
    setState(() {
      _isUsageBannerCollapsed = !_isUsageBannerCollapsed;
    });
    await prefs.setBool('is_usage_banner_collapsed_$userId', _isUsageBannerCollapsed);
  }

  Future<void> _toggleDependentBanner() async {
    final prefs = await SharedPreferences.getInstance();
    final int userId = prefs.getInt('user_id') ?? 0;
    setState(() {
      _isDependentBannerCollapsed = !_isDependentBannerCollapsed;
    });
    try {
      await prefs.setBool('is_dep_banner_collapsed_$userId', _isDependentBannerCollapsed);
    } catch (_) {}
  }

  Future<void> _fetchDailyUsage() async {
    final prefs = await SharedPreferences.getInstance();
    final int userId = prefs.getInt('user_id') ?? 0;
    if (userId == 0) return;

    try {
      final int tzOffsetMinutes = DateTime.now().timeZoneOffset.inMinutes;
      final res = await http.get(
        Uri.parse('$backendUrl/api/user/daily-usage?user_id=$userId&tz_offset_minutes=$tzOffsetMinutes'),
      ).timeout(const Duration(seconds: 15));

      if (res.statusCode == 200) {
        final dynamic rawData = jsonDecode(res.body);
        if (mounted && rawData is Map) {
          final int limit = (rawData['daily_limit'] as num?)?.toInt() ?? 20;
          final int used = (rawData['used_today'] as num?)?.toInt() ?? 0;
          final int remaining = (rawData['remaining'] as num?)?.toInt() ?? 20;
          final int pct = (rawData['percentage'] as num?)?.toInt() ?? 100;
          setState(() {
            _dailyLimit = limit;
            _usedToday = used;
            _remainingToday = remaining;
            _usagePercentage = pct;
          });
          await _saveCachedDailyUsage(limit, used, remaining, pct);
        }
      }
    } catch (_) {
      // Retain previous or cached values on network error
    }
  }

  final Map<String, bool> _syncInFlight = {'self': false, 'dependent': false};
  final Map<String, bool> _syncQueued = {'self': false, 'dependent': false};

  Future<void> _syncTabToServer(int userId, String chatTab) async {
    if (userId <= 0 || _isOffline) return;
    if (_syncInFlight[chatTab] == true) {
      _syncQueued[chatTab] = true;
      return;
    }
    _syncInFlight[chatTab] = true;
    try {
      final sourceList = chatTab == 'self' ? _selfMessages : _dependentMessages;
      final snapshot = sourceList.take(60).map((m) => m.toJson()).toList();
      await http.post(
        Uri.parse('$backendUrl/api/chat-messages/sync'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'user_id': userId,
          'chat_tab': chatTab,
          'messages': snapshot,
        }),
      ).timeout(const Duration(seconds: 8));
    } catch (_) {
      // Keep local cache; next save or open will sync cleanly
    } finally {
      _syncInFlight[chatTab] = false;
      if (_syncQueued[chatTab] == true) {
        _syncQueued[chatTab] = false;
        _syncTabToServer(userId, chatTab);
      }
    }
  }

  Future<void> _saveMessages({bool syncToServer = true}) async {
    final prefs = await SharedPreferences.getInstance();
    final int userId = prefs.getInt('user_id') ?? 0;
    final String chatTab = _selectedChatTab == 0 ? 'self' : 'dependent';
    if (_selectedChatTab == 0) {
      final String encodedData = jsonEncode(_selfMessages.map((message) => message.toJson()).toList());
      await prefs.setString('chat_history_$userId', encodedData);
    } else {
      final String encodedData = jsonEncode(_dependentMessages.map((message) => message.toJson()).toList());
      await prefs.setString('chat_history_${userId}_dependent', encodedData);
    }
    if (syncToServer && userId > 0) {
      _syncTabToServer(userId, chatTab);
    }
  }

  void _resetSelfChat({bool notify = true}) {
    final resetFn = () {
      _selfMessages.clear();
      _selfMessages.add(ChatMessage(
        text: "Hello! I'm your SymptoAid AI assistant. How can I help you today? Please describe any symptoms you are experiencing.",
        isUser: false,
        timestamp: DateTime.now(),
      ));
    };
    if (notify && mounted) {
      setState(resetFn);
    } else {
      resetFn();
    }
  }

  void _resetDependentChat({bool notify = true}) {
    final name = (_activeDependent != null && _activeDependent!['name']?.toString().trim().isNotEmpty == true)
        ? _activeDependent!['name'].toString().trim()
        : (_activeDependent?['relationship'] ?? 'your family member');
    final rel = _activeDependent?['relationship'] ?? 'Dependent';

    final resetFn = () {
      _dependentMessages.clear();
      _dependentMessages.add(ChatMessage(
        text: "Hello! I'm ready to evaluate symptoms for $name ($rel). Please describe any symptoms or changes you are noticing so I can provide safe, tailored guidance.",
        isUser: false,
        timestamp: DateTime.now(),
      ));
    };
    if (notify && mounted) {
      setState(resetFn);
    } else {
      resetFn();
    }
  }

  void _resetChat() {
    if (_selectedChatTab == 0) {
      _resetSelfChat();
    } else {
      _resetDependentChat();
    }
  }

  Future<void> _loadMessages() async {
    final prefs = await SharedPreferences.getInstance();
    final int userId = prefs.getInt('user_id') ?? 0;

    // Load Self messages
    final String? savedSelf = prefs.getString('chat_history_$userId');
    _selfMessages.clear();
    if (savedSelf != null) {
      try {
        final List<dynamic> decodedList = jsonDecode(savedSelf);
        _selfMessages.addAll(decodedList.map((json) => ChatMessage.fromJson(json)).toList());
      } catch (_) {}
    }
    if (_selfMessages.isEmpty) {
      _resetSelfChat(notify: false);
    }

    // Load Dependent messages
    final String? savedDep = prefs.getString('chat_history_${userId}_dependent');
    _dependentMessages.clear();
    if (savedDep != null) {
      try {
        final List<dynamic> decodedList = jsonDecode(savedDep);
        _dependentMessages.addAll(decodedList.map((json) => ChatMessage.fromJson(json)).toList());
      } catch (_) {}
    }
    if (_dependentMessages.isEmpty) {
      _resetDependentChat(notify: false);
    }

    if (mounted) setState(() {});

    if (userId > 0) {
      _syncChatThreadsFromServer(userId);
    }
  }

  Future<void> _reconcileTabFromServer({
    required int userId,
    required String chatTab,
    required bool serverExists,
    required List<dynamic> rawServerMsgs,
    required String? serverUpdatedAtStr,
    required SharedPreferences prefs,
  }) async {
    final List<ChatMessage> targetList = chatTab == 'self' ? _selfMessages : _dependentMessages;
    final String cacheKey = chatTab == 'self' ? 'chat_history_$userId' : 'chat_history_${userId}_dependent';

    final List<ChatMessage> serverMsgs = [];
    for (final item in rawServerMsgs) {
      if (item is Map) {
        try {
          serverMsgs.add(ChatMessage.fromJson(Map<String, dynamic>.from(item)));
        } catch (_) {}
      }
    }

    final bool localHasRealChat = targetList.any((m) => m.isUser);
    final bool serverHasRealChat = serverMsgs.any((m) => m.isUser);

    DateTime? latestTimestamp(List<ChatMessage> msgs) {
      DateTime? latest;
      for (final m in msgs) {
        if (latest == null || m.timestamp.isAfter(latest)) {
          latest = m.timestamp;
        }
      }
      return latest;
    }

    if (!localHasRealChat && serverHasRealChat) {
      targetList
        ..clear()
        ..addAll(serverMsgs);
      await prefs.setString(cacheKey, jsonEncode(targetList.map((m) => m.toJson()).toList()));
      if (!serverExists) {
        // Persist reconstructed legacy history into user_chat_threads for exact future restores
        _syncTabToServer(userId, chatTab);
      }
    } else if (localHasRealChat && !serverExists) {
      await _syncTabToServer(userId, chatTab);
    } else if (localHasRealChat && serverExists) {
      final localLatest = latestTimestamp(targetList);
      final serverLatest = latestTimestamp(serverMsgs);
      final serverUpdatedAt = serverUpdatedAtStr != null ? DateTime.tryParse(serverUpdatedAtStr)?.toLocal() : null;

      if (!serverHasRealChat && serverUpdatedAt != null && localLatest != null && serverUpdatedAt.isAfter(localLatest.add(const Duration(seconds: 2)))) {
        if (chatTab == 'self') {
          _resetSelfChat(notify: false);
        } else {
          _resetDependentChat(notify: false);
        }
        await prefs.setString(cacheKey, jsonEncode(targetList.map((m) => m.toJson()).toList()));
      } else if (serverHasRealChat && serverLatest != null && (localLatest == null || serverLatest.isAfter(localLatest.add(const Duration(seconds: 2))))) {
        targetList
          ..clear()
          ..addAll(serverMsgs);
        await prefs.setString(cacheKey, jsonEncode(targetList.map((m) => m.toJson()).toList()));
      } else if (localLatest != null && (serverLatest == null || localLatest.isAfter(serverLatest.add(const Duration(seconds: 2))))) {
        await _syncTabToServer(userId, chatTab);
      }
    }
  }

  Future<void> _syncChatThreadsFromServer(int userId) async {
    if (userId <= 0 || _isOffline) return;
    try {
      final res = await http
          .get(Uri.parse('$backendUrl/api/chat-messages/$userId'))
          .timeout(const Duration(seconds: 8));
      if (res.statusCode != 200 || !mounted || _isLoading) return;

      final data = jsonDecode(res.body);
      if (data is! Map || data['status'] != 'success') return;

      final prefs = await SharedPreferences.getInstance();
      await _reconcileTabFromServer(
        userId: userId,
        chatTab: 'self',
        serverExists: data['self_exists'] == true,
        rawServerMsgs: (data['self_messages'] is List) ? List<dynamic>.from(data['self_messages']) : const [],
        serverUpdatedAtStr: data['self_updated_at']?.toString(),
        prefs: prefs,
      );
      await _reconcileTabFromServer(
        userId: userId,
        chatTab: 'dependent',
        serverExists: data['dependent_exists'] == true,
        rawServerMsgs: (data['dependent_messages'] is List) ? List<dynamic>.from(data['dependent_messages']) : const [],
        serverUpdatedAtStr: data['dependent_updated_at']?.toString(),
        prefs: prefs,
      );

      if (mounted) setState(() {});
    } catch (_) {
      // Offline or unreachable: preserve local chat cache
    }
  }

  Future<void> _clearHistory({String target = 'current'}) async {
    final prefs = await SharedPreferences.getInstance();
    final int userId = prefs.getInt('user_id') ?? 0;

    final effectiveTarget = target == 'current'
        ? (_selectedChatTab == 0 ? 'self' : 'dependent')
        : target;

    if (effectiveTarget == 'self') {
      _resetSelfChat();
      await prefs.setString('chat_history_$userId', jsonEncode(_selfMessages.map((m) => m.toJson()).toList()));
      if (userId > 0) _syncTabToServer(userId, 'self');
    } else if (effectiveTarget == 'dependent') {
      _resetDependentChat();
      await prefs.setString('chat_history_${userId}_dependent', jsonEncode(_dependentMessages.map((m) => m.toJson()).toList()));
      if (userId > 0) _syncTabToServer(userId, 'dependent');
    } else if (effectiveTarget == 'both') {
      _resetSelfChat(notify: false);
      _resetDependentChat(notify: false);
      await prefs.setString('chat_history_$userId', jsonEncode(_selfMessages.map((m) => m.toJson()).toList()));
      await prefs.setString('chat_history_${userId}_dependent', jsonEncode(_dependentMessages.map((m) => m.toJson()).toList()));
      if (userId > 0) {
        _syncTabToServer(userId, 'self');
        _syncTabToServer(userId, 'dependent');
      }
      if (mounted) setState(() {});
    }

    if (!mounted) return;
    String toastMsg = 'Chat cleared.';
    if (effectiveTarget == 'self') {
      toastMsg = '"For Myself" chat cleared. Dependent chat & history preserved.';
    } else if (effectiveTarget == 'dependent') {
      toastMsg = '"For Dependent / Family" chat cleared. Personal chat preserved.';
    } else if (effectiveTarget == 'both') {
      toastMsg = 'Both chats cleared. Medical history & Health Track preserved.';
    }
    AppToast.showInfo(
      context,
      title: 'Chat Cleared',
      message: toastMsg,
    );
  }

  Future<void> _permanentlyDeleteAllHistory({String target = 'current'}) async {
    final prefs = await SharedPreferences.getInstance();
    final int? userId = prefs.getInt('user_id');

    if (userId == null) return;

    final String effectiveTarget = target == 'current'
        ? (_selectedChatTab == 0 ? 'self' : 'dependent')
        : target;

    try {
      final url = Uri.parse('$backendUrl/api/history/$userId?scope=$effectiveTarget');
      final response = await http.delete(url);

      if (response.statusCode == 200 && mounted) {
        // Always refresh cached history so Medical History screen reflects the deleted records
        await prefs.remove('cached_history_$userId');

        final String keyPrefixToRemove = effectiveTarget == 'self' ? 'self__' : 'dep_';
        final bool deletingBothChats = effectiveTarget == 'both';
        final Set<String> symptomKeysToCancel = <String>{};

        bool belongsToDeletedChat(String symptomKey) {
          return deletingBothChats || symptomKey.startsWith(keyPrefixToRemove);
        }

        // Filter symptom_tracker_states_$userId so only the targeted tab's tracker states are removed
        final rawStates = prefs.getString('symptom_tracker_states_$userId');
        if (rawStates != null && rawStates.isNotEmpty) {
          try {
            final decoded = jsonDecode(rawStates);
            if (decoded is Map) {
              for (final key in decoded.keys) {
                final symptomKey = key.toString();
                if (belongsToDeletedChat(symptomKey)) {
                  symptomKeysToCancel.add(symptomKey);
                }
              }
              decoded.removeWhere((k, _) => k.toString().startsWith(keyPrefixToRemove));
              await prefs.setString('symptom_tracker_states_$userId', jsonEncode(decoded));
            }
          } catch (_) {}
        }

        // Filter active_timers so only the targeted tab's recovery check-in timers are removed
        final prefix = 'med_tracker_${userId}_';
        final rawTimers = prefs.getString('${prefix}active_timers');
        if (rawTimers != null && rawTimers.isNotEmpty) {
          try {
            final decoded = jsonDecode(rawTimers);
            if (decoded is List) {
              final remainingTimers = decoded.where((entry) {
                if (entry is Map) {
                  final sk = entry['symptomKey']?.toString() ?? '';
                  if (belongsToDeletedChat(sk)) {
                    symptomKeysToCancel.add(sk);
                  }
                  return !sk.startsWith(keyPrefixToRemove);
                }
                return true;
              }).toList();
              await prefs.setString('${prefix}active_timers', jsonEncode(remainingTimers));
            }
          } catch (_) {}
        }

        // Cancel only recovery check-in notifications belonging to deleted symptoms.
        // Other app notifications and reminders for the preserved chat stay active.
        for (final symptomKey in symptomKeysToCancel) {
          await NotificationService.cancelSymptomCheckInReminder(symptomKey);
        }

        if (effectiveTarget == 'self') {
          await prefs.remove('chat_history_$userId');
          for (final key in prefs.getKeys().toList()) {
            if (key.startsWith(prefix) && key != '${prefix}active_timers') {
              await prefs.remove(key);
            }
          }
          await prefs.setString('${prefix}status', 'IDLE');
          try {
            await NotificationService.cancelAllDoseReminders();
          } catch (_) {}
          _resetSelfChat(notify: false);
          await prefs.setString('chat_history_$userId', jsonEncode(_selfMessages.map((m) => m.toJson()).toList()));
        } else if (effectiveTarget == 'dependent') {
          await prefs.remove('chat_history_${userId}_dependent');
          _resetDependentChat(notify: false);
          await prefs.setString('chat_history_${userId}_dependent', jsonEncode(_dependentMessages.map((m) => m.toJson()).toList()));
        } else {
          await prefs.remove('chat_history_$userId');
          await prefs.remove('chat_history_${userId}_dependent');
          await prefs.remove('symptom_tracker_states_$userId');
          await prefs.remove('offline_sync_queue');
          for (final key in prefs.getKeys().toList()) {
            if (key.startsWith(prefix)) {
              await prefs.remove(key);
            }
          }
          await prefs.setString('${prefix}status', 'IDLE');
          try {
            await NotificationService.cancelAllDoseReminders();
          } catch (_) {}
          _resetSelfChat(notify: false);
          _resetDependentChat(notify: false);
        }

        if (mounted) setState(() {});

        if (!mounted) return;
        final String tabTitle = effectiveTarget == 'dependent' ? '"For Dependent / Family"' : '"For Myself"';
        final String preservedTitle = effectiveTarget == 'dependent' ? '"For Myself"' : '"For Dependent / Family"';
        AppToast.showSuccess(
          context,
          title: 'Records Erased',
          message: 'All $tabTitle chat, Medical History & Health Track records erased ($preservedTitle preserved).',
        );
      }
    } catch (e) {
      if (mounted) {
        AppToast.showError(
          context,
          title: 'Action Failed',
          message: 'Failed to delete records: $e',
        );
      }
    }
  }

  void _resendUserMessage(String text) {
    if (_isLoading) return;
    // If the top message is an empty or failed AI message, remove it so it gets cleanly replaced
    if (_messages.isNotEmpty && !_messages.first.isUser) {
      final firstText = _messages.first.text.toLowerCase();
      if (firstText.trim().isEmpty ||
          firstText.contains('unable to') ||
          firstText.contains('connection error') ||
          firstText.contains('temporarily busy') ||
          firstText.contains('analysis stopped') ||
          firstText.contains('empty or interrupted')) {
        setState(() {
          _messages.removeAt(0);
        });
      }
    }
    _handleSubmitted(text);
  }

  /// Automatically starts the Health Tracker recovery check-in timer (4h for YELLOW/RED, 24h for GREEN)
  /// and schedules the Android OS notification right when a clinical assessment finishes,
  /// even if the user never opens My Health Track or taps any check-in button.
  Future<void> _autoStartSymptomCheckInTimer({
    required int userId,
    required String rawSymptoms,
    required String aiResponse,
    required String triageTier,
    required int severityScore,
    required List<String> otcMeds,
  }) async {
    if (userId <= 0) return;
    final triageUpper = triageTier.toUpperCase().trim();
    final bool isClinicalTier =
        triageUpper.contains('GREEN') ||
        triageUpper.contains('YELLOW') ||
        triageUpper.contains('RED');
    if (!isClinicalTier) return;

    try {
      String formattedRaw = rawSymptoms.trim();
      if (_selectedChatTab == 1 &&
          _activeDependent != null &&
          !formattedRaw.startsWith('[')) {
        final rel = (_activeDependent!['relationship'] ?? 'Dependent')
            .toString()
            .trim();
        final depName =
            (_activeDependent!['name']?.toString().trim().isNotEmpty == true)
                ? _activeDependent!['name'].toString().trim()
                : 'My $rel';
        final depAge = '${_activeDependent!['age'] ?? ''} years'.trim();
        final depWt =
            '${_activeDependent!['weight'] ?? ''} ${_activeDependent!['weight_unit'] ?? 'kg'}'
                .trim();
        formattedRaw = '[$rel: $depName, $depAge, $depWt] $formattedRaw';
      }

      final patientInfo =
          HealthProgressScreen.parsePatientAndRawSymptom(formattedRaw);
      final String personKey = patientInfo['personKey'] as String;
      final String personLabel = patientInfo['personLabel'] as String;
      final String cleanName = HealthProgressScreen.cleanSymptomDisplay(
        formattedRaw,
        aiResponse: aiResponse,
      );
      if (cleanName == 'General Check' &&
          severityScore == 0 &&
          otcMeds.isEmpty) {
        return;
      }

      final String symptomKey = '${personKey}__${cleanName.toLowerCase()}';
      final String normalizedTier = triageUpper.contains('RED')
          ? 'RED'
          : (triageUpper.contains('YELLOW') ? 'YELLOW' : 'GREEN');
      final Duration interval = HealthProgressScreen.checkInIntervalForTier(
        normalizedTier,
        severityScore,
      );
      final DateTime dueAt = DateTime.now().add(interval);

      // Update Dashboard active timers cache immediately so the check-in badge activates on time
      final prefs = await SharedPreferences.getInstance();
      final prefix = 'med_tracker_${userId}_';
      final rawTimers = prefs.getString('${prefix}active_timers');
      final List<Map<String, dynamic>> timers = [];
      if (rawTimers != null && rawTimers.isNotEmpty) {
        final decoded = jsonDecode(rawTimers);
        if (decoded is List) {
          for (final entry in decoded) {
            if (entry is Map &&
                entry['symptomKey']?.toString() != symptomKey) {
              timers.add(Map<String, dynamic>.from(entry));
            }
          }
        }
      }
      timers.add({
        'symptomKey': symptomKey,
        'symptomName': cleanName,
        'status': 'INITIAL',
        'nextCheckInDueMs': dueAt.millisecondsSinceEpoch,
      });
      await prefs.setString('${prefix}active_timers', jsonEncode(timers));

      await NotificationService.requestPermissions();
      await NotificationService.scheduleSymptomCheckInReminder(
        symptomKey: symptomKey,
        symptomName: cleanName,
        personLabel: personLabel,
        scheduledTime: dueAt,
        interval: interval,
      );
    } catch (_) {}
  }

  Future<void> _handleSubmitted(String text, {bool isAnswering = false, bool skipQuestions = false}) async {
    if (text.trim().isEmpty || _isLoading) return;

    if (_selectedChatTab == 1 && _activeDependent == null) {
      _showDependentProfileSheet();
      AppToast.showWarning(
        context,
        title: 'Profile Required',
        message: 'Please set up the dependent medical profile before starting the consultation.',
      );
      return;
    }

    if (!_isOffline && _remainingToday <= 0) {
      _showDailyLimitSnackBar();
      return;
    }

    final requestId = ++_activeRequestId;
    _isCancelled = false;
    _textController.clear();
    setState(() {
      _quickReplyAnswers.clear();
      _otherSelectedQuestions.clear();
      for (final c in _otherControllers.values) {
        c.clear();
      }
      _quickReplyDismissed = false;
    });

    final bool isAnsweringQuestions = !skipQuestions && (isAnswering || text.contains('?:') || text.contains('? :'));

    List<String> pastSymptoms = _messages.where((m) => m.isUser).take(3).map((m) => m.text).toList().reversed.toList();

    final prefs = await SharedPreferences.getInstance();
    final int userId = prefs.getInt('user_id') ?? 0;

    // Insert user message
    setState(() {
      _messages.insert(0, ChatMessage(text: text, isUser: true, timestamp: DateTime.now()));
      _isLoading = true;
    });
    _saveMessages(syncToServer: false);

    // Insert an empty AI bubble immediately — we'll fill it as tokens arrive
    final aiMessage = ChatMessage(text: '', isUser: false, timestamp: DateTime.now());
    _activeAiMessage = aiMessage;
    setState(() {
      _messages.insert(0, aiMessage);
    });

    // ── ACTIVE PILL TRACKER CONTEXT ──────────────────────────────────────────
    String? activeMedicationContext;
    String? activePillDrug;
    if (_selectedChatTab == 0 && _activeDependent == null) {
      try {
        final prefs = await SharedPreferences.getInstance();
        final prefix = 'med_tracker_${userId}_';
        final drug = prefs.getString('${prefix}drug');
        final status = prefs.getString('${prefix}status') ?? 'IDLE';
        final startTimeStr = prefs.getString('${prefix}start_time');
        final dose = prefs.getInt('${prefix}dose') ?? 0;
        if (drug != null && (status == 'COUNTDOWN' || status == 'CHECKIN_DUE')) {
          activePillDrug = drug;
          String elapsedStr = 'recently';
          if (startTimeStr != null) {
            final start = DateTime.tryParse(startTimeStr);
            if (start != null) {
              final diff = DateTime.now().difference(start);
              final mins = diff.inMinutes;
              final hrs = mins ~/ 60;
              final remMins = mins % 60;
              if (hrs > 0) {
                elapsedStr = '$hrs hr $remMins min ago';
              } else {
                elapsedStr = '$mins min ago';
              }
            }
          }
          final intervalMins = prefs.getInt('${prefix}interval') ?? 240;
          final intervalStr = intervalMins >= 60 ? '${intervalMins ~/ 60}-hour' : '$intervalMins-minute';
          activeMedicationContext = 'Currently taking "$drug" (Dose #$dose taken $elapsedStr). Tracker status: $status ($intervalStr safe interval active).';
        }
      } catch (_) {}
    }

    // ── HEALTH TRACKER RECOVERY CHECK-IN CONTEXT (SELF OR ACTIVE DEPENDENT) ──
    String? healthTrackerContext;
    if (userId > 0) {
      try {
        final rawStates = prefs.getString('symptom_tracker_states_$userId');
        if (rawStates != null && rawStates.isNotEmpty) {
          final decoded = jsonDecode(rawStates);
          if (decoded is Map) {
            String expectedPersonKey = 'self';
            if (_selectedChatTab == 1 && _activeDependent != null) {
              final rel = (_activeDependent!['relationship'] ?? 'Dependent').toString().trim();
              final depName = (_activeDependent!['name']?.toString().trim().isNotEmpty == true)
                  ? _activeDependent!['name'].toString().trim()
                  : 'My $rel';
              expectedPersonKey = 'dep_${depName.toLowerCase()}_${rel.toLowerCase()}';
            }

            final now = DateTime.now();
            final List<Map<String, dynamic>> entries = [];
            decoded.forEach((key, val) {
              final kStr = key.toString();
              if (!kStr.startsWith('${expectedPersonKey}__') || val is! Map) return;
              final status = val['status']?.toString() ?? '';
              if (status != 'WORSE' &&
                  status != 'BETTER' &&
                  status != 'SAME' &&
                  status != 'RECOVERED') {
                return;
              }
              final int? lastMs = (val['lastCheckInTimeMs'] as num?)?.toInt();
              final DateTime? lastDt = lastMs != null
                  ? DateTime.fromMillisecondsSinceEpoch(lastMs)
                  : (val['lastCheckInTime'] != null
                      ? DateTime.tryParse(val['lastCheckInTime'].toString())
                      : null);
              if (lastDt != null && now.difference(lastDt).inDays > 7) return;
              entries.add({
                'sortMs': lastDt?.millisecondsSinceEpoch ?? 0,
                'lastDt': lastDt,
                'status': status,
                'symptomName': val['symptomName']?.toString() ?? kStr.split('__').last,
                'curSev': (val['overrideSeverity'] as num?)?.toInt() ?? 0,
                'prevSev': (val['previousSeverity'] as num?)?.toInt() ?? 0,
                'tier': val['overrideTier']?.toString() ?? 'YELLOW',
              });
            });

            if (entries.isNotEmpty) {
              entries.sort((a, b) => (b['sortMs'] as int).compareTo(a['sortMs'] as int));
              final lines = <String>[];
              for (final e in entries.take(5)) {
                final DateTime? dt = e['lastDt'] as DateTime?;
                String ago = 'recently';
                if (dt != null) {
                  final mins = now.difference(dt).inMinutes;
                  if (mins < 2) {
                    ago = 'just now';
                  } else if (mins < 60) {
                    ago = '${mins}m ago';
                  } else if (mins < 1440) {
                    ago = '${mins ~/ 60}h ago';
                  } else {
                    ago = '${mins ~/ 1440}d ago';
                  }
                }
                final status = e['status'] as String;
                final sym = e['symptomName'] as String;
                final curSev = e['curSev'] as int;
                final prevSev = e['prevSev'] as int;
                final tier = e['tier'] as String;
                String desc;
                if (status == 'WORSE') {
                  desc = 'Feeling Worse (severity worsened from $prevSev/10 to $curSev/10, Tier: $tier)';
                } else if (status == 'BETTER') {
                  desc = 'Getting Better (severity improved from $prevSev/10 to $curSev/10, Tier: $tier)';
                } else if (status == 'SAME') {
                  desc = 'Still the Same (severity remained at $curSev/10, Tier: $tier)';
                } else {
                  desc = 'Fully Recovered (marked 0/10)';
                }
                lines.add('- $sym: User checked in "$desc" [$ago]');
              }
              healthTrackerContext = lines.join('\n');
            }
          }
        }
      } catch (_) {}
    }

    // ── OFFLINE INTERCEPT ────────────────────────────────────────────────────
    if (_isOffline) {
      int? offlineUserAge;
      String? offlinePregnancyStatus;
      if (_selectedChatTab == 1 && _activeDependent != null) {
        final rawAge = _activeDependent!['age']?.toString() ?? '';
        offlineUserAge = int.tryParse(rawAge.replaceAll(RegExp(r'[^0-9]'), ''));
        offlinePregnancyStatus = 'Not Applicable';
      } else {
        try {
          final cachedProfileStr = prefs.getString('cached_medical_profile_$userId');
          if (cachedProfileStr != null) {
            final profileMap = jsonDecode(cachedProfileStr);
            if (profileMap is Map) {
              final rawAge = profileMap['age']?.toString();
              if (rawAge != null) offlineUserAge = int.tryParse(rawAge);
              offlinePregnancyStatus = profileMap['pregnancy_status']?.toString();
            }
          }
          offlineUserAge ??= int.tryParse(prefs.getString('user_age') ?? '');
          offlinePregnancyStatus ??= prefs.getString('user_pregnancy_status');
        } catch (_) {}
      }

      await OfflineSymptomService.loadCachedLibrary();
      final localResponse = OfflineSymptomService.matchSymptom(
            text,
            userAge: offlineUserAge,
            pregnancyStatus: offlinePregnancyStatus,
          ) ?? OfflineSymptomService.unknownOfflineResponse();

      String replyText = localResponse['reply'] as String? ?? '';
      final List<String> offlineOtcMeds = List<String>.from(localResponse['otcMeds'] ?? []);
      final bool isOfflineRed = localResponse['triageTier']?.toString().toUpperCase().contains('RED') ?? false;
      if ((_selectedChatTab == 0 || _activeDependent == null) && activePillDrug != null && !isOfflineRed) {
        final List<String> overdoseConflicts = [];
        final List<String> alternativeConflicts = [];

        for (final rawMed in offlineOtcMeds) {
          final trimmedMed = rawMed.trim();
          final trimmedLower = trimmedMed.toLowerCase();
          if (trimmedMed.startsWith('⚠️') ||
              trimmedMed.startsWith('🚨') ||
              trimmedLower.startsWith('note:') ||
              trimmedLower.startsWith('important:') ||
              trimmedLower.startsWith('urgent:')) {
            continue;
          }

          final cleanCandidate = trimmedMed
              .replaceFirst(RegExp(r'^\[(12\+\s*Adult|<12\s*Kids)\]\s*', caseSensitive: false), '')
              .trim();
          final check = MedicationSafetyService.checkInteraction(
            activeDrug: activePillDrug,
            candidateDrug: cleanCandidate,
          );
          final candidateName = MedicationSafetyService.extractCleanName(cleanCandidate);

          if (check.isDangerousOverdose) {
            if (!overdoseConflicts.contains(candidateName)) {
              overdoseConflicts.add(candidateName);
            }
          } else if (check.type == RemedyInteractionType.alternativeOption ||
              check.type == RemedyInteractionType.sameActiveMedication) {
            if (!alternativeConflicts.contains(candidateName)) {
              alternativeConflicts.add(candidateName);
            }
          }
        }

        if (overdoseConflicts.isNotEmpty) {
          final conflictList = overdoseConflicts.join(', ');
          final activeInfo = MedicationSafetyService.getMedicationInfo(activePillDrug);
          final ingredientNote = activeInfo.activeIngredients.isNotEmpty
              ? ' (${activeInfo.activeIngredients.join(', ')})'
              : '';
          final warningLine =
              '⚠️ Active Pill Overdose Warning: You are currently tracking $activePillDrug$ingredientNote. Do NOT combine it with $conflictList while your current dose timer is active to prevent overdose.';
          replyText += '\n\n⚠️ **Medication Safety Warning:** You are currently tracking **$activePillDrug**$ingredientNote. Do NOT combine it with **$conflictList** while this dose timer is active to prevent accidental overdose.';
          offlineOtcMeds.insert(0, warningLine);
        } else if (alternativeConflicts.isNotEmpty) {
          final altList = alternativeConflicts.join(', ');
          final warningLine =
              '⚠️ Active Medication Note: You are currently tracking $activePillDrug. Do NOT double up with $altList right now; finish your active dose window before switching.';
          replyText += '\n\n⚠️ **Active Medication Note:** You are currently tracking **$activePillDrug**. Avoid doubling up with **$altList** during this active dosing window.';
          offlineOtcMeds.insert(0, warningLine);
        } else {
          final drugLower = activePillDrug.toLowerCase();
          final combinedLower = '${replyText.toLowerCase()} ${offlineOtcMeds.join(' ').toLowerCase()}';
          if ((drugLower.contains('paracetamol') ||
                  drugLower.contains('biogesic') ||
                  drugLower.contains('tempra') ||
                  drugLower.contains('bioflu') ||
                  drugLower.contains('neozep')) &&
              (combinedLower.contains('paracetamol') ||
                  combinedLower.contains('neozep') ||
                  combinedLower.contains('bioflu') ||
                  combinedLower.contains('decolgen'))) {
            final warningLine =
                '⚠️ Active Pill Safety Warning: You are currently tracking $activePillDrug. Do NOT take a second medicine containing Paracetamol while this dose is active to avoid overdose.';
            replyText += '\n\n⚠️ **Medication Safety Warning:** You are currently tracking **$activePillDrug**. Do NOT take a second medication containing Paracetamol (such as Bioflu, Decolgen, or Neozep) while this dose is active to prevent accidental overdose.';
            offlineOtcMeds.insert(0, warningLine);
          }
        }
      }

      final aiOfflineMsg = ChatMessage(
        text: replyText,
        isUser: false,
        timestamp: DateTime.now(),
        triageTier: localResponse['triageTier'] as String? ?? 'UNKNOWN',
        severityScore: (localResponse['severityScore'] as num?)?.toInt() ?? 0,
        otcMeds: offlineOtcMeds,
        foodsToEat: List<String>.from(localResponse['foodsToEat'] ?? []),
        foodsToAvoid: List<String>.from(localResponse['foodsToAvoid'] ?? []),
        lifestyleChanges: List<String>.from(localResponse['lifestyleChanges'] ?? []),
        clarifyingQuestions: const [], // Clarifying questions disabled in offline mode for direct complete guidance
        isOfflineGenerated: true,
      );

      setState(() {
        // Remove the empty placeholder bubble
        _messages.remove(aiMessage);
        _messages.insert(0, aiOfflineMsg);
        _isLoading = false;
      });
      _saveMessages();

      // Queue for sync when internet returns (only for actual medical symptom checks, not social chat)
      if (localResponse['isSocial'] != true && aiOfflineMsg.triageTier != 'UNKNOWN') {
        String offlineSymptomsText = text;
        if (_selectedChatTab == 1 && _activeDependent != null && !text.startsWith('[')) {
          final rel = (_activeDependent!['relationship'] ?? 'Dependent').toString().trim();
          final depName = (_activeDependent!['name']?.toString().trim().isNotEmpty == true)
              ? _activeDependent!['name'].toString().trim()
              : 'My $rel';
          final depAge = '${_activeDependent!['age'] ?? ''} years'.trim();
          final depWt = '${_activeDependent!['weight'] ?? ''} ${_activeDependent!['weight_unit'] ?? 'kg'}'.trim();
          offlineSymptomsText = '[$rel: $depName, $depAge, $depWt] $text';
        }
        await OfflineSymptomService.enqueue(
          userId: userId,
          symptomsText: offlineSymptomsText,
          replyText: aiOfflineMsg.text,
          timestamp: aiOfflineMsg.timestamp,
          triageTier: aiOfflineMsg.triageTier,
          severityScore: aiOfflineMsg.severityScore,
          otcMeds: aiOfflineMsg.otcMeds,
          foodsToEat: aiOfflineMsg.foodsToEat,
          foodsToAvoid: aiOfflineMsg.foodsToAvoid,
          lifestyleChanges: aiOfflineMsg.lifestyleChanges,
        );
        await _autoStartSymptomCheckInTimer(
          userId: userId,
          rawSymptoms: offlineSymptomsText,
          aiResponse: aiOfflineMsg.text,
          triageTier: aiOfflineMsg.triageTier,
          severityScore: aiOfflineMsg.severityScore,
          otcMeds: aiOfflineMsg.otcMeds,
        );
      }
      return;
    }
    // ── END OFFLINE INTERCEPT ────────────────────────────────────────────────

    // ── AI CODE TRACE (for presentation / debugging) ─────────────────────────
    // 1. User symptom text reaches this online-only block after the offline check.
    // 2. `backendUrl` (lib/constants.dart) points the Flutter app to the Render FastAPI server.
    // 3. This POST calls main.py -> @app.post("/api/check-symptoms").
    // 4. main.py forwards symptoms, profile, and history to ai_engine.py -> call_gemini_analysis().
    // 5. The returned JSON below becomes the AI reply, triage level, and recommendations on this chat screen.
    // ── END AI CODE TRACE ────────────────────────────────────────────────────
    try {
      // [TRACE-02: FRONTEND TO BACKEND CONNECTION] Sends the user's symptom data from Flutter to FastAPI.
      // [FRONTEND -> BACKEND CONNECTION] Sends user symptoms JSON via HTTP POST to FastAPI (/api/check-symptoms)
      // [TRACE-05: AI ENGINE HANDOFF] The HTTP POST below starts main.py -> ai_engine.py processing.
      final response = await http.post(
        Uri.parse('$backendUrl/api/check-symptoms'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'user_id': userId,
          'symptoms_text': text,
          'history': pastSymptoms,
          'language_preference': _selectedLanguage,
          'active_medication': (_selectedChatTab == 1 || _activeDependent != null) ? null : activeMedicationContext,
          'health_tracker_summary': ?healthTrackerContext,
          'ai_mode': _aiMode,
          'tz_offset_minutes': DateTime.now().timeZoneOffset.inMinutes,
          'is_answering_questions': isAnsweringQuestions,
          'skip_questions': skipQuestions,
          if (_selectedChatTab == 1 && _activeDependent != null) 'dependent_profile': _activeDependent,
        }),
      ).timeout(const Duration(seconds: 60));

      if (_isCancelled || requestId != _activeRequestId) return;

      if (response.statusCode == 200) {
        // [TRACE-06: AI RESPONSE DISPLAY] Reads the backend JSON so this screen can show the AI reply and recommendations.
        // [BACKEND -> FRONTEND RESPONSE] Decodes JSON triage result (triage_tier, reply, recommendations) from FastAPI/AI
        final dynamic rawData = jsonDecode(response.body);
        final Map<String, dynamic> data = (rawData is Map<String, dynamic>)
            ? rawData
            : (rawData is Map ? Map<String, dynamic>.from(rawData) : {});

        if (data['usage'] != null && data['usage'] is Map) {
          final dynamic u = data['usage'];
          final int limit = (u['daily_limit'] as num?)?.toInt() ?? 20;
          final int used = (u['used_today'] as num?)?.toInt() ?? 0;
          final int remaining = (u['remaining'] as num?)?.toInt() ?? 20;
          final int pct = (u['percentage'] as num?)?.toInt() ?? 100;
          setState(() {
            _dailyLimit = limit;
            _usedToday = used;
            _remainingToday = remaining;
            _usagePercentage = pct;
          });
          _saveCachedDailyUsage(limit, used, remaining, pct);
        }

        final dynamic rawRecs = data['recommendations'];
        final Map<String, dynamic> recs = (rawRecs is Map<String, dynamic>)
            ? rawRecs
            : (rawRecs is Map ? Map<String, dynamic>.from(rawRecs) : {});

        final fullReply = data['reply']?.toString() ?? '';
        final triage = data['triage_tier']?.toString() ?? 'UNKNOWN';
        final severity = (data['severity_score'] as num?)?.toInt() ?? 0;
        final rawOtc = recs['otc_medications'];
        final List<String> otc = triage.toUpperCase().contains('RED')
            ? <String>[
                '🚨 Urgent Medical Referral Only: Do NOT self-medicate with Over-the-Counter (OTC) drugs for emergency (RED) symptoms. Proceed immediately to the nearest Hospital Emergency Room (ER) or consult a licensed physician/medical specialist.',
              ]
            : ((rawOtc is List) ? rawOtc.map((e) => e.toString()).toList() : <String>[]);
        final rawFoodsEat = recs['foods_to_eat'];
        final foodsEat = (rawFoodsEat is List) ? rawFoodsEat.map((e) => e.toString()).toList() : <String>[];
        final rawFoodsAvoid = recs['foods_to_avoid'];
        final foodsAvoid = (rawFoodsAvoid is List) ? rawFoodsAvoid.map((e) => e.toString()).toList() : <String>[];
        final rawLifestyle = recs['lifestyle_changes'];
        final lifestyle = (rawLifestyle is List) ? rawLifestyle.map((e) => e.toString()).toList() : <String>[];
        final rawQuestions = data['clarifying_questions'];
        final questions = (rawQuestions is List) ? List<dynamic>.from(rawQuestions) : <dynamic>[];
        final logId = (data['log_id'] as num?)?.toInt();

        // ── CLIENT-SIDE TYPEWRITER STREAMING ANIMATION ──
        final words = fullReply.split(' ');
        String currentText = '';
        for (int i = 0; i < words.length; i++) {
          if (_isCancelled || requestId != _activeRequestId || !mounted) break;
          currentText += (i == 0 ? words[i] : ' ${words[i]}');
          setState(() {
            aiMessage.text = currentText;
          });
          await Future.delayed(const Duration(milliseconds: 10));
        }

        if (mounted && !_isCancelled && requestId == _activeRequestId) {
          setState(() {
            aiMessage.text = fullReply;
            aiMessage.triageTier = triage;
            aiMessage.severityScore = severity;
            aiMessage.otcMeds = otc;
            aiMessage.foodsToEat = foodsEat;
            aiMessage.foodsToAvoid = foodsAvoid;
            aiMessage.lifestyleChanges = lifestyle;
            aiMessage.clarifyingQuestions = questions;
            aiMessage.logId = logId;
            if (questions.isNotEmpty) {
              _quickReplyDismissed = false;
              _quickReplyAnswers.clear();
              _otherSelectedQuestions.clear();
              for (final c in _otherControllers.values) {
                c.clear();
              }
            }
          });

          final bool isSocial = data['is_social'] == true;

          // ── AUTO-START HEALTH TRACKER RECOVERY TIMER & OS NOTIFICATION ──
          if (!isSocial && questions.isEmpty) {
            await _autoStartSymptomCheckInTimer(
              userId: userId,
              rawSymptoms: text,
              aiResponse: fullReply,
              triageTier: triage,
              severityScore: severity,
              otcMeds: otc,
            );
          }

          // ── AUTO-RESOLVE MED TRACKER ONLY ON TRUE SYMPTOM RESOLUTION (NEVER WIPE ACTIVE COUNTDOWN) ──
          if (!isSocial) {
            try {
              final prefs = await SharedPreferences.getInstance();
              final prefix = 'med_tracker_${userId}_';
              final currentStatus = prefs.getString('${prefix}status') ?? 'IDLE';
              final bool hasActivePillCountdown = currentStatus == 'COUNTDOWN' || currentStatus == 'CHECKIN_DUE';

              // If user is actively taking medication with a running timer, NEVER erase their pill or cancel reminders!
              if (!hasActivePillCountdown) {
                if (triage.toUpperCase().contains('GREEN') && severity <= 1 && otc.isEmpty) {
                  final activeDrug = prefs.getString('${prefix}drug');
                  if (activeDrug != null || currentStatus != 'IDLE') {
                    final drugName = activeDrug ?? (prefs.getString('${prefix}recovery_drug') ?? 'medication');
                    await prefs.setString('${prefix}recovery_verdict', 'BETTER');
                    await prefs.setString('${prefix}recovery_drug', drugName);
                    await prefs.setString('${prefix}recovery_verdict_time', DateTime.now().toIso8601String());
                    await prefs.remove('${prefix}drug');
                    await prefs.remove('${prefix}dose');
                    await prefs.remove('${prefix}interval');
                    await prefs.remove('${prefix}start_time');
                    await prefs.setString('${prefix}status', 'RESOLVED');
                    await NotificationService.cancelAllDoseReminders();
                  }
                } else if (severity > 1 || otc.isNotEmpty) {
                  // New active symptom check (e.g. cough, fever)! Clear old recovery verdict
                  await prefs.remove('${prefix}recovery_verdict');
                  await prefs.remove('${prefix}recovery_drug');
                  await prefs.remove('${prefix}recovery_verdict_time');
                  if (currentStatus == 'RESOLVED' || currentStatus == 'ESCALATE') {
                    await prefs.remove('${prefix}drug');
                    await prefs.remove('${prefix}dose');
                    await prefs.remove('${prefix}interval');
                    await prefs.remove('${prefix}start_time');
                    await prefs.setString('${prefix}status', 'IDLE');
                  }
                }
              }
            } catch (_) {}
          }
        }
      } else {
        _showErrorBubble();
      }

      _saveMessages();
    } catch (e) {
      if (requestId == _activeRequestId && !_isCancelled && mounted) {
        setState(() {
          aiMessage.text = 'Unable to connect. Please check your internet connection and try again.';
        });
        _saveMessages();
      }
    } finally {
      if (requestId == _activeRequestId) {
        _activeStreamClient = null;
        _activeAiMessage = null;
        if (mounted) setState(() => _isLoading = false);
      }
    }
  }



  Future<void> _stopAnalysis() async {
    if (!_isLoading) return;

    final activeMessage = _activeAiMessage;
    _activeRequestId++;
    _isCancelled = true;
    _activeStreamClient?.close();
    _activeStreamClient = null;

    if (mounted) {
      setState(() {
        _isLoading = false;
        if (activeMessage != null) {
          activeMessage.text = 'Analysis stopped. You can describe your symptoms again whenever you are ready.';
          activeMessage.triageTier = 'UNKNOWN';
          activeMessage.severityScore = 0;
          activeMessage.otcMeds = [];
          activeMessage.foodsToEat = [];
          activeMessage.foodsToAvoid = [];
          activeMessage.lifestyleChanges = [];
          activeMessage.clarifyingQuestions = [];
        }
      });
    }
    _activeAiMessage = null;
    await _saveMessages();
  }
  String _formatTimestamp(DateTime timestamp) {
    final local = timestamp.toLocal();
    final month = local.month.toString().padLeft(2, '0');
    final day = local.day.toString().padLeft(2, '0');
    final year = local.year;
    final hourInt = local.hour;
    final minute = local.minute.toString().padLeft(2, '0');
    final period = hourInt >= 12 ? 'PM' : 'AM';
    final displayHour = (hourInt % 12 == 0 ? 12 : hourInt % 12).toString().padLeft(2, '0');
    return '$month/$day/$year $displayHour:$minute $period';
  }

  void _showErrorBubble() {
    if (!mounted) return;
    setState(() => _messages.insert(0, ChatMessage(text: "Unable to connect. Please check your internet connection and try again.", isUser: false, timestamp: DateTime.now())));
  }

  Future<void> _submitFeedback(ChatMessage message, int rating, {String comment = ''}) async {
    if (message.logId == null) return;
    
    setState(() {
      message.userFeedback = rating;
    });
    _saveMessages(); // Save locally so the thumb stays highlighted on reload

    try {
      await http.post(
        Uri.parse('$backendUrl/api/chat/feedback'),
        headers: {'Content-Type': 'application/json'},
        body: jsonEncode({
          'log_id': message.logId,
          'feedback': rating,
          'comment': comment,
        }),
      );
    } catch (e) {
      // Ignore network errors for feedback silently
    }
  }

  Future<void> _showBadFeedbackDialog(ChatMessage message) async {
    final TextEditingController commentController = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Row(
          children: [
            Icon(Icons.feedback_outlined, color: Color(0xFF0052CC), size: 24),
            SizedBox(width: 12),
            Text('Provide Feedback', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: Color(0xFF0A2540))),
          ],
        ),
        content: TextField(
          controller: commentController,
          maxLines: 3,
          decoration: InputDecoration(
            hintText: 'Tell us how we can improve...',
            hintStyle: TextStyle(color: Colors.grey.shade500, fontSize: 14),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: Colors.grey.shade300),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: const BorderSide(color: Color(0xFF0052CC), width: 2),
            ),
            filled: true,
            fillColor: Colors.grey.shade50,
            contentPadding: const EdgeInsets.all(16),
          ),
        ),
        actionsPadding: const EdgeInsets.only(right: 16, bottom: 16),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, null),
            child: Text('Cancel', style: TextStyle(color: Colors.grey.shade600, fontWeight: FontWeight.bold)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF0052CC),
              foregroundColor: Colors.white,
              elevation: 0,
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () => Navigator.pop(ctx, commentController.text.trim()),
            child: const Text('Submit', style: TextStyle(fontWeight: FontWeight.bold)),
          ),
        ],
      ),
    );
    // result is null if dismissed, empty string if skipped, text if typed
    if (result != null && result.isNotEmpty) {
      _submitFeedback(message, -1, comment: result);
    }
  }

  void _showDailyLimitSnackBar() {
    if (!mounted) return;
    AppToast.show(
      context,
      title: "Daily Limit Reached ($_dailyLimit/$_dailyLimit)",
      message: "Quota resets at 12:00 AM • Offline library still active",
      accentColor: const Color(0xFFEF4444),
      icon: Icons.lock_clock_rounded,
      duration: const Duration(seconds: 4),
    );
  }

  // --- NEW: MATCHING DASHBOARD COLORS ---
  Color _getTriageColor(String tier) {
    switch (tier.toUpperCase().trim()) {
      case 'RED': return Colors.red.shade600;
      case 'YELLOW': return Colors.amber.shade600;
      case 'GREEN':
      default: return const Color(0xFF00875A); // Dashboard Medical Green
    }
  }

  Widget _buildDailyUsageBanner() {
    // Only show when online and when the user has pressed the arrow at the bottom to expand it
    if (_isOffline || _isUsageBannerCollapsed) return const SizedBox.shrink();

    final Color ringColor = _usagePercentage > 50
        ? const Color(0xFF22C55E) // Bright Green
        : (_usagePercentage > 20
            ? const Color(0xFFF59E0B) // Amber
            : const Color(0xFFEF4444)); // Red

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(14, 8, 14, 4),
      decoration: BoxDecoration(
        color: const Color(0xFF18181B),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: const Color(0xFF27272A), width: 1),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withOpacity(0.10),
            blurRadius: 8,
            offset: const Offset(0, -2),
          )
        ],
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: _toggleUsageBanner,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Row(
                      children: [
                        const Icon(Icons.auto_awesome, size: 12, color: Color(0xFF94A3B8)),
                        const SizedBox(width: 5),
                        Text(
                          "Gemini Models",
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w600,
                            color: Colors.grey.shade400,
                            letterSpacing: 0.2,
                          ),
                        ),
                      ],
                    ),
                    Row(
                      children: [
                        Text(
                          "Used: $_usedToday | $_remainingToday/$_dailyLimit left",
                          style: TextStyle(
                            fontSize: 10.5,
                            fontWeight: FontWeight.w500,
                            color: Colors.grey.shade400,
                          ),
                        ),
                        const SizedBox(width: 4),
                        const Icon(
                          Icons.keyboard_arrow_down_rounded,
                          size: 18,
                          color: Color(0xFF94A3B8),
                        ),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Text(
                      "Daily Limit Remaining",
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                      ),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          "$_remainingToday/$_dailyLimit ($_usagePercentage%)",
                          style: const TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: Colors.white,
                          ),
                        ),
                        const SizedBox(width: 8),
                        SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(
                            value: _usagePercentage / 100.0,
                            strokeWidth: 2.5,
                            backgroundColor: const Color(0xFF3F3F46),
                            valueColor: AlwaysStoppedAnimation<Color>(ringColor),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF5F8FC), // Matching Dashboard Background
      appBar: AppBar(
        title: const Text('Symptom Checker', style: TextStyle(fontWeight: FontWeight.w900, color: Color(0xFF0A2540))),
        backgroundColor: const Color(0xFFF5F8FC),
        elevation: 0,
        iconTheme: const IconThemeData(color: Color(0xFF0A2540)),
        actions: [
          PopupMenuButton<String>(
            icon: const Icon(Icons.language, color: Color(0xFF0052CC)),
            tooltip: 'Select Language',
            onSelected: (String newValue) {
              setState(() {
                _selectedLanguage = newValue;
              });
            },
            itemBuilder: (BuildContext context) {
              return _languages.map((String choice) {
                return PopupMenuItem<String>(
                  value: choice,
                  child: Text(
                    choice,
                    style: TextStyle(
                      fontWeight: _selectedLanguage == choice ? FontWeight.bold : FontWeight.normal,
                      color: _selectedLanguage == choice ? const Color(0xFF0052CC) : const Color(0xFF0A2540),
                    ),
                  ),
                );
              }).toList();
            },
          ),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            tooltip: 'Clear or Delete Chat',
            onPressed: () {
              final bool isDepTab = _selectedChatTab == 1;
              final String tabLabel = isDepTab ? 'For Dependent / Family' : 'For Myself';
              final String otherTabLabel = isDepTab ? 'For Myself' : 'For Dependent / Family';
              final String target = isDepTab ? 'dependent' : 'self';

              showDialog(
                context: context,
                builder: (BuildContext dialogContext) {
                  return AlertDialog(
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
                          child: const Icon(Icons.delete_outline_rounded, color: Color(0xFFDC2626), size: 22),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            'Reset "$tabLabel"',
                            style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 17, color: Color(0xFF0A2540)),
                          ),
                        ),
                      ],
                    ),
                    content: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          'Choose how you want to clear "$tabLabel" ($otherTabLabel will not be affected):',
                          style: const TextStyle(fontSize: 13, color: Color(0xFF475569), height: 1.4),
                        ),
                        const SizedBox(height: 14),
                        ElevatedButton.icon(
                          onPressed: () async {
                            Navigator.pop(dialogContext);
                            await _clearHistory(target: target);
                          },
                          icon: const Icon(Icons.cleaning_services_rounded, size: 17),
                          label: const Text(
                            "Clear Chat Screen Only",
                            style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13.5),
                          ),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF0052CC),
                            foregroundColor: Colors.white,
                            elevation: 0,
                            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 14),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                          ),
                        ),
                        const SizedBox(height: 4),
                        const Text(
                          'Keeps your Medical History & Health Track safe.',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 11.5, color: Color(0xFF64748B)),
                        ),
                        const SizedBox(height: 12),
                        OutlinedButton.icon(
                          onPressed: () async {
                            Navigator.pop(dialogContext);
                            final bool? confirmFull = await showDialog<bool>(
                              context: context,
                              builder: (ctx) => AlertDialog(
                                backgroundColor: Colors.white,
                                surfaceTintColor: Colors.transparent,
                                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
                                title: const Row(
                                  children: [
                                    Icon(Icons.warning_amber_rounded, color: Color(0xFFDC2626), size: 24),
                                    SizedBox(width: 10),
                                    Expanded(
                                      child: Text(
                                        'Confirm Full Delete',
                                        style: TextStyle(fontWeight: FontWeight.w800, fontSize: 17, color: Color(0xFF0A2540)),
                                      ),
                                    ),
                                  ],
                                ),
                                content: Text(
                                  'This will permanently erase all "$tabLabel" chat messages, Medical History records from the database, and active Health Track timers.\n\nYour "$otherTabLabel" chat and history will remain safe.',
                                  style: const TextStyle(fontSize: 13.5, color: Color(0xFF475569), height: 1.45),
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(ctx, false),
                                    child: const Text(
                                      'Cancel',
                                      style: TextStyle(color: Color(0xFF64748B), fontWeight: FontWeight.w700),
                                    ),
                                  ),
                                  ElevatedButton.icon(
                                    onPressed: () => Navigator.pop(ctx, true),
                                    icon: const Icon(Icons.delete_forever_rounded, size: 17),
                                    label: const Text('Yes, Full Delete', style: TextStyle(fontWeight: FontWeight.w800)),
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
                            if (confirmFull == true) {
                              await _permanentlyDeleteAllHistory(target: target);
                            }
                          },
                          icon: const Icon(Icons.delete_forever_rounded, size: 18, color: Color(0xFFDC2626)),
                          label: const Text(
                            "Full Delete (Chat, History & Track)",
                            style: TextStyle(fontWeight: FontWeight.w800, fontSize: 13, color: Color(0xFFDC2626)),
                          ),
                          style: OutlinedButton.styleFrom(
                            side: const BorderSide(color: Color(0xFFFCA5A5), width: 1.4),
                            backgroundColor: const Color(0xFFFEF2F2),
                            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 14),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          'Permanently deletes "$tabLabel" records only.',
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 11.5, color: Color(0xFFDC2626)),
                        ),
                      ],
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(dialogContext),
                        child: const Text(
                          "Cancel",
                          style: TextStyle(color: Color(0xFF64748B), fontWeight: FontWeight.w700),
                        ),
                      ),
                    ],
                  );
                },
              );
            },
          )
        ],
      ),
      body: ResponsiveCenter(
        maxWidth: 750,
        child: Column(
          children: [
          _buildChatModeTabs(),
          if (_selectedChatTab == 1 && _activeDependent != null)
            _buildActiveDependentBanner(),
          // ── Offline Banner ────────────────────────────────────────────────
          if (_isOffline && !_isOfflineBannerCollapsed)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(16, 2, 16, 6),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFFFFFBEB), Color(0xFFFEF3C7)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: const Color(0xFFFCD34D), width: 1.2),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFFD97706).withOpacity(0.08),
                    blurRadius: 8,
                    offset: const Offset(0, 2),
                  ),
                ],
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    InkWell(
                      onTap: () => setState(() => _isOfflineBannerCollapsed = true),
                      borderRadius: BorderRadius.circular(8),
                      child: Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.all(5),
                            decoration: BoxDecoration(
                              color: const Color(0xFFFDE68A),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: const Icon(
                              Icons.wifi_off_rounded,
                              color: Color(0xFF92400E),
                              size: 15,
                            ),
                          ),
                          const SizedBox(width: 8),
                          const Text(
                            'You\'re Offline',
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w800,
                              color: Color(0xFF78350F),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                            decoration: BoxDecoration(
                              color: const Color(0xFFFDE68A),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(color: const Color(0xFFF59E0B).withOpacity(0.4)),
                            ),
                            child: Text(
                              '${OfflineSymptomService.availableSymptomCount} Available',
                              style: const TextStyle(
                                fontSize: 10.5,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFF92400E),
                              ),
                            ),
                          ),
                          const Spacer(),
                          Container(
                            padding: const EdgeInsets.all(3),
                            decoration: BoxDecoration(
                              color: const Color(0xFFFDE68A),
                              borderRadius: BorderRadius.circular(7),
                            ),
                            child: const Icon(
                              Icons.keyboard_arrow_up_rounded,
                              color: Color(0xFF78350F),
                              size: 18,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: OfflineSymptomService.availableSymptomNames.map((symptomName) {
                        return Material(
                          color: Colors.white.withOpacity(0.92),
                          borderRadius: BorderRadius.circular(20),
                          child: InkWell(
                            borderRadius: BorderRadius.circular(20),
                            onTap: _isLoading ? null : () => _handleSubmitted(symptomName),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4.5),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(20),
                                border: Border.all(color: const Color(0xFFFCD34D)),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    width: 5,
                                    height: 5,
                                    decoration: const BoxDecoration(
                                      color: Color(0xFFF59E0B),
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                  const SizedBox(width: 5),
                                  Text(
                                    symptomName,
                                    style: const TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w700,
                                      color: Color(0xFF78350F),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      }).toList(),
                    ),
                  ],
                ),
              ),
            ),
          // ─────────────────────────────────────────────────────────────────
          Expanded(
            child: (_selectedChatTab == 1 && _activeDependent == null)
                ? _buildDependentSetupPrompt()
                : ListView.builder(
                    reverse: true,
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    itemCount: _messages.length,
                    itemBuilder: (context, index) => _buildMessageBubble(_messages[index]),
                  ),
          ),
          if (_isLoading) 
            Padding(
              padding: const EdgeInsets.all(12.0), 
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: _aiMode == 'deep' ? const Color(0xFF7C3AED) : const Color(0xFF0052CC),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Text(
                    _aiMode == 'deep'
                        ? 'Deep thinking…'
                        : 'Analyzing your symptoms…',
                    style: TextStyle(
                      color: _aiMode == 'deep' ? const Color(0xFF7C3AED) : Colors.grey.shade600,
                      fontSize: 13,
                      fontStyle: FontStyle.italic,
                      fontWeight: _aiMode == 'deep' ? FontWeight.w600 : FontWeight.normal,
                    ),
                  )
                ],
              )
            ),
          
          if (_messages.isNotEmpty && !_messages.first.isUser && _messages.first.clarifyingQuestions.isNotEmpty && !_isOffline && !_messages.first.isOfflineGenerated) ...[
            if (_quickReplyDismissed)
              GestureDetector(
                onTap: () => setState(() => _quickReplyDismissed = false),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                  decoration: BoxDecoration(
                    color: Colors.white,
                    border: Border(top: BorderSide(color: Colors.grey.shade200)),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const Icon(Icons.quiz_outlined, size: 14, color: Color(0xFF0052CC)),
                      const SizedBox(width: 6),
                      Text(
                        "Tap to show Questions (${_messages.first.clarifyingQuestions.length})",
                        style: const TextStyle(fontSize: 12, color: Color(0xFF0052CC), fontWeight: FontWeight.w600),
                      ),
                    ],
                  ),
                ),
              )
            else
              _buildQuickReplyPanel(_messages.first.clarifyingQuestions),
          ],

          // --- MODERN INPUT AREA ---
          if (!_isOffline && _remainingToday <= 0)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
              color: const Color(0xFFFEF2F2),
              child: Row(
                children: [
                  const Icon(Icons.info_outline_rounded, size: 14, color: Color(0xFFDC2626)),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      "Daily limit reached ($_dailyLimit/$_dailyLimit). Resets tonight at 12:00 AM.",
                      style: const TextStyle(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFFB91C1C),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          Container(
            decoration: BoxDecoration(
              color: Colors.white,
              boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.03), blurRadius: 10, offset: const Offset(0, -5))]
            ),
            child: SafeArea(
              top: false,
              bottom: MediaQuery.of(context).viewInsets.bottom == 0,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (!_isOffline) _buildDailyUsageBanner(),
                  if (!_isOffline) _buildAiModeSelector(),
                  if (_isOffline) _buildOfflineTopBar(),
                  _buildSuggestionBar(),
                  Padding(
                    padding: EdgeInsets.symmetric(
                      horizontal: 16.0,
                      vertical: MediaQuery.of(context).viewInsets.bottom > 0 ? 6.0 : 12.0,
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 16),
                            decoration: BoxDecoration(
                              color: const Color(0xFFF5F8FC),
                              borderRadius: BorderRadius.circular(24),
                              border: Border.all(
                                color: _isListening ? const Color(0xFFE53935) : Colors.grey.shade200,
                                width: _isListening ? 1.5 : 1.0,
                              ),
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: TextField(
                                    controller: _textController, 
                                    focusNode: _focusNode,
                                    onSubmitted: _handleSubmitted, 
                                    decoration: InputDecoration(
                                      hintText: _isListening
                                          ? 'Listening... Speak your symptoms...'
                                          : (!_isOffline && _remainingToday <= 0)
                                              ? 'Daily limit reached (resets at 12:00 AM)...'
                                              : 'Describe symptoms or tap mic...',
                                      hintStyle: TextStyle(
                                        color: _isListening
                                            ? const Color(0xFFE53935)
                                            : (!_isOffline && _remainingToday <= 0)
                                                ? Colors.grey.shade400
                                                : Colors.grey.shade500,
                                        fontSize: 13.5,
                                        fontWeight: _isListening ? FontWeight.w600 : FontWeight.normal,
                                      ),
                                      border: InputBorder.none,
                                      focusedBorder: InputBorder.none,
                                      enabledBorder: InputBorder.none,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                InkWell(
                                  onTap: _toggleListening,
                                  borderRadius: BorderRadius.circular(20),
                                  child: Container(
                                    padding: const EdgeInsets.all(6),
                                    decoration: BoxDecoration(
                                      color: _isListening ? const Color(0xFFFEE2E2) : Colors.transparent,
                                      shape: BoxShape.circle,
                                    ),
                                    child: Icon(
                                      _isListening ? Icons.mic_rounded : Icons.mic_none_rounded,
                                      size: 20,
                                      color: _isListening ? const Color(0xFFE53935) : const Color(0xFF0052CC),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        // Stop button while loading, send button otherwise
                        AnimatedSwitcher(
                          duration: const Duration(milliseconds: 200),
                          child: _isLoading
                              ? Container(
                                  key: const ValueKey('stop'),
                                  decoration: const BoxDecoration(color: Color(0xFFE53935), shape: BoxShape.circle),
                                  child: IconButton(
                                    icon: const Icon(Icons.stop_rounded),
                                    color: Colors.white,
                                    onPressed: _stopAnalysis,
                                    tooltip: 'Stop analysis',
                                  ),
                                )
                              : Container(
                                  key: const ValueKey('send'),
                                  decoration: BoxDecoration(
                                    color: (!_isOffline && _remainingToday <= 0) ? Colors.grey.shade400 : const Color(0xFF0052CC),
                                    shape: BoxShape.circle,
                                  ),
                                  child: IconButton(
                                    icon: const Icon(Icons.send_rounded),
                                    color: Colors.white,
                                    onPressed: () => _handleSubmitted(_textController.text),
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
        ],
      ),
      ),
    );
  }

  Widget _buildAiModeSelector() {
    final isKeyboardOpen = MediaQuery.of(context).viewInsets.bottom > 0;
    return Container(
      width: double.infinity,
      padding: EdgeInsets.symmetric(horizontal: 14, vertical: isKeyboardOpen ? 3 : 6),
      decoration: BoxDecoration(
        color: const Color(0xFFFAFBFD),
        border: Border(
          bottom: BorderSide(color: Colors.grey.shade200, width: 0.8),
        ),
      ),
      child: Row(
        children: [
          Tooltip(
            message: 'Deep Clinical: Thorough medical reasoning, history checks, and drug safety analysis.',
            triggerMode: TooltipTriggerMode.longPress,
            preferBelow: false,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4.5),
              decoration: BoxDecoration(
                color: const Color(0xFF7C3AED),
                borderRadius: BorderRadius.circular(14),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF7C3AED).withOpacity(0.2),
                    blurRadius: 4,
                    offset: const Offset(0, 1),
                  )
                ],
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.psychology_rounded,
                    size: 13,
                    color: Colors.white,
                  ),
                  SizedBox(width: 4),
                  Text(
                    'Deep Clinical',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: Colors.white,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const Spacer(),
          Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: _toggleUsageBanner,
              borderRadius: BorderRadius.circular(10),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 7,
                      height: 7,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: _usagePercentage > 50
                            ? const Color(0xFF22C55E)
                            : (_usagePercentage > 20
                                ? const Color(0xFFF59E0B)
                                : const Color(0xFFEF4444)),
                      ),
                    ),
                    const SizedBox(width: 6),
                    const Text(
                      'Gemini Models',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFF475569),
                      ),
                    ),
                    const SizedBox(width: 3),
                    Icon(
                      _isUsageBannerCollapsed
                          ? Icons.keyboard_arrow_up_rounded
                          : Icons.keyboard_arrow_down_rounded,
                      size: 16,
                      color: const Color(0xFF64748B),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildOfflineTopBar() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xFFFAFBFD),
        border: Border(
          bottom: BorderSide(color: Colors.grey.shade200, width: 0.8),
        ),
      ),
      child: Row(
        children: [
          InkWell(
            onTap: () => setState(() => _isOfflineBannerCollapsed = !_isOfflineBannerCollapsed),
            borderRadius: BorderRadius.circular(12),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: const Color(0xFFFEF3C7),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: const Color(0xFFFDE68A)),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(Icons.wifi_off_rounded, size: 12, color: Color(0xFF92400E)),
                  const SizedBox(width: 4),
                  const Text(
                    'Offline Mode',
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFF92400E),
                    ),
                  ),
                  const SizedBox(width: 3),
                  Icon(
                    _isOfflineBannerCollapsed
                        ? Icons.keyboard_arrow_down_rounded
                        : Icons.keyboard_arrow_up_rounded,
                    size: 14,
                    color: const Color(0xFF92400E),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildChatModeTabs() {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 6),
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: const Color(0xFFE2E8F0),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Expanded(
            child: GestureDetector(
              onTap: () {
                if (_selectedChatTab != 0) {
                  setState(() {
                    _selectedChatTab = 0;
                    _quickReplyAnswers.clear();
                    _quickReplyDismissed = false;
                  });
                }
              },
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 8),
                decoration: BoxDecoration(
                  color: _selectedChatTab == 0 ? Colors.white : Colors.transparent,
                  borderRadius: BorderRadius.circular(12),
                  boxShadow: _selectedChatTab == 0
                      ? [
                          BoxShadow(
                            color: Colors.black.withOpacity(0.06),
                            blurRadius: 4,
                            offset: const Offset(0, 2),
                          ),
                        ]
                      : null,
                ),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        Icons.person_rounded,
                        size: 16,
                        color: _selectedChatTab == 0 ? const Color(0xFF0052CC) : const Color(0xFF64748B),
                      ),
                      const SizedBox(width: 5),
                      Text(
                        'For Myself',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: _selectedChatTab == 0 ? FontWeight.w800 : FontWeight.w600,
                          color: _selectedChatTab == 0 ? const Color(0xFF0052CC) : const Color(0xFF64748B),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 4),
          Expanded(
            child: GestureDetector(
              onTap: () {
                if (_selectedChatTab != 1) {
                  setState(() {
                    _selectedChatTab = 1;
                    _quickReplyAnswers.clear();
                    _quickReplyDismissed = false;
                  });
                  if (_activeDependent == null) {
                    _showDependentProfileSheet();
                  }
                }
              },
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 8),
                decoration: BoxDecoration(
                  color: _selectedChatTab == 1 ? const Color(0xFF00875A) : Colors.transparent,
                  borderRadius: BorderRadius.circular(12),
                  boxShadow: _selectedChatTab == 1
                      ? [
                          BoxShadow(
                            color: const Color(0xFF00875A).withOpacity(0.25),
                            blurRadius: 4,
                            offset: const Offset(0, 2),
                          ),
                        ]
                      : null,
                ),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        Icons.family_restroom_rounded,
                        size: 16,
                        color: _selectedChatTab == 1 ? Colors.white : const Color(0xFF64748B),
                      ),
                      const SizedBox(width: 5),
                      Text(
                        'For Dependent / Family',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: _selectedChatTab == 1 ? FontWeight.w800 : FontWeight.w600,
                          color: _selectedChatTab == 1 ? Colors.white : const Color(0xFF64748B),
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
    );
  }

  Widget _buildDependentSetupPrompt() {
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Container(
          padding: const EdgeInsets.all(22),
          decoration: BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: const Color(0xFFE2E8F0)),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withOpacity(0.04),
                blurRadius: 12,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: const Color(0xFFF0FDF4),
                  shape: BoxShape.circle,
                  border: Border.all(color: const Color(0xFFBBF7D0)),
                ),
                child: const Icon(Icons.family_restroom_rounded, size: 40, color: Color(0xFF00875A)),
              ),
              const SizedBox(height: 16),
              const Text(
                'Consultation for Dependent / Family',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                  color: Color(0xFF0A2540),
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'This tab is dedicated for consulting on behalf of your child, mother, father, spouse, or other family member.\n\nPlease fill in their medical details so AI dosage calculations and safety guidance are tailored specifically for them.',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  color: Color(0xFF64748B),
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 20),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  onPressed: _showDependentProfileSheet,
                  icon: const Icon(Icons.assignment_ind_rounded, size: 20),
                  label: const Text('Fill Medical Details', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF00875A),
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(vertical: 13),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    elevation: 0,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildActiveDependentBanner() {
    if (_activeDependent == null) return const SizedBox.shrink();
    final rel = _activeDependent!['relationship'] ?? 'Family Member';
    final name = (_activeDependent!['name']?.toString().trim().isNotEmpty == true)
        ? _activeDependent!['name'].toString().trim()
        : rel;
    final age = _activeDependent!['age'] ?? '';
    final weight = _activeDependent!['weight'] ?? '';
    final weightUnit = _activeDependent!['weight_unit'] ?? 'kg';
    final allergies = _activeDependent!['allergies']?.toString() ?? 'None';
    final chronic = _activeDependent!['chronic_condition']?.toString() ?? 'None';
    final meds = _activeDependent!['current_medications']?.toString() ?? 'None';

    final ageDisplay = age.toString().isNotEmpty ? '$age yrs' : '';
    final weightDisplay = weight.toString().isNotEmpty ? '$weight $weightUnit' : '';
    final detailsList = [ageDisplay, weightDisplay].where((s) => s.isNotEmpty).join(' • ');

    return Container(
      width: double.infinity,
      margin: const EdgeInsets.fromLTRB(16, 2, 16, 6),
      decoration: BoxDecoration(
        color: const Color(0xFFF0FDF4),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: const Color(0xFF86EFAC), width: 1.2),
        boxShadow: [
          BoxShadow(
            color: const Color(0xFF16A34A).withOpacity(0.06),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: _toggleDependentBanner,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: AnimatedCrossFade(
              duration: const Duration(milliseconds: 200),
              crossFadeState: _isDependentBannerCollapsed
                  ? CrossFadeState.showSecond
                  : CrossFadeState.showFirst,
              firstChild: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(4.5),
                        decoration: BoxDecoration(
                          color: const Color(0xFFDCFCE7),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Icon(Icons.family_restroom_rounded, size: 16, color: Color(0xFF166534)),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: RichText(
                          overflow: TextOverflow.ellipsis,
                          text: TextSpan(
                            style: const TextStyle(fontSize: 13.0, color: Color(0xFF14532D)),
                            children: [
                              const TextSpan(text: 'Consulting for: ', style: TextStyle(fontWeight: FontWeight.w500)),
                              TextSpan(
                                text: '$name ($rel)',
                                style: const TextStyle(fontWeight: FontWeight.w800),
                              ),
                              if (detailsList.isNotEmpty)
                                TextSpan(
                                  text: '  [$detailsList]',
                                  style: const TextStyle(fontSize: 11.5, color: Color(0xFF166534), fontWeight: FontWeight.w600),
                                ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      const Icon(
                        Icons.keyboard_arrow_up_rounded,
                        size: 20,
                        color: Color(0xFF166534),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      InkWell(
                        onTap: _showDependentProfileSheet,
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: const Color(0xFF86EFAC)),
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.edit_outlined, size: 12, color: Color(0xFF166534)),
                              SizedBox(width: 4),
                              Text(
                                'Edit Profile',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: Color(0xFF166534),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      InkWell(
                        onTap: () async {
                          final confirmed = await showDialog<bool>(
                            context: context,
                            builder: (ctx) => AlertDialog(
                              backgroundColor: Colors.white,
                              surfaceTintColor: Colors.transparent,
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                              title: const Text('Switch Person?', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16, color: Color(0xFF0A2540))),
                              content: const Text(
                                'This will switch the active consultation to another family member or child.',
                                style: TextStyle(fontSize: 13.5, color: Color(0xFF475569)),
                              ),
                              actionsPadding: const EdgeInsets.only(right: 14, bottom: 12),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.pop(ctx, false),
                                  child: const Text('Cancel', style: TextStyle(color: Colors.grey)),
                                ),
                                ElevatedButton(
                                  onPressed: () => Navigator.pop(ctx, true),
                                  style: ElevatedButton.styleFrom(
                                    backgroundColor: const Color(0xFF00875A),
                                    foregroundColor: Colors.white,
                                    elevation: 0,
                                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                                  ),
                                  child: const Text('Switch Person', style: TextStyle(fontWeight: FontWeight.bold)),
                                ),
                              ],
                            ),
                          );
                          if (confirmed == true) {
                            await _setActiveDependent(null);
                            _resetDependentChat();
                            _showDependentProfileSheet();
                          }
                        },
                        borderRadius: BorderRadius.circular(8),
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: const Color(0xFFCBD5E1)),
                          ),
                          child: const Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.swap_horiz_rounded, size: 13, color: Color(0xFF475569)),
                              SizedBox(width: 4),
                              Text(
                                'Switch Person',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: Color(0xFF475569),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                  if ((allergies != 'None' && allergies.trim().isNotEmpty) ||
                      (chronic != 'None' && chronic.trim().isNotEmpty) ||
                      (meds != 'None' && meds.trim().isNotEmpty)) ...[
                    const SizedBox(height: 7),
                    Wrap(
                      spacing: 6,
                      runSpacing: 5,
                      children: [
                        if (allergies != 'None' && allergies.trim().isNotEmpty)
                          _buildBannerBadge(
                            icon: Icons.warning_amber_rounded,
                            label: 'Allergies: $allergies',
                            color: const Color(0xFFB45309),
                            bgColor: const Color(0xFFFEF3C7),
                          ),
                        if (chronic != 'None' && chronic.trim().isNotEmpty)
                          _buildBannerBadge(
                            icon: Icons.monitor_heart_outlined,
                            label: 'Chronic: $chronic',
                            color: const Color(0xFF166534),
                            bgColor: const Color(0xFFDCFCE7),
                          ),
                        if (meds != 'None' && meds.trim().isNotEmpty)
                          _buildBannerBadge(
                            icon: Icons.medication_outlined,
                            label: 'Meds: $meds',
                            color: const Color(0xFF166534),
                            bgColor: const Color(0xFFDCFCE7),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
              secondChild: Row(
                children: [
                  Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      color: const Color(0xFFDCFCE7),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: const Icon(Icons.family_restroom_rounded, size: 14, color: Color(0xFF166534)),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: RichText(
                      overflow: TextOverflow.ellipsis,
                      text: TextSpan(
                        style: const TextStyle(fontSize: 12.0, color: Color(0xFF14532D)),
                        children: [
                          const TextSpan(text: 'Consulting for: ', style: TextStyle(fontWeight: FontWeight.w500)),
                          TextSpan(
                            text: '$name ($rel)',
                            style: const TextStyle(fontWeight: FontWeight.w800),
                          ),
                          if (detailsList.isNotEmpty)
                            TextSpan(
                              text: ' • $detailsList',
                              style: const TextStyle(fontSize: 11, color: Color(0xFF166534), fontWeight: FontWeight.w600),
                            ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  const Icon(
                    Icons.keyboard_arrow_down_rounded,
                    size: 18,
                    color: Color(0xFF166534),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildBannerBadge({
    required IconData icon,
    required String label,
    required Color color,
    required Color bgColor,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: bgColor,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: color),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              label,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10.5,
                color: color,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildDeleteOptionTile({
    required IconData icon,
    required Color iconColor,
    required Color bgColor,
    required Color borderColor,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
    bool isDestructive = false,
  }) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(12),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: borderColor, width: 1.2),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(9),
                  border: Border.all(color: borderColor),
                ),
                child: Icon(icon, size: 18, color: iconColor),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w800,
                        color: isDestructive ? const Color(0xFF991B1B) : const Color(0xFF0A2540),
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: isDestructive ? const Color(0xFFB91C1C) : const Color(0xFF475569),
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 4),
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Icon(
                  Icons.chevron_right_rounded,
                  size: 18,
                  color: isDestructive ? const Color(0xFFDC2626) : const Color(0xFF64748B),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _setActiveDependent(Map<String, dynamic>? data) async {
    setState(() {
      _activeDependent = data;
    });
    try {
      final prefs = await SharedPreferences.getInstance();
      final userId = prefs.getInt('user_id') ?? 0;
      final activeKey = 'active_dependent_profile_${userId}_v1';
      final lastKey = 'last_dependent_profile_${userId}_v1';
      if (data != null) {
        final encoded = jsonEncode(data);
        await prefs.setString(activeKey, encoded);
        await prefs.setString(lastKey, encoded);
        await prefs.setString('active_dependent_profile_v1', encoded);
        await prefs.setString('last_dependent_profile_v1', encoded);
        _rememberedDependent = data;
      } else {
        await prefs.remove(activeKey);
        await prefs.remove('active_dependent_profile_v1');
      }
    } catch (_) {}
  }

  Future<void> _loadRememberedDependent() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final userId = prefs.getInt('user_id') ?? 0;
      final activeKey = 'active_dependent_profile_${userId}_v1';
      final lastKey = 'last_dependent_profile_${userId}_v1';

      // 1. Maintain active dependent session across app restarts until user presses X or Switch to Me
      final activeRaw = prefs.getString(activeKey) ?? prefs.getString('active_dependent_profile_v1');
      if (activeRaw != null && activeRaw.isNotEmpty) {
        final decodedActive = jsonDecode(activeRaw);
        if (decodedActive is Map) {
          final map = Map<String, dynamic>.from(decodedActive);
          if (mounted) {
            setState(() {
              _activeDependent = map;
            });
          } else {
            _activeDependent = map;
          }
        }
      }

      // 2. Load last profile for pre-filling the sheet
      final raw = prefs.getString(lastKey) ?? prefs.getString('last_dependent_profile_v1');
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          _rememberedDependent = Map<String, dynamic>.from(decoded);
        }
      }
    } catch (_) {}
  }

  void _showDependentProfileSheet() {
    final existing = _activeDependent;
    final initial = existing ?? _rememberedDependent;
    String selectedRel = initial?['relationship']?.toString() ?? 'Child';
    final nameCtrl = TextEditingController(text: initial?['name']?.toString() ?? '');
    final ageCtrl = TextEditingController(text: initial?['age']?.toString() ?? '');
    final weightCtrl = TextEditingController(text: initial?['weight']?.toString() ?? '');
    String weightUnit = initial?['weight_unit']?.toString() ?? 'kg';
    String selectedGender = initial?['gender']?.toString() ?? 'Male';
    final allergyCtrl = TextEditingController(text: initial?['allergies']?.toString() ?? 'None');
    final chronicCtrl = TextEditingController(text: initial?['chronic_condition']?.toString() ?? 'None');
    final medsCtrl = TextEditingController(text: initial?['current_medications']?.toString() ?? 'None');
    String? ageErrorText;

    InputDecoration buildSheetInputDecoration({
      required String hintText,
      required IconData prefixIcon,
      String? suffixText,
      String? errorText,
    }) {
      return InputDecoration(
        hintText: hintText,
        hintStyle: TextStyle(fontSize: 13, color: Colors.grey.shade400),
        prefixIcon: Icon(prefixIcon, size: 18, color: const Color(0xFF64748B)),
        suffixText: suffixText,
        suffixStyle: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF475569)),
        errorText: errorText,
        errorStyle: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: Color(0xFFE53935)),
        errorMaxLines: 2,
        contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
        filled: true,
        fillColor: const Color(0xFFF8FAFC),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: Color(0xFFCBD5E1)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(
            color: errorText != null ? const Color(0xFFE53935) : const Color(0xFFE2E8F0),
            width: errorText != null ? 1.5 : 1.0,
          ),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: BorderSide(
            color: errorText != null ? const Color(0xFFE53935) : const Color(0xFF00875A),
            width: 1.5,
          ),
        ),
        errorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: Color(0xFFE53935), width: 1.5),
        ),
        focusedErrorBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(12),
          borderSide: const BorderSide(color: Color(0xFFE53935), width: 1.5),
        ),
      );
    }

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (sheetContext, setModalState) {
            final mediaQuery = MediaQuery.of(sheetContext);
            final double bottomInset = mediaQuery.viewInsets.bottom;
            final double maxHeight = mediaQuery.size.height * 0.90;

            return Container(
              constraints: BoxConstraints(maxHeight: maxHeight),
              decoration: const BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
              ),
              child: SafeArea(
                top: false,
                bottom: true,
                child: Padding(
                  padding: EdgeInsets.only(
                    top: 16,
                    left: 20,
                    right: 20,
                    bottom: bottomInset > 0 ? (bottomInset + 16) : 20,
                  ),
                  child: SingleChildScrollView(
                    physics: const BouncingScrollPhysics(),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Center(
                          child: Container(
                            width: 40,
                            height: 4,
                            margin: const EdgeInsets.only(bottom: 14),
                            decoration: BoxDecoration(
                              color: Colors.grey.shade300,
                              borderRadius: BorderRadius.circular(2),
                            ),
                          ),
                        ),
                        Row(
                          children: [
                            Container(
                              padding: const EdgeInsets.all(10),
                              decoration: BoxDecoration(
                                color: const Color(0xFFF0FDF4),
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: const Color(0xFFBBF7D0)),
                              ),
                              child: const Icon(Icons.family_restroom_rounded, color: Color(0xFF00875A), size: 22),
                            ),
                            const SizedBox(width: 12),
                            const Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'Consult for Dependent / Family',
                                    style: TextStyle(
                                      fontSize: 16.5,
                                      fontWeight: FontWeight.w800,
                                      color: Color(0xFF0A2540),
                                    ),
                                  ),
                                  SizedBox(height: 2),
                                  Text(
                                    'Dosing & safety adapt specifically for this person',
                                    style: TextStyle(fontSize: 12, color: Color(0xFF64748B)),
                                  ),
                                ],
                              ),
                            ),
                            IconButton(
                              icon: const Icon(Icons.close_rounded, size: 20, color: Color(0xFF64748B)),
                              onPressed: () => Navigator.pop(ctx),
                            ),
                          ],
                        ),
                        const SizedBox(height: 18),
                        const Text('Relationship', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF334155))),
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            _buildChoiceChip('Child', selectedRel == 'Child', () => setModalState(() => selectedRel = 'Child'), icon: Icons.child_care_rounded),
                            _buildChoiceChip('Mother', selectedRel == 'Mother', () => setModalState(() => selectedRel = 'Mother'), icon: Icons.woman_rounded),
                            _buildChoiceChip('Father', selectedRel == 'Father', () => setModalState(() => selectedRel = 'Father'), icon: Icons.man_rounded),
                            _buildChoiceChip('Elderly Parent', selectedRel == 'Elderly Parent', () => setModalState(() => selectedRel = 'Elderly Parent'), icon: Icons.elderly_rounded),
                            _buildChoiceChip('Spouse / Partner', selectedRel == 'Spouse / Partner', () => setModalState(() => selectedRel = 'Spouse / Partner'), icon: Icons.favorite_border_rounded),
                            _buildChoiceChip('Sibling', selectedRel == 'Sibling', () => setModalState(() => selectedRel = 'Sibling'), icon: Icons.people_outline_rounded),
                            _buildChoiceChip('Other', selectedRel == 'Other', () => setModalState(() => selectedRel = 'Other'), icon: Icons.person_outline_rounded),
                          ],
                        ),
                        const SizedBox(height: 16),
                        const Text('Name', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF334155))),
                        const SizedBox(height: 6),
                        TextField(
                          controller: nameCtrl,
                          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Color(0xFF0A2540)),
                          decoration: buildSheetInputDecoration(
                            hintText: 'e.g. Lucas, Nanay, Tatay, etc.',
                            prefixIcon: Icons.badge_outlined,
                          ),
                        ),
                        const SizedBox(height: 14),
                        const Text('Age (Years) *', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF334155))),
                        const SizedBox(height: 6),
                        TextField(
                          controller: ageCtrl,
                          keyboardType: TextInputType.number,
                          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Color(0xFF0A2540)),
                          onChanged: (val) {
                            final trimmed = val.trim();
                            if (trimmed.isEmpty) {
                              setModalState(() => ageErrorText = null);
                              return;
                            }
                            final parsed = int.tryParse(trimmed);
                            if (parsed == null || parsed <= 0) {
                              setModalState(() => ageErrorText = 'Must be greater than 0');
                              return;
                            }
                            if (parsed > 100) {
                              setModalState(() => ageErrorText = 'Age limit is 100 years');
                              return;
                            }
                            setModalState(() => ageErrorText = null);
                          },
                          decoration: buildSheetInputDecoration(
                            hintText: 'e.g. 5, 12, 65',
                            prefixIcon: Icons.cake_outlined,
                            suffixText: 'years',
                            errorText: ageErrorText,
                          ),
                        ),
                        const SizedBox(height: 14),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              flex: 3,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text('Weight (kg / lbs)', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF334155))),
                                  const SizedBox(height: 6),
                                  TextField(
                                    controller: weightCtrl,
                                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                                    style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Color(0xFF0A2540)),
                                    decoration: buildSheetInputDecoration(
                                      hintText: 'e.g. 18 or 50',
                                      prefixIcon: Icons.monitor_weight_outlined,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              flex: 2,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  const Text('Unit', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF334155))),
                                  const SizedBox(height: 6),
                                  Container(
                                    height: 46,
                                    padding: const EdgeInsets.all(3),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFF1F5F9),
                                      borderRadius: BorderRadius.circular(12),
                                      border: Border.all(color: const Color(0xFFE2E8F0)),
                                    ),
                                    child: Row(
                                      children: [
                                        Expanded(
                                          child: GestureDetector(
                                            onTap: () => setModalState(() => weightUnit = 'kg'),
                                            child: Container(
                                              decoration: BoxDecoration(
                                                color: weightUnit == 'kg' ? const Color(0xFF00875A) : Colors.transparent,
                                                borderRadius: BorderRadius.circular(9),
                                              ),
                                              alignment: Alignment.center,
                                              child: Text(
                                                'kg',
                                                style: TextStyle(
                                                  fontSize: 12.5,
                                                  fontWeight: FontWeight.bold,
                                                  color: weightUnit == 'kg' ? Colors.white : const Color(0xFF475569),
                                                ),
                                              ),
                                            ),
                                          ),
                                        ),
                                        Expanded(
                                          child: GestureDetector(
                                            onTap: () => setModalState(() => weightUnit = 'lbs'),
                                            child: Container(
                                              decoration: BoxDecoration(
                                                color: weightUnit == 'lbs' ? const Color(0xFF00875A) : Colors.transparent,
                                                borderRadius: BorderRadius.circular(9),
                                              ),
                                              alignment: Alignment.center,
                                              child: Text(
                                                'lbs',
                                                style: TextStyle(
                                                  fontSize: 12.5,
                                                  fontWeight: FontWeight.bold,
                                                  color: weightUnit == 'lbs' ? Colors.white : const Color(0xFF475569),
                                                ),
                                              ),
                                            ),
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
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            const Icon(Icons.info_outline_rounded, size: 14, color: Color(0xFF00875A)),
                            const SizedBox(width: 5),
                            Expanded(
                              child: Text(
                                'Weight helps calculate accurate pediatric and weight-based medication dosing.',
                                style: TextStyle(fontSize: 11, color: Colors.grey.shade600, fontWeight: FontWeight.w500),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 16),
                        const Text('Gender', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF334155))),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(
                              child: _buildChoiceChip('Male', selectedGender == 'Male', () => setModalState(() => selectedGender = 'Male'), icon: Icons.male_rounded),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: _buildChoiceChip('Female', selectedGender == 'Female', () => setModalState(() => selectedGender = 'Female'), icon: Icons.female_rounded),
                            ),
                          ],
                        ),
                        const SizedBox(height: 16),
                        const Text('Known Allergies', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF334155))),
                        const SizedBox(height: 6),
                        TextField(
                          controller: allergyCtrl,
                          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Color(0xFF0A2540)),
                          decoration: buildSheetInputDecoration(
                            hintText: 'e.g. None, Penicillin, Seafood',
                            prefixIcon: Icons.warning_amber_rounded,
                          ),
                        ),
                        const SizedBox(height: 14),
                        const Text('Chronic Conditions', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF334155))),
                        const SizedBox(height: 6),
                        TextField(
                          controller: chronicCtrl,
                          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Color(0xFF0A2540)),
                          decoration: buildSheetInputDecoration(
                            hintText: 'e.g. None, Asthma, Diabetes, Hypertension',
                            prefixIcon: Icons.monitor_heart_outlined,
                          ),
                        ),
                        const SizedBox(height: 14),
                        const Text('Current Medications', style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF334155))),
                        const SizedBox(height: 6),
                        TextField(
                          controller: medsCtrl,
                          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Color(0xFF0A2540)),
                          decoration: buildSheetInputDecoration(
                            hintText: 'e.g. None, Inhaler, Maintenance medicines',
                            prefixIcon: Icons.medication_outlined,
                          ),
                        ),
                        const SizedBox(height: 22),
                        SizedBox(
                          width: double.infinity,
                          child: ElevatedButton.icon(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF00875A),
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(vertical: 14),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                              elevation: 0,
                            ),
                            icon: Icon(existing != null ? Icons.check_circle_outline_rounded : Icons.chat_bubble_outline_rounded, size: 18),
                            onPressed: () {
                              final ageText = ageCtrl.text.trim();
                              final parsedAge = int.tryParse(ageText);
                              if (ageText.isEmpty) {
                                setModalState(() => ageErrorText = 'Please enter an age');
                                return;
                              }
                              if (parsedAge == null || parsedAge <= 0) {
                                setModalState(() => ageErrorText = 'Must be greater than 0');
                                return;
                              }
                              if (parsedAge > 100) {
                                setModalState(() => ageErrorText = 'Age limit is 100 years');
                                return;
                              }
                              final depData = {
                                'is_dependent': true,
                                'relationship': selectedRel,
                                'name': nameCtrl.text.trim(),
                                'age': ageText,
                                'age_unit': 'years',
                                'gender': selectedGender,
                                'weight': weightCtrl.text.trim(),
                                'weight_unit': weightUnit,
                                'allergies': allergyCtrl.text.trim().isEmpty ? 'None' : allergyCtrl.text.trim(),
                                'chronic_condition': chronicCtrl.text.trim().isEmpty ? 'None' : chronicCtrl.text.trim(),
                                'current_medications': medsCtrl.text.trim().isEmpty ? 'None' : medsCtrl.text.trim(),
                              };
                              _setActiveDependent(depData);
                              setState(() {
                                _selectedChatTab = 1;
                              });
                              if (_dependentMessages.length <= 1) {
                                _resetDependentChat();
                              }
                              Navigator.pop(ctx);
                              final displayName = nameCtrl.text.trim().isNotEmpty ? nameCtrl.text.trim() : selectedRel;
                              AppToast.showSuccess(
                                context,
                                title: 'Consultation Active',
                                message: 'Now consulting for $displayName ($selectedRel)',
                              );
                            },
                            label: Text(
                              existing != null ? 'Update Dependent Profile' : 'Start Consultation for $selectedRel',
                              style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
                            ),
                          ),
                        ),
                        if (existing != null) ...[
                          const SizedBox(height: 8),
                          SizedBox(
                            width: double.infinity,
                            child: TextButton.icon(
                              onPressed: () async {
                                await _setActiveDependent(null);
                                _resetDependentChat();
                                Navigator.pop(ctx);
                                AppToast.showInfo(
                                  context,
                                  title: 'Dependent Cleared',
                                  message: 'Cleared dependent profile. You can set up another family member anytime.',
                                );
                              },
                              icon: const Icon(Icons.refresh_rounded, size: 16, color: Color(0xFF64748B)),
                              label: const Text(
                                'Clear & Start Fresh for Another Person',
                                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: Color(0xFF64748B)),
                              ),
                            ),
                          ),
                        ],
                        const SizedBox(height: 12),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildChoiceChip(String label, bool isSelected, VoidCallback onTap, {IconData? icon}) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8.5),
        decoration: BoxDecoration(
          color: isSelected ? const Color(0xFFF0FDF4) : const Color(0xFFF8FAFC),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: isSelected ? const Color(0xFF00875A) : const Color(0xFFCBD5E1),
            width: isSelected ? 1.5 : 1.0,
          ),
        ),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (icon != null) ...[
                Icon(
                  icon,
                  size: 16,
                  color: isSelected ? const Color(0xFF00875A) : const Color(0xFF64748B),
                ),
                const SizedBox(width: 6),
              ],
              Text(
                label,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: isSelected ? FontWeight.w800 : FontWeight.w600,
                  color: isSelected ? const Color(0xFF00875A) : const Color(0xFF475569),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildSuggestionBar() {
    if (_symptomSuggestions.isEmpty) {
      return const SizedBox.shrink();
    }

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.only(top: 8, bottom: 6, left: 14, right: 14),
      decoration: BoxDecoration(
        color: const Color(0xFFFAFBFD),
        border: Border(
          bottom: BorderSide(color: Colors.grey.shade200, width: 0.8),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const Icon(Icons.auto_awesome_rounded, size: 13, color: Color(0xFF0052CC)),
              const SizedBox(width: 5),
              Text(
                "Suggested Symptoms (${_symptomSuggestions.length})",
                style: const TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF0A2540),
                  letterSpacing: 0.2,
                ),
              ),
              const Spacer(),
              GestureDetector(
                onTap: () {
                  setState(() {
                    _symptomSuggestions = [];
                  });
                },
                child: Padding(
                  padding: const EdgeInsets.all(2.0),
                  child: Icon(Icons.close_rounded, size: 15, color: Colors.grey.shade400),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            physics: const BouncingScrollPhysics(),
            child: Row(
              children: _symptomSuggestions.map((symptom) {
                final icon = symptom['icon'] as String? ?? '🩺';
                final label = symptom['label'] as String? ?? '';
                final cleanEnglish = symptom['english'] as String? ?? '';
                final tagalog = symptom['tagalog'] as String? ?? '';
                final displayTitle = tagalog.isNotEmpty ? '$cleanEnglish ($tagalog)' : label;

                return Padding(
                  padding: const EdgeInsets.only(right: 8.0),
                  child: Material(
                    color: Colors.transparent,
                    child: InkWell(
                      onTap: () => _applySymptomSuggestion(symptom),
                      borderRadius: BorderRadius.circular(20),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6.5),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF0F5FF),
                          borderRadius: BorderRadius.circular(20),
                          border: Border.all(color: const Color(0xFFCCE0FF), width: 1),
                          boxShadow: [
                            BoxShadow(
                              color: const Color(0xFF0052CC).withValues(alpha: 0.04),
                              blurRadius: 4,
                              offset: const Offset(0, 1),
                            ),
                          ],
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(icon, style: const TextStyle(fontSize: 13.5)),
                            const SizedBox(width: 6),
                            Text(
                              displayTitle,
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFF0052CC),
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
          ),
        ],
      ),
    );
  }

  Widget _buildQuickReplyPanel(List<dynamic> questions) {
    final mediaQuery = MediaQuery.of(context);
    final double screenHeight = mediaQuery.size.height;
    final double keyboardHeight = mediaQuery.viewInsets.bottom;
    final bool isKeyboardOpen = keyboardHeight > 0;
    final double availableHeight = (screenHeight - keyboardHeight - mediaQuery.padding.top - kToolbarHeight).clamp(100.0, screenHeight);

    // Dynamic responsive height: scales safely across ALL screen sizes & resolutions
    final double maxPanelHeight = isKeyboardOpen
        ? (availableHeight * 0.38).clamp(90.0, 135.0)
        : (screenHeight * 0.30).clamp(160.0, 240.0);

    return Container(
      constraints: BoxConstraints(maxHeight: maxPanelHeight),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border(top: BorderSide(color: Colors.grey.shade200)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Header with dismiss
          Padding(
            padding: EdgeInsets.fromLTRB(16, isKeyboardOpen ? 4 : 8, 8, 0),
            child: Row(
              children: [
                const Icon(Icons.quiz_outlined, size: 15, color: Color(0xFF0052CC)),
                const SizedBox(width: 6),
                const Expanded(child: Text("Quick Reply", style: TextStyle(fontWeight: FontWeight.bold, color: Color(0xFF0A2540), fontSize: 12))),
                GestureDetector(
                  onTap: () => setState(() => _quickReplyDismissed = true),
                  child: Padding(
                    padding: EdgeInsets.all(isKeyboardOpen ? 4 : 8),
                    child: const Icon(Icons.close, size: 16, color: Colors.grey),
                  ),
                ),
              ],
            ),
          ),
          // Scrollable content
          Flexible(
            child: SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(16, isKeyboardOpen ? 2 : 4, 16, isKeyboardOpen ? 4 : 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ...questions.asMap().entries.map((entry) {
                    final int fallbackId = entry.key;
                    final q = entry.value;
                    final int qId = (q['id'] as num?)?.toInt() ?? fallbackId;
                    final String type = q['type'] as String? ?? 'multiple_choice';
                    final bool isMulti = _isMultiSelectQuestion(q);
                    final String text = q['question_text'] as String? ?? q['question'] as String? ?? '';
                    final currentAnswer = _quickReplyAnswers[qId];
                    final bool isOtherSelected = _otherSelectedQuestions.contains(qId);

                    Widget inputWidget = const SizedBox.shrink();
                    
                    if (type == 'slider') {
                      double currentVal = (currentAnswer ?? q['min'] ?? 1).toDouble();
                      inputWidget = Row(
                        children: [
                          Expanded(
                            child: SliderTheme(
                              data: SliderThemeData(overlayShape: SliderComponentShape.noOverlay),
                              child: Slider(
                                value: currentVal,
                                min: (q['min'] ?? 1).toDouble(),
                                max: (q['max'] ?? 10).toDouble(),
                                divisions: ((q['max'] ?? 10) - (q['min'] ?? 1)).toInt(),
                                label: currentVal.round().toString(),
                                activeColor: const Color(0xFF0052CC),
                                onChanged: (val) => setState(() => _quickReplyAnswers[qId] = val.round()),
                              ),
                            ),
                          ),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                            decoration: BoxDecoration(color: const Color(0xFF0052CC), borderRadius: BorderRadius.circular(6)),
                            child: Text("${currentVal.round()}", style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 12)),
                          ),
                        ],
                      );
                    } else if (type == 'yes_no') {
                      inputWidget = Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            children: [
                              _quickChip("Yes", !isOtherSelected && currentAnswer == "Yes", () => _selectStandardOption(qId, "Yes")),
                              _quickChip("No", !isOtherSelected && currentAnswer == "No", () => _selectStandardOption(qId, "No")),
                              _quickChip("Other", isOtherSelected, () => _toggleOther(qId)),
                            ],
                          ),
                          if (isOtherSelected) ...[
                            const SizedBox(height: 6),
                            SizedBox(
                              height: 36,
                              child: TextField(
                                controller: _getOtherController(qId),
                                onChanged: (val) {
                                  _quickReplyAnswers[qId] = val.trim().isNotEmpty ? "Other: $val" : "Other";
                                },
                                decoration: InputDecoration(
                                  hintText: "e.g. only vomiting, occasional, etc.",
                                  hintStyle: TextStyle(fontSize: 11, color: Colors.grey.shade400),
                                  isDense: true,
                                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide(color: Colors.grey.shade300)),
                                  focusedBorder: const OutlineInputBorder(
                                    borderRadius: BorderRadius.all(Radius.circular(8)),
                                    borderSide: BorderSide(color: Color(0xFF0052CC), width: 1.2),
                                  ),
                                ),
                                style: const TextStyle(fontSize: 12),
                              ),
                            ),
                          ],
                        ],
                      );
                    } else if (type == 'multiple_choice' || isMulti) {
                      List<String> rawOptions = List<String>.from(q['options'] ?? []);
                      List<String> options = rawOptions.where((o) => !o.toLowerCase().startsWith('other')).toList();
                      final List<String> multiSelected = currentAnswer is List
                          ? List<String>.from(currentAnswer.map((e) => e.toString()))
                          : <String>[];

                      inputWidget = Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            children: [
                              ...options.map((opt) {
                                final bool isSelected = isMulti
                                    ? multiSelected.contains(opt)
                                    : (!isOtherSelected && currentAnswer == opt);
                                return _quickChip(
                                  opt,
                                  isSelected,
                                  () => isMulti
                                      ? _toggleMultiOption(qId, opt)
                                      : _selectStandardOption(qId, opt),
                                  isMulti: isMulti,
                                );
                              }),
                              _quickChip(
                                "Other",
                                isOtherSelected,
                                () => _toggleOther(qId, isMulti: isMulti),
                                isMulti: isMulti,
                              ),
                            ],
                          ),
                          if (isOtherSelected) ...[
                            const SizedBox(height: 6),
                            SizedBox(
                              height: 36,
                              child: TextField(
                                controller: _getOtherController(qId),
                                onChanged: (val) {
                                  if (!isMulti) {
                                    _quickReplyAnswers[qId] = val.trim().isNotEmpty ? "Other: $val" : "Other";
                                  }
                                },
                                decoration: InputDecoration(
                                  hintText: "Please specify (type here...)",
                                  hintStyle: TextStyle(fontSize: 11, color: Colors.grey.shade400),
                                  isDense: true,
                                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(8),
                                    borderSide: BorderSide(color: Colors.grey.shade300),
                                  ),
                                  focusedBorder: const OutlineInputBorder(
                                    borderRadius: BorderRadius.all(Radius.circular(8)),
                                    borderSide: BorderSide(color: Color(0xFF0052CC), width: 1.2),
                                  ),
                                ),
                                style: const TextStyle(fontSize: 12),
                              ),
                            ),
                          ],
                        ],
                      );
                    }

                    return Padding(
                      padding: const EdgeInsets.only(bottom: 8.0),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(text, style: const TextStyle(fontSize: 12, color: Color(0xFF0A2540), fontWeight: FontWeight.w500)),
                          if (isMulti) ...[
                            const SizedBox(height: 2),
                            Text(
                              "Select all that apply",
                              style: TextStyle(fontSize: 10.5, color: Colors.grey.shade600, fontStyle: FontStyle.italic),
                            ),
                          ],
                          const SizedBox(height: 4),
                          inputWidget,
                        ],
                      ),
                    );
                  }),
                  const SizedBox(height: 4),
                  SizedBox(
                    width: double.infinity,
                    height: 38,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF0052CC),
                        foregroundColor: Colors.white,
                        elevation: 0,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      ),
                      onPressed: () {
                        List<String> answers = [];
                        for (int i = 0; i < questions.length; i++) {
                          final q = questions[i];
                          final qId = (q['id'] as num?)?.toInt() ?? i;
                          final qText = q['question_text'] as String? ?? q['question'] as String? ?? 'Q${i + 1}';
                          final bool qIsMulti = _isMultiSelectQuestion(q);
                          final ans = _quickReplyAnswers[qId];
                          String? finalAns;
                          if (qIsMulti) {
                            final List<String> parts = ans is List
                                ? ans.map((e) => e.toString().trim()).where((e) => e.isNotEmpty).toList()
                                : <String>[];
                            if (_otherSelectedQuestions.contains(qId)) {
                              final typed = _getOtherController(qId).text.trim();
                              parts.add(typed.isNotEmpty ? "Other: $typed" : "Other");
                            }
                            if (parts.isNotEmpty) {
                              finalAns = parts.join(", ");
                            }
                          } else if (_otherSelectedQuestions.contains(qId)) {
                            final typed = _getOtherController(qId).text.trim();
                            finalAns = typed.isNotEmpty ? "Other: $typed" : (ans?.toString() ?? "Other");
                          } else {
                            if (ans != null && ans.toString().isNotEmpty) {
                              finalAns = ans.toString();
                            }
                          }
                          if (finalAns != null && finalAns.isNotEmpty) {
                            answers.add("$qText: $finalAns");
                          }
                        }
                        if (answers.isNotEmpty) {
                          _handleSubmitted(answers.join("\n"), isAnswering: true);
                        } else {
                          AppToast.showWarning(
                            context,
                            title: 'Notice',
                            message: 'Please answer the questions before submitting.',
                          );
                        }
                      },
                      child: const Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Icon(
                            Icons.check_circle_outline_rounded,
                            size: 15,
                            color: Colors.white,
                          ),
                          SizedBox(width: 6),
                          Text(
                            "Submit Answers",
                            style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12.5),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _quickChip(String label, bool selected, VoidCallback onTap, {bool isMulti = false}) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? const Color(0xFF0052CC) : const Color(0xFFF5F8FC),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: selected ? const Color(0xFF0052CC) : Colors.grey.shade300),
        ),
        child: isMulti
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    selected ? Icons.check_box_rounded : Icons.check_box_outline_blank_rounded,
                    size: 14,
                    color: selected ? Colors.white : Colors.grey.shade600,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 12,
                      color: selected ? Colors.white : const Color(0xFF0A2540),
                      fontWeight: selected ? FontWeight.bold : FontWeight.normal,
                    ),
                  ),
                ],
              )
            : Text(
                label,
                style: TextStyle(
                  fontSize: 12,
                  color: selected ? Colors.white : const Color(0xFF0A2540),
                  fontWeight: selected ? FontWeight.bold : FontWeight.normal,
                ),
              ),
      ),
    );
  }

  void _showMessageOptions(ChatMessage message) {
    if (message.text.trim().isEmpty) return;

    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Container(
        decoration: const BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
        ),
        padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 16),
        child: SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 40,
                height: 4,
                margin: const EdgeInsets.only(bottom: 16),
                decoration: BoxDecoration(
                  color: Colors.grey.shade300,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              if (message.isUser)
                ListTile(
                  leading: Container(
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: const Color(0xFFEBF3FE),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: const Icon(Icons.replay_rounded, color: Color(0xFF0052CC), size: 20),
                  ),
                  title: const Text('Resend Message', style: TextStyle(fontWeight: FontWeight.w600, color: Color(0xFF0A2540))),
                  subtitle: const Text('Send this message again to the AI assistant', style: TextStyle(fontSize: 12, color: Colors.grey)),
                  onTap: () {
                    Navigator.pop(ctx);
                    if (!_isLoading) {
                      _resendUserMessage(message.text);
                    }
                  },
                ),
              ListTile(
                leading: Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF1F5F9),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Icon(Icons.copy_rounded, color: Color(0xFF475569), size: 20),
                ),
                title: const Text('Copy Text', style: TextStyle(fontWeight: FontWeight.w600, color: Color(0xFF0A2540))),
                onTap: () {
                  Navigator.pop(ctx);
                  Clipboard.setData(ClipboardData(text: message.text));
                  AppToast.showSuccess(
                    context,
                    title: 'Copied',
                    message: 'Message copied to clipboard',
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  // --- UPDATED BUBBLE STYLING ---
  Widget _buildMessageBubble(ChatMessage message) {
    if (!message.isUser && message.text.trim().isEmpty) {
      return const SizedBox.shrink();
    }

    final String upperTier = message.triageTier.toUpperCase().trim();
    final bool isQuestionOnlyBubble = !message.isUser &&
        (upperTier == 'MONITOR' ||
            message.clarifyingQuestions.isNotEmpty ||
            (message.otcMeds.isEmpty &&
                message.foodsToEat.isEmpty &&
                message.foodsToAvoid.isEmpty &&
                message.lifestyleChanges.isEmpty &&
                (message.text.toLowerCase().contains('questions below') ||
                    message.text.toLowerCase().contains('clarifying question') ||
                    message.text.toLowerCase().contains('mga pangutana sa ubos') ||
                    message.text.toLowerCase().contains('katanungan sa ibaba'))));

    bool isRed = !isQuestionOnlyBubble && upperTier == 'RED';
    
    return GestureDetector(
      onLongPress: () => _showMessageOptions(message),
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 8.0),
        alignment: message.isUser ? Alignment.centerRight : Alignment.centerLeft,
        child: Container(
          padding: EdgeInsets.all(message.isUser ? 14.0 : 20.0),
          constraints: BoxConstraints(
            maxWidth: (MediaQuery.of(context).size.width * 0.85).clamp(260.0, 580.0),
          ),
          decoration: BoxDecoration(
            color: message.isUser ? const Color(0xFF0052CC) : Colors.white, // User: Blue, AI: White Card
            boxShadow: message.isUser ? [] : [BoxShadow(color: Colors.black.withOpacity(0.04), blurRadius: 10, offset: const Offset(0, 4))],
            borderRadius: BorderRadius.only(
              topLeft: const Radius.circular(20), topRight: const Radius.circular(20),
              bottomLeft: message.isUser ? const Radius.circular(20) : Radius.zero,
              bottomRight: message.isUser ? Radius.zero : const Radius.circular(20),
            ),
            // Emergency Red Border highlighting
            border: isRed ? Border.all(color: Colors.red.shade400, width: 1.5) : null,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              // Offline Badge
              if (!message.isUser && message.isOfflineGenerated) ...[
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFFF3CD),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: const Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.wifi_off_rounded, size: 13, color: Color(0xFF856404)),
                      SizedBox(width: 4),
                      Text('Offline Response', style: TextStyle(color: Color(0xFF856404), fontSize: 11, fontWeight: FontWeight.bold)),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
              ],
              // AI Triage Badge (hidden on Step 1 clarifying question bubbles)
              if (!message.isUser && upperTier != 'UNKNOWN' && !isQuestionOnlyBubble) ...[
                Builder(
                  builder: (context) {
                    final rawTier = message.triageTier.toUpperCase().trim();
                    final cleanTier = (rawTier == 'RED' || rawTier == 'YELLOW') ? rawTier : 'GREEN';
                    final tierColor = _getTriageColor(cleanTier);

                    return Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      decoration: BoxDecoration(
                        color: tierColor.withOpacity(0.1),
                        borderRadius: BorderRadius.circular(12)
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(cleanTier == 'RED' ? Icons.warning_rounded : Icons.health_and_safety, size: 14, color: tierColor),
                          const SizedBox(width: 4),
                          Text(
                            '$cleanTier TIER', 
                            style: TextStyle(color: tierColor, fontSize: 11, fontWeight: FontWeight.bold)
                          ),
                        ],
                      ),
                    );
                  },
                ),
                const SizedBox(height: 12),
              ],

              // Emergency Reassurance Banner (RED Tier)
              if (!message.isUser && isRed) ...[
                Container(
                  margin: const EdgeInsets.only(bottom: 12),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  decoration: BoxDecoration(
                    color: const Color(0xFFFEF2F2),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: const Color(0xFFFECACA), width: 1),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(Icons.favorite_rounded, size: 16, color: Colors.red.shade700),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              "Don't Panic • Stay Calm",
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                                color: Colors.red.shade900,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              "Take slow, deep breaths. A red alert means this needs prompt medical evaluation, not panic. Rest comfortably and seek emergency care.",
                              style: TextStyle(
                                fontSize: 11,
                                height: 1.35,
                                color: Colors.red.shade800,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              
              // Main Text
              if (message.text.isNotEmpty)
                _buildCleanMessageText(message),

              // User message footer (Timestamp)
              if (message.isUser) ...[
                const SizedBox(height: 6),
                Align(
                  alignment: Alignment.bottomRight,
                  child: Text(
                    _formatTimestamp(message.timestamp),
                    style: TextStyle(color: Colors.white.withOpacity(0.7), fontSize: 11),
                  ),
                ),
              ],

              // AI message footer (Feedback buttons + Timestamp)
              if (!message.isUser) ...[
                const SizedBox(height: 10),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    if (message.logId != null)
                      Row(
                        children: [
                          Tooltip(
                            message: "Good response",
                            child: IconButton(
                              icon: Icon(message.userFeedback == 1 ? Icons.thumb_up : Icons.thumb_up_outlined),
                              iconSize: 18,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(),
                              color: message.userFeedback == 1 ? const Color(0xFF0052CC) : Colors.grey.shade500,
                              onPressed: () => _submitFeedback(message, 1),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Tooltip(
                            message: "Bad response",
                            child: IconButton(
                              icon: Icon(message.userFeedback == -1 ? Icons.thumb_down : Icons.thumb_down_outlined),
                              iconSize: 18,
                              padding: EdgeInsets.zero,
                              constraints: const BoxConstraints(),
                              color: message.userFeedback == -1 ? Colors.red.shade600 : Colors.grey.shade500,
                              onPressed: () => _showBadFeedbackDialog(message),
                            ),
                          ),
                        ],
                      )
                    else
                      const SizedBox(),
                    Text(
                      _formatTimestamp(message.timestamp),
                      style: TextStyle(color: Colors.grey.shade500, fontSize: 11),
                    ),
                  ],
                ),
              ],

              // Recommendation Sub-cards
              if (!message.isUser && (message.otcMeds.isNotEmpty || message.foodsToEat.isNotEmpty || message.foodsToAvoid.isNotEmpty || message.lifestyleChanges.isNotEmpty)) ...[
                const SizedBox(height: 16),
                const Divider(height: 1, color: Color(0xFFF5F8FC)),
                const SizedBox(height: 12),
                if (message.otcMeds.isNotEmpty)
                  _buildRecommendationCard(
                    title: message.triageTier.toUpperCase().contains('RED')
                        ? "Urgent Medical Referral (No OTC)"
                        : "OTC Medications",
                    icon: message.triageTier.toUpperCase().contains('RED')
                        ? Icons.local_hospital_rounded
                        : Icons.medication_outlined,
                    items: message.otcMeds
                        .map(_cleanOtcDisplayText)
                        .where((item) => item.isNotEmpty)
                        .toList(),
                    color: message.triageTier.toUpperCase().contains('RED')
                        ? const Color(0xFFDC2626)
                        : Colors.blue.shade700,
                    footer: _buildNearbyCareActionButtons(message),
                  ),
                if (message.foodsToEat.isNotEmpty || message.foodsToAvoid.isNotEmpty)
                  _buildRecommendationCard(title: "Dietary Guidelines", icon: Icons.restaurant_outlined, items: [...message.foodsToEat.map((f) => "✔ $f"), ...message.foodsToAvoid.map((f) => "❌ $f")], color: const Color(0xFF00875A)),
                if (message.lifestyleChanges.isNotEmpty)
                  _buildRecommendationCard(title: "Lifestyle Advice", icon: Icons.self_improvement, items: message.lifestyleChanges, color: Colors.amber.shade700),
                const SizedBox(height: 8),
                _buildAiMedicalReminderBanner(),
              ],
            ],
          ),
        ),
      ),
    );
  }

  // --- MODERN NESTED CARDS ---
  String _cleanOtcDisplayText(String value) {
    return value
        .replaceAll(RegExp(r'\s*\[FDA[^\]]*\]', caseSensitive: false), '')
        .replaceAll(
          RegExp(r'\s*\[?\s*Verified dataset match\s*\]?', caseSensitive: false),
          '',
        )
        .replaceAll(RegExp(r'\s{2,}'), ' ')
        .trim();
  }

  Widget _buildNearbyCareActionButtons(ChatMessage message) {
    final bool isRed = message.triageTier.toUpperCase().contains('RED');
    if (isRed) {
      return Padding(
        padding: const EdgeInsets.only(top: 12),
        child: SizedBox(
          width: double.infinity,
          child: ElevatedButton.icon(
            onPressed: () => NearbyCareSheet.show(
              context,
              initialCategory: 'hospital',
            ),
            icon: const Icon(Icons.local_hospital_rounded, size: 17),
            label: const Text(
              'Find Nearest Hospital / ER',
              style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800),
            ),
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFDC2626),
              foregroundColor: Colors.white,
              elevation: 0,
              padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 12),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Row(
        children: [
          Expanded(
            child: ElevatedButton.icon(
              onPressed: () => NearbyCareSheet.show(
                context,
                initialCategory: 'pharmacy',
                recommendedMeds: message.otcMeds
                    .map(_cleanOtcDisplayText)
                    .where((item) => item.isNotEmpty)
                    .toList(),
              ),
              icon: const Icon(Icons.local_pharmacy_rounded, size: 15),
              label: const Text(
                'Nearest Botika',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11.8, fontWeight: FontWeight.w700),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFF1D4ED8),
                foregroundColor: Colors.white,
                elevation: 0,
                padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 8),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: OutlinedButton.icon(
              onPressed: () => NearbyCareSheet.show(
                context,
                initialCategory: 'barangay',
                recommendedMeds: message.otcMeds
                    .map(_cleanOtcDisplayText)
                    .where((item) => item.isNotEmpty)
                    .toList(),
              ),
              icon: const Icon(Icons.account_balance_rounded, size: 15, color: Color(0xFF00875A)),
              label: const Text(
                'Nearest Brgy',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.8,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFF00875A),
                ),
              ),
              style: OutlinedButton.styleFrom(
                backgroundColor: const Color(0xFFECFDF5),
                side: const BorderSide(color: Color(0xFF6EE7B7)),
                padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 8),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRecommendationCard({required String title, required IconData icon, required List<String> items, required Color color, Widget? footer}) {
    if (items.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFFF5F8FC), // Soft inner background
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: Colors.grey.shade200)
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, color: color, size: 18), 
              const SizedBox(width: 8), 
               Expanded(
                 child: Text(
                   title,
                   maxLines: 2,
                   overflow: TextOverflow.ellipsis,
                   style: const TextStyle(
                     fontWeight: FontWeight.w900,
                     color: Color(0xFF0A2540),
                     fontSize: 13,
                   ),
                 ),
               )
            ]
          ),
          const SizedBox(height: 8),
          ...items.map((item) {
            final trimmed = item.trim();
            final isWarning = trimmed.startsWith('⚠️') || 
                              trimmed.startsWith('🚨') ||
                              trimmed.toLowerCase().startsWith('note:') || 
                              trimmed.toLowerCase().startsWith('important:');

            if (isWarning) {
              return Container(
                margin: const EdgeInsets.only(left: 26, top: 6, bottom: 2),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFF7ED),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: const Color(0xFFFED7AA)),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.warning_amber_rounded, size: 15, color: Color(0xFFC2410C)),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        trimmed,
                        style: const TextStyle(
                          color: Color(0xFFC2410C),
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

            String? ageBadgeLabel;
            Color? badgeBg;
            Color? badgeFg;
            String displayItem = trimmed;

            if (displayItem.startsWith('[12+ Adult]')) {
              ageBadgeLabel = '12+ Adult';
              badgeBg = const Color(0xFFDBEAFE);
              badgeFg = const Color(0xFF1D4ED8);
              displayItem = displayItem.substring('[12+ Adult]'.length).trim();
            } else if (displayItem.startsWith('[<12 Kids]')) {
              ageBadgeLabel = '<12 Kids';
              badgeBg = const Color(0xFFD1FAE5);
              badgeFg = const Color(0xFF047857);
              displayItem = displayItem.substring('[<12 Kids]'.length).trim();
            }

            if (ageBadgeLabel != null) {
              final hasDash = displayItem.contains(' — ');
              final parts = hasDash ? displayItem.split(' — ') : [displayItem];
              return Padding(
                padding: const EdgeInsets.only(left: 26, top: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      margin: const EdgeInsets.only(top: 1, right: 6),
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                      decoration: BoxDecoration(
                        color: badgeBg,
                        borderRadius: BorderRadius.circular(5),
                      ),
                      child: Text(
                        ageBadgeLabel,
                        style: TextStyle(
                          color: badgeFg,
                          fontSize: 10.5,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    Expanded(
                      child: hasDash
                          ? RichText(
                              text: TextSpan(
                                style: TextStyle(color: Colors.grey.shade800, fontSize: 13, height: 1.35),
                                children: [
                                  TextSpan(
                                    text: parts[0],
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w700,
                                      color: Color(0xFF0A2540),
                                    ),
                                  ),
                                  const TextSpan(
                                    text: ' — ',
                                    style: TextStyle(
                                      fontWeight: FontWeight.w600,
                                      color: Color(0xFF64748B),
                                    ),
                                  ),
                                  TextSpan(
                                    text: parts.sublist(1).join(' — '),
                                    style: TextStyle(color: Colors.grey.shade800),
                                  ),
                                ],
                              ),
                            )
                          : Text(
                              displayItem,
                              style: const TextStyle(
                                color: Color(0xFF0A2540),
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                                height: 1.35,
                              ),
                            ),
                    ),
                  ],
                ),
              );
            }

            if (trimmed.contains(' — ')) {
              final parts = trimmed.split(' — ');
              return Padding(
                padding: const EdgeInsets.only(left: 26, top: 4),
                child: RichText(
                  text: TextSpan(
                    style: TextStyle(color: Colors.grey.shade800, fontSize: 13, height: 1.35),
                    children: [
                      TextSpan(
                        text: '• ${parts[0]}',
                        style: const TextStyle(
                          fontWeight: FontWeight.w700,
                          color: Color(0xFF0A2540),
                        ),
                      ),
                      const TextSpan(
                        text: ' — ',
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF64748B),
                        ),
                      ),
                      TextSpan(
                        text: parts.sublist(1).join(' — '),
                        style: TextStyle(color: Colors.grey.shade800),
                      ),
                    ],
                  ),
                ),
              );
            }

            return Padding(
              padding: const EdgeInsets.only(left: 26, top: 4),
              child: Text(item, style: TextStyle(color: Colors.grey.shade800, fontSize: 13, height: 1.3)),
            );
          }),
          ?footer,
        ],
      ),
    );
  }

  /// Professional, concise AI medical reminder banner placed at the bottom of AI recommendations.
  Widget _buildAiMedicalReminderBanner() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
      decoration: BoxDecoration(
        color: const Color(0xFFEFF6FF),
        borderRadius: BorderRadius.circular(12),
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
              size: 15,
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
                    fontSize: 12,
                    fontWeight: FontWeight.w800,
                    color: Color(0xFF0A2540),
                  ),
                ),
                SizedBox(height: 2),
                Text(
                  'I am an AI assistant providing general triage and home-care guidance. It is still best to consult a licensed doctor or healthcare professional for a proper checkup.',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: Color(0xFF334155),
                    fontWeight: FontWeight.w500,
                    height: 1.35,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Cleanly renders assistant and user messages without raw hashtags or asterisk clutter.
  Widget _buildCleanMessageText(ChatMessage message) {
    final textColor = message.isUser ? Colors.white : const Color(0xFF0A2540);

    if (message.isUser) {
      return Text(
        message.text,
        style: TextStyle(color: textColor, fontSize: 15, height: 1.4),
      );
    }

    // Assistant response formatting: clean up markdown hashtags (#, ##, ###) and raw bullet asterisks (* )
    final lines = message.text.split('\n');
    final cleanedLines = <String>[];

    for (final line in lines) {
      var trimmed = line.trim();
      // Remove raw hashtag headers: "### Title" -> "**Title**"
      if (trimmed.startsWith('#')) {
        trimmed = trimmed.replaceFirst(RegExp(r'^#+\s*'), '');
        if (trimmed.isNotEmpty && !trimmed.startsWith('**')) {
          trimmed = '**$trimmed**';
        }
      }
      // Replace "* " or "- " with unicode bullet "• "
      if (trimmed.startsWith('* ') || trimmed.startsWith('- ')) {
        trimmed = '• ${trimmed.substring(2).trim()}';
      }
      cleanedLines.add(trimmed);
    }

    final cleanedText = cleanedLines.join('\n');

    // Parse **bold** into TextSpans so raw asterisks are hidden and rendered with bold font weight
    final List<InlineSpan> spans = [];
    final regex = RegExp(r'\*\*(.*?)\*\*');
    int lastIndex = 0;

    for (final match in regex.allMatches(cleanedText)) {
      if (match.start > lastIndex) {
        spans.add(TextSpan(
          text: cleanedText.substring(lastIndex, match.start),
          style: TextStyle(color: textColor, fontSize: 15, height: 1.4),
        ));
      }
      spans.add(TextSpan(
        text: match.group(1),
        style: TextStyle(
          color: textColor,
          fontSize: 15,
          fontWeight: FontWeight.w800,
          height: 1.4,
        ),
      ));
      lastIndex = match.end;
    }

    if (lastIndex < cleanedText.length) {
      spans.add(TextSpan(
        text: cleanedText.substring(lastIndex),
        style: TextStyle(color: textColor, fontSize: 15, height: 1.4),
      ));
    }

    return RichText(
      text: TextSpan(children: spans),
    );
  }
}
