import 'dart:convert';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../constants.dart';
import 'medication_safety_service.dart';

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
    String triageTier = 'GREEN',
    int severityScore = 0,
    List<String> otcMeds = const [],
    List<String> foodsToEat = const [],
    List<String> foodsToAvoid = const [],
    List<String> lifestyleChanges = const [],
  }) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_queueKey);
    final List<dynamic> queue = raw != null ? jsonDecode(raw) : [];
    queue.add({
      'user_id': userId,
      'symptoms_text': symptomsText,
      'reply_text': replyText,
      'timestamp': timestamp.toUtc().toIso8601String(),
      'triage_tier': triageTier,
      'severity_score': severityScore,
      'otc_medications': otcMeds,
      'foods_to_eat': foodsToEat,
      'foods_to_avoid': foodsToAvoid,
      'lifestyle_changes': lifestyleChanges,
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
      'triageTier': 'GREEN',
      'severityScore': 4,
      'otcMeds': [
        'Paracetamol (Biogesic / Tempra 500mg) — First-line for fever reduction & body heat (1 tablet every 4–6 hours as needed, max 4,000mg/day)',
        'Ibuprofen (Medicol Advance / Advil 200–400mg) — Alternative for stubborn high fever or body aches (take with meals every 6–8 hours)',
        '⚠️ Note: Choose only ONE fever reducer; do not take both together without doctor\'s advice.',
      ],
      'otcMedsKids': [
        'Paracetamol Pediatric Drops/Syrup (Calpol / Tempra 100mg/mL drops or 120mg/5mL syrup) — Dose strictly by child\'s weight (10–15 mg/kg every 4–6 hrs, max 5 doses/day)',
        'Ibuprofen Pediatric Suspension (Dolan FP / Medicol for Kids 100mg/5mL) — For children >6 months only; take with milk or food every 6–8 hrs',
        '⚠️ NEVER give Aspirin to children or teenagers due to fatal Reye\'s Syndrome risk!',
        '⚠️ Note: Always use the measuring dropper or syringe provided with the medication.',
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
      'clarifyingQuestions': <dynamic>[],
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
      'triageTier': 'GREEN',
      'severityScore': 3,
      'otcMeds': [
        'Paracetamol (Biogesic 500mg) — For mild to moderate tension headache or fever (1 tablet every 4–6 hours as needed)',
        'Ibuprofen (Medicol Advance 200–400mg) — For throbbing headache, sinus pressure, or migraine relief (take with meals every 6–8 hours)',
        'Ibuprofen + Paracetamol (Alaxan FR) — Alternative for intense tension headache with neck or muscle tightness (take after meals)',
        '⚠️ Note: Choose only ONE pain reliever above; NEVER take or combine multiple pain relievers together!',
      ],
      'otcMedsKids': [
        'Paracetamol Pediatric Suspension (Calpol / Tempra 120mg/5mL or 250mg/5mL) — Safe first-line relief dosed by weight (10–15 mg/kg every 4–6 hrs)',
        'Ibuprofen Pediatric Suspension (Dolan FP 100mg/5mL) — For persistent headache in children >6 months (take with meals or milk)',
        'Rest in a quiet, dark room with a cool washcloth on forehead and gentle hydration',
        '⚠️ NEVER give Aspirin to children or teens (severe Reye\'s Syndrome risk)!',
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
      'clarifyingQuestions': <dynamic>[],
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
      'triageTier': 'GREEN',
      'severityScore': 4,
      'otcMeds': [
        'Mefenamic Acid (Dolfenal 500mg) — For acute dental nerve pain & throbbing toothache (1 capsule every 8 hours with meals, max 7 days)',
        'Paracetamol (Biogesic 500mg) — For mild toothache or if sensitive stomach / fever present (1–2 tablets every 4–6 hours as needed)',
        'Ibuprofen + Paracetamol (Alaxan FR) — Alternative for severe pain with gum inflammation or swelling (1 capsule every 6 hours after meals)',
        '⚠️ Note: Choose only ONE pain reliever above; NEVER combine or take together to avoid overdose!',
      ],
      'otcMedsKids': [
        'Paracetamol Pediatric Syrup (Tempra / Calpol) — First-line safe pain relief dosed by weight (10–15 mg/kg every 4–6 hrs)',
        'Ibuprofen Pediatric Suspension (Dolan FP 100mg/5mL) — For gum swelling and inflammation in kids >6 months (take with meals)',
        'Warm salt water mouth rinse (for kids old enough to swish and spit without swallowing)',
        '⚠️ NEVER put crushed Aspirin or pain pills on gums. Schedule a pediatric dental clinic visit.',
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
      'clarifyingQuestions': <dynamic>[],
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
      'triageTier': 'GREEN',
      'severityScore': 3,
      'otcMeds': [
        'Carbocisteine (Solmux 500mg) or Ambroxol (Ambrolex 30mg) — For wet cough with phlegm (dissolves & loosens thick mucus; take every 8 hours)',
        'Dextromethorphan (Robitussin DM) — For dry, tickly, or hacking cough without phlegm (suppresses coughing fits; take every 6–8 hours)',
        'Warm water with calamansi & honey — Natural soothing remedy for throat tickle and vocal strain',
        'Throat Lozenges (Strepsils / Difflam) — For accompanying raw throat pain or soreness',
        '⚠️ Note: Match ONE oral cough medicine to your cough type (mucolytic for wet phlegm OR suppressant for dry cough) — NEVER combine wet and dry cough pills together.',
      ],
      'otcMedsKids': [
        'Carbocisteine Pediatric Syrup (Solmux / Loviscol 100mg/5mL) — For productive cough with phlegm in kids >2 yrs (take every 8 hrs)',
        'Ambroxol Pediatric Syrup (Ambrolex 15mg/5mL) — Mucolytic for wet cough in children',
        'Warm calamansi water with honey (HONEY ONLY FOR CHILDREN > 1 YEAR; NEVER give honey to infants under 1 yr due to botulism risk)',
        'Saline nasal drops + bulb syringe to clear post-nasal drip triggering the cough',
        '⚠️ Do NOT give OTC cough suppressants (like dextromethorphan) to young children without pediatrician guidance, and do not combine multiple cough syrups together.',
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
      'clarifyingQuestions': <dynamic>[],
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
      'triageTier': 'GREEN',
      'severityScore': 2,
      'otcMeds': [
        'Neozep Forte / Decolgen Forte (Phenylephrine + Paracetamol) — For clogged nose, sinus pressure, headache & mild fever (1 tablet every 6 hours)',
        'Cetirizine (Alnix / Virlix 10mg) or Loratadine (Allerta 10mg) — For clear runny nose, allergic sneezing & itchy eyes (1 tablet daily at bedtime)',
        'Saline Nasal Spray (Sterimar / Muconase) — For safe non-medicated nasal flushing to clear blocked airways',
        'Paracetamol (Biogesic 500mg) — For fever or headache (only if taking an antihistamine alone)',
        '⚠️ Multi-Pill Overdose Warning: Neozep and Decolgen ALREADY contain Paracetamol. Do NOT combine them with Biogesic/Tempra, and never double up on multiple oral cold or allergy pills together!',
      ],
      'otcMedsKids': [
        'Saline Nasal Drops / Spray (Sterimar Baby / Muconase) — Gentle non-medicated saline drops to loosen mucus in small nasal passages',
        'Cetirizine Pediatric Drops/Syrup (Alnix 2.5mg/mL drops or 5mg/5mL syrup) — For runny nose & allergic sneezing in kids >6 months (once daily)',
        'Paracetamol Pediatric Syrup (Tempra / Calpol) — For mild fever or body discomfort (dose strictly by weight)',
        '⚠️ Avoid multi-symptom adult decongestant pills (Neozep/Decolgen). Use steam inhalation or cool-mist humidifier.',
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
      'clarifyingQuestions': <dynamic>[],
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
      'triageTier': 'GREEN',
      'severityScore': 4,
      'otcMeds': [
        'Antacid (Kremil-S / Gaviscon) — For hyperacidity, acid reflux & heartburn (chew 1–2 tablets 1 hour after meals and at bedtime)',
        'Simethicone (Kremil-S Advance / Restime) — For trapped stomach gas, bloating, and kabag',
        'Oral Rehydration Salts (Hydrite / ORS) — For dehydration and fluid loss if accompanied by loose stools or diarrhea',
        'Buscopan (Hyoscine-N-butylbromide 10mg) — For sharp cramping or spasmodic abdominal muscle pain (1 tablet as needed)',
        '⚠️ Note: Choose only ONE antacid option (e.g. Kremil-S OR Gaviscon) and avoid taking NSAID pain pills (Ibuprofen, Mefenamic Acid) for stomach pain. Never combine multiple oral medications unnecessarily.',
      ],
      'otcMedsKids': [
        'Oral Rehydration Salts (Hydrite / Pedialyte 45) — Essential fluid & electrolyte replenishment for loose stools or vomiting (sip slowly)',
        'Simethicone Pediatric Drops (Restime / Disflatyl 40mg/0.6mL drops) — For infant colic, gas bubbles, and bloated tummy (kabag)',
        'Probiotics / Zinc supplement drops (as recommended by pediatrician for gut mucosal recovery)',
        '⚠️ NEVER give adult anti-diarrheal pills (like Loperamide/Imodium) or NSAIDs to young children with stomach ache. Consult pediatrician if pain is severe.',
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
      'clarifyingQuestions': <dynamic>[],
    },
    'wound': {
      'symptomName': 'Ordinary Wounds (Sugat / Hiwa)',
      'keywords': [
        'wound',
        'wounds',
        'cut',
        'cuts',
        'scrape',
        'scrapes',
        'graze',
        'laceration',
        'puncture',
        'bleeding',
        'sugat',
        'hiwa',
        'gasgas',
        'nasugatan',
        'nahiwa',
      ],
      'reply': '''**🩹 Ordinary Wounds — Clinical Assessment**

Based on your report, you are managing a **skin cut, scrape, or wound**.

**Immediate First Aid Steps:**
• Apply firm, direct pressure with clean gauze or cloth for 5–10 minutes to stop bleeding.
• Wash the wound thoroughly under clean running tap water and mild soap to flush out dirt.
• Apply an antiseptic solution such as **Povidone-Iodine (Betadine)**.
• Cover with a sterile adhesive bandage (Band-Aid) or sterile gauze dressing.

**When to Seek Immediate Medical Attention:**
🚨 Deep gaping edges that won't close (needs stitches within 6–8 hours) • Continuous bleeding after 10 minutes of direct pressure • Numbness or weakness in the limb • Dirty or rusty nail puncture (requires Tetanus shot within 48 hours) • Signs of infection (spreading redness, heat, throbbing, pus, or fever).''',
      'triageTier': 'GREEN',
      'severityScore': 4,
      'otcMeds': [
        'Povidone-Iodine (Betadine 10% Antiseptic Solution / Ointment) — First-line topical antiseptic to prevent wound infection',
        'Paracetamol (Biogesic 500mg) — For mild to moderate wound pain (1 tablet every 4–6 hours as needed)',
        'Mefenamic Acid (Dolfenal 500mg) — For acute inflammatory pain from cuts or scrapes (take with meals, max 7 days)',
        '⚠️ Note: Choose only ONE oral pain reliever above; do not take both together.',
      ],
      'otcMedsKids': [
        'Povidone-Iodine (Betadine Antiseptic Solution) — Clean and disinfect the wound surface gently',
        'Paracetamol Pediatric Suspension (Calpol / Tempra) — Dose strictly by child\'s weight for pain relief',
        'Sterile adhesive bandages (Band-Aid) to keep wound clean',
      ],
      'foodsToEat': [
        'Protein-rich foods (eggs, chicken, fish) to support tissue repair and collagen synthesis',
        'Vitamin C sources (oranges, calamansi, guava) to boost immune defense and wound healing',
        'Zinc-rich foods (lean meat, beans, nuts) to accelerate skin regeneration',
        'Abundant drinking water to keep tissues well-hydrated',
      ],
      'foodsToAvoid': [
        'Sugary snacks and sodas that can trigger systemic inflammation and delay healing',
        'Alcohol, which can thin blood and impair recovery',
        'Unhygienic street food with potential contamination risk',
      ],
      'lifestyleChanges': [
        'Keep the dressing clean and dry; change bandages daily or whenever wet or soiled',
        'Elevate the injured limb above heart level when resting to reduce swelling and throbbing',
        'Avoid picking or scratching at scabs as they protect new tissue underneath',
        'Verify your Tetanus immunization status (get a booster if your last shot was >5–10 years ago)',
      ],
      'clarifyingQuestions': [
        {
          'id': 951,
          'type': 'multiple_choice',
          'question_text': 'What caused the wound?',
          'options': [
            'Clean cut (knife, tool, or glass)',
            'Scrape or graze (fall on concrete / asphalt)',
            'Dirty or rusty object (nail / metal)',
            'Blunt bump or crush injury',
          ],
        },
        {
          'id': 952,
          'type': 'multiple_choice',
          'question_text': 'Where is it, and does it look shallow or deep?',
          'options': [
            'Shallow surface scrape or scratch',
            'Minor cut on hand, arm, or leg',
            'Deep gaping cut (flesh/fat visible)',
            'Puncture wound from sharp object',
          ],
        },
        {
          'id': 953,
          'type': 'multiple_choice',
          'question_text': 'Is it still bleeding, or do you have numbness or difficulty moving the area?',
          'options': [
            'Bleeding has stopped with pressure',
            'Still bleeding after 5-10 mins of firm pressure',
            'Numbness, tingling, or hard to move joint',
            'Minor oozing, no numbness',
          ],
        },
        {
          'id': 954,
          'type': 'slider',
          'question_text': 'How severe is your pain from 1-10?',
          'options': <String>[],
        },
      ],
    },
    'animal_bite': {
      'symptomName': 'Animal Bites & Scratches (Kagat ng Aso / Pusa)',
      'keywords': [
        'animal',
        'bite',
        'bites',
        'bitten',
        'scratch',
        'scratches',
        'scratched',
        'dog',
        'puppy',
        'cat',
        'kitten',
        'aso',
        'pusa',
        'kagat ng aso',
        'kagat ng pusa',
        'kalmot',
        'kinalmot',
        'kinagat',
        'rabies',
        'kagat',
        'hayop',
      ],
      'reply': '''**🐕 Animal Bites or Scratches — URGENT CLINICAL EVALUATION**

Any bite or scratch from an animal (dog, cat, stray animal, or bat) requires **immediate urgent action** because of the risk of **Rabies and severe bacterial infection**.

**🚨 MANDATORY IMMEDIATE FIRST AID:**
1. **WASH WITH SOAP AND RUNNING WATER IMMEDIATELY:** Wash the wound vigorously under running tap water using bath soap or laundry soap for **at least 10 to 15 minutes**. This removes a substantial portion of the virus from the wound!
2. **DISINFECT:** Apply **Povidone-Iodine (Betadine)** or 70% alcohol.
3. **DO NOT COVER TIGHTLY:** Do not bind or stitch the wound closed, as this traps bacteria and virus.
4. **GO TO THE NEAREST ANIMAL BITE CENTER (ABTC) OR ER IMMEDIATELY:** Post-Exposure Prophylaxis (Anti-Rabies Vaccine + Rabies Immunoglobulin + Anti-Tetanus) must be started as soon as possible. Rabies is 100% fatal once clinical symptoms begin!

**⚠️ STRICT MEDICAL WARNINGS:**
• **NEVER** apply garlic (bawang), tandem/tandok, or acid to the wound.
• **NEVER** squeeze, suck, or cut the wound to bleed.
• Observe the animal for 14 days if alive and confined, but **NEVER delay starting vaccination** while waiting.''',
      'triageTier': 'RED',
      'severityScore': 9,
      'otcMeds': [
        '🚨 Urgent Medical Referral Only: Do NOT self-medicate with Over-the-Counter (OTC) drugs. Proceed directly to an Animal Bite Treatment Center (ABTC) or Hospital ER for Rabies Post-Exposure Prophylaxis (PEP) & Tetanus evaluation!',
      ],
      'otcMedsKids': [
        '🚨 Urgent Medical Referral Only: Do NOT self-medicate the child with Over-the-Counter (OTC) drugs. Take the child to an Emergency Room or Animal Bite Treatment Center (ABTC) immediately!',
      ],
      'foodsToEat': [
        'Warm, nutrient-dense broth or soup to maintain energy while seeking medical care',
        'Plenty of drinking water and oral fluids to stay well-hydrated',
      ],
      'foodsToAvoid': [
        'Alcohol and caffeinated drinks',
        'Heavy strenuous activity that raises blood pressure before reaching the clinic',
      ],
      'lifestyleChanges': [
        'WASH WITH SOAP AND RUNNING WATER FOR 10–15 MINUTES IMMEDIATELY',
        'Go immediately to the nearest Animal Bite Treatment Center (ABTC) or Hospital ER',
        'Do not apply tandok, garlic, or cut the wound',
        'Observe the biting animal for 14 days if alive, without delaying medical vaccination',
      ],
      'clarifyingQuestions': [
        {
          'id': 961,
          'type': 'multiple_choice',
          'question_text': 'What animal caused it, and when did it happen?',
          'options': [
            'Dog or puppy (within 24 hours)',
            'Cat or kitten (within 24 hours)',
            'Stray / wild animal (unvaccinated)',
            'Happened more than 24 hours ago',
          ],
        },
        {
          'id': 962,
          'type': 'multiple_choice',
          'question_text': 'Did the bite or scratch break your skin?',
          'options': [
            'Yes, skin is broken and bleeding',
            'Yes, scratch with minor bleeding / oozing',
            'Red mark or bruise, skin intact',
            'Saliva contact on existing open cut',
          ],
        },
        {
          'id': 963,
          'type': 'multiple_choice',
          'question_text': 'Have you washed the wound with soap and running water?',
          'options': [
            'Washed immediately with soap & water for 10-15 mins',
            'Washed briefly with water only',
            'Applied alcohol or Betadine only',
            'Haven\'t washed or cleaned it yet',
          ],
        },
        {
          'id': 964,
          'type': 'slider',
          'question_text': 'How severe is your pain from 1-10?',
          'options': <String>[],
        },
      ],
    },
    'kabuhi': {
      'symptomName': 'Kabuhi (Epigastric Flutter & Fasting Discomfort)',
      'keywords': [
        'kabuhi',
        'gikabuhi',
        'ginakabuhi',
        'kabuhion',
        'pitik sa tiyan',
        'pitik-pitik',
        'nalipasan og kaon',
        'nalipasan ng gutom',
        'epigastric flutter',
        'stomach flutter',
      ],
      'reply': '''**🫀 Kabuhi / Epigastric Flutter & Fasting Discomfort — Offline Assessment**

Based on your symptoms, you may be experiencing **Kabuhi**, a well-recognized Philippine symptom complex most commonly caused by **skipping meals ("nalipasan ng gutom")**, **too much coffee or caffeine on an empty stomach**, or sudden **stress and anxiety ("kaba-kaba")**.

**Two Common Types of Kabuhi:**
1. **Fasting & Caffeine Kabuhi (Most Common):** Empty stomach acid irritation, low blood sugar (hypoglycemia), or caffeine-induced adrenaline spikes. Causes fluttering or pulsating in the upper abdomen ("pitik-pitik"), cold sweat ("panugnaw"), shaky hands, or dizziness.
2. **Post-Meal Acid Reflux (Dyspepsia):** Burning chest sensation (heartburn) or acid rising after a heavy, fatty meal.

**What you should do right now:**
• If your stomach is empty: Eat a light snack immediately (crackers, SkyFlakes, biscuit, warm soup, or a ripe banana) and drink warm water.
• Do NOT drink coffee, energy drinks, or soda on an empty stomach.
• Rest in a comfortable seated position and take slow, deep breaths to calm fluttering.

**Seek immediate medical attention if you experience:**
🚨 Severe crushing chest pain radiating to arm or jaw • Shortness of breath • Black, tarry stools or vomiting blood • Fainting or sudden loss of consciousness

*This is an offline response based on clinical symptom guidelines. For full AI analysis, please connect to the internet.*''',
      'triageTier': 'GREEN',
      'severityScore': 4,
      'otcMeds': [
        'Antacid (Kremil-S / Gaviscon) — Chew 1 tablet to neutralize excess stomach acid caused by fasting or coffee',
        'Oral Rehydration Salts (Hydrite) — If accompanied by cold sweats (panugnaw), trembling, or weakness',
        '⚠️ Note: If kabuhi is due to an empty stomach, eat a small snack first before taking medications.',
      ],
      'otcMedsKids': [
        'Oral Rehydration Salts (Hydrite / Pedialyte) — Essential fluid & electrolyte replenishment if feeling weak, dizzy, or sweaty',
        'Simethicone Pediatric Drops (Restime / Disflatyl) — For stomach gas, fluttering, and bloating (kabag)',
        '⚠️ Note: Offer a light snack (crackers, lugaw, or banana) immediately if the child skipped a meal. Avoid giving coffee or soda to children.',
      ],
      'foodsToEat': [
        'Light carbohydrate snacks: SkyFlakes, crackers, bread, or a ripe banana',
        'Warm rice porridge (lugaw) or clear chicken soup',
        'Warm water or warm ginger tea (salabat)',
        'Warm water with a small spoonful of honey/sugar if feeling weak or shaky',
      ],
      'foodsToAvoid': [
        'STRICTLY AVOID: Coffee, 3-in-1 coffee, energy drinks, and strong caffeine (especially on an empty stomach!)',
        'Carbonated soft drinks and acidic citrus juices',
        'Spicy dishes, chili, and sour vinegar that sting an empty stomach',
        'Skipping meals or long hours of fasting',
      ],
      'lifestyleChanges': [
        'Eat on time: Never let your stomach go completely empty ("iwasan ang malipasan ng gutom")',
        'Never drink coffee or caffeine without eating breakfast or a snack first',
        'Rest in a comfortable, seated or semi-reclined position with slow deep breaths',
        'Seek prompt clinic or RHU checkup if fluttering is severe or accompanied by chest pain',
      ],
      'clarifyingQuestions': [
        {
          'id': 971,
          'type': 'multiple_choice',
          'question_text': 'What do you think triggered this kabuhi feeling?',
          'options': [
            'Skipped meal / empty stomach (nalipasan og kaon)',
            'Drank too much coffee or caffeine on an empty stomach',
            'Ate a heavy, oily, or spicy meal recently',
            'Sudden nervousness, stress, or panic (kaba-kaba)',
          ],
        },
        {
          'id': 972,
          'type': 'multiple_choice',
          'question_text': 'What specific sensations are you experiencing?',
          'options': [
            'Pulsating or fluttering in upper stomach ("pitik-pitik")',
            'Cold sweats, trembling hands/knees, or weakness (luya / panugnaw)',
            'Burning stomach acid rising to chest (heartburn)',
            'Gas bloating / stomach churning',
          ],
        },
        {
          'id': 973,
          'type': 'multiple_choice',
          'question_text': 'Have you eaten or drank anything to relieve it today?',
          'options': [
            'Haven\'t eaten anything yet / empty stomach',
            'Ate a light snack, biscuit, or warm soup',
            'Drank warm water or sweet drink',
            'Only coffee, energy drink, or soda',
          ],
        },
        {
          'id': 974,
          'type': 'slider',
          'question_text': 'Rate your overall discomfort, flutter, or weakness from 1 to 10',
          'options': <String>[],
        },
      ],
    },
  };

  // ─── Dynamic In-Memory Cache & OTA Sync ────────────────────────────────────

  static const String _cachedSymptomsKey = 'cached_offline_symptoms';
  static Map<String, dynamic> _activeLibrary = Map<String, dynamic>.from(_symptomLibrary);
  static bool _hasLoadedFromPrefs = false;
  static int? _cachedUserAge;
  static String? _cachedPregnancyStatus;

  /// Sets or updates cached user profile metadata for offline OTC personalization.
  static void setUserProfile({int? age, String? pregnancyStatus}) {
    if (age != null) _cachedUserAge = age;
    if (pregnancyStatus != null) _cachedPregnancyStatus = pregnancyStatus;
  }

  /// Loads cached symptoms from device storage and merges with baseline library.
  static Future<void> loadCachedLibrary() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final ageStr = prefs.getString('user_age');
      if (ageStr != null && ageStr.isNotEmpty) {
        _cachedUserAge = int.tryParse(ageStr);
      }
      final preg = prefs.getString('user_pregnancy_status');
      if (preg != null && preg.isNotEmpty) {
        _cachedPregnancyStatus = preg;
      }
      final raw = prefs.getString(_cachedSymptomsKey);
      if (raw != null && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        final Map<String, dynamic> incoming = {};
        if (decoded is Map) {
          decoded.forEach((k, v) {
            if (v is Map) {
              final slugKey = (v['slug']?.toString() ?? k.toString()).trim().toLowerCase();
              incoming[slugKey] = Map<String, dynamic>.from(v);
            }
          });
        } else if (decoded is List) {
          for (final item in decoded) {
            if (item is Map) {
              final key = (item['slug']?.toString() ?? 'symptom_${item['id']}').trim().toLowerCase();
              incoming[key] = Map<String, dynamic>.from(item);
            }
          }
        }
        if (incoming.isNotEmpty) {
          _activeLibrary = incoming;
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
      final res = await http.get(
        Uri.parse('$url/api/offline-library'),
      ).timeout(const Duration(seconds: 8));

      if (res.statusCode == 200) {
        final dynamic data = jsonDecode(res.body);
        if (data is Map && data['status'] == 'success' && data['symptoms'] != null) {
          final Map<String, dynamic> symptomsMap = {};
          final rawSymptoms = data['symptoms'];

          if (rawSymptoms is Map) {
            rawSymptoms.forEach((k, v) {
              if (v is Map) {
                final slugKey = (v['slug']?.toString() ?? k.toString()).trim().toLowerCase();
                symptomsMap[slugKey] = Map<String, dynamic>.from(v);
              }
            });
          } else if (rawSymptoms is List) {
            for (final item in rawSymptoms) {
              if (item is Map) {
                final key = (item['slug']?.toString() ?? 'symptom_${item['id']}').trim().toLowerCase();
                symptomsMap[key] = Map<String, dynamic>.from(item);
              }
            }
          }

          if (symptomsMap.isNotEmpty) {
            final prefs = await SharedPreferences.getInstance();
            await prefs.setString(_cachedSymptomsKey, jsonEncode(symptomsMap));

            // Match the exact active symptom library from Admin Panel
            _activeLibrary = symptomsMap;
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
      final clean = rawName.split('(').first.trim();
      if (clean.isEmpty) return clean;
      return clean[0].toUpperCase() + clean.substring(1);
    }).toSet().toList();
  }

  /// Returns count of available offline symptoms.
  static int get availableSymptomCount => _activeLibrary.length;

  /// Returns structured symptom items for autocomplete suggestions.
  static List<Map<String, dynamic>> getAvailableSuggestions() {
    final List<Map<String, dynamic>> list = [];
    for (final entry in _activeLibrary.entries) {
      final key = entry.key;
      final val = entry.value as Map<String, dynamic>;

      String rawName = val['symptomName'] as String? ?? val['symptom_name'] as String? ?? '';
      String icon = '🩺';

      if (key == 'fever') {
        rawName = 'Fever (Lagnat)';
        icon = '🌡️';
      } else if (key == 'headache') {
        rawName = 'Headache (Sakit ng Ulo)';
        icon = '🤕';
      } else if (key == 'toothache') {
        rawName = 'Toothache (Sakit ng Ngipin)';
        icon = '🦷';
      } else if (key == 'cough') {
        rawName = 'Cough (Ubo)';
        icon = '🫁';
      } else if (key == 'colds') {
        rawName = 'Common Cold (Sipon)';
        icon = '🤧';
      } else if (key == 'stomach_ache') {
        rawName = 'Stomach Ache (Sakit ng Tiyan)';
        icon = '🤢';
      } else {
        final reply = val['reply'] as String? ?? '';
        final match = RegExp(
          r'^(\*\*|\s)*([\u{1F300}-\u{1F9FF}]|[\u{2600}-\u{26FF}]|[\u{2700}-\u{27BF}])',
          unicode: true,
        ).firstMatch(reply);
        if (match != null && match.group(2) != null) {
          icon = match.group(2)!;
        }
        if (rawName.isEmpty) {
          rawName = key.replaceAll('_', ' ').split(' ').map((w) => w.isNotEmpty ? '${w[0].toUpperCase()}${w.substring(1)}' : '').join(' ');
        }
      }

      final cleanEnglish = rawName.split('(').first.trim();
      String tagalog = '';
      if (rawName.contains('(') && rawName.contains(')')) {
        tagalog = rawName.substring(rawName.indexOf('(') + 1, rawName.indexOf(')')).trim();
      }

      final dynamic rawKw = val['keywords'];
      final List<String> keywords = rawKw is List
          ? rawKw.map((k) => k.toString().toLowerCase().trim()).where((k) => k.isNotEmpty).toList()
          : [];

      list.add({
        'id': key,
        'label': rawName,
        'english': cleanEnglish,
        'tagalog': tagalog,
        'icon': icon,
        'keywords': keywords,
      });
    }
    return list;
  }

  /// List of conversational lead-in phrases that trigger symptom suggestions.
  static const List<String> _triggerPrefixes = [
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

  /// Returns matching offline symptom suggestions based on user input.
  static List<Map<String, dynamic>> getSuggestionsForQuery(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return [];

    final lower = trimmed.toLowerCase();
    final all = getAvailableSuggestions();

    // Check if input has continuation conjunctions (e.g. "fever and ...", "ubo at ...", "headache, ...")
    String activeSegment = lower;
    final conjunctions = [' and ', ' at ', ', ', '; '];
    for (final conj in conjunctions) {
      if (activeSegment.contains(conj)) {
        activeSegment = activeSegment.substring(activeSegment.lastIndexOf(conj) + conj.length).trim();
      }
    }

    // If active segment is empty because user just typed "and " or ", " or "at "
    if (activeSegment.isEmpty && (lower.endsWith(' and') || lower.endsWith(' at') || lower.endsWith(','))) {
      // Suggest all symptoms that are not already present in the prompt
      return all.where((s) {
        final eng = (s['english'] as String).toLowerCase();
        final tag = (s['tagalog'] as String).toLowerCase();
        return !lower.contains(eng) && (tag.isEmpty || !lower.contains(tag));
      }).toList();
    }

    // 1. Check if user typed a lead-in / trigger prefix in activeSegment
    String? matchedPrefix;
    for (final prefix in _triggerPrefixes) {
      if (activeSegment == prefix || activeSegment.startsWith('$prefix ')) {
        matchedPrefix = prefix;
        break;
      }
    }

    if (matchedPrefix != null) {
      final queryPart = activeSegment.substring(matchedPrefix.length).trim();
      
      // If user only typed the trigger prefix (e.g. "I have a", "May", "Sakit ng")
      if (queryPart.isEmpty) {
        if (matchedPrefix == 'sakit ng' || matchedPrefix == 'masakit ang' || matchedPrefix == 'sumasakit ang') {
          // Prioritize symptoms with "sakit ng" (headache, toothache, stomach ache)
          final matches = all.where((s) {
            final t = (s['tagalog'] as String).toLowerCase();
            final kws = (s['keywords'] as List<String>);
            return t.contains('sakit') || kws.any((k) => k.contains('sakit'));
          }).toList();
          return matches.isNotEmpty ? matches : all;
        }
        return all;
      }

      // If user typed prefix + partial symptom (e.g. "I have a fev")
      return _filterSuggestions(all, queryPart);
    }

    // 2. If activeSegment is a continuation after "and" or "," but not a full sentence prefix
    if (activeSegment.isNotEmpty && activeSegment != lower) {
      if (activeSegment.length >= 2) {
        return _filterSuggestions(all, activeSegment);
      }
      return [];
    }

    // 3. No trigger prefix: search directly by partial keyword (require at least 2 chars)
    if (lower.length < 2) return [];
    return _filterSuggestions(all, lower);
  }

  /// Internal filtering with relevance scoring (exact prefix > substring).
  static List<Map<String, dynamic>> _filterSuggestions(List<Map<String, dynamic>> items, String query) {
    final List<Map<String, dynamic>> results = [];
    final Map<String, int> scores = {};

    for (final item in items) {
      final english = (item['english'] as String).toLowerCase();
      final tagalog = (item['tagalog'] as String).toLowerCase();
      final label = (item['label'] as String).toLowerCase();
      final keywords = item['keywords'] as List<String>;

      int score = 0;

      if (english == query || tagalog == query) {
        score = 100;
      } else if (english.startsWith(query)) {
        score = 80;
      } else if (tagalog.startsWith(query)) {
        score = 75;
      } else if (keywords.any((k) => k.startsWith(query))) {
        score = 60;
      } else if (english.contains(query)) {
        score = 40;
      } else if (tagalog.contains(query)) {
        score = 35;
      } else if (label.contains(query)) {
        score = 30;
      } else if (keywords.any((k) => k.contains(query))) {
        score = 20;
      }

      if (score > 0) {
        scores[item['id']] = score;
        results.add(item);
      }
    }

    // Sort by relevance score descending
    results.sort((a, b) => (scores[b['id']] ?? 0).compareTo(scores[a['id']] ?? 0));
    return results;
  }

  /// Attempts to match [userInput] against known symptoms (baseline + OTA synced).
  /// Returns the response map if matched, or `null` if unknown.
  static Map<String, dynamic>? matchSymptom(
    String userInput, {
    int? userAge,
    String? pregnancyStatus,
  }) {
    final effectiveAge = userAge ?? _cachedUserAge;
    final effectivePregnancy = pregnancyStatus ?? _cachedPregnancyStatus ?? 'None';
    final lower = userInput.toLowerCase().trim();

    // 1. Check if user input is an interactive follow-up / clarifying response
    final followUp = _evaluateClarifyingAnswers(
      lower,
      userInput,
      userAge: effectiveAge,
      pregnancyStatus: effectivePregnancy,
    );
    if (followUp != null) {
      return followUp;
    }

    // 2. Check if user input is a casual greeting, thank you, goodbye, or help message
    final socialReply = _matchOfflineSocialChat(lower);
    if (socialReply != null) {
      return socialReply;
    }

    // 3. Match against active library (checking name, slug, and keywords)
    for (final entry in _activeLibrary.entries) {
      final val = Map<String, dynamic>.from(entry.value as Map);
      
      // A. Check symptom name (e.g. "sakit ng paa", "fever", "toothache")
      final rawName = (val['symptomName'] as String? ?? val['symptom_name'] as String? ?? '').toLowerCase();
      final cleanName = rawName.split('(').first.trim();
      if (cleanName.isNotEmpty && (lower.contains(cleanName) || (lower.length >= 4 && cleanName.contains(lower)))) {
        return _normalizeEntry(val, userAge: effectiveAge, pregnancyStatus: effectivePregnancy);
      }

      // B. Check slug (e.g. "sakit_ng_paa" -> "sakit ng paa")
      final slug = (val['slug'] as String? ?? entry.key).toLowerCase().replaceAll('_', ' ').trim();
      if (slug.isNotEmpty && (lower.contains(slug) || (lower.length >= 4 && slug.contains(lower)))) {
        return _normalizeEntry(val, userAge: effectiveAge, pregnancyStatus: effectivePregnancy);
      }

      // C. Check keywords list
      final dynamic rawKw = val['keywords'];
      final List<String> keywords = rawKw is List ? rawKw.map((k) => k.toString().toLowerCase().trim()).toList() : [];

      for (final kw in keywords) {
        if (kw.isEmpty) continue;
        if (lower.contains(kw) || (lower.length >= 4 && kw.contains(lower))) {
          return _normalizeEntry(val, userAge: effectiveAge, pregnancyStatus: effectivePregnancy);
        }
      }
    }

    return null;
  }

  /// Handles conversational greetings, gratitude, closures, and help inquiries in Offline Mode.
  static Map<String, dynamic>? _matchOfflineSocialChat(String lower) {
    final clean = lower.replaceAll(RegExp(r'[^a-z0-9\s\-]'), '').trim();
    if (clean.isEmpty) return null;

    // Do not intercept if the message already contains a known symptom keyword
    for (final entry in _activeLibrary.entries) {
      final val = entry.value as Map;
      final rawKw = val['keywords'];
      final List<String> kws = rawKw is List ? rawKw.map((k) => k.toString().toLowerCase().trim()).toList() : [];
      for (final kw in kws) {
        if (kw.length >= 3 && RegExp(r'\b' + RegExp.escape(kw) + r'\b').hasMatch(clean)) {
          return null;
        }
      }
    }

    final isBisaya = RegExp(r'\b(musta|maayong|buntag|udto|hapon|gabii|adlaw|bai|pre|ayo|unsay|unsa|tabang|daghang|kaayo|way sapayan|amping|babay)\b').hasMatch(clean);
    final isTagalog = !isBisaya && RegExp(r'\b(kamusta|kumusta|magandang|umaga|tanghali|gabi|araw|po|opo|tulong|anong|ano|maraming|salamat|walang anuman|paalam|ingat)\b').hasMatch(clean);

    // 1. Greetings
    const greetings = {
      'hello', 'hi', 'hey', 'yo', 'yow', 'yoo', 'sup', 'wassup', 'whats up',
      'good morning', 'good afternoon', 'good evening', 'good day',
      'how are you', 'how are you doing', 'hello doc', 'hi doc',
      'kamusta', 'kumusta', 'kamusta po', 'kumusta po', 'musta', 'musta bai', 'musta bro',
      'magandang umaga', 'magandang hapon', 'magandang gabi', 'magandang araw',
      'maayong buntag', 'maayong udto', 'maayong hapon', 'maayong gabii', 'maayong adlaw',
      'ayo', 'hello po', 'hi po', 'hola',
    };
    final words = clean.split(RegExp(r'\s+'));
    final isGreeting = greetings.contains(clean) ||
        (words.length <= 4 && words.any((w) => ['hello', 'hi', 'hey', 'yo', 'yow', 'kamusta', 'kumusta', 'musta', 'maayong', 'magandang'].contains(w)));

    if (isGreeting) {
      String reply;
      if (isBisaya) {
        reply = '''👋 **Maayong adlaw! Naa ka karon sa Offline Mode.**

Bisan walay internet, pwede gihapon ka makig-chat nako! Makita nimo sa **ibabaw sa screen ang mga currently available nga offline symptoms** (o i-tap ang **Offline Mode** sa ubos).

Unsay imong gibati karon? I-type lang ang imong sintomas sa ubos aron matabangan tika dayon!''';
      } else if (isTagalog) {
        reply = '''👋 **Kamusta! Kasalukuyan kang nasa Offline Mode.**

Kahit walang internet, pwede ka pa ring makipag-chat sa akin! Makikita mo sa **itaas ng screen ang mga currently available na offline symptoms** (o i-tap ang **Offline Mode** sa ibaba).

Ano ang nararamdaman mo ngayon? I-type lang ang iyong sintomas sa ibaba at tutulungan kita agad!''';
      } else {
        reply = '''👋 **Hello! You're currently in Offline Mode.**

Even without an internet connection, you can still chat with me! You can check the **currently available offline symptoms at the top of the screen** (or tap **Offline Mode** below to view them).

How are you feeling today? Just type your symptom below and I'll help you right away!''';
      }

      return {
        'reply': reply,
        'triageTier': 'UNKNOWN',
        'severityScore': 0,
        'otcMeds': <String>[],
        'foodsToEat': <String>[],
        'foodsToAvoid': <String>[],
        'lifestyleChanges': <String>[],
        'clarifyingQuestions': <dynamic>[],
        'isSocial': true,
      };
    }

    // 2. Help / "What can you do?" / "Available symptoms"
    final isHelp = RegExp(r'\b(help|tulong|tabang|what can you do|available symptom|available symptoms|offline symptom|offline symptoms|unsay sintomas|anong sintomas|how to use)\b').hasMatch(clean);
    if (isHelp) {
      String reply;
      if (isBisaya) {
        reply = '''🩺 **SymptoAid Offline Mode — Giunsa Paggamit**

Bisan walay internet, pwede nimo i-type ang bisan unsa sa mga **currently available nga offline symptoms nga makita sa ibabaw** para makakuha og OTC nga tambal (Adult ug Kids) ug tambag sa balay.''';
      } else if (isTagalog) {
        reply = '''🩺 **SymptoAid Offline Mode — Paano Gamitin**

Kahit walang internet, i-type lang ang alinman sa mga **currently available na offline symptoms na makikita sa itaas** para makakuha ng OTC na gamot (Adult at Kids) at home care tips.''';
      } else {
        reply = '''🩺 **SymptoAid Offline Mode — How I Can Help**

While you're offline, simply type any of the **currently available offline symptoms shown at the top of the screen** to get instant clinical guidance, diet tips, and OTC medicines (for both Adults & Kids).''';
      }

      return {
        'reply': reply,
        'triageTier': 'UNKNOWN',
        'severityScore': 0,
        'otcMeds': <String>[],
        'foodsToEat': <String>[],
        'foodsToAvoid': <String>[],
        'lifestyleChanges': <String>[],
        'clarifyingQuestions': <dynamic>[],
        'isSocial': true,
      };
    }

    // 3. Gratitude
    final isThanks = words.length <= 5 && RegExp(r'\b(thank|thanks|ty|salamat|daghang salamat|maraming salamat)\b').hasMatch(clean);
    if (isThanks) {
      String reply;
      if (isBisaya) {
        reply = '''😊 **Way sapayan!** Pahulay og tarong ug inom og daghang tubig. Naa ra ko pirmi bisan offline ka kung naa pa kay gustong i-check nga sintomas!''';
      } else if (isTagalog) {
        reply = '''😊 **Walang anuman!** Magpahinga nang maayos at uminom ng maraming tubig. Nandito lang ako kahit offline ka kung may iba ka pang sintomas na gustong i-check!''';
      } else {
        reply = '''😊 **You're very welcome!** Please get plenty of rest and stay well hydrated. I'm right here even while you're offline if you need to check another symptom!''';
      }

      return {
        'reply': reply,
        'triageTier': 'UNKNOWN',
        'severityScore': 0,
        'otcMeds': <String>[],
        'foodsToEat': <String>[],
        'foodsToAvoid': <String>[],
        'lifestyleChanges': <String>[],
        'clarifyingQuestions': <dynamic>[],
        'isSocial': true,
      };
    }

    // 4. Goodbye / Closure
    final isBye = words.length <= 4 && RegExp(r'\b(bye|goodbye|see you|take care|paalam|ingat|amping|babay|ok|okay|sige)\b').hasMatch(clean);
    if (isBye) {
      String reply;
      if (isBisaya) {
        reply = '''👋 **Amping kanunay ug maayo unta nga maulian na ka!** I-check lang ang mga available nga offline symptoms sa ibabaw kung kinahanglan pa nimo og tabang.''';
      } else if (isTagalog) {
        reply = '''👋 **Mag-iingat ka palagi at magpagaling agad!** Tingnan lang ang mga available na offline symptoms sa itaas kung kailangan mo pa ng gabay habang offline.''';
      } else {
        reply = '''👋 **Take care and get well soon!** Feel free to check the available offline symptoms at the top whenever you need offline guidance.''';
      }

      return {
        'reply': reply,
        'triageTier': 'UNKNOWN',
        'severityScore': 0,
        'otcMeds': <String>[],
        'foodsToEat': <String>[],
        'foodsToAvoid': <String>[],
        'lifestyleChanges': <String>[],
        'clarifyingQuestions': <dynamic>[],
        'isSocial': true,
      };
    }

    return null;
  }

  /// Evaluates clarifying question answers and dynamically escalates triage when needed.
  static Map<String, dynamic>? _evaluateClarifyingAnswers(
    String lower,
    String originalInput, {
    int? userAge,
    String? pregnancyStatus,
  }) {
    final isStructuredAnswer = originalInput.contains(':') ||
        lower.contains('temperature') ||
        lower.contains('phlegm') ||
        lower.contains('swelling') ||
        lower.contains('pain located');

    if (!isStructuredAnswer) return null;

    final isPediatric = userAge != null && userAge < 12;
    final isMaternal = pregnancyStatus != null &&
        pregnancyStatus.isNotEmpty &&
        pregnancyStatus.toLowerCase() != 'none';
    final maternalLabel = isMaternal
        ? (pregnancyStatus.toLowerCase() == 'both' ? 'pregnant and breastfeeding' : pregnancyStatus.toLowerCase())
        : '';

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
      List<String> swellingOtc = [];
      if (isMaternal) {
        swellingOtc.add('⚠️ Maternal Safety Note: Because you are currently $maternalLabel, always consult your OB-GYN or dentist before taking any pain medication.');
        swellingOtc.add('Paracetamol (500mg) — For dental discomfort with OB-GYN approval (strictly avoid Ibuprofen / NSAIDs).');
      } else if (isPediatric) {
        swellingOtc.add('Paracetamol Pediatric Syrup (Tempra / Calpol) — Dosed strictly by weight (10–15 mg/kg every 4–6 hrs)');
        swellingOtc.add('Ibuprofen Pediatric Suspension (Dolan FP 100mg/5mL) — For children >6 months with food/milk');
        swellingOtc.add('⚠️ NEVER give Aspirin to children (Reye\'s Syndrome risk). See a pediatric dentist urgently.');
      } else {
        swellingOtc.add('Paracetamol (Biogesic 500mg) — For mild pain or accompanying fever (every 4–6 hours)');
        swellingOtc.add('Ibuprofen (Medicol Advance 200–400mg) — For dental inflammation and swelling (take with meals)');
        swellingOtc.add('⚠️ Note: Choose only ONE pain reliever; do NOT combine or take both together!');
      }

      String swellingReply = '''⚠️ **Dental / Facial Swelling Alert (YELLOW Tier)**

You noted **facial or gum swelling** associated with your dental pain. Swelling indicates that infection may have spread into deep tissues or formed an abscess.

**Action Steps:**
• Schedule an urgent consultation with a licensed dentist or emergency dental clinic.
• Gently rinse your mouth with warm salt water to help soothe tissue.
• Take appropriate pain relief with meals for temporary comfort.
• Do **not** apply heat directly to the outside of your cheek (use a cold pack instead).

*If swelling spreads to your eye or throat, seek emergency care immediately.*''';

      if (isMaternal) {
        swellingReply += '\n\n🤰 **Maternal Safety Note:** Because you are currently $maternalLabel, avoid NSAIDs (Ibuprofen, Mefenamic Acid). Consult your OB-GYN or dentist promptly.';
      }

      return {
        'reply': swellingReply,
        'triageTier': 'YELLOW',
        'severityScore': 7,
        'otcMeds': swellingOtc,
        'foodsToEat': ['Lukewarm soft soups', 'Lugaw', 'Water'],
        'foodsToAvoid': ['Hard foods', 'Hot liquids', 'Sugary snacks'],
        'lifestyleChanges': ['Apply cold pack to cheek for 15 mins', 'Elevate head with pillows', 'Visit dentist urgently'],
        'clarifyingQuestions': <dynamic>[],
      };
    }

    if (hasHighFever) {
      List<String> feverOtc = [];
      if (isMaternal) {
        feverOtc.add('⚠️ Maternal Safety Note: Because you are currently $maternalLabel, always consult your OB-GYN or attending physician before taking any medication.');
        feverOtc.add('Paracetamol (500mg) — First-line safe fever reducer during pregnancy/nursing (avoid Ibuprofen).');
      } else if (isPediatric) {
        feverOtc.add('Paracetamol Pediatric Drops/Syrup (Calpol / Tempra) — Dose strictly by child weight (10–15 mg/kg every 4–6 hrs)');
        feverOtc.add('⚠️ NEVER give Aspirin to children (fatal Reye\'s Syndrome risk)!');
      } else {
        feverOtc.add('Paracetamol (500mg every 4–6 hours as needed, max 4 doses/day)');
      }

      String feverReply = '''⚠️ **High Fever Alert (>39°C / 102.2°F)**

Your reported temperature is in the **high fever range**. High temperatures place additional metabolic stress on the body and can lead to dehydration.

**Recommended Actions:**
• Take **Paracetamol** as indicated for age-appropriate fever reduction.
• Apply cool damp cloths (sponge bath) to the forehead, armpits, and neck.
• Drink plenty of room-temperature fluids, oral rehydration salts (ORS), or coconut water.
• 🚨 **Seek Medical Attention:** If the temperature does not drop within 2 hours of medication, or if accompanied by a stiff neck, rash, or confusion.

*For children under 5, monitor closely for febrile convulsions.*''';

      if (isMaternal) {
        feverReply += '\n\n🤰 **Maternal Safety Note:** Because you are currently $maternalLabel, persistent high fever can affect pregnancy; contact your OB-GYN immediately.';
      }

      return {
        'reply': feverReply,
        'triageTier': 'YELLOW',
        'severityScore': 7,
        'otcMeds': feverOtc,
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
      'triageTier': 'GREEN',
      'severityScore': 3,
      'otcMeds': ['Use recommended OTC relief as previously outlined'],
      'foodsToEat': ['Warm fluids, balanced gentle foods'],
      'foodsToAvoid': ['Irritating foods, cold sodas'],
      'lifestyleChanges': ['Continue resting and monitor progress'],
      'clarifyingQuestions': <dynamic>[],
    };
  }

  static bool _isOralMedicationOption(String medText) {
    final lower = medText.toLowerCase();
    const nonOralKeywords = [
      'band-aid',
      'bandage',
      'gauze',
      'antiseptic',
      'povidone',
      'betadine',
      'ointment',
      'cream',
      'lotion',
      'compress',
      'saline',
      'mouth rinse',
      'salt water',
      'rest in ',
      'sterile ',
      'humidifier',
      'steam inhalation',
      'probiotic',
      'bulb syringe',
    ];
    if (nonOralKeywords.any(lower.contains)) return false;

    final info = MedicationSafetyService.getMedicationInfo(medText);
    return !info.isSoothingComplementary &&
        (info.format == RemedyFormat.pill ||
            info.format == RemedyFormat.soothingLiquid);
  }

  static bool _hasExistingMultiPillWarning(List<String> warnings) {
    return warnings.any((w) {
      final wl = w.toLowerCase();
      return wl.contains('choose only one') ||
          wl.contains('multiple') ||
          wl.contains('combine') ||
          wl.contains('together') ||
          wl.contains('overdose') ||
          wl.contains('double-dose') ||
          wl.contains('double up') ||
          wl.contains('do not take both');
    });
  }

  static void _appendMultiPillSafetyWarnings({
    required List<String> adultMeds,
    required List<String> kidsMeds,
    required List<String> warnings,
  }) {
    if (_hasExistingMultiPillWarning(warnings)) return;

    final oralAdults = adultMeds.where(_isOralMedicationOption).toList();
    bool hasParacetamolOverlap = false;
    bool hasNsaidOverlap = false;

    for (int i = 0; i < oralAdults.length; i++) {
      for (int j = i + 1; j < oralAdults.length; j++) {
        final interaction = MedicationSafetyService.checkInteraction(
          activeDrug: oralAdults[i],
          candidateDrug: oralAdults[j],
        );
        if (interaction.type == RemedyInteractionType.sameDrugOverdoseRisk) {
          hasParacetamolOverlap = true;
        } else if (interaction.type == RemedyInteractionType.nsaidOverlapRisk) {
          hasNsaidOverlap = true;
        }
      }
    }

    if (hasParacetamolOverlap) {
      warnings.add(
        '⚠️ Multi-Pill Overdose Warning: More than one listed medicine contains Paracetamol. Choose only ONE option and NEVER combine them together to avoid liver damage or overdose.',
      );
      return;
    }

    if (hasNsaidOverlap) {
      warnings.add(
        '⚠️ Multi-NSAID Warning: Choose only ONE NSAID pain reliever above; NEVER take multiple NSAIDs together to prevent stomach bleeding or ulcers.',
      );
      return;
    }

    if (oralAdults.length >= 2) {
      warnings.add(
        '⚠️ Medication Safety Note: Choose only ONE appropriate oral medicine above at a time. NEVER combine or take multiple pills together without doctor\'s advice to avoid accidental overdose.',
      );
      return;
    }

    final oralKids = kidsMeds.where(_isOralMedicationOption).toList();
    if (oralKids.length >= 2) {
      warnings.add(
        '⚠️ Pediatric Multi-Medicine Note: Choose only ONE appropriate pediatric syrup/drops option unless directed by a pediatrician; NEVER double-dose or combine multiple medicines together.',
      );
    }
  }

  /// Normalizes keys from backend camelCase or snake_case into the exact schema required,
  /// displaying both Adult (12+) and Kids (<12) OTC formulations with clear labels and pregnancy/maternal contraindication safety.
  static Map<String, dynamic> _normalizeEntry(
    Map<String, dynamic> raw, {
    int? userAge,
    String? pregnancyStatus,
  }) {
    final rawT = (raw['triageTier'] as String? ?? raw['triage_tier'] as String? ?? 'GREEN').toUpperCase().trim();
    final normalizedTier = (rawT == 'RED' || rawT == 'YELLOW') ? rawT : 'GREEN';

    final effectivePregnancy = pregnancyStatus ?? _cachedPregnancyStatus ?? 'None';

    // 1. Combine both Adult (12+) and Kids (<12) OTC medicines with explicit age labels
    final dynamic adultRaw = raw['otcMedsAdult'] ?? raw['otc_meds_adult'] ?? raw['otcMeds'] ?? raw['otc_meds'];
    final dynamic kidsRaw = raw['otcMedsKids'] ?? raw['otc_meds_kids'];

    final List<String> adultList = adultRaw is List
        ? adultRaw.map((e) => e.toString().trim()).where((s) => s.isNotEmpty).toList()
        : <String>[];
    final List<String> kidsList = kidsRaw is List
        ? kidsRaw.map((e) => e.toString().trim()).where((s) => s.isNotEmpty).toList()
        : <String>[];

    final List<String> rawOtc = [];
    final List<String> warnings = [];

    bool isWarningItem(String s) {
      final l = s.toLowerCase();
      return s.startsWith('⚠️') ||
          s.startsWith('🚨') ||
          l.startsWith('note:') ||
          l.startsWith('important:') ||
          l.startsWith('urgent:');
    }

    for (final med in adultList) {
      if (isWarningItem(med)) {
        if (!warnings.contains(med)) warnings.add(med);
      } else {
        final cleanMed = med.replaceFirst(RegExp(r'^\[12\+\s*Adult\]\s*', caseSensitive: false), '');
        rawOtc.add('[12+ Adult] $cleanMed');
      }
    }

    for (final med in kidsList) {
      if (isWarningItem(med)) {
        if (!warnings.contains(med)) warnings.add(med);
      } else {
        final cleanMed = med.replaceFirst(RegExp(r'^\[<12\s*Kids\]\s*', caseSensitive: false), '');
        rawOtc.add('[<12 Kids] $cleanMed');
      }
    }

    rawOtc.addAll(warnings);

    // 2. Pregnancy & Breastfeeding Safety Filtering
    final isMaternal = effectivePregnancy.isNotEmpty && effectivePregnancy.toLowerCase() != 'none';
    List<String> finalOtc = [];
    String replyText = raw['reply'] as String? ?? '';

    if (isMaternal) {
      final statusLabel = effectivePregnancy.toLowerCase() == 'both'
          ? 'pregnant and breastfeeding'
          : effectivePregnancy.toLowerCase();

      // Prepend mandatory maternal safety note
      finalOtc.add(
        '⚠️ Maternal Safety Note: Because you are currently $statusLabel, always consult your OB-GYN or attending physician before taking any medication.',
      );

      // Filter out contraindicated agents
      final contraindicatedTerms = [
        'ibuprofen',
        'mefenamic',
        'alaxan',
        'aspirin',
        'advil',
        'dolfenal',
        'phenylephrine',
        'neozep',
        'decolgen',
      ];

      for (final med in rawOtc) {
        final medLower = med.toLowerCase();
        final hasContraindication = contraindicatedTerms.any((term) => medLower.contains(term));
        if (!hasContraindication) {
          finalOtc.add(med);
        }
      }

      if (finalOtc.length <= 1) {
        finalOtc.add('[12+ Adult] Paracetamol (500mg) — First-line safe option for fever/pain if approved by your OB-GYN (strictly avoid NSAIDs like Ibuprofen/Mefenamic Acid).');
      }

      if (!replyText.contains('Maternal Safety Note') && !replyText.contains('Maternal Safety Notice')) {
        replyText += '\n\n⚠️ **Maternal Safety Note:** Because you are currently $statusLabel, avoid NSAIDs (Ibuprofen, Mefenamic Acid) and oral decongestants. Always consult your OB-GYN or attending doctor before taking any medication.';
      }
    } else {
      finalOtc = List<String>.from(rawOtc);
    }

    // 3. Enforce multi-pill / overdose prevention warnings on final visible OTC meds
    final visibleAdults = finalOtc
        .where((m) => m.startsWith('[12+ Adult]'))
        .map((m) => m.substring('[12+ Adult]'.length).trim())
        .toList();
    final visibleKids = finalOtc
        .where((m) => m.startsWith('[<12 Kids]'))
        .map((m) => m.substring('[<12 Kids]'.length).trim())
        .toList();
    final existingWarnings = finalOtc.where(isWarningItem).toList();
    if (!_hasExistingMultiPillWarning(existingWarnings)) {
      final autoWarnings = <String>[];
      _appendMultiPillSafetyWarnings(
        adultMeds: visibleAdults,
        kidsMeds: visibleKids,
        warnings: autoWarnings,
      );
      for (final w in autoWarnings) {
        if (!finalOtc.contains(w)) finalOtc.add(w);
      }
    }

    if (normalizedTier == 'RED') {
      finalOtc = [
        '🚨 Urgent Medical Referral Only: Do NOT self-medicate with Over-the-Counter (OTC) drugs for emergency (RED) symptoms. Proceed immediately to the nearest Hospital Emergency Room (ER) or consult a licensed physician/medical specialist.',
      ];
    }

    return {
      'keywords': List<String>.from(raw['keywords'] ?? []),
      'reply': replyText,
      'triageTier': normalizedTier,
      'severityScore': (raw['severityScore'] as num?)?.toInt() ?? (raw['severity_score'] as num?)?.toInt() ?? 4,
      'otcMeds': finalOtc,
      'foodsToEat': List<String>.from(raw['foodsToEat'] ?? raw['foods_to_eat'] ?? []),
      'foodsToAvoid': List<String>.from(raw['foodsToAvoid'] ?? raw['foods_to_avoid'] ?? []),
      'lifestyleChanges': List<String>.from(raw['lifestyleChanges'] ?? raw['lifestyle_changes'] ?? []),
      'clarifyingQuestions': <dynamic>[],
    };
  }

  /// Returns the standard "not available offline" response.
  static Map<String, dynamic> unknownOfflineResponse() {
    return {
      'reply':
          '🔌 **You\'re currently in Offline Mode.**\n\nI can\'t assess that specific symptom without internet yet, but you can check the **currently available offline symptoms shown at the top of the screen** (or tap **Offline Mode** below to view them).\n\nPlease connect to the internet for a full AI clinical assessment of other symptoms!',
      'triageTier': 'UNKNOWN',
      'severityScore': 0,
      'otcMeds': <String>[],
      'foodsToEat': <String>[],
      'foodsToAvoid': <String>[],
      'lifestyleChanges': <String>[],
      'clarifyingQuestions': <dynamic>[],
      'isSocial': true,
    };
  }
}
