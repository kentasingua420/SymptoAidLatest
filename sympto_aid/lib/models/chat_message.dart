class ChatMessage {
  String text;
  final bool isUser;
  String triageTier;
  int severityScore;
  List<String> otcMeds;
  List<String> foodsToEat;
  List<String> foodsToAvoid;
  List<String> lifestyleChanges;
  List<dynamic> clarifyingQuestions;
  final DateTime timestamp;
  int? logId;
  int? userFeedback;
  bool isOfflineGenerated;

  ChatMessage({
    required this.text,
    required this.isUser,
    this.triageTier = 'UNKNOWN',
    this.severityScore = 0,
    this.otcMeds = const [],
    this.foodsToEat = const [],
    this.foodsToAvoid = const [],
    this.lifestyleChanges = const [],
    this.clarifyingQuestions = const [],
    this.logId,
    this.userFeedback,
    this.isOfflineGenerated = false,
    DateTime? timestamp,
  }) : timestamp = timestamp ?? DateTime.now();

  Map<String, dynamic> toJson() => {
    'text': text,
    'isUser': isUser,
    'triageTier': triageTier,
    'severityScore': severityScore,
    'otcMeds': otcMeds,
    'foodsToEat': foodsToEat,
    'foodsToAvoid': foodsToAvoid,
    'lifestyleChanges': lifestyleChanges,
    'clarifyingQuestions': clarifyingQuestions,
    'logId': logId,
    'userFeedback': userFeedback,
    'isOfflineGenerated': isOfflineGenerated,
    'timestamp': timestamp.toIso8601String(),
  };

  factory ChatMessage.fromJson(Map<String, dynamic> json) => ChatMessage(
    text: json['text'] ?? '',
    isUser: json['isUser'] ?? false,
    triageTier: json['triageTier'] ?? 'UNKNOWN',
    severityScore: (json['severityScore'] as num?)?.toInt() ?? 0,
    otcMeds: List<String>.from(json['otcMeds'] ?? []),
    foodsToEat: List<String>.from(json['foodsToEat'] ?? []),
    foodsToAvoid: List<String>.from(json['foodsToAvoid'] ?? []),
    lifestyleChanges: List<String>.from(json['lifestyleChanges'] ?? []),
    clarifyingQuestions: json['clarifyingQuestions'] != null ? List<dynamic>.from(json['clarifyingQuestions']) : [],
    logId: (json['logId'] as num?)?.toInt(),
    userFeedback: (json['userFeedback'] as num?)?.toInt(),
    isOfflineGenerated: json['isOfflineGenerated'] ?? false,
    timestamp: json['timestamp'] != null
        ? (DateTime.tryParse(json['timestamp'] as String)?.toLocal() ?? DateTime.now())
        : DateTime.now(),
  );
}