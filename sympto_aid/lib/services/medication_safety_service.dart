
/// Form of the medication or remedy.
enum RemedyFormat {
  pill, // Oral tablet, capsule, caplet
  soothingLiquid, // Suspension, liquid antacid, cough syrup
  lozenge, // Throat lozenges (Strepsils, Difflam, etc.)
  sprayOrGargle, // Saline nasal spray, throat spray, oral gargle
  topicalRub, // Vicks vaporub, chest balm
  hydrationSalt, // Hydrite, ORS, electrolytes
  naturalRemedy, // Calamansi honey, ginger tea, warm fluids
}

/// Clinical interaction classification between an active tracked medication
/// and another candidate OTC remedy.
enum RemedyInteractionType {
  sameActiveMedication, // The exact same medication being tracked
  sameDrugOverdoseRisk, // Shares identical active ingredient (e.g. Paracetamol + Paracetamol)
  nsaidOverlapRisk, // Double NSAID combination (e.g. Ibuprofen + Mefenamic Acid)
  alternativeOption, // Same condition / purpose (e.g. Kremil-S vs Gaviscon, Paracetamol vs Ibuprofen)
  safeComplementary, // Gentle non-pill relief (lozenge, saline, ORS, chest rub)
  safeDifferentClass, // Different drug classes with no overlapping risk (e.g. Paracetamol + Cetirizine)
}

/// Structured medication analysis with dosing intervals and safety metadata.
class MedicationInfo {
  final String rawText;
  final String cleanName;
  final String instructions;
  final RemedyFormat format;
  final int intervalMinutes;
  final int maxDoses;
  final String intervalLabel;
  final List<String> activeIngredients;
  final bool isSoothingComplementary;

  const MedicationInfo({
    required this.rawText,
    required this.cleanName,
    required this.instructions,
    required this.format,
    required this.intervalMinutes,
    required this.maxDoses,
    required this.intervalLabel,
    required this.activeIngredients,
    required this.isSoothingComplementary,
  });
}

/// Result of checking whether two medications can be safely taken together.
class InteractionCheckResult {
  final RemedyInteractionType type;
  final String title;
  final String message;
  final String? sharedIngredient;
  final bool isDangerousOverdose;

  const InteractionCheckResult({
    required this.type,
    required this.title,
    required this.message,
    this.sharedIngredient,
    this.isDangerousOverdose = false,
  });
}

/// Comprehensive medication safety service for intelligent OTC categorization,
/// multi-pill overdose detection, and dynamic dosing intervals.
class MedicationSafetyService {
  /// Known Paracetamol / Acetaminophen drug names & brands
  static const Set<String> _paracetamolKeywords = {
    'paracetamol',
    'acetaminophen',
    'biogesic',
    'bioflu',
    'neozep',
    'decolgen',
    'alaxan',
    'tuseran',
    'tempra',
    'calpol',
    'panadol',
    'rexidol',
  };

  /// Known NSAID drug names & brands
  static const Set<String> _nsaidKeywords = {
    'ibuprofen',
    'advil',
    'medicol',
    'alaxan',
    'mefenamic',
    'ponstan',
    'dolfenal',
    'gardan',
    'naproxen',
    'flanax',
    'aspirin',
  };

  /// Known Antihistamines
  static const Set<String> _antihistamineKeywords = {
    'cetirizine',
    'alnix',
    'allerta',
    'virlix',
    'loratadine',
    'claritin',
    'chlorpheniramine',
    'diphenhydramine',
    'benadryl',
  };

  /// Known Antacids & acid reducers
  static const Set<String> _antacidKeywords = {
    'kremil',
    'gaviscon',
    'maalox',
    'antacid',
    'aluminum hydroxide',
    'magnesium carbonate',
    'simethicone',
    'restime',
    'omeprazole',
  };

  /// Known Mucolytics / Expectorants
  static const Set<String> _mucolyticKeywords = {
    'carbocisteine',
    'solmux',
    'loviscol',
    'ambroxol',
    'ambrolex',
    'mucosolvan',
    'guaifenesin',
    'robitussin',
    'dextromethorphan',
  };

