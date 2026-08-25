# AI Chat & Response Troubleshooting Guide

> **Context:** When the AI chat loading stalls for ~30 seconds and fails with *"Connection error. Ensure your backend is running."*, this document explains the root causes and exact recovery steps.

---

## 🛑 Root Causes of AI Chat Timeouts / 30s Errors

1. **Invalid Gemini Model Names (404 Retries):**
   - If `models_to_try` in `ai_engine.py` contains non-existent or experimental model names (e.g. `gemini-3.6-flash`, `gemini-3.5-flash`), the Google GenAI SDK attempts each model, receives HTTP 404, waits, and retries. This wastes 10–15 seconds before hitting a working model.
2. **Server-Sent Events (SSE) Wi-Fi Buffering:**
   - Attempting raw network SSE streaming (`/api/check-symptoms/stream`) causes Android Wi-Fi network stacks to buffer small `"thinking"` keepalive pings. If the phone does not receive actual message tokens before its socket timeout, the connection drops.
3. **Simulated Server Typewriter Delays:**
   - Looping through words on the server with `await asyncio.sleep(0.03)` adds 6–10s of unnecessary artificial delay on top of Gemini's processing time.

---

## 🛠️ The Standard Architecture (Client-Side Typewriter Stream)

### 1. Model Configuration (`ai_engine.py`)
Always use valid, current Gemini flash models:
```python
models_to_try = ["gemini-2.5-flash", "gemini-2.0-flash", "gemini-1.5-flash"]
```

### 2. Backend Endpoint (`main.py`)
- The primary chat endpoint is `POST /api/check-symptoms`.
- It executes `call_gemini_analysis(...)`, saves the log to `symptom_logs` in MySQL, enforces the rolling 5-log limit, and returns the full dictionary including `log_id`.
- Avoid routing standard mobile chat through `/api/check-symptoms/stream`.

### 3. Flutter Chat Request (`chat_screen.dart`)
- Sends a clean, direct HTTP POST request to `$backendUrl/api/check-symptoms` with a 60-second timeout.
- Once the JSON payload arrives, Flutter executes a **client-side typewriter animation** (~22ms per word):

```dart
// ── CLIENT-SIDE TYPEWRITER STREAMING ANIMATION ──
final words = fullReply.split(' ');
String currentText = '';
for (int i = 0; i < words.length; i++) {
  if (_isCancelled || requestId != _activeRequestId || !mounted) break;
  currentText += (i == 0 ? words[i] : ' ${words[i]}');
  setState(() {
    aiMessage.text = currentText;
  });
  await Future.delayed(const Duration(milliseconds: 22));
}
```

- When streaming finishes, the structured fields (`triageTier`, `severityScore`, `otcMeds`, `foodsToEat`, `foodsToAvoid`, `lifestyleChanges`, `clarifyingQuestions`, `logId`) are assigned to update all badges and cards.

---

## 📋 Quick Diagnostic Checklist

If the user reports AI chat connection errors:

1. **Verify Local IP Address**:
   - Check `constants.dart`: `const String backendUrl = 'http://<YOUR_LOCAL_IP>:8000';`.
   - Ensure the PC's IPv4 address matches your phone's network (`ipconfig` in Command Prompt).
2. **Verify Gemini Model List in `ai_engine.py`**:
   - Ensure `models_to_try` only has valid models (`gemini-2.5-flash`, `gemini-2.0-flash`, `gemini-1.5-flash`).
3. **Verify Endpoint in `chat_screen.dart`**:
   - Ensure `chat_screen.dart` calls `http.post(Uri.parse('$backendUrl/api/check-symptoms'))`.
4. **Verify Backend Status**:
   - Ensure `uvicorn main:app --reload --host 0.0.0.0 --port 8000` is running in the terminal.
