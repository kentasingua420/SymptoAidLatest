# SymptoAid Architecture Guidelines

**CRITICAL: Do NOT modify the core architecture or tangle these three files. Maintain strict Separation of Concerns.**

1. `database.py`
   - **Purpose:** Handles all MySQL database connection pooling and setup.
   - **Rule:** Do NOT add API routes or AI logic here. It should only expose database connection utilities like `get_db_connection()`.

2. `ai_engine.py`
   - **Purpose:** Handles the Artificial Intelligence module, including the Gemini API interactions and the Kaggle Random Forest ML training.
   - **Rule:** Do NOT add FastAPI routing or database saving logic here. It should accept inputs (symptoms, history, profile), process them, and return a dictionary/JSON payload.

3. `main.py`
   - **Purpose:** The main FastAPI server, API routing, and Pydantic data models.
   - **Rule:** Do NOT write raw AI interaction logic or direct database pool initializations here. Import `get_db_connection` from `database.py` and `call_gemini_analysis` from `ai_engine.py`. Ensure any new features (like new API endpoints) do not interfere with the AI logic.

**When adding new features:** Add new endpoints strictly to `main.py` or new dedicated route files. If the new feature requires AI, build a helper function in `ai_engine.py` and call it from `main.py`. If it requires database access, use `get_db_connection()` from `database.py`.

## Database Schema Rule

**CRITICAL: `schema.sql` is the read-only reference for the full database schema. Never use DROP TABLE on the live database.**

- `schema.sql` documents every table's `CREATE TABLE` statement. It is **NOT executable** — it's purely for reference.
- **Rule:** When adding a new table or column, use `ALTER TABLE` directly on the live MySQL database. Then update the matching `CREATE TABLE` block in `schema.sql` to keep the documentation in sync.
- **NEVER** create a Python script that runs `DROP TABLE` at the module level. Always use `if __name__ == '__main__':` guards for any database scripts.

## Offline Symptom Library Rule

**CRITICAL: When adding new symptoms to `offline_symptom_service.dart`, every entry in `_symptomLibrary` MUST follow this exact structure. Do NOT deviate.**

- **File:** `sympto_aid/lib/services/offline_symptom_service.dart`
- **Each symptom entry MUST contain ALL of these keys:**
  - `keywords`: `List<String>` — lowercase trigger words (English + Tagalog).
  - `reply`: `String` — the full offline assessment text (Markdown-formatted).
  - `triageTier`: `String` — one of `'MONITOR'`, `'RED'`, `'YELLOW'`, `'GREEN'`, `'UNKNOWN'`.
  - `severityScore`: `int` — a number from 0–10.
  - `otcMeds`: `List<String>` — OTC medication suggestions.
  - `foodsToEat`: `List<String>` — recommended foods.
  - `foodsToAvoid`: `List<String>` — foods to avoid.
  - `lifestyleChanges`: `List<String>` — lifestyle/home care tips.
  - `clarifyingQuestions`: `List<Map>` — each question map MUST have:
    - `'id'`: `int` — unique ID (use 900+ range to avoid collision with online IDs).
    - `'type'`: `String` — must be `'multiple_choice'`, `'yes_no'`, or `'slider'`.
    - `'question_text'`: `String` — the question label shown to the user.
    - `'options'`: `List<String>` — answer choices (required for `multiple_choice` and `yes_no`).

- **Why this matters:** The Quick Reply panel in `chat_screen.dart` reads `q['id']` as `int`, `q['type']` as `String`, and `q['question_text']` as `String`. If ANY of these keys are missing or named differently (e.g., `'question'` instead of `'question_text'`), the app will crash with `type 'Null' is not a subtype of type 'int'`.

- **Copy the Fever entry as a template** when adding new symptoms (Headache, Cough, Colds, etc.). Only change the values, never the key names.

## AI Chat & Streaming Stability Rule

**CRITICAL: Do NOT replace the direct HTTP POST symptom check with server SSE streaming.**

- **Mobile Request Pattern:** `chat_screen.dart` MUST use standard `http.post(Uri.parse('$backendUrl/api/check-symptoms'))` with a 60-second timeout.
- **Typewriter Effect:** Always handle the streaming / typewriter effect on the **client-side** inside Flutter (looping through words with `Future.delayed(Duration(milliseconds: 22))`).
- **Gemini Model Routing:** In `ai_engine.py`, `models_to_try` MUST use valid Gemini flash model names (`gemini-2.5-flash`, `gemini-2.0-flash`, `gemini-1.5-flash`). Never use placeholder or 404-prone model names.
- **Detailed Reference:** See `.agents/AI_CHAT_STREAMING_FIX.md` for full troubleshooting instructions.

## APK Release & Website Download Deployment Rule

**CRITICAL: Whenever rebuilding the Flutter APK for production, you MUST sync the output binary to `sympto_backend/downloads/SymptoAid.apk`.**

- The landing website (`https://symptoaid.onrender.com`) serves the mobile app APK directly from `sympto_backend/downloads/SymptoAid.apk`.
- If you only run `flutter build apk --release`, the new binary stays isolated in `sympto_aid/build/app/outputs/flutter-apk/app-release.apk`, and the website will continue serving the outdated APK from yesterday.
- **Mandatory 4-Step Release Workflow:**
  1. Bump `version` in BOTH `sympto_aid/pubspec.yaml` (e.g. `version: 1.0.6+7`) AND `sympto_aid/lib/constants.dart` (`currentAppVersionCode = 7; currentAppVersionName = '1.0.6';`), and `/api/app-version` in `sympto_backend/main.py`.
  2. Run `flutter build apk --release` in `sympto_aid`.
  3. Copy the compiled APK to the backend downloads folder:
     `Copy-Item -Path "sympto_aid\build\app\outputs\flutter-apk\app-release.apk" -Destination "sympto_backend\downloads\SymptoAid.apk" -Force`
  4. Commit & push `sympto_backend/downloads/SymptoAid.apk`, `pubspec.yaml`, and `constants.dart` to GitHub so Render automatically deploys the updated APK.
## Backend Fast Startup & Cloudflare / ISP Accessibility Rule

**CRITICAL: Backend startup MUST take under 1 second. Never run heavy computation or blocking I/O at module import time.**

- **The Issue & ISP Access:** Render runs behind Cloudflare's global edge network. When container startup takes too long (exceeding Render's port scan timeout), Cloudflare marks the backend origin as unhealthy or dead. Certain Philippine ISPs (PLDT, Converge, Globe) cache this failed route, causing `https://symptoaid.onrender.com/` to hang indefinitely unless users route through Cloudflare WARP/VPN.
- **Rule 1: Pre-compiled ML Models:** In `ai_engine.py`, never train `RandomForestClassifier` or parse `dataset.csv` synchronously at import. Always use the pre-compiled `ml_model.joblib` binary, keep an instant lightweight fallback at line 1, and run any retraining strictly in a background daemon thread (`threading.Thread(..., daemon=True)`).
- **Rule 2: Asynchronous Startup Hooks:** In `main.py`, never run synchronous database queries directly inside `@app.on_event("startup")`. Always delegate schema checks and database initialization to `asyncio.create_task(_run_startup_checks())` so Uvicorn binds port 10000 immediately (< 0.5s).
- **Rule 3: Clean Dependencies:** Keep `requirements.txt` lean. Avoid importing deprecated or unused heavy packages (like legacy `google-generativeai`) to ensure rapid container building and dependency resolution.


