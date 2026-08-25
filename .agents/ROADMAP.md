# SymptoAid Feature Roadmap

> **Last Updated:** August 15, 2026  
> **Status Legend:** 🟢 Easy | 🟡 Medium | 🔴 Complex  
> **Priority:** ⭐ High | ◻️ Normal | ◽ Low

---

## 🏥 Core Health Features

### ⭐ Health Summary PDF Export 🟡
- Generate a downloadable PDF report summarizing the patient's symptom history, triage results, medications, and AI recommendations.
- Patients can share this with their real-world doctor for informed consultations.
- **Where:** New endpoint in `main.py`, new screen/button in Flutter.

### ⭐ Medication Reminders 🟡
- Push notifications reminding patients to take prescribed medications on schedule.
- Configurable times and dosage frequency per medication.
- **Where:** New `medication_reminders` table in DB, Flutter local notifications (`flutter_local_notifications` package).

### ⭐ Symptom History Dashboard 🟡
- Visual charts and graphs (line charts, bar charts) showing symptom trends over time.
- Track severity scores, triage tier changes, and recurring patterns.
- **Where:** New Flutter screen using `fl_chart` package, pulls from existing `symptom_logs` table.

### ◻️ Emergency SOS Button 🟢
- One-tap button that calls local emergency services (911 / 143 PH).
- Optionally sends SMS with GPS coordinates to emergency contacts.
- **Where:** New widget in Flutter dashboard, uses `url_launcher` and `geolocator` packages.

### ◽ Family Profiles 🔴
- Manage health profiles for multiple family members under one account.
- Switch between profiles when chatting with the AI.
- **Where:** New `family_members` table, profile switcher UI, update AI context to accept selected profile.

---

## 🤖 AI & Intelligence

### ⭐ Image-Based Analysis (Gemini Vision) 🟡
- Let users upload photos (rashes, skin conditions, swelling, wounds) alongside their symptom text.
- Gemini analyzes the image + text together for more accurate assessments.
- **Where:** Update `ai_engine.py` to use multimodal Gemini input, add image picker in `chat_screen.dart`.

### ⭐ Voice Input (Speech-to-Text) 🟢
- Microphone button in the chat screen for hands-free symptom description.
- Converts speech to text, then sends to the AI as normal.
- **Where:** Flutter `speech_to_text` package, new mic button in `chat_screen.dart`.

### ◻️ AI Follow-up Scheduler 🟡
- After a diagnosis, the AI suggests a follow-up check-in (e.g., "Let's check on this in 3 days").
- System sends a push notification when the follow-up is due.
- **Where:** New `follow_ups` table, scheduled notification logic, AI prompt update to suggest follow-up timing.

### ◻️ Multi-turn Conversation Memory 🟡
- AI maintains context across multiple sessions without re-reading all history logs every time.
- Summarize past sessions into a compact "patient context" that persists.
- **Where:** New `conversation_summaries` table, summarization step in `ai_engine.py`.

### ◽ Symptom Auto-Suggest 🟢
- As the user types symptoms, show auto-complete suggestions from the known symptom library.
- Reduces typos and helps users describe symptoms accurately.
- **Where:** Flutter `TypeAhead` widget in `chat_screen.dart`, pulls from `SYMPTOMS` list or `offline_symptom_service.dart`.

---

## 👤 User Experience

### ⭐ Dark Mode 🟢
- System-wide dark theme toggle in Settings.
- Respects system theme preference by default.
- **Where:** `ThemeData` in `main.dart`, toggle in `settings_screen.dart`, persist with `SharedPreferences`.

### ⭐ Push Notifications 🟡
- Firebase Cloud Messaging (FCM) for real-time notifications.
- Used for: announcements, medication reminders, follow-up alerts, OTP codes.
- **Where:** `firebase_messaging` package, new `device_tokens` table, notification handler in `main.dart`.

### ◻️ Onboarding Tutorial 🟢 Done
- First-time user walkthrough highlighting key features (chat, profile, prescriptions).
- Shown once after registration, skippable.
- **Where:** New `onboarding_screen.dart` with page indicators, shown based on `SharedPreferences` flag.

