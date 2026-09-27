import os
import json
import re
import time
import asyncio
import threading
from typing import Optional
from dotenv import load_dotenv
from google import genai
from google.genai import types
from sklearn.ensemble import RandomForestClassifier
import numpy as np
import pandas as pd

load_dotenv()

# --- 1. GEMINI CLIENT SETUP ---
GEMINI_KEYS = [
    k.strip() for k in [
        os.getenv("GEMINI_API_KEY"),
        os.getenv("GEMINI_API_KEY_2"),
        os.getenv("GEMINI_API_KEY_3"),
        os.getenv("GEMINI_API_KEY_4"),
        os.getenv("GEMINI_API_KEY_5"),
    ] if k and not k.startswith("PASTE_YOUR_")
]
if not GEMINI_KEYS:
    raise RuntimeError("No valid Gemini API keys found in .env!")

gemini_clients = [genai.Client(api_key=k) for k in GEMINI_KEYS]
print(f"Loaded {len(gemini_clients)} Gemini API key(s) for rotation.")

_current_key_cursor = 0

def get_gemini_keys_metadata() -> list:
    """Returns safe metadata about configured Gemini API keys (index, masked key, active status)."""
    results = []
    for i in range(5):
        env_var = "GEMINI_API_KEY" if i == 0 else f"GEMINI_API_KEY_{i+1}"
        configured = i < len(GEMINI_KEYS)
        raw_key = GEMINI_KEYS[i] if configured else ""
        masked = f"{raw_key[:6]}...{raw_key[-4:]}" if len(raw_key) > 10 else ("Configured" if configured else "Not Configured")
        results.append({
            "key_index": i,
            "key_number": i + 1,
            "env_var": env_var,
            "is_active": configured,
            "masked_key": masked
        })
    return results

# --- 2. ML ENGINE (Kaggle Dataset) ---
# Instant baseline model so ai_engine import is instantaneous (<0.01s)
DEFAULT_SYMPTOMS = [
    "fever", "cough", "headache", "watery eyes", "chest pain", "vomiting", "fatigue",
    "joint pain", "stomach pain", "chills", "nausea", "loss of appetite"
]
SYMPTOMS = list(DEFAULT_SYMPTOMS)

# Fast initial fallback model (fit 12 rows, takes <0.002s)
ml_model = RandomForestClassifier(n_estimators=5, random_state=42)
_init_data = np.eye(len(DEFAULT_SYMPTOMS), dtype=int)
_init_labels = [
    "Flu", "Common Cold", "Migraine", "Allergies", "Cardiac Emergency",
    "Gastroenteritis", "Fatigue", "Arthritis", "Gastritis", "Viral Infection",
    "Food Poisoning", "General Infection"
]
ml_model.fit(_init_data, _init_labels)

def _init_full_ml_model():
    """Loads pre-trained model or trains in the background without blocking server startup / port binding."""
    global ml_model, SYMPTOMS
    base_dir = os.path.dirname(os.path.abspath(__file__))

    # 1. Try loading pre-trained joblib
    joblib_path = os.path.join(base_dir, "ml_model.joblib")
    if os.path.exists(joblib_path):
        try:
            import joblib
            data = joblib.load(joblib_path)
            ml_model = data["model"]
            SYMPTOMS = data["symptoms"]
            print(f"[ML Engine] Fast-loaded pre-trained model ({len(SYMPTOMS)} symptoms ready).")
            return
        except Exception as e:
            print(f"[ML Engine] joblib load failed ({e}), training from dataset...")

    # 2. Optimized vectorized training from dataset.csv (30x faster)
    try:
        csv_path = os.path.join(base_dir, "dataset.csv")
        if not os.path.exists(csv_path):
            print("[ML Engine] 'dataset.csv' not found. Using baseline fallback model.")
            return

        df = pd.read_csv(csv_path).fillna('None')
        all_symptoms = set()
        for col in df.columns[1:]:
            for symptom in df[col].unique():
                if symptom != 'None':
                    all_symptoms.add(str(symptom).strip().replace('_', ' '))
        symptom_list = list(all_symptoms)

        data_values = df.values
        training_data = []
        training_labels = []
        for row in data_values:
            disease = str(row[0]).strip()
            row_syms = {str(v).strip().replace('_', ' ') for v in row[1:] if str(v) != 'None'}
            features = [1 if sym in row_syms else 0 for sym in symptom_list]
            training_data.append(features)
            training_labels.append(disease)

        trained_clf = RandomForestClassifier(n_estimators=30, random_state=42)
        trained_clf.fit(training_data, training_labels)
        ml_model = trained_clf
        SYMPTOMS = symptom_list
        print(f"[ML Engine] Background model ready: {len(SYMPTOMS)} symptoms and {len(set(training_labels))} diseases.")
    except Exception as e:
        print(f"[ML Engine] Background ML training failed: {e}")

# Start initialization in background thread so server binds port immediately
threading.Thread(target=_init_full_ml_model, daemon=True).start()

# --- 3. HELPER FUNCTIONS ---
def extract_symptom_features(text: str):
    text = text.lower()
    features = [1 if sym in text else 0 for sym in SYMPTOMS]
    return np.array([features])

