import 'dart:convert';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A local knowledge base for common symptoms.
/// Currently contains: Fever
/// To add more: just append to [_symptomLibrary].
class OfflineSymptomService {
  // ─── Connectivity ───────────────────────────────────────────────────────────

  /// Returns true if the device currently has network access.
  static Future<bool> isOnline() async {
    final results = await Connectivity().checkConnectivity();
    return results.any((r) =>
        r == ConnectivityResult.mobile ||
        r == ConnectivityResult.wifi ||
        r == ConnectivityResult.ethernet);
  }

  /// Emits connectivity changes as a stream.
  static Stream<List<ConnectivityResult>> get onConnectivityChanged =>
      Connectivity().onConnectivityChanged;

  // ─── Offline Queue ───────────────────────────────────────────────────────────

  static const _queueKey = 'offline_sync_queue';

  /// Save a chat exchange to the local sync queue.
  static Future<void> enqueue({
    required int userId,
    required String symptomsText,
    required String replyText,
    required DateTime timestamp,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_queueKey);
    final List<dynamic> queue = raw != null ? jsonDecode(raw) : [];
    queue.add({
      'user_id': userId,
      'symptoms_text': symptomsText,
      'reply_text': replyText,
      'timestamp': timestamp.toIso8601String(),
    });
    await prefs.setString(_queueKey, jsonEncode(queue));
  }