  /// Cleans and extracts the primary drug/brand name from a raw medication string.
  static String extractCleanName(String rawText) {
    if (rawText.trim().isEmpty) return '';

    String cleaned = rawText.trim();
    if (cleaned.contains(' — ')) {
      cleaned = cleaned.split(' — ').first.trim();
    } else if (cleaned.contains(':')) {
      cleaned = cleaned.split(':').first.trim();
    }

    // Strip leading numbering or bullet marks (e.g., "1. ", "• ")
    cleaned = cleaned.replaceAll(RegExp(r'^\s*([0-9]+\.|\-|\*|•)\s*'), '');

    // Cut off common instruction boundary keywords
    final lower = cleaned.toLowerCase();
    final cutoffKeywords = [
      ' chew ',
      ' take ',
      ' drink ',
      ' dissolve ',
      ' apply ',
      ' for ',
      ' every ',
      ' once ',
      ' twice ',
      ' 1 tablet',
      ' 1 capsule',
      ' 1-2 tablets',
      ' 1 sachet',
    ];

    for (final kw in cutoffKeywords) {
      final idx = lower.indexOf(kw);
      if (idx > 0) {
        cleaned = cleaned.substring(0, idx).trim();
        break;
      }
    }

    cleaned = cleaned.replaceAll(RegExp(r'[,.;\-]+$'), '').trim();
    return cleaned.isNotEmpty ? cleaned : rawText.trim();
  }

  /// Parses a medication string into structured [MedicationInfo].
  static MedicationInfo getMedicationInfo(String rawText, {String? fullInstructions}) {
    final cleanName = extractCleanName(rawText);
    final combinedLower = '${rawText.toLowerCase()} ${(fullInstructions ?? '').toLowerCase()}';

    // 1. Determine Format
    final format = _detectFormat(combinedLower);

    // 2. Identify Active Ingredients
    final activeIngredients = _detectIngredients(combinedLower);

    // 3. Determine if this is gentle soothing complementary relief
    final isSoothing = (format == RemedyFormat.lozenge ||
        format == RemedyFormat.sprayOrGargle ||
        format == RemedyFormat.topicalRub ||
        format == RemedyFormat.hydrationSalt ||
        format == RemedyFormat.naturalRemedy);

    // 4. Determine Dynamic Interval and Max Doses
    final intervalConfig = _calculateIntervalAndDoses(
      combinedLower: combinedLower,
      cleanName: cleanName,
      isSoothing: isSoothing,
    );

    return MedicationInfo(
      rawText: rawText,
      cleanName: cleanName,
      instructions: fullInstructions ?? '',
      format: format,
      intervalMinutes: intervalConfig.intervalMinutes,
      maxDoses: intervalConfig.maxDoses,
      intervalLabel: intervalConfig.intervalLabel,
      activeIngredients: activeIngredients,
      isSoothingComplementary: isSoothing,
    );
  }

