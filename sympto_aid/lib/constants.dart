// [TRACE-01: BACKEND URL CONFIGURATION] Flutter uses this Render URL for API calls, including AI symptom analysis.
// Cloud Production URL (Render + TiDB Cloud MySQL)
const String backendUrl = 'https://symptoaid.onrender.com';

// Local Development (comment out production above and uncomment below):
//const String backendUrl = 'http://192.168.1.6:8000';

// Hotspot Testing (this computer's hotspot IPv4; comment out the active URL above and uncomment this line):
//const String backendUrl = 'http://10.82.149.226:8000';

// Current Client App Version (matches pubspec.yaml 1.3.34+65)
const int currentAppVersionCode = 65;
const String currentAppVersionName = '1.3.34';
