import 'dart:convert';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../constants.dart';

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
    'toothache': {
      'symptomName': 'Toothache (Sakit ng Ngipin)',
      'keywords': [
        'toothache',
        'sakit ng ngipin',
        'masakit ngipin',
        'dental pain',
        'ngipin',
        'sumasakit ngipin',
        'tooth ache',
        'masakit ang ngipin',
        'dentista',
      ],
      'reply': '''**🦷 Toothache (Sakit ng Ngipin) — Offline Assessment**

Based on your symptoms, you may be experiencing dental discomfort or a **toothache**.

**What you should know:**
• Most toothaches are caused by tooth decay, cavities, inflamed dental pulp, gum irritation, or an impacted wisdom tooth.
• Temporary home care helps manage pain, but toothaches generally require a licensed dentist to resolve the underlying cause.
• Warm salt water mouth rinses help cleanse the affected area and reduce bacterial activity.

**Seek immediate dental or medical emergency care if you experience:**
🚨 Facial or jaw swelling • Fever with chills • Inability to swallow or open mouth fully • Severe throbbing pain radiating to the neck or ear

*This is an offline response based on common symptom patterns. For a full AI analysis, please connect to the internet.*''',
      'triageTier': 'MONITOR',
      'severityScore': 4,
      'otcMeds': [
        'Paracetamol (500mg every 4–6 hours as needed for pain)',
        'Ibuprofen (200–400mg every 6–8 hours with meals, if no stomach ulcers)',
        'Mefenamic Acid (500mg every 8 hours with food for acute dental pain, max 7 days)',
      ],
      'foodsToEat': [
        'Soft, warm foods (lugaw, soup, mashed potatoes)',
        'Warm water and hydrating fluids',
        'Bananas and soft fruits',
        'Yogurt or pudding',
      ],
      'foodsToAvoid': [
        'Very hot, cold, or icy beverages',
        'Hard, crunchy, or chewy foods (nuts, candies)',
        'Sugary sweets and carbonated sodas',
        'Citrus or highly acidic foods that sting exposed dentin',
      ],
      'lifestyleChanges': [
        'Gently rinse mouth with warm salt water (1/2 tsp salt in 1 cup warm water) 3–4 times daily',
        'Apply a cold compress to the outside of your cheek for 15 minutes at a time',
        'Avoid placing crushed aspirin or painkillers directly against gums (can cause chemical burns)',
        'Keep your head elevated while lying down to reduce throbbing pressure',
        'Schedule an appointment with a dental clinic as soon as possible',
      ],
      'clarifyingQuestions': [
        {
          'id': 908,
          'type': 'yes_no',
          'question_text': 'Do you notice any swelling on your face, jaw, or gums?',
          'options': ['Yes', 'No'],
        },
        {
          'id': 909,
          'type': 'multiple_choice',
          'question_text': 'What triggers or worsens the pain?',
          'options': ['Cold or hot food/drinks', 'Biting or chewing', 'Constant throbbing with no trigger', 'Lying down flat'],
        },
        {
          'id': 910,
          'type': 'multiple_choice',
          'question_text': 'How long has the toothache lasted?',
          'options': ['Less than 24 hours', '1–3 days', 'More than 3 days'],
        },
      ],
    },
    'cough': {
      'symptomName': 'Cough (Ubo)',
      'keywords': [
        'cough',
        'ubo',
        'inuubo',
        'ubong may plema',
        'tuyo na ubo',
        'dry cough',
        'wet cough',
        'productive cough',
        'plema',
        'makati ang lalamunan',
        'coughing',
      ],
      'reply': '''**🫁 Cough (Ubo) — Offline Assessment**

Based on your symptoms, you may be experiencing a **cough**, which is a natural reflex to clear the airways of mucus, irritants, or foreign particles.

**What you should know:**
• **Dry cough (walang plema):** Often caused by viral throat irritation, allergies, dust, or environmental irritants.
• **Wet/productive cough (may plema):** Expels secretions from the respiratory tract, commonly accompanying the common cold or bronchitis.
• Stay well-hydrated to thin mucus secretions.

**Seek immediate medical attention if you experience:**
🚨 Difficulty breathing or shortness of breath • Coughing up blood or rust-colored phlegm • High fever lasting more than 3 days • Persistent chest pain when breathing • Wheezing or stridor

*This is an offline response based on common symptom patterns. For a full AI analysis, please connect to the internet.*''',
      'triageTier': 'MONITOR',
      'severityScore': 3,
      'otcMeds': [
        'For wet cough: Guaifenesin or Carbocisteine (helps loosen and expel thick phlegm)',
        'For dry, tickly cough: Dextromethorphan (suppresses disruptive nighttime coughing)',
        'Warm water with calamansi/lemon and honey (natural soothing remedy)',
        'Throat lozenges for soothing pharyngeal irritation',
      ],
      'foodsToEat': [
        'Warm chicken broth, soups, and lugaw',
        'Abundant warm water and herbal teas (ginger, salabat)',
        'Honey with warm water or calamansi juice (for children above 1 year)',
        'Vitamin C-rich fruits (oranges, papayas, strawberries)',
      ],
      'foodsToAvoid': [
        'Ice-cold or iced drinks',
        'Fried, oily, and greasy snacks that trigger throat irritation',
        'Dairy products if they make your phlegm feel heavier',
        'Very spicy or powdered seasonings',
      ],
      'lifestyleChanges': [
        'Drink at least 8–10 glasses of warm water daily to keep airways hydrated',
        'Inhale steam from a bowl of hot water to loosen chest congestion',
        'Use an extra pillow to elevate your head while sleeping',
        'Avoid cigarette smoke, vaping, and air pollution',
        'Rest your voice and get adequate sleep',
      ],
      'clarifyingQuestions': [
        {
          'id': 911,
          'type': 'multiple_choice',
          'question_text': 'What type of cough are you experiencing?',
          'options': ['Dry and tickly (no phlegm)', 'Productive / wet (with phlegm)', 'Barking or seal-like', 'Sudden coughing fits'],
        },
        {
          'id': 912,
          'type': 'multiple_choice',
          'question_text': 'What color is your phlegm (if any)?',
          'options': ['Clear / white', 'Yellow or greenish', 'Brownish / rust-colored', 'No phlegm (dry)'],
        },
        {
          'id': 913,
          'type': 'yes_no',
          'question_text': 'Are you experiencing any shortness of breath or wheezing?',
          'options': ['Yes', 'No'],
        },
      ],
    },
    'colds': {
      'symptomName': 'Common Cold (Sipon)',
      'keywords': [
        'colds',
        'sipon',
        'runny nose',
        'barado ang ilong',
        'baradong ilong',
        'bahing',
        'sneeze',
        'congestion',
        'sinus',
        'stuffy nose',
        'sneezing',
      ],
      'reply': '''**🤧 Common Cold (Sipon) — Offline Assessment**

Based on your symptoms, you may be experiencing the **common cold** (viral upper respiratory tract infection).

**What you should know:**
• The common cold is caused by viral infections (most frequently rhinoviruses) and resolves on its own within 7–10 days.
• Antibiotics are **not effective** against viral colds and should never be taken without a physician's prescription.
• Primary care focuses on symptom relief, hydration, and nasal clearing.

**Consult a healthcare clinic if you experience:**
🚨 High fever (>38.5°C) • Symptoms lasting longer than 10–14 days without improvement • Severe sinus/facial pain or eye swelling • Earache or difficulty hearing

*This is an offline response based on common symptom patterns. For a full AI analysis, please connect to the internet.*''',
      'triageTier': 'MONITOR',
      'severityScore': 2,
      'otcMeds': [
        'Cetirizine or Loratadine (for sneezing, runny nose, and itchy watery eyes)',
        'Phenylephrine oral decongestants (for nasal blockage; consult if hypertensive)',
        'Saline nasal spray or drops (safely flushes nasal passages)',
        'Paracetamol (for accompanying low-grade fever or mild headache)',
      ],
      'foodsToEat': [
        'Warm water, warm lemon/calamansi tea',
        'Chicken noodle soup and warm broths',
        'Citrus fruits (calamansi, dalandan, oranges)',
        'Lugaw with ginger (salabat)',
      ],
      'foodsToAvoid': [
        'Ice-cold water and chilled desserts',
        'Dairy in large amounts if it increases sensation of mucus',
        'Alcohol and excessive caffeine (promotes dehydration)',
      ],
      'lifestyleChanges': [
        'Use normal saline nasal rinse to clear crusting and congested nasal passages',
        'Steam inhalation (suob) for 10 minutes to soothe swollen nasal tissues',
        'Wash hands frequently with soap to prevent spreading viruses to family members',
        'Elevate your head with an extra pillow when sleeping',
        'Get at least 8 hours of restorative sleep',
      ],
      'clarifyingQuestions': [
        {
          'id': 914,
          'type': 'multiple_choice',
          'question_text': 'What is your primary cold symptom?',
          'options': ['Runny nose (watery mucus)', 'Stuffy / congested nose', 'Frequent sneezing', 'Sinus pressure around forehead/cheeks'],
        },
        {
          'id': 915,
          'type': 'yes_no',
          'question_text': 'Do you also have a fever or body chills?',
          'options': ['Yes', 'No'],
        },
        {
          'id': 916,
          'type': 'multiple_choice',
          'question_text': 'How many days have you had these symptoms?',
          'options': ['1–3 days', '4–7 days', 'More than a week', 'More than 2 weeks'],
        },
      ],
    },
    'stomach_ache': {
      'symptomName': 'Stomach Ache (Sakit ng Tiyan)',
      'keywords': [
        'stomach ache',
        'sakit ng tiyan',
        'abdominal pain',
        'masakit tiyan',
        'kabag',
        'cramping',
        'hyperacidity',
        'sinisikmura',
        'heartburn',
        'acid reflux',
        'diarrhea',
        'nagtatae',
        'tiyan',
      ],
      'reply': '''**🤢 Stomach Ache / Abdominal Discomfort (Sakit ng Tiyan) — Offline Assessment**

Based on your symptoms, you may be experiencing **abdominal discomfort**, which can range from mild indigestion or gas to gastritis or gastroenteritis.

**What you should know:**
• Mild stomach pain is frequently caused by indigestion, gas (kabag), hyperacidity, or eating irritating foods.
• If accompanied by loose stools, preventing dehydration with oral rehydration salts (ORS) is the top priority.
• Never take strong pain relievers like NSAIDs (Ibuprofen, Mefenamic Acid) on an empty stomach with acid pain.

**Seek immediate emergency medical care if you experience:**
🚨 Severe, sudden, or unbearable sharp abdominal pain • Inability to keep any fluids down for >24 hours • Black, tarry stools or blood in vomit/stool • High fever with rigid, tender belly • Pain starting around the navel and moving to the lower right abdomen (possible appendicitis)

*This is an offline response based on common symptom patterns. For a full AI analysis, please connect to the internet.*''',
      'triageTier': 'MONITOR',
      'severityScore': 4,
      'otcMeds': [
        'Antacids (Aluminum/Magnesium Hydroxide or Calcium Carbonate) for hyperacidity and heartburn',
        'Simethicone (for bloating, gas, and kabag)',
        'Oral Rehydration Salts (ORS / Hydrite) for replenishing lost fluids if having loose stools',
        'Hyoscine-N-butylbromide (for mild smooth muscle abdominal cramps)',
      ],
      'foodsToEat': [
        'BRAT diet: Bananas, Rice (plain or lugaw), Applesauce, Toast',
        'Oral Rehydration Salts dissolved in clean drinking water',
        'Clear broths and electrolyte solutions',
        'Ginger or chamomile tea (eases gut spasms)',
      ],
      'foodsToAvoid': [
        'Dairy products and cow\'s milk until gut recovers',
        'Fatty, deep-fried, and greasy meals',
        'Spicy dishes, chili, and acidic tomato sauces',
        'Coffee, tea, alcohol, and carbonated sodas',
        'Artificial sweeteners and beans that produce excessive gas',
      ],
      'lifestyleChanges': [
        'Sip small amounts of fluids frequently rather than gulping large glasses',
        'Apply a warm heating pad or warm water bag to the abdomen for 15–20 minutes',
        'Eat smaller, more frequent meals instead of heavy portions',
        'Avoid lying flat immediately after eating; stay upright for at least 2 hours',
        'Rest in a comfortable curled or semi-reclined posture',
      ],
      'clarifyingQuestions': [
        {
          'id': 917,
          'type': 'multiple_choice',
          'question_text': 'Where is the pain located in your abdomen?',
          'options': ['Upper middle (stomach/acid area)', 'Lower right abdomen', 'Lower abdomen / pelvic', 'All over / cramping'],
        },
        {
          'id': 918,
          'type': 'yes_no',
          'question_text': 'Are you also having diarrhea or loose watery stools?',
          'options': ['Yes', 'No'],
        },
        {
          'id': 919,
          'type': 'yes_no',
          'question_text': 'Have you vomited or felt severe nausea?',
          'options': ['Yes', 'No'],
        },
      ],
    },
  };

  // ─── Dynamic In-Memory Cache & OTA Sync ────────────────────────────────────

  static const String _cachedSymptomsKey = 'cached_offline_symptoms';
  static Map<String, dynamic> _activeLibrary = Map<String, dynamic>.from(_symptomLibrary);
  static bool _hasLoadedFromPrefs = false;

  /// Loads cached symptoms from device storage and merges with baseline library.
  static Future<void> loadCachedLibrary() async {
    if (_hasLoadedFromPrefs) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_cachedSymptomsKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        final Map<String, dynamic> incoming = {};
        if (decoded is Map) {
          incoming.addAll(Map<String, dynamic>.from(decoded));
        } else if (decoded is List) {
          for (final item in decoded) {
            if (item is Map) {
              final key = item['slug']?.toString() ?? 'symptom_${item['id']}';
              incoming[key] = item;
            }
          }
        }
        if (incoming.isNotEmpty) {
          _activeLibrary = Map<String, dynamic>.from(_symptomLibrary);
          _activeLibrary.addAll(incoming);
          _hasLoadedFromPrefs = true;
          return;
        }
      }
    } catch (_) {}
    _hasLoadedFromPrefs = true;
  }

  /// Syncs the offline knowledge base over-the-air from the backend when online.
  static Future<bool> syncLibrary([String url = backendUrl]) async {
    try {
      final online = await isOnline();
      if (!online) return false;

      final res = await http.get(
        Uri.parse('$url/api/offline-library'),
      ).timeout(const Duration(seconds: 10));

      if (res.statusCode == 200) {
        final dynamic data = jsonDecode(res.body);
        if (data is Map && data['status'] == 'success' && data['symptoms'] != null) {
          final Map<String, dynamic> symptomsMap = {};
          final rawSymptoms = data['symptoms'];

          if (rawSymptoms is Map) {
            symptomsMap.addAll(Map<String, dynamic>.from(rawSymptoms));
          } else if (rawSymptoms is List) {
            for (final item in rawSymptoms) {
              if (item is Map) {
                final key = item['slug']?.toString() ?? 'symptom_${item['id']}';
                symptomsMap[key] = item;
              }
            }
          }

          if (symptomsMap.isNotEmpty) {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setString(_cachedSymptomsKey, jsonEncode(symptomsMap));

            _activeLibrary = Map<String, dynamic>.from(_symptomLibrary);
            _activeLibrary.addAll(symptomsMap);
            _hasLoadedFromPrefs = true;
            return true;
          }
        }
      }
    } catch (_) {
      // Gracefully silent on transient network errors
    }
    return false;
  }

  // ─── Info Helpers ───────────────────────────────────────────────────────────

  /// Returns clean user-facing symptom names.
  static List<String> get availableSymptomNames {
    return _activeLibrary.entries.map((e) {
      final val = e.value as Map<String, dynamic>;
      final rawName = val['symptomName'] as String? ?? val['symptom_name'] as String? ?? e.key;
      return rawName.split('(').first.trim();
    }).toSet().toList();
  }

  /// Returns count of available offline symptoms.
  static int get availableSymptomCount => _activeLibrary.length;

  // ─── Matching Logic & Clarifying Follow-ups ─────────────────────────────────

  /// Try to match user input against the local symptom library or evaluate follow-up answers.
  static Map<String, dynamic>? matchSymptom(String userInput) {
    final lower = userInput.toLowerCase().trim();

    // 1. Check if user input is an interactive follow-up / clarifying response
    final followUp = _evaluateClarifyingAnswers(lower, userInput);
    if (followUp != null) {
      return followUp;
    }

    // 2. Match against active library (checking name, slug, and keywords)
    for (final entry in _activeLibrary.entries) {
      final val = Map<String, dynamic>.from(entry.value as Map);
      
      // A. Check symptom name (e.g. "sakit ng paa", "fever", "toothache")
      final rawName = (val['symptomName'] as String? ?? val['symptom_name'] as String? ?? '').toLowerCase();
      final cleanName = rawName.split('(').first.trim();
      if (cleanName.isNotEmpty && (lower.contains(cleanName) || cleanName.contains(lower))) {
        return _normalizeEntry(val);
      }

      // B. Check slug (e.g. "sakit_ng_paa" -> "sakit ng paa")
      final slug = (val['slug'] as String? ?? entry.key).toLowerCase().replaceAll('_', ' ').trim();
      if (slug.isNotEmpty && (lower.contains(slug) || slug.contains(lower))) {
        return _normalizeEntry(val);
      }

      // C. Check keywords list
      final dynamic rawKw = val['keywords'];
      final List<String> keywords = rawKw is List ? rawKw.map((k) => k.toString().toLowerCase().trim()).toList() : [];

      for (final kw in keywords) {
        if (kw.isEmpty) continue;
        if (lower.contains(kw) || kw.contains(lower)) {
          return _normalizeEntry(val);
        }
      }
    }

    return null;
  }

  /// Evaluates clarifying question answers and dynamically escalates triage when needed.
  static Map<String, dynamic>? _evaluateClarifyingAnswers(String lower, String originalInput) {
    final isStructuredAnswer = originalInput.contains(':') ||
        lower.contains('temperature') ||
        lower.contains('phlegm') ||
        lower.contains('swelling') ||
        lower.contains('pain located');

    if (!isStructuredAnswer) return null;

    // Severe escalation triggers
    final hasHighFever = lower.contains('above 39') || lower.contains('>39') || lower.contains('high temp');
    final hasSwelling = lower.contains('swelling') && (lower.contains('yes') || lower.contains('true'));
    final hasBreathShortness = (lower.contains('shortness of breath') || lower.contains('wheezing')) && (lower.contains('yes') || lower.contains('true'));
    final hasSevereDuration = lower.contains('more than 3 days') || lower.contains('more than a week') || lower.contains('more than 2 weeks');

    if (hasBreathShortness) {
      return {
        'reply': '''🚨 **Immediate Medical Care Recommended (RED Alert)**

You reported **shortness of breath or difficulty breathing**. This is a critical respiratory red flag.

**Immediate Instructions:**
• Do **not** delay care. Go to the nearest emergency room or clinic immediately.
• Sit upright in a comfortable position; do not lie flat.
• Loosen tight clothing around your neck and chest.
• Avoid exertion, panic, or rapid movements.

*Emergency hotlines (Philippines): 911 / Local Barangay Health Station*''',
        'triageTier': 'RED',
        'severityScore': 9,
        'otcMeds': <String>[],
        'foodsToEat': <String>['Sips of water if conscious and not choking'],
        'foodsToAvoid': <String>['Solid food', 'Cold drinks'],
        'lifestyleChanges': <String>['Seek emergency transportation immediately', 'Sit upright'],
        'clarifyingQuestions': <dynamic>[],
      };
    }

    if (hasSwelling) {
      return {
        'reply': '''⚠️ **Dental / Facial Swelling Alert (YELLOW Tier)**

You noted **facial or gum swelling** associated with your dental pain. Swelling indicates that infection may have spread into deep tissues or formed an abscess.

**Action Steps:**
• Schedule an urgent consultation with a licensed dentist or emergency dental clinic.
• Gently rinse your mouth with warm salt water to help soothe tissue.
• Take Paracetamol or Ibuprofen with meals for temporary pain management.
• Do **not** apply heat directly to the outside of your cheek (use a cold pack instead).

*If swelling spreads to your eye or throat, seek emergency care immediately.*''',
        'triageTier': 'YELLOW',
        'severityScore': 7,
        'otcMeds': [
          'Paracetamol (500mg every 4–6 hours)',
          'Ibuprofen (200–400mg every 6–8 hours with meals)',
        ],
        'foodsToEat': ['Lukewarm soft soups', 'Lugaw', 'Water'],
        'foodsToAvoid': ['Hard foods', 'Hot liquids', 'Sugary snacks'],
        'lifestyleChanges': ['Apply cold pack to cheek for 15 mins', 'Elevate head with pillows', 'Visit dentist urgently'],
        'clarifyingQuestions': <dynamic>[],
      };
    }

    if (hasHighFever) {
      return {
        'reply': '''⚠️ **High Fever Alert (>39°C / 102.2°F)**

Your reported temperature is in the **high fever range**. High temperatures place additional metabolic stress on the body and can lead to dehydration.

**Recommended Actions:**
• Take **Paracetamol (500mg)** every 4–6 hours (max 4 doses in 24 hours).
• Apply cool damp cloths (sponge bath) to the forehead, armpits, and neck.
• Drink plenty of room-temperature fluids, oral rehydration salts (ORS), or coconut water.
• 🚨 **Seek Medical Attention:** If the temperature does not drop within 2 hours of medication, or if accompanied by a stiff neck, rash, or confusion.

*For children under 5, monitor closely for febrile convulsions.*''',
        'triageTier': 'YELLOW',
        'severityScore': 7,
        'otcMeds': ['Paracetamol (500mg every 4–6 hours)'],
        'foodsToEat': ['Oral Rehydration Salts (ORS)', 'Water and clear broth', 'Watermelon / citrus'],
        'foodsToAvoid': ['Heavy, greasy food', 'Alcohol', 'Caffeine'],
        'lifestyleChanges': ['Tepid sponge bath (not cold/ice)', 'Wear light cotton clothes', 'Rest in a cool airy room'],
        'clarifyingQuestions': <dynamic>[],
      };
    }

    if (hasSevereDuration) {
      return {
        'reply': '''⚠️ **Persistent Symptom Notice (Clinic Consultation Recommended)**

You indicated that your symptoms have persisted for **more than 3 days**.

**Clinical Guidance:**
• Viral upper respiratory and common ailments typically begin improving within 48 to 72 hours.
• A duration longer than 3 days suggests the need for professional evaluation to check for secondary bacterial infections or other underlying conditions.
• Continue resting and staying hydrated until you can visit your local clinic.

*Bring a list of any OTC medications you have taken when visiting the doctor.*''',
        'triageTier': 'YELLOW',
        'severityScore': 6,
        'otcMeds': ['Continue recommended OTC remedies for relief as indicated'],
        'foodsToEat': ['Nutrient-dense warm meals', 'Abundant fluids'],
        'foodsToAvoid': ['Junk food', 'Excessive sugar'],
        'lifestyleChanges': ['Schedule a clinic checkup', 'Ensure adequate sleep', 'Track temperature and symptoms daily'],
        'clarifyingQuestions': <dynamic>[],
      };
    }

    // Standard reassuring follow-up
    return {
      'reply': '''✅ **Follow-up Details Recorded**

Thank you for clarifying your symptoms. Your responses align with common non-urgent patterns.

**Self-Care Summary:**
• Continue following the recommended dietary and hydration guidance.
• Use indicated OTC relief as needed, adhering strictly to package dosage.
• If your condition worsens or new warning signs develop, please consult a healthcare professional.

*Tip: You can ask about another symptom at any time.*''',
      'triageTier': 'MONITOR',
      'severityScore': 3,
      'otcMeds': ['Use recommended OTC relief as previously outlined'],
      'foodsToEat': ['Warm fluids, balanced gentle foods'],
      'foodsToAvoid': ['Irritating foods, cold sodas'],
      'lifestyleChanges': ['Continue resting and monitor progress'],
      'clarifyingQuestions': <dynamic>[],
    };
  }

  /// Normalizes keys from backend camelCase or snake_case into the exact schema required.
  static Map<String, dynamic> _normalizeEntry(Map<String, dynamic> raw) {
    return {
      'keywords': List<String>.from(raw['keywords'] ?? []),
      'reply': raw['reply'] as String? ?? '',
      'triageTier': raw['triageTier'] as String? ?? raw['triage_tier'] as String? ?? 'MONITOR',
      'severityScore': (raw['severityScore'] as num?)?.toInt() ?? (raw['severity_score'] as num?)?.toInt() ?? 4,
      'otcMeds': List<String>.from(raw['otcMeds'] ?? raw['otc_meds'] ?? []),
      'foodsToEat': List<String>.from(raw['foodsToEat'] ?? raw['foods_to_eat'] ?? []),
      'foodsToAvoid': List<String>.from(raw['foodsToAvoid'] ?? raw['foods_to_avoid'] ?? []),
      'lifestyleChanges': List<String>.from(raw['lifestyleChanges'] ?? raw['lifestyle_changes'] ?? []),
      'clarifyingQuestions': List<dynamic>.from(raw['clarifyingQuestions'] ?? raw['clarifying_questions'] ?? []),
    };
  }

  /// Returns the standard "not available offline" response.
  static Map<String, dynamic> unknownOfflineResponse() {
    final names = availableSymptomNames.join(', ');
    return {
      'reply':
          '🔌 **You\'re currently offline.**\n\nI can only assess these common symptoms offline: **$names** ($availableSymptomCount available).\n\nPlease connect to the internet for a comprehensive AI-powered clinical assessment.',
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