  /// Evaluates interaction between currently active drug and candidate remedy.
  static InteractionCheckResult checkInteraction({
    required String activeDrug,
    required String candidateDrug,
  }) {
    final activeInfo = getMedicationInfo(activeDrug);
    final candidateInfo = getMedicationInfo(candidateDrug);

    final cleanActive = activeInfo.cleanName.toLowerCase();
    final cleanCandidate = candidateInfo.cleanName.toLowerCase();

    // 1. Same active medication check
    if (cleanActive == cleanCandidate ||
        cleanActive.contains(cleanCandidate) ||
        cleanCandidate.contains(cleanActive)) {
      return InteractionCheckResult(
        type: RemedyInteractionType.sameActiveMedication,
        title: 'Active Tracker Medication',
        message: 'This is the exact medication you are currently monitoring.',
        isDangerousOverdose: false,
      );
    }

    // 2. Soothing complementary relief check
    if (candidateInfo.isSoothingComplementary) {
      return InteractionCheckResult(
        type: RemedyInteractionType.safeComplementary,
        title: 'Safe Soothing Relief',
        message:
            '${candidateInfo.cleanName} is gentle soothing relief. It can be used safely alongside oral medications without interference.',
        isDangerousOverdose: false,
      );
    }

    // 3. True Paracetamol / Acetaminophen Overdose check
    final activeHasParacetamol = activeInfo.activeIngredients.contains('Paracetamol');
    final candidateHasParacetamol = candidateInfo.activeIngredients.contains('Paracetamol');

    if (activeHasParacetamol && candidateHasParacetamol) {
      return InteractionCheckResult(
        type: RemedyInteractionType.sameDrugOverdoseRisk,
        title: 'Multi-Pill Overdose Warning',
        message:
            'Both ${activeInfo.cleanName} and ${candidateInfo.cleanName} contain Paracetamol (Acetaminophen). Ingesting multiple Paracetamol medications at once can cause acute liver failure and overdose.',
        sharedIngredient: 'Paracetamol',
        isDangerousOverdose: true,
      );
    }

    // 4. Multi-NSAID Overdose / Stomach Bleeding check
    final activeHasNsaid = activeInfo.activeIngredients.contains('NSAID');
    final candidateHasNsaid = candidateInfo.activeIngredients.contains('NSAID');

    if (activeHasNsaid && candidateHasNsaid) {
      return InteractionCheckResult(
        type: RemedyInteractionType.nsaidOverlapRisk,
        title: 'Multi-NSAID Warning',
        message:
            'Both ${activeInfo.cleanName} and ${candidateInfo.cleanName} belong to the NSAID pain reliever class. Taking multiple NSAIDs simultaneously increases the risk of acute stomach irritation, ulcers, and bleeding.',
        sharedIngredient: 'NSAID (Anti-inflammatory)',
        isDangerousOverdose: true,
      );
    }

    // 5. Antacid Alternative check (e.g. Kremil-S vs Gaviscon)
    final activeHasAntacid = activeInfo.activeIngredients.contains('Antacid');
    final candidateHasAntacid = candidateInfo.activeIngredients.contains('Antacid');

    if (activeHasAntacid && candidateHasAntacid) {
      return InteractionCheckResult(
        type: RemedyInteractionType.alternativeOption,
        title: 'Alternative Option (Choose One)',
        message:
            'Both ${activeInfo.cleanName} and ${candidateInfo.cleanName} provide acidity relief. Choose one preferred antacid rather than taking both at the same time.',
        isDangerousOverdose: false,
      );
    }

    // 6. Pain reliever alternatives (Paracetamol vs NSAID)
    if ((activeHasParacetamol && candidateHasNsaid) || (activeHasNsaid && candidateHasParacetamol)) {
      return InteractionCheckResult(
        type: RemedyInteractionType.alternativeOption,
        title: 'Alternative Pain Relief',
        message:
            '${candidateInfo.cleanName} is an alternative pain relief option. Complete your current ${activeInfo.cleanName} safety window before switching.',
        isDangerousOverdose: false,
      );
    }

    // 7. Safe different medication class (e.g. Antihistamine + Paracetamol, or Cough Phlegm + Fever)
    return InteractionCheckResult(
      type: RemedyInteractionType.safeDifferentClass,
      title: 'Safe Co-medication',
      message:
          '${activeInfo.cleanName} and ${candidateInfo.cleanName} treat different symptoms with non-conflicting active ingredients.',
      isDangerousOverdose: false,
    );
  }

  // --- PRIVATE HELPER METHODS ---

  static RemedyFormat _detectFormat(String text) {
    if (text.contains('lozenge') ||
        text.contains('lozenges') ||
        text.contains('strepsils') ||
        text.contains('difflam') ||
        text.contains('ricola') ||
        text.contains('halls')) {
      return RemedyFormat.lozenge;
    }

    if (text.contains('nasal spray') ||
        text.contains('saline spray') ||
        text.contains('gargle') ||
        text.contains('mouthwash') ||
        text.contains('bactidol') ||
        text.contains('kamillosan') ||
        text.contains('muconase') ||
        text.contains('sterimar')) {
      return RemedyFormat.sprayOrGargle;
    }

    if (text.contains('vaporub') ||
        text.contains('vapor rub') ||
        text.contains('vicks') ||
        text.contains('menthol') ||
        text.contains('ointment') ||
        text.contains('balm') ||
        text.contains('efficascent') ||
        text.contains('white flower')) {
      return RemedyFormat.topicalRub;
    }

    if (text.contains('oral rehydration') ||
        text.contains('hydrite') ||
        text.contains('ors') ||
        text.contains('pedialyte') ||
        text.contains('electrolyte') ||
        text.contains('sachet in')) {
      return RemedyFormat.hydrationSalt;
    }

    if (text.contains('calamansi') ||
        text.contains('honey') ||
        text.contains('ginger') ||
        text.contains('salabat') ||
        text.contains('tepid sponge') ||
        text.contains('lugaw') ||
        text.contains('broth') ||
        text.contains('soup')) {
      return RemedyFormat.naturalRemedy;
    }

    if (text.contains('suspension') ||
        text.contains('liquid') ||
        text.contains('syrup') ||
        text.contains('drops')) {
      return RemedyFormat.soothingLiquid;
    }

    return RemedyFormat.pill;
  }