TAGALOG_WORDS = {
    'ang', 'mga', 'ng', 'sa', 'ay', 'kung', 'dahil', 'kasi', 'hindi', 'meron', 'mayroon',
    'wala', 'nito', 'dito', 'niyan', 'diyan', 'noon', 'doon', 'nandoon', 'nandito',
    'ano', 'sino', 'bakit', 'paano', 'kailan', 'nasaan', 'saan', 'alin',
    'kamusta', 'kumusta', 'opo', 'po', 'salamat', 'naman', 'talaga', 'sobra', 'sobrang',
    'masakit', 'sumasakit', 'kumikirot', 'lagnat', 'nilalagnat', 'inuubo', 'sipon',
    'sinisipon', 'nahihilo', 'hilo', 'gamot', 'uminom', 'inumin', 'pakiramdam',
    'maramdaman', 'tiyan', 'leeg', 'likod', 'dibdib', 'ulo', 'katawan', 'bata',
    'matanda', 'buntis', 'baka', 'kailangan', 'dapat', 'pwede', 'maaari',
    'subalit', 'ngunit', 'pero', 'tatae', 'pagduduwal', 'nagsusuka', 'suka',
    'pababa', 'pataas', 'araw', 'gabi', 'kahapon', 'ngayon', 'bukas', 'simula',
    'akong', 'kanyang', 'aming', 'inyong', 'nilang'
}

BISAYA_WORDS = {
    'unsa', 'ngano', 'kanus-a', 'diin', 'asa', 'giunsa', 'pila', 'tagpila', 'kinsa',
    'naa', 'naay', 'aduna', 'dili', 'ayaw', 'walay', 'nako', 'nimo', 'niya', 'namo',
    'ninyo', 'nila', 'akoa', 'akong', 'imoha', 'imong', 'iyaha', 'iyang', 'amoa',
    'among', 'inyoha', 'inyong', 'ilaha', 'ilang', 'kini', 'kani', 'niini', 'niana',
    'kadto', 'dinhi', 'diri', 'diha', 'didto', 'kaayo', 'gyud', 'jud', 'pud', 'pod',
    'sad', 'bitaw', 'lagi', 'intawon', 'hilanat', 'gihilantan', 'hilantan', 'giubo',
    'kahuot', 'hangak', 'kasukaon', 'kalibanga', 'panuhot', 'tul-an', 'liog', 'bukobuko',
    'tiil', 'hawak', 'labad', 'pamati', 'gibati', 'karon', 'kagahapon', 'gahapon',
    'ugma', 'motumar', 'tambal', 'tambalan', 'mainom', 'paimna', 'nagsugod', 'sugod',
    'tungod', 'apan', 'lami', 'hilabihan', 'daghang', 'panahon', 'buhat', 'kulang',
    'gaw', 'unya', 'ug', 'og'
}

ENGLISH_WORDS = {
    'the', 'be', 'to', 'of', 'and', 'a', 'in', 'that', 'have', 'has', 'had', 'i', 'it',
    'for', 'not', 'on', 'with', 'he', 'as', 'you', 'do', 'does', 'did', 'at', 'this',
    'but', 'his', 'by', 'from', 'they', 'we', 'say', 'her', 'she', 'or', 'an', 'will',
    'my', 'one', 'all', 'would', 'there', 'their', 'what', 'so', 'up', 'out', 'if',
    'about', 'who', 'get', 'which', 'go', 'me', 'when', 'make', 'can', 'cannot', 'cant',
    'like', 'time', 'no', 'just', 'him', 'know', 'take', 'taking', 'people', 'into',
    'year', 'your', 'good', 'some', 'could', 'them', 'see', 'other', 'than', 'then',
    'now', 'look', 'only', 'come', 'its', 'over', 'think', 'also', 'back', 'after',
    'use', 'two', 'how', 'our', 'work', 'first', 'well', 'way', 'even', 'new', 'want',
    'because', 'any', 'these', 'give', 'day', 'days', 'most', 'us', 'feel', 'feeling',
    'felt', 'fever', 'feverish', 'cough', 'coughing', 'cold', 'colds', 'headache',
    'throat', 'sore', 'pain', 'stomach', 'ache', 'aches', 'started', 'today', 'yesterday',
    'scale', 'severe', 'severity', 'breathing', 'breathe', 'nose', 'nasal', 'congestion',
    'experience', 'experiencing', 'symptoms', 'symptom', 'medicine', 'pill', 'pills',
    'body', 'head', 'chest', 'arm', 'leg', 'hours', 'sleep', 'swollen', 'rash', 'vomit',
    'vomiting', 'nausea', 'dizzy', 'dizziness', 'diarrhea', 'flu', 'sick', 'doctor', 'doc',
    'questions', 'question', 'answers', 'answer', 'such', 'difficulty', 'hard', 'relief'
}

def detect_user_language(text: str) -> str:
    tokens = re.findall(r"[a-zA-Z'-]+", text.lower())
    if not tokens:
        return "English"

    en_matches = sum(1 for w in tokens if w in ENGLISH_WORDS)
    tl_matches = sum(1 for w in tokens if w in TAGALOG_WORDS)
    ceb_matches = sum(1 for w in tokens if w in BISAYA_WORDS)

    # If English words dominate, return English or code-switched English
    if en_matches >= 2 and en_matches > tl_matches and en_matches > ceb_matches:
        if ceb_matches > tl_matches and ceb_matches >= 2 and ceb_matches >= en_matches * 0.35:
            return "Bisaya-English mix"
        if tl_matches >= 2 and tl_matches >= en_matches * 0.35:
            return "Taglish"
        if ceb_matches >= 2 and ceb_matches >= en_matches * 0.35:
            return "Bisaya-English mix"
        return "English"

    if tl_matches > ceb_matches and tl_matches >= 1:
        if en_matches >= 2 and en_matches >= tl_matches * 0.35:
            return "Taglish"
        return "Tagalog"

    if ceb_matches > tl_matches and ceb_matches >= 1:
        if en_matches >= 2 and en_matches >= ceb_matches * 0.35:
            return "Bisaya-English mix"
        return "Bisaya"

    return "English"