### ◻️ Multi-Language Settings Toggle 🟢
- Explicit language picker in Settings (English, Tagalog, Bisaya, Taglish).
- Overrides auto-detect when set.
- **Where:** Dropdown in `settings_screen.dart`, saves to `SharedPreferences`, passes to `language_preference` in API calls.

### ◽ Accessibility Improvements 🟢
- Font size adjustment slider.
- High contrast mode option.
- Screen reader semantic labels on all interactive elements.
- **Where:** Settings screen, `MediaQuery.textScaleFactor`, semantic labels in widgets.

---

## 🔒 Security & Admin

### ⭐ Two-Factor Authentication (2FA) 🟡
- Optional 2FA via email OTP on login (reuses existing OTP infrastructure).
- Toggle on/off in Settings.
- **Where:** New `two_factor_enabled` column in `users` table, additional check in `/api/login`.

### ◻️ Session Management 🟡
- View all active sessions (device, location, last active).
- Revoke sessions remotely.
- **Where:** New `user_sessions` table, new API endpoints, new Settings sub-screen.

### ◻️ Admin Analytics Dashboard 🟡
- Usage statistics: active users, symptom submissions per day, most common symptoms.
- Triage distribution pie chart (GREEN / YELLOW / RED).
- Top diagnosed conditions.
- **Where:** New admin dashboard page with Chart.js, new aggregate API endpoints.

### ◻️ API Rate Limiting 🟢
- Protect endpoints from abuse (brute-force login, spam symptom submissions).
- Use `slowapi` or custom middleware.
- **Where:** FastAPI middleware in `main.py`.

### ◽ Audit Log Viewer 🟢
- Admin UI to browse the `user_activity_logs` table with filters (date, user, activity type).
- **Where:** New admin dashboard page, already has the data — just needs a frontend.

---

## 📊 Data & Integrations

### ◻️ Nearby Clinics & Pharmacies Map 🟡
- Google Maps integration showing nearby hospitals, clinics, and pharmacies.
- Filter by specialty, open hours, distance.
- **Where:** New Flutter screen using `google_maps_flutter`, Google Places API.

### ◻️ Health Data Export (CSV/JSON) 🟢
- Export all personal health data (symptoms, prescriptions, profiles) as CSV or JSON.
- Useful for data portability and sharing with healthcare providers.
- **Where:** New API endpoint in `main.py`, download button in Settings.

### ◽ Wearable Device Integration 🔴
- Sync heart rate, step count, sleep data from smartwatches (Google Fit / Apple Health).
- Display in health dashboard, factor into AI analysis.
- **Where:** `health` Flutter package, new `wearable_data` table, update AI prompt with vitals.

### ◽ Pharmacy Drug Database 🔴
- Searchable database of common medications with dosage info, side effects, and interactions.
- Cross-reference with patient's current medications for conflict warnings.
- **Where:** New `drug_database` table (or external API), new search screen in Flutter.

---

## 📱 Technical Improvements

### ⭐ Backend Auto-Reload 🟢
- Always run backend with `--reload` flag during development.
- Add a `start.bat` / `start.sh` script for one-click server startup.
- **Where:** New script in `sympto_backend/`.

### ◻️ Automated Testing 🟡
- Unit tests for API endpoints (`pytest`).
- Widget tests for critical Flutter screens.
- **Where:** `tests/` directories in both backend and Flutter.

### ◻️ CI/CD Pipeline 🟡
- GitHub Actions for automated testing on push.
- Auto-build APK on tagged releases.
- **Where:** `.github/workflows/` YAML configs.

### ◽ Database Migrations 🟡
- Use Alembic or a migration script system instead of raw `ALTER TABLE`.
- Track schema changes in version control.
- **Where:** New `migrations/` directory in backend.

---

## Implementation Notes

- **Start with ⭐ High Priority items** — they deliver the most user value.
- **🟢 Easy items** can be knocked out quickly for visible progress.
- **🔴 Complex items** need proper planning before starting.
- Always follow the architecture rules in `AGENTS.md`:
  - API routes → `main.py`
  - AI logic → `ai_engine.py`
  - Database connections → `database.py`
  - New tables → `ALTER TABLE` on live DB + update `schema.sql`