  static List<String> _detectIngredients(String text) {
    final ingredients = <String>{};

    for (final kw in _paracetamolKeywords) {
      if (text.contains(kw)) {
        ingredients.add('Paracetamol');
        break;
      }
    }

    for (final kw in _nsaidKeywords) {
      if (text.contains(kw)) {
        ingredients.add('NSAID');
        break;
      }
    }

    for (final kw in _antihistamineKeywords) {
      if (text.contains(kw)) {
        ingredients.add('Antihistamine');
        break;
      }
    }

    for (final kw in _antacidKeywords) {
      if (text.contains(kw)) {
        ingredients.add('Antacid');
        break;
      }
    }

    for (final kw in _mucolyticKeywords) {
      if (text.contains(kw)) {
        ingredients.add('Mucolytic');
        break;
      }
    }

    return ingredients.toList();
  }

  static _IntervalConfig _calculateIntervalAndDoses({
    required String combinedLower,
    required String cleanName,
    required bool isSoothing,
  }) {
    if (isSoothing) {
      return const _IntervalConfig(
        intervalMinutes: 120, // 2 hours check-in for soothing relief
        maxDoses: 6,
        intervalLabel: 'As needed • Soothing relief',
      );
    }

    // 1. Check for Once Daily (24h / 1 Dose)
    if (combinedLower.contains('once daily') ||
        combinedLower.contains('once a day') ||
        combinedLower.contains('at bedtime') ||
        combinedLower.contains('every 24') ||
        combinedLower.contains('24 hours') ||
        combinedLower.contains('24h') ||
        cleanName.toLowerCase().contains('cetirizine') ||
        cleanName.toLowerCase().contains('alnix') ||
        cleanName.toLowerCase().contains('allerta') ||
        cleanName.toLowerCase().contains('virlix') ||
        cleanName.toLowerCase().contains('loratadine') ||
        cleanName.toLowerCase().contains('claritin') ||
        cleanName.toLowerCase().contains('omeprazole')) {
      return const _IntervalConfig(
        intervalMinutes: 1440, // 24 hours
        maxDoses: 1,
        intervalLabel: 'Once Daily (24h) • Max 1/day',
      );
    }

    // 2. Check for Twice Daily (12h / 2 Doses)
    if (combinedLower.contains('twice daily') ||
        combinedLower.contains('twice a day') ||
        combinedLower.contains('2 times a day') ||
        combinedLower.contains('every 12') ||
        combinedLower.contains('12 hours') ||
        combinedLower.contains('12h') ||
        cleanName.toLowerCase().contains('naproxen') ||
        cleanName.toLowerCase().contains('flanax')) {
      return const _IntervalConfig(
        intervalMinutes: 720, // 12 hours
        maxDoses: 2,
        intervalLabel: 'Safe 12h interval • Max 2/day',
      );
    }

    // 3. Check for 3 Times Daily (8h / 3 Doses)
    if (combinedLower.contains('3 times daily') ||
        combinedLower.contains('3 times a day') ||
        combinedLower.contains('three times') ||
        combinedLower.contains('every 8') ||
        combinedLower.contains('8 hours') ||
        combinedLower.contains('8h') ||
        cleanName.toLowerCase().contains('mefenamic') ||
        cleanName.toLowerCase().contains('ponstan') ||
        cleanName.toLowerCase().contains('dolfenal') ||
        cleanName.toLowerCase().contains('ambroxol') ||
        cleanName.toLowerCase().contains('carbocisteine') ||
        cleanName.toLowerCase().contains('solmux')) {
      return const _IntervalConfig(
        intervalMinutes: 480, // 8 hours
        maxDoses: 3,
        intervalLabel: 'Safe 8h interval • Max 3/day',
      );
    }

    // 4. Check for Every 6 Hours (6h / 4 Doses)
    if (combinedLower.contains('every 6') ||
        combinedLower.contains('6 hours') ||
        combinedLower.contains('6h') ||
        combinedLower.contains('4 times daily') ||
        combinedLower.contains('4 times a day') ||
        cleanName.toLowerCase().contains('bioflu') ||
        cleanName.toLowerCase().contains('neozep') ||
        cleanName.toLowerCase().contains('decolgen') ||
        cleanName.toLowerCase().contains('alaxan')) {
      return const _IntervalConfig(
        intervalMinutes: 360, // 6 hours
        maxDoses: 4,
        intervalLabel: 'Safe 6h interval • Max 4/day',
      );
    }

    // 5. Default 4 Hours (240m / 4 Doses) for standard Paracetamol, antacids, etc.
    return const _IntervalConfig(
      intervalMinutes: 240, // 4 hours
      maxDoses: 4,
      intervalLabel: 'Safe 4h interval • Max 4/day',
    );
  }
}

class _IntervalConfig {
  final int intervalMinutes;
  final int maxDoses;
  final String intervalLabel;

  const _IntervalConfig({
    required this.intervalMinutes,
    required this.maxDoses,
    required this.intervalLabel,
  });
}