async def call_gemini_analysis(
    symptoms_text: str, 
    profile: dict, 
    history_text: str, 
    language_preference: str,
    active_medication: Optional[str] = None,
    ai_mode: str = "fast"
) -> dict:
    # ML Prediction
    features = extract_symptom_features(symptoms_text)
    predicted_disease = "Unknown/General Symptom" if sum(features[0]) == 0 else str(ml_model.predict(features)[0])
    detected_language = detect_user_language(symptoms_text)
    
    language_instruction = f"Strict Language Rule: The user explicitly selected {language_preference}. You MUST reply entirely in {language_preference}."
    if language_preference == "Auto Detect":
        language_instruction = f"""
    Strict Language Rule: You MUST match the language and tone of the user's input. (DETECTED: {detected_language})
    - If the user types in English (or answers survey questions in English), you MUST reply entirely in English. NEVER reply in Tagalog or Bisaya if the user communicated in English.
    - If the user types in a mix of Tagalog and English (Taglish), reply in natural Taglish.
    - If the user types in a mix of Bisaya and Tagalog (Bisalog), reply in natural Bisalog.
    - If the user types in a mix of Bisaya and English, reply in natural Bisaya-English mix.
    - If the user types purely in Cebuano (Bisaya), reply entirely in Cebuano.
    - If the user types purely in Tagalog, reply entirely in Tagalog.
    - If the user types purely in English, reply entirely in English.
        """

    p = profile or {}
    prof_name = p.get('full_name', 'Unknown')
    prof_gender = p.get('gender', 'Not specified')
    prof_age = p.get('age', 'Not specified')
    prof_height = p.get('height', 'Not specified')
    prof_weight = p.get('weight', 'Not specified')
    prof_bmi = p.get('bmi', 'Not specified')
    prof_allergies = p.get('allergies', 'None')
    prof_chronic = p.get('chronic_condition', 'None')
    prof_meds = p.get('current_medications', 'None')
    active_tracker_text = active_medication if active_medication else "None currently running."

    prompt = f"""
    You are a continuous personal health assistant for a returning patient.
    {language_instruction}

    PATIENT PROFILE: Name: {prof_name}, Gender: {prof_gender}, Age: {prof_age}, Height: {prof_height}, Weight: {prof_weight}, BMI: {prof_bmi}, Allergies: {prof_allergies}, Chronic Conditions: {prof_chronic}, Current Medications: {prof_meds}

    PATIENT ACTIVE PILL TRACKER (CURRENTLY RUNNING):
    {active_tracker_text}

    PATIENT RECENT HISTORY LOGS (Last 5 Entries):
    {history_text}

    CURRENT MESSAGE FROM PATIENT: "{symptoms_text}"
    LOCAL ML PREDICTION: {predicted_disease}

    CRITICAL INSTRUCTIONS:
    1. ALWAYS read the PATIENT RECENT HISTORY LOGS and ACTIVE PILL TRACKER first before responding.
    2. If the patient sends a greeting like "hello", "hi", etc., acknowledge them by name of their last reported condition and ask for a follow-up update.
    3. If the patient reports NEW symptoms, analyze them while referencing patterns from history logs and their active pill tracker.
    4. CONVERSATIONAL DIAGNOSIS RULE:
       - If the user provides a VAGUE or INCOMPLETE symptom (e.g., "I have a fever", "My stomach hurts"), you MUST ask clarifying questions in your reply (e.g., duration, severity scale). In this case, DO NOT provide OTC medications, foods, or lifestyle changes yet (leave the arrays empty).
       - CRITICAL FOR VAGUE SYMPTOMS: You MUST output your questions in the 'clarifying_questions' JSON array so the frontend can render buttons. Set 'type' to "slider" (for severity 1-10), "yes_no" (for boolean questions), or "multiple_choice" (include an "options" array).
       - If the user provides SUFFICIENT DETAIL (e.g., "I have a bad fever for 3 days", "severe stomach pain"), THEN provide the full diagnosis, OTC medications, dietary advice, and lifestyle changes (and leave clarifying_questions empty).
    5. Always assign a triage tier based on the FULL picture (current message + history + active pills combined).
    6. ALWAYS factor in the PATIENT PROFILE details when analyzing symptoms, assigning tiers, or suggesting OTC medications.
    7. ACTIVE PILL TRACKER & MULTI-PILL COMPATIBILITY / OVERDOSE GUARD (CRUCIAL PHILIPPINE DRUG SAFETY RULE):
       - If the patient has an active pill running in their tracker:
         a) DUPLICATE ACTIVE INGREDIENT WARNING (OVERDOSE PREVENTION):
            * Paracetamol is contained in: Biogesic, Tempra, Calpol, Bioflu, Neozep, Decolgen, Alaxan FR, Rexidol, Symdex.
            * Ibuprofen is contained in: Medicol Advance, Advil, Alaxan FR.
            * Mefenamic Acid is contained in: Dolfenal, Ponstan, Gardan.
            * If the user is currently taking one of these (e.g. Biogesic) and asks for another symptom where popular remedies also contain that same ingredient (e.g. Bioflu, Neozep, Alaxan FR), you MUST EXPLICITLY WARN THEM NOT TO COMBINE OR TAKE BOTH:
              "⚠️ Since you recently took [Current Pill], do NOT take [New Pill] right now because both contain [Ingredient], which can cause an accidental overdose! Instead, you can safely take [alternative with different active ingredient, e.g. Cetirizine/Alnix for runny nose, or saline nasal spray]."
         b) SAFE TO COMBINE (COMPATIBLE MEDICATIONS):
            * If the new medication has a DIFFERENT active ingredient and therapeutic mechanism with NO negative interaction (for example: Paracetamol for fever + Cetirizine/Alnix for colds/allergies, or Paracetamol + Solmux/Ambroxol for cough, or Paracetamol + Kremil-S antacid for stomach gas/acid), you MUST EXPLICITLY REASSURE THE PATIENT THAT IT IS SAFE TO TAKE BOTH:
              "✅ It is safe to take [New Pill] while your [Current Pill] is still active because they contain different active ingredients and do not clash. Drink a full glass of water and take them after a light snack/meal."
            * For antacids (Kremil-S, Gaviscon), advise spacing them by 1-2 hours so they do not interfere with the absorption of other pills.
         c) PRIOR CONDITION RECOVERY CHECK:
            * Ask the patient how their prior symptom (the one they started the tracker for) is feeling now after taking the earlier dose.
    8. PHILIPPINE HOUSEHOLD PHARMACY BRANDS:
       - When recommending OTC medications, prioritize recognizable Philippine pharmacy brands:
         * Fever / Headache: Paracetamol (Biogesic / Tempra), Ibuprofen (Medicol Advance)
         * Body / Joint / Toothache: Ibuprofen + Paracetamol (Alaxan FR), Mefenamic Acid (Dolfenal)
         * Cough (with phlegm): Carbocisteine (Solmux), Ambroxol (Ambrolex)
         * Dry Cough: Dextromethorphan (Robitussin DM)
         * Colds / Runny nose / Allergy: Neozep Forte, Bioflu, Cetirizine (Alnix / Virlix), Loratadine (Allerta), Saline spray (Sterimar)
         * Stomach / Acid / Diarrhea: Kremil-S, Gaviscon, Diatabs, Hydrite ORS, Buscopan

    You MUST respond ONLY with a raw JSON object. No markdown backticks.
    {{
      "triage_tier": "GREEN" or "YELLOW" or "RED",
      "severity_score": 1,
      "reply": "Your empathetic, context-aware response here. Ask clarifying questions if the symptom is vague. Provide full advice if detailed.",
      "clarifying_questions": [
          {{"id": 1, "question_text": "How long have you felt this?", "type": "multiple_choice", "options": ["Just started", "1-2 days", "More than 3 days"]}},
          {{"id": 2, "question_text": "Rate your pain from 1 to 10", "type": "slider", "min": 1, "max": 10}},
          {{"id": 3, "question_text": "Are you experiencing nausea?", "type": "yes_no"}}
      ],
      "behavioral_insight": "Analyze patterns across history logs. If same symptom appears multiple times across different dates, flag it as recurring. If no pattern, state 'No recurring patterns detected.'",
      "recommendations": {{"otc_medications": [], "foods_to_eat": [], "foods_to_avoid": [], "lifestyle_changes": []}}
    }}
    """
    
    models_to_try = ["gemini-2.5-flash"]

    # Configure thinking budget: Fast Mode (0 = instant response), Deep Mode (1024 = thorough clinical reasoning)
    if ai_mode == "deep":
        gen_config = types.GenerateContentConfig(
            thinking_config=types.ThinkingConfig(thinking_budget=1024),
            response_mime_type="application/json"
        )
    else:
        gen_config = types.GenerateContentConfig(
            thinking_config=types.ThinkingConfig(thinking_budget=0),
            response_mime_type="application/json"
        )

    response = None
    last_error = None
    chosen_key_index = None
    chosen_model_name = None

    global _current_key_cursor
    num_clients = len(gemini_clients)
    start_cursor = _current_key_cursor
    _current_key_cursor = (_current_key_cursor + 1) % num_clients
    t0 = time.time()

    for offset in range(num_clients):
        client_index = (start_cursor + offset) % num_clients
        api_client = gemini_clients[client_index]
        for model_name in models_to_try:
            for attempt in range(2):
                try:
                    response = await api_client.aio.models.generate_content(
                        model=model_name,
                        contents=prompt,
                        config=gen_config
                    )
                    break  
                except Exception as e:
                    last_error = e
                    err_str = str(e)
                    if "503" in err_str:
                        print(f"[Key {client_index+1}] {model_name} overloaded (attempt {attempt + 1}/2), retrying...")
                        await asyncio.sleep(2)
                    elif "429" in err_str:
                        print(f"[Key {client_index+1}] {model_name} rate limited, trying next key/model...")
                        await asyncio.sleep(1)
                        break  
                    elif "404" in err_str:
                        print(f"[Key {client_index+1}] {model_name} not found, trying next model...")
                        break  
                    else:
                        print(f"[Key {client_index+1}] {model_name} error: {e}, trying next model...")
                        break  
            if response:
                chosen_key_index = client_index
                chosen_model_name = model_name
                break
        if response:
            print(f"[OK] Responded using Key {client_index+1}, Model: {chosen_model_name}")
            break

    elapsed_ms = int((time.time() - t0) * 1000)

    if not response:
        raise last_error

    raw_text = response.text.strip()
    json_match = re.search(r'\{.*\}', raw_text, re.DOTALL)
    clean_json = json_match.group(0) if json_match else raw_text 
        
    try:
        data = json.loads(clean_json)
    except Exception:
        # Clean trailing commas or common JSON syntax artifacts
        cleaned = re.sub(r',\s*([\}\]])', r'\1', clean_json)
        try:
            data = json.loads(cleaned)
        except Exception:
            data = {
                "triage_tier": "UNKNOWN",
                "severity_score": 0,
                "reply": raw_text,
                "clarifying_questions": [],
                "behavioral_insight": "No recurring patterns detected.",
                "recommendations": {"otc_medications": [], "foods_to_eat": [], "foods_to_avoid": [], "lifestyle_changes": []}
            }

    if not isinstance(data, dict):
        data = {"reply": str(data)}
    data.setdefault("triage_tier", "UNKNOWN")
    data.setdefault("severity_score", 0)
    data.setdefault("reply", raw_text)
    data.setdefault("clarifying_questions", [])
    data.setdefault("behavioral_insight", "No recurring patterns detected.")
    if not isinstance(data.get("recommendations"), dict):
        data["recommendations"] = {"otc_medications": [], "foods_to_eat": [], "foods_to_avoid": [], "lifestyle_changes": []}
    else:
        data["recommendations"].setdefault("otc_medications", [])
        data["recommendations"].setdefault("foods_to_eat", [])
        data["recommendations"].setdefault("foods_to_avoid", [])
        data["recommendations"].setdefault("lifestyle_changes", [])

    # Extract token usage metadata from Gemini response
    prompt_tokens = 0
    candidates_tokens = 0
    total_tokens = 0
    if hasattr(response, 'usage_metadata') and response.usage_metadata:
        um = response.usage_metadata
        prompt_tokens = getattr(um, 'prompt_token_count', None) or (um.get('prompt_token_count') if isinstance(um, dict) else 0) or 0
        candidates_tokens = getattr(um, 'candidates_token_count', None) or (um.get('candidates_token_count') if isinstance(um, dict) else 0) or 0
        total_tokens = getattr(um, 'total_token_count', None) or (um.get('total_token_count') if isinstance(um, dict) else 0) or (prompt_tokens + candidates_tokens)

    if total_tokens == 0:
        prompt_tokens = max(1, len(prompt) // 4)
        candidates_tokens = max(1, len(raw_text) // 4)
        total_tokens = prompt_tokens + candidates_tokens

    data["_usage"] = {
        "key_index": chosen_key_index if chosen_key_index is not None else 0,
        "model_name": chosen_model_name or "gemini-2.5-flash",
        "prompt_tokens": int(prompt_tokens),
        "candidates_tokens": int(candidates_tokens),
        "total_tokens": int(total_tokens),
        "response_ms": int(elapsed_ms)
    }

    return data


async def stream_gemini_analysis(symptoms_text: str, profile: dict, history_text: str, language_preference: str):
    """
    Async generator that streams the AI reply token by token.
    Yields plain text chunks, then a final special JSON line with metadata.
    """
    # Run ML prediction synchronously (it's fast)
    features = extract_symptom_features(symptoms_text)
    predicted_disease = "Unknown/General Symptom" if sum(features[0]) == 0 else str(ml_model.predict(features)[0])
    detected_language = detect_user_language(symptoms_text)

    language_instruction = f"Strict Language Rule: The user explicitly selected {language_preference}. You MUST reply entirely in {language_preference}."
    if language_preference == "Auto Detect":
        language_instruction = f"""
    Strict Language Rule: You MUST match the language and tone of the user's input. (DETECTED: {detected_language})
    - If the user types in English (or answers survey questions in English), you MUST reply entirely in English. NEVER reply in Tagalog or Bisaya if the user communicated in English.
    - If the user types in a mix of Tagalog and English (Taglish), reply in natural Taglish.
    - If the user types in a mix of Bisaya and Tagalog (Bisalog), reply in natural Bisalog.
    - If the user types in a mix of Bisaya and English, reply in natural Bisaya-English mix.
    - If the user types purely in Cebuano (Bisaya), reply entirely in Cebuano.
    - If the user types purely in Tagalog, reply entirely in Tagalog.
    - If the user types purely in English, reply entirely in English.
        """

    p = profile or {}
    prof_name = p.get('full_name', 'Unknown')
    prof_gender = p.get('gender', 'Not specified')
    prof_age = p.get('age', 'Not specified')
    prof_height = p.get('height', 'Not specified')
    prof_weight = p.get('weight', 'Not specified')
    prof_bmi = p.get('bmi', 'Not specified')
    prof_allergies = p.get('allergies', 'None')
    prof_chronic = p.get('chronic_condition', 'None')
    prof_meds = p.get('current_medications', 'None')

    prompt = f"""
    You are a continuous personal health assistant for a returning patient.
    {language_instruction}

    PATIENT PROFILE: Name: {prof_name}, Gender: {prof_gender}, Age: {prof_age}, Height: {prof_height}, Weight: {prof_weight}, BMI: {prof_bmi}, Allergies: {prof_allergies}, Chronic Conditions: {prof_chronic}, Current Medications: {prof_meds}

    PATIENT RECENT HISTORY LOGS (Last 5 Entries):
    {history_text}

    CURRENT MESSAGE FROM PATIENT: "{symptoms_text}"
    LOCAL ML PREDICTION: {predicted_disease}

    CRITICAL INSTRUCTIONS:
    1. ALWAYS read the PATIENT RECENT HISTORY LOGS first before responding.
    2. If the patient sends a greeting like "hello", "hi", etc., acknowledge them by name of their last reported condition and ask for a follow-up update.
    3. If the patient reports NEW symptoms, analyze them while referencing patterns from history logs.
    4. CONVERSATIONAL DIAGNOSIS RULE:
       - If the user provides a VAGUE or INCOMPLETE symptom (e.g., "I have a fever", "My stomach hurts"), you MUST ask clarifying questions in your reply (e.g., duration, severity scale). In this case, DO NOT provide OTC medications, foods, or lifestyle changes yet (leave the arrays empty).
       - CRITICAL FOR VAGUE SYMPTOMS: You MUST output your questions in the 'clarifying_questions' JSON array so the frontend can render buttons. Set 'type' to "slider" (for severity 1-10), "yes_no" (for boolean questions), or "multiple_choice" (include an "options" array).
       - If the user provides SUFFICIENT DETAIL (e.g., "I have a bad fever for 3 days", "severe stomach pain"), THEN provide the full diagnosis, OTC medications, dietary advice, and lifestyle changes (and leave clarifying_questions empty).
    5. Always assign a triage tier based on the FULL picture (current message + history combined).
    6. ALWAYS factor in the PATIENT PROFILE details when analyzing symptoms, assigning tiers, or suggesting OTC medications.

    You MUST respond ONLY with a raw JSON object. No markdown backticks.
    {{
      "triage_tier": "GREEN" or "YELLOW" or "RED",
      "severity_score": 1,
      "reply": "Your empathetic, context-aware response here. Ask clarifying questions if the symptom is vague. Provide full advice if detailed.",
      "clarifying_questions": [
          {{"id": 1, "question_text": "How long have you felt this?", "type": "multiple_choice", "options": ["Just started", "1-2 days", "More than 3 days"]}},
          {{"id": 2, "question_text": "Rate your pain from 1 to 10", "type": "slider", "min": 1, "max": 10}},
          {{"id": 3, "question_text": "Are you experiencing nausea?", "type": "yes_no"}}
      ],
      "behavioral_insight": "Analyze patterns across history logs. If same symptom appears multiple times across different dates, flag it as recurring. If no pattern, state 'No recurring patterns detected.'",
      "recommendations": {{"otc_medications": [], "foods_to_eat": [], "foods_to_avoid": [], "lifestyle_changes": []}}
    }}
    """

    models_to_try = ["gemini-2.5-flash", "gemini-3.5-flash", "gemini-3.6-flash", "gemini-3.7-flash"]
    full_text = ""
    last_error = None
    chosen_key_index = None
    chosen_model_name = None

    global _current_key_cursor
    num_clients = len(gemini_clients)
    start_cursor = _current_key_cursor
    _current_key_cursor = (_current_key_cursor + 1) % num_clients
    t0 = time.time()

    for offset in range(num_clients):
        client_index = (start_cursor + offset) % num_clients
        api_client = gemini_clients[client_index]
        for model_name in models_to_try:
            for attempt in range(2):
                try:
                    # Use streaming generate_content
                    async for chunk in await api_client.aio.models.generate_content_stream(
                        model=model_name,
                        contents=prompt
                    ):
                        if chunk.text:
                            full_text += chunk.text
                            yield ("text", chunk.text)
                    chosen_key_index = client_index
                    chosen_model_name = model_name
                    print(f"[OK] Streamed using Key {client_index+1}, Model: {chosen_model_name}")
                    # Parse the full accumulated JSON after streaming completes
                    json_match = re.search(r'\{.*\}', full_text.strip(), re.DOTALL)
                    clean_json = json_match.group(0) if json_match else full_text.strip()
                    try:
                        parsed = json.loads(clean_json)
                    except Exception:
                        cleaned = re.sub(r',\s*([\}\]])', r'\1', clean_json)
                        try:
                            parsed = json.loads(cleaned)
                        except Exception:
                            parsed = {"reply": full_text.strip(), "triage_tier": "UNKNOWN", "severity_score": 0, "clarifying_questions": [], "recommendations": {}}

                    elapsed_ms = int((time.time() - t0) * 1000)
                    prompt_tokens = max(1, len(prompt) // 4)
                    candidates_tokens = max(1, len(full_text) // 4)
                    total_tokens = prompt_tokens + candidates_tokens

                    parsed["_usage"] = {
                        "key_index": chosen_key_index,
                        "model_name": chosen_model_name,
                        "prompt_tokens": int(prompt_tokens),
                        "candidates_tokens": int(candidates_tokens),
                        "total_tokens": int(total_tokens),
                        "response_ms": int(elapsed_ms)
                    }

                    yield ("metadata", parsed)
                    return
                except Exception as e:
                    last_error = e
                    err_str = str(e)
                    if "503" in err_str:
                        print(f"[Key {client_index+1}] {model_name} overloaded (attempt {attempt+1}/2), retrying...")
                        await asyncio.sleep(2)
                    elif "429" in err_str:
                        print(f"[Key {client_index+1}] {model_name} rate limited, trying next model...")
                        await asyncio.sleep(1)
                        break
                    elif "404" in err_str:
                        print(f"[Key {client_index+1}] {model_name} not found, trying next model...")
                        break
                    else:
                        print(f"[Key {client_index+1}] {model_name} stream error: {e}, trying next...")
                        break
            if full_text:
                break
        if full_text:
            break

    if not full_text:
        raise last_error


def detect_symptom_language(text: str) -> str:
    """Detects whether an admin symptom name is primarily English, Tagalog, or Bisaya."""
    lower = text.lower().strip()
    if '(' in text and ')' in text:
        first_part = text.split('(')[0].strip()
        sub = detect_symptom_language(first_part)
        if sub == "English":
            return "English with Tagalog terms in parentheses"

    bisaya_terms = [
        'sakit sa', 'tiil', 'liog', 'bukobuko', 'hawak', 'labad', 'labad sa ulo',
        'hilanat', 'hilantan', 'hubak', 'kalibanga', 'kasukaon', 'panuhot', 'hangak', 'tul-an'
    ]
    tagalog_terms = [
        'sakit ng', 'masakit', 'sumasakit', 'leeg', 'likod', 'paa', 'tiyan', 'lalamunan',
        'lagnat', 'ubo', 'sipon', 'plema', 'nagtatae', 'nahihilo', 'sinisikmura', 'pananakit', 'paninigas'
    ]

    b_count = sum(1 for w in bisaya_terms if w in lower)
    t_count = sum(1 for w in tagalog_terms if w in lower)

    if b_count > t_count and b_count >= 1:
        return "Bisaya"
    if t_count > b_count and t_count >= 1:
        return "Tagalog"
    return "English"


def sanitize_clinical_reply(reply: str) -> str:
    """Sanitizes raw markdown headings (#, ##, ###) and asterisk bullets from clinical reply."""
    if not reply:
        return ""
    lines = []
    for raw_line in reply.split('\n'):
        line = raw_line.strip()
        # Convert any markdown headers (#, ##, ###) into bold text
        h_match = re.match(r'^[#]+\s*(.*)$', line)
        if h_match:
            heading = h_match.group(1).strip()
            heading = re.sub(r'^\*\*|\*\*$', '', heading).strip()
            if heading:
                lines.append(f"**{heading}**")
            continue
        # Convert bullet lists like '* **Text**' or '- Text' or '* Text' into unicode bullet '• '
        bullet_match = re.match(r'^[\*\-]\s+(.*)$', line)
        if bullet_match:
            item_text = bullet_match.group(1).strip()
            lines.append(f"• {item_text}")
            continue
        lines.append(raw_line)

    clean_text = '\n'.join(lines)
    clean_text = re.sub(r'(?m)^#+\s*', '', clean_text)
    clean_text = re.sub(r'•\s*[\*\-]\s*', '• ', clean_text)
    return clean_text.strip()


async def draft_offline_symptom(symptom_name: str) -> dict:
    """
    Uses Gemini to draft an evidence-based clinical knowledge base entry for an offline symptom,
    strictly grounded in Philippine DOH Clinical Practice Guidelines and WHO Primary Care Guidelines.
    Restricts medications strictly to safe, Philippine FDA-approved Over-the-Counter (OTC) remedies.
    """
    clean_name = symptom_name.strip()
    slug = re.sub(r'[^a-z0-9]+', '_', clean_name.lower()).strip('_')
    target_language = detect_symptom_language(clean_name)
    
    prompt = f"""
    You are a Senior Medical Officer and Clinical Triage Specialist adhering strictly to:
    1. Philippine Department of Health (DOH) Clinical Practice Guidelines
    2. World Health Organization (WHO) Primary Care Guidelines
    3. Philippine FDA-approved Over-the-Counter (OTC) Medication Monographs

    TASK: Draft an offline clinical knowledge base entry for the symptom: "{clean_name}".

    STRICT LANGUAGE REQUIREMENT (DETECTED INPUT LANGUAGE: {target_language}):
    You MUST write the ENTIRE entry (the "reply", "otc_meds", "foods_to_eat", "foods_to_avoid", "lifestyle_changes", and "clarifying_questions") strictly in {target_language}:
    - If detected language is English (e.g. "Stiff Neck", "Chest Pain", "Back Pain", "Migraine"):
      -> You MUST write the ENTIRE reply and all guidance in 100% natural, clear, professional ENGLISH. Absolutely NO Tagalog or Bisaya sentences.
    - If detected language is Tagalog / Filipino (e.g. "Sakit ng Paa", "Paninigas ng Leeg", "Sakit ng Tiyan"):
      -> You MUST write the ENTIRE reply and all guidance in natural, compassionate TAGALOG / FILIPINO.
    - If detected language is Bisaya / Cebuano (e.g. "Sakit sa Liog", "Sakit sa Tiil", "Labad sa Ulo"):
      -> You MUST write the ENTIRE reply and all guidance in natural BISAYA / CEBUANO.
    - If detected language is English with Tagalog notes (e.g. "Chest Pain (Sakit sa Dibdib)"):
      -> Write primarily in ENGLISH, with Tagalog terms included in parentheses.

    STRICT CLEAN FORMATTING RULES FOR "reply":
    - ABSOLUTELY NO HASHTAGS (#, ##, ###). NEVER use '#' for headings!
    - ABSOLUTELY NO ASTERISKS FOR BULLETS (* or -). NEVER use '*' or '-' for bullet points!
    - For bullet points, ALWAYS use the clean unicode bullet character: "• " (e.g., "• Rest and elevate the affected area").
    - Do NOT duplicate lists of medications, foods, or lifestyle tips inside the "reply" text — those are displayed separately in interactive chips.
    - The "reply" MUST follow this exact clean structure:

**[EMOJI] [Symptom Name] — Offline Assessment**

[A brief, reassuring 2-3 sentence overview explaining what the symptom is and its most common causes, written in {target_language}.]

**What you should know:**
• [Clinical takeaway 1 in {target_language}]
• [Clinical takeaway 2 in {target_language}]
• [Clinical takeaway 3 in {target_language}]

**Monitor for danger signs:**
🚨 [Danger sign 1] • [Danger sign 2] • [Danger sign 3]

*This is an offline response based on common clinical patterns. For full AI analysis, connect to the internet.*

    STRICT MEDICAL & SAFETY RULES:
    - MEDICATIONS: You MUST ONLY recommend safe Over-the-Counter (OTC) non-prescription medicines (e.g., Paracetamol, Ibuprofen, Mefenamic Acid, Cetirizine, Antacids, Oral Rehydration Salts/Hydrite). 
      ABSOLUTELY NO ANTIBIOTICS (e.g. Amoxicillin), NO STEROIDS, and NO PRESCRIPTION DRUGS.
    - KEYWORDS: Provide 8 to 15 lowercase keywords in English, Tagalog, and colloquial slang (e.g. for Stiff Neck: "stiff neck", "neck pain", "sore neck", "leeg", "paninigas ng leeg", "masakit leeg", "ngalay leeg").
    - TRIAGE TIER: Must be one of: "MONITOR", "GREEN", "YELLOW", "RED".
    - CLARIFYING QUESTIONS: Always leave as an empty list []. Offline symptoms provide immediate, complete guidance without back-and-forth interactive questions.

    You MUST output ONLY a valid, raw JSON object with this exact structure:
    {{
      "symptom_name": "{clean_name}",
      "slug": "{slug}",
      "keywords": ["keyword1", "keyword2", "tagalog1", "tagalog2"],
      "reply": "Clean formatted clinical response following the template above...",
      "triage_tier": "MONITOR",
      "severity_score": 4,
      "otc_meds": ["Medicine 1 (dose guidance)", "Medicine 2 (dose guidance)"],
      "foods_to_eat": ["Recommended food 1", "Recommended food 2"],
      "foods_to_avoid": ["Food to avoid 1", "Food to avoid 2"],
      "lifestyle_changes": ["Self-care tip 1", "Self-care tip 2"],
      "clarifying_questions": [],
      "medical_source": "Philippine DOH & WHO Clinical Guidelines"
    }}
    """

    models_to_try = ["gemini-2.5-flash", "gemini-3.5-flash", "gemini-3.6-flash", "gemini-3.7-flash"]
    response = None
    last_error = None
    chosen_key_index = None
    chosen_model_name = None

    global _current_key_cursor
    num_clients = len(gemini_clients)
    start_cursor = _current_key_cursor
    _current_key_cursor = (_current_key_cursor + 1) % num_clients
    t0 = time.time()

    for offset in range(num_clients):
        client_index = (start_cursor + offset) % num_clients
        api_client = gemini_clients[client_index]
        for model_name in models_to_try:
            for attempt in range(2):
                try:
                    response = await api_client.aio.models.generate_content(
                        model=model_name,
                        contents=prompt
                    )
                    break
                except Exception as e:
                    last_error = e
                    err_str = str(e)
                    if "503" in err_str:
                        await asyncio.sleep(2)
                    elif "429" in err_str:
                        await asyncio.sleep(1)
                        break
                    elif "404" in err_str:
                        break
                    else:
                        break
            if response:
                chosen_key_index = client_index
                chosen_model_name = model_name
                break
        if response:
            print(f"[OK] Drafted symptom '{clean_name}' using Key {client_index+1}, Model: {chosen_model_name}")
            break

    if not response:
        raise last_error or RuntimeError("Could not generate offline symptom draft.")

    raw_text = response.text.strip()
    json_match = re.search(r'\{.*\}', raw_text, re.DOTALL)
    clean_json = json_match.group(0) if json_match else raw_text

    try:
        data = json.loads(clean_json)
    except Exception:
        cleaned = re.sub(r',\s*([\}\]])', r'\1', clean_json)
        data = json.loads(cleaned)

    # Validate and normalize keys to guarantee offline library compatibility
    data.setdefault("symptom_name", clean_name)
    data.setdefault("slug", slug)

    # Ensure symptom name and slug are always included in keywords
    raw_kw = data.get("keywords", [])
    kw_list = [k.lower().strip() for k in raw_kw if isinstance(k, str) and k.strip()]
    for essential in [clean_name.lower().strip(), slug.replace('_', ' ').strip()]:
        if essential and essential not in kw_list:
            kw_list.insert(0, essential)
    data["keywords"] = list(dict.fromkeys(kw_list)) if kw_list else [clean_name.lower()]
    
    # Sanitize clinical reply to strip any stray hashtags or asterisks
    raw_reply = data.get("reply", f"**{clean_name} — Offline Assessment**\n\nRest and monitor your symptoms.")
    data["reply"] = sanitize_clinical_reply(raw_reply)
    
    data.setdefault("triage_tier", "MONITOR")
    data.setdefault("severity_score", 4)
    data.setdefault("otc_meds", ["Paracetamol (500mg every 4–6 hours as needed)"])
    data.setdefault("foods_to_eat", ["Water and clear fluids", "Soft nutritious meals"])
    data.setdefault("foods_to_avoid", ["Excessive caffeine", "Alcohol", "Very spicy foods"])
    data.setdefault("lifestyle_changes", ["Rest in a comfortable environment", "Monitor symptoms"])
    data["clarifying_questions"] = []
    data.setdefault("medical_source", "Philippine DOH & WHO Clinical Guidelines")

    elapsed_ms = int((time.time() - t0) * 1000)

    # Extract token usage metadata from Gemini response
    prompt_tokens = 0
    candidates_tokens = 0
    total_tokens = 0
    if hasattr(response, 'usage_metadata') and response.usage_metadata:
        um = response.usage_metadata
        prompt_tokens = getattr(um, 'prompt_token_count', None) or (um.get('prompt_token_count') if isinstance(um, dict) else 0) or 0
        candidates_tokens = getattr(um, 'candidates_token_count', None) or (um.get('candidates_token_count') if isinstance(um, dict) else 0) or 0
        total_tokens = getattr(um, 'total_token_count', None) or (um.get('total_token_count') if isinstance(um, dict) else 0) or (prompt_tokens + candidates_tokens)

    if total_tokens == 0:
        prompt_tokens = max(1, len(prompt) // 4)
        candidates_tokens = max(1, len(raw_text) // 4)
        total_tokens = prompt_tokens + candidates_tokens

    data["_usage"] = {
        "key_index": chosen_key_index if chosen_key_index is not None else 0,
        "model_name": chosen_model_name or "gemini-2.5-flash",
        "prompt_tokens": int(prompt_tokens),
        "candidates_tokens": int(candidates_tokens),
        "total_tokens": int(total_tokens),
        "response_ms": int(elapsed_ms)
    }

    return data