  /// Returns all pending offline records that haven't been synced yet.
  static Future<List<Map<String, dynamic>>> getPendingQueue() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_queueKey);
    if (raw == null) return [];
    final list = jsonDecode(raw) as List<dynamic>;
    return list.cast<Map<String, dynamic>>();
  }

  /// Clears the offline queue after a successful sync.
  static Future<void> clearQueue() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_queueKey);
  }

  // ─── Local Symptom Library ───────────────────────────────────────────────────

  /// Map of symptom keywords → local response data.
  /// Keys are lowercase keyword lists; value is the response payload.
  static const Map<String, dynamic> _symptomLibrary = {
    'fever': {
      'keywords': [
        'fever',
        'lagnat',
        'high temperature',
        'mainit ang katawan',
        'high temp',
        'temperature',
        'malagnat',
      ],
      'reply': '''**🌡️ Fever — Offline Assessment**

Based on your symptoms, you may be experiencing a **fever** (elevated body temperature above 37.5°C / 99.5°F).

**What you should know:**
• Fever is often a sign your immune system is fighting an infection.
• Most fevers are caused by viral infections (flu, colds) and resolve within 3–5 days.
• A fever above **39°C (102.2°F)** or lasting more than 3 days requires medical attention.
• For children under 3 months with any fever, seek medical care immediately.

**Monitor for danger signs:**
🚨 Difficulty breathing • Stiff neck • Rash • Confusion • Seizures

*This is an offline response based on common symptom patterns. For a full AI analysis, please connect to the internet.*''',
      'triageTier': 'MONITOR',
      'severityScore': 4,
      'otcMeds': [
        'Paracetamol (500mg every 4–6 hours)',
        'Ibuprofen (200–400mg every 6–8 hours, with food)',
      ],
      'foodsToEat': [
        'Water and clear fluids (stay hydrated)',
        'Coconut water (electrolytes)',
        'Chicken soup or broth',
        'Fresh fruits (oranges, watermelon)',
        'Rice porridge (lugaw)',
      ],
      'foodsToAvoid': [
        'Alcohol',
        'Caffeinated drinks (coffee, energy drinks)',
        'Heavy, greasy, or fried foods',
        'Very spicy foods',
      ],
      'lifestyleChanges': [
        'Rest as much as possible',
        'Keep room well-ventilated and cool',
        'Apply a cool damp cloth to forehead',
        'Wear light, breathable clothing',
        'Monitor temperature every 4 hours',
      ],
      'clarifyingQuestions': [
        {
          'id': 901,
          'type': 'multiple_choice',
          'question_text': 'How high is your temperature?',
          'options': ['Below 38°C (mild)', '38–39°C (moderate)', 'Above 39°C (high)', 'I haven\'t checked'],
        },
        {
          'id': 902,
          'type': 'multiple_choice',
          'question_text': 'How long have you had the fever?',
          'options': ['Less than 24 hours', '1–3 days', 'More than 3 days'],
        },
        {
          'id': 903,
          'type': 'multiple_choice',
          'question_text': 'Do you have any other symptoms?',
          'options': ['Headache', 'Body aches', 'Sore throat', 'Cough', 'Chills', 'None of these'],
        },
      ],
    },
    'headache': {
      'keywords': [
        'headache',
        'sakit ng ulo',
        'head pain',
        'migraine',
        'masakit ulo',
        'sumasakit ulo',
        'head ache',
        'tension headache',
        'throbbing head',
      ],
      'reply': '''**🤕 Headache — Offline Assessment**

Based on your symptoms, you may be experiencing a **headache**, which is one of the most common health complaints.

**What you should know:**
• Most headaches are **tension-type headaches** caused by stress, fatigue, poor posture, or dehydration.
• **Migraines** are more intense, often one-sided, and may include nausea, light/sound sensitivity, or visual disturbances (aura).
• Headaches can also be triggered by skipped meals, lack of sleep, eye strain, or caffeine withdrawal.
• Most headaches resolve within a few hours with rest and OTC pain relief.

**Seek medical attention immediately if you experience:**
🚨 Sudden "worst headache of your life" • Fever + stiff neck • Confusion or slurred speech • Vision changes • Headache after a head injury • Weakness or numbness on one side

*This is an offline response based on common symptom patterns. For a full AI analysis, please connect to the internet.*''',
      'triageTier': 'MONITOR',
      'severityScore': 3,
      'otcMeds': [
        'Paracetamol (500mg every 4–6 hours)',
        'Ibuprofen (200–400mg every 6–8 hours, with food)',
        'Aspirin (for adults only, 300–600mg every 4–6 hours)',
      ],
      'foodsToEat': [
        'Water (dehydration is a top headache cause)',
        'Ginger tea (natural anti-inflammatory)',
        'Bananas (magnesium helps relax muscles)',
        'Almonds and nuts (magnesium-rich)',
        'Leafy greens (spinach, kangkong)',
        'Watermelon (hydration + electrolytes)',
      ],
      'foodsToAvoid': [
        'Alcohol (especially red wine)',
        'Aged cheeses',
        'Processed meats (hot dogs, bacon)',
        'Foods with MSG',
        'Excessive caffeine',
        'Chocolate (in large amounts)',
      ],
      'lifestyleChanges': [
        'Rest in a quiet, dark room',
        'Apply a cold or warm compress to forehead or neck',
        'Drink plenty of water',
        'Practice deep breathing or relaxation techniques',
        'Avoid screen time until headache subsides',
        'Maintain a regular sleep schedule',
        'Take breaks if working at a computer for long periods',
      ],
      'clarifyingQuestions': [
        {
          'id': 904,
          'type': 'multiple_choice',
          'question_text': 'Where is the pain located?',
          'options': ['Forehead / temples', 'One side of the head', 'Back of the head / neck', 'All over', 'Behind the eyes'],
        },
        {
          'id': 905,
          'type': 'multiple_choice',
          'question_text': 'How would you describe the pain?',
          'options': ['Dull, constant pressure', 'Throbbing or pulsing', 'Sharp or stabbing', 'Tight band around head'],
        },
        {
          'id': 906,
          'type': 'multiple_choice',
          'question_text': 'How long have you had this headache?',
          'options': ['Less than 1 hour', 'A few hours', '1–2 days', 'More than 3 days'],
        },
        {
          'id': 907,
          'type': 'yes_no',
          'question_text': 'Are you also experiencing nausea or sensitivity to light/sound?',
          'options': ['Yes', 'No'],
        },
      ],
    },
  };

  // ─── Info Helpers ───────────────────────────────────────────────────────────

  /// Returns the list of available offline symptom names (e.g. ['Fever', 'Headache']).
  static List<String> get availableSymptomNames =>
      _symptomLibrary.keys.map((k) => k[0].toUpperCase() + k.substring(1)).toList();

  /// Returns a count of how many symptoms are available offline.
  static int get availableSymptomCount => _symptomLibrary.length;

  // ─── Matching Logic ──────────────────────────────────────────────────────────

  /// Try to match user input against the local symptom library.
  /// Returns the symptom response map, or null if no match found.
  static Map<String, dynamic>? matchSymptom(String userInput) {
    final lower = userInput.toLowerCase();
    for (final entry in _symptomLibrary.values) {
      final keywords = List<String>.from(entry['keywords'] as List);
      for (final keyword in keywords) {
        if (lower.contains(keyword)) {
          return Map<String, dynamic>.from(entry);
        }
      }
    }
    return null;
  }

  /// Returns the standard "not available offline" response.
  static Map<String, dynamic> unknownOfflineResponse() {
    final names = availableSymptomNames.join(', ');
    return {
      'reply':
          '🔌 **You\'re currently offline.**\n\nI can only answer about these symptoms offline: **$names** ($availableSymptomCount available).\n\nPlease connect to the internet for a full AI-powered analysis of your symptoms.',
      'triageTier': 'UNKNOWN',
      'severityScore': 0,
      'otcMeds': <String>[],
      'foodsToEat': <String>[],
      'foodsToAvoid': <String>[],
      'lifestyleChanges': <String>[],
      'clarifyingQuestions': <dynamic>[],
    };
  }
}
