import os
import json
import re
import difflib
import time
import asyncio
import threading
import uuid
from collections import deque
from datetime import datetime, timedelta, timezone
from typing import Optional
import httpx
from dotenv import load_dotenv
from google import genai
from google.genai import types
from sklearn.ensemble import RandomForestClassifier
import numpy as np
import pandas as pd

load_dotenv(override=True)

# --- 1. GEMINI CLIENT SETUP (PRIMARY AI PROVIDER) ---
GEMINI_KEYS = [
    k.strip() for k in [
        os.getenv("GEMINI_API_KEY"),
        os.getenv("GEMINI_API_KEY_2"),
        os.getenv("GEMINI_API_KEY_3"),
        os.getenv("GEMINI_API_KEY_4"),
        os.getenv("GEMINI_API_KEY_5"),
    ] if k and not k.startswith("PASTE_YOUR_")
]

# --- 1B. GROQ API SETUP (FREE EMERGENCY BACKUP PROVIDER) ---
GROQ_KEYS = list(dict.fromkeys(
    k.strip() for k in [
        os.getenv("GROQ_API_KEY"),
        os.getenv("GROQ_API_KEY_1"),
        os.getenv("GROQ_API_KEY_2"),
        os.getenv("GROQ_API_KEY_3"),
        os.getenv("GROQ_API_KEY_4"),
        os.getenv("GROQ_API_KEY_5"),
    ] if k and k.strip() and not k.strip().startswith("PASTE_YOUR_")
))

if not GEMINI_KEYS and not GROQ_KEYS:
    raise RuntimeError("No valid Gemini or Groq API keys found in .env!")

# Disable google-genai's hidden internal tenacity backoff so 503/429 fail fast (<1.5s) into our multi-key failover!
_FAST_HTTP_OPTIONS = types.HttpOptions(retry_options=types.HttpRetryOptions(attempts=1))
gemini_clients = [genai.Client(api_key=k, http_options=_FAST_HTTP_OPTIONS) for k in GEMINI_KEYS]
print(
    f"Loaded {len(gemini_clients)} Gemini API key(s) (primary) and "
    f"{len(GROQ_KEYS)} Groq API key(s) (emergency fallback)."
)

_current_key_cursor = 0
_dead_key_until: dict[int, float] = {}
_retired_model_per_key: dict[tuple[int, str], float] = {}

_groq_key_cursor = 0
_dead_groq_key_until: dict[int, float] = {}
_retired_groq_model: dict[str, float] = {}
_groq_rate_limited_until: dict[tuple[int, str], float] = {}

GROQ_API_URL = "https://api.groq.com/openai/v1/chat/completions"
# Verified live active Groq production chat models (each has an independent 8,000 TPM / 1,000 RPD free bucket = 24k TPM / 3k RPD per key)
GROQ_BACKUP_MODELS = [
    "openai/gpt-oss-120b",
    "qwen/qwen3.8-27b",
    "openai/gpt-oss-20b",
]

# Active Google Gemini Flash models in rotation order (live-benchmarked on 10k-char clinical prompts)
ACTIVE_MODELS_LIST = [
    "gemini-3.5-flash-lite",
    "gemini-2.5-flash",
    "gemini-3.1-flash-lite",
    "gemini-3.5-flash",
]


def _build_model_config(model_name: str) -> types.GenerateContentConfig:
    """Returns the empirically verified fastest JSON config per Gemini Flash model."""
    cfg_kwargs = {"response_mime_type": "application/json"}
    if model_name == "gemini-3.1-flash-lite":
        # 3.1-flash-lite thinks heavily by default (>15s); MINIMAL cuts latency to ~6-7s
        cfg_kwargs["thinking_config"] = types.ThinkingConfig(thinking_level="MINIMAL")
    elif model_name == "gemini-2.5-flash":
        # 2.5-flash supports thinking_budget=0 (~2.1s on legacy keys; 404 keys are auto-cached & skipped)
        cfg_kwargs["thinking_config"] = types.ThinkingConfig(thinking_budget=0)
    return types.GenerateContentConfig(**cfg_kwargs)


def _compact_prompt_for_groq(prompt: str) -> str:
    """
    Compacts whitespace/indentation and trims irrelevant special-case blocks so Groq calls stay
    well under the 8,000 TPM free-tier bucket without losing any clinical or prescription safety rules.
    """
    text = prompt or ""
    # Strip the lengthy Kabuhi clinical section when "kabuhi" is not mentioned in the patient message/history
    msg_marker = 'CURRENT MESSAGE FROM PATIENT:'
    patient_tail = text.split(msg_marker, 1)[1].lower() if msg_marker in text else text.lower()
    if "kabuhi" not in patient_tail:
        text = re.sub(
            r'\* SPECIAL CLINICAL HANDLING FOR "KABUHI".*?(?=\n\s*PATIENT PROFILE:|\n\s*""")',
            "",
            text,
            flags=re.DOTALL,
        )
    # Trim excess indentation and blank lines
    compact_lines = [line.strip() for line in text.splitlines() if line.strip()]
    return "\n".join(compact_lines)


async def _call_groq_json(
    prompt: str,
    timeout_seconds: float = 18.0,
    max_tokens: int = 1100,
) -> tuple[str, dict, int, str]:
    """
    Emergency fallback caller to Groq's OpenAI-compatible Chat Completions endpoint using httpx.
    Rotates across 3 active Groq models (each with its own independent 8,000 TPM / 1,000 RPD quota).
    Returns (raw_json_text, usage_dict, groq_key_index, groq_model_name).
    Only invoked when primary Gemini keys/models are unavailable (e.g. global 503 overload).
    """
    if not GROQ_KEYS:
        raise RuntimeError("GROQ_API_KEY is not configured.")

    global _groq_key_cursor
    num_keys = len(GROQ_KEYS)
    start_idx = _groq_key_cursor
    _groq_key_cursor = (_groq_key_cursor + 1) % num_keys

    now_ts = time.time()
    healthy_groq_keys = [
        (start_idx + off) % num_keys
        for off in range(num_keys)
        if _dead_groq_key_until.get((start_idx + off) % num_keys, 0.0) <= now_ts
    ]
    if not healthy_groq_keys:
        healthy_groq_keys = [(start_idx + off) % num_keys for off in range(num_keys)]

    compact_prompt = _compact_prompt_for_groq(prompt)
    last_err: Optional[Exception] = None
    per_try_timeout = max(5.0, min(timeout_seconds, 18.0))

    # Prioritize models NOT currently in 429 TPM cooldown first, then fall back to cooling ones if needed
    ordered_pairs: list[tuple[int, str]] = []
    cooling_pairs: list[tuple[int, str]] = []
    for model_name in GROQ_BACKUP_MODELS:
        if _retired_groq_model.get(model_name, 0.0) > now_ts:
            continue
        for gk_idx in healthy_groq_keys:
            if _groq_rate_limited_until.get((gk_idx, model_name), 0.0) > now_ts:
                cooling_pairs.append((gk_idx, model_name))
            else:
                ordered_pairs.append((gk_idx, model_name))
    candidate_groq_pairs = ordered_pairs + cooling_pairs

    async with httpx.AsyncClient(
        timeout=httpx.Timeout(per_try_timeout, connect=5.0)
    ) as client:
        for gk_idx, model_name in candidate_groq_pairs:
            api_key = GROQ_KEYS[gk_idx]
            payload = {
                "model": model_name,
                "messages": [
                    {
                        "role": "system",
                        "content": (
                            "You are SymptoAid, a compassionate Philippine clinical triage and health "
                            "guidance assistant. Strictly obey every clinical safety rule, prescription "
                            "safety rule, language rule, and JSON schema instruction in the user prompt. "
                            "Respond ONLY with a single valid raw JSON object (no markdown fences)."
                        ),
                    },
                    {"role": "user", "content": compact_prompt},
                ],
                "temperature": 0.25,
                "max_completion_tokens": max_tokens,
                "response_format": {"type": "json_object"},
            }
            if model_name.startswith("openai/gpt-oss"):
                payload["reasoning_effort"] = "low"
            elif model_name.startswith("qwen/"):
                payload["reasoning_effort"] = "none"

            try:
                resp = await client.post(
                    GROQ_API_URL,
                    headers={
                        "Authorization": f"Bearer {api_key}",
                        "Content-Type": "application/json",
                    },
                    json=payload,
                )
                if resp.status_code == 200:
                    body = resp.json()
                    choices = body.get("choices") or []
                    msg = choices[0].get("message", {}) if choices else {}
                    raw_text = (msg.get("content") or "").strip()
                    if not raw_text:
                        raise RuntimeError(f"Groq '{model_name}' returned empty content.")
                    usage = body.get("usage") or {}
                    return raw_text, usage, gk_idx, model_name

                err_detail = resp.text[:300]
                if resp.status_code in (401, 403):
                    _dead_groq_key_until[gk_idx] = time.time() + 1800.0
                elif resp.status_code == 404:
                    _retired_groq_model[model_name] = time.time() + 1800.0
                elif resp.status_code == 429:
                    # Respect Groq TPM bucket cooldown (default 20s) and immediately rotate to next Groq model
                    retry_s = 20.0
                    m_wait = re.search(r'try again in\s+(\d+(?:\.\d+)?)s', err_detail, re.IGNORECASE)
                    if m_wait:
                        retry_s = min(60.0, max(5.0, float(m_wait.group(1))))
                    _groq_rate_limited_until[(gk_idx, model_name)] = time.time() + retry_s
                last_err = RuntimeError(
                    f"Groq HTTP {resp.status_code} on '{model_name}': {err_detail}"
                )
                print(f"[Groq Key {gk_idx + 1}] {last_err}")
            except Exception as exc:
                last_err = exc
                print(f"[Groq Key {gk_idx + 1}] {model_name} error: {exc}")

    raise last_err or RuntimeError("All Groq backup models failed.")

# --- LIVE AI DIAGNOSTICS & ERROR TRACKING ---
_recent_ai_errors = deque(maxlen=100)
_ai_error_listeners = []

def classify_gemini_error(e: Exception, model_name: str, key_index: int) -> dict:
    """Classifies an AI error into a clean, human-readable diagnostic category with actionable advice."""
    err_str = str(e)
    if "503" in err_str or "overloaded" in err_str.lower() or "service unavailable" in err_str.lower():
        return {
            "error_code": "503",
            "error_type": "MODEL_OVERLOADED",
            "severity": "WARNING",
            "title": "Model Overloaded (503)",
            "summary": f"Google's servers for '{model_name}' are currently experiencing high traffic / overload.",
            "suggestion": f"The model '{model_name}' was busy. Automatic failover routed to a fallback model. If this persists, Google is experiencing elevated latency."
        }
    elif "429" in err_str or "quota" in err_str.lower() or "rate limit" in err_str.lower() or "resource_exhausted" in err_str.lower():
        return {
            "error_code": "429",
            "error_type": "RATE_LIMIT_EXCEEDED",
            "severity": "WARNING",
            "title": "Rate Limit / Quota Exceeded (429)",
            "summary": f"Account #{key_index + 1} reached the 15 RPM or daily quota for '{model_name}'.",
            "suggestion": f"Rotated automatically to next Google Account key. Ensure all 5 keys are configured in Render environment variables for 7,500 requests/day."
        }
    elif "404" in err_str or "not found" in err_str.lower():
        return {
            "error_code": "404",
            "error_type": "MODEL_DEPRECATED_OR_NOT_FOUND",
            "severity": "ERROR",
            "title": "Model Not Found / Retired (404)",
            "summary": f"Model '{model_name}' is not found or has been retired/deprecated by Google API.",
            "suggestion": f"The model '{model_name}' is no longer available. Please update ACTIVE_MODELS_LIST in ai_engine.py to active Flash models (e.g. gemini-3.5-flash-lite, gemini-3.5-flash, gemini-3.6-flash)."
        }
    elif (
        "401" in err_str
        or "403" in err_str
        or "unauthenticated" in err_str.lower()
        or "permission" in err_str.lower()
        or "PERMISSION_DENIED" in err_str
        or "api_key_invalid" in err_str.lower()
        or "api key not valid" in err_str.lower()
    ):
        is_401 = "401" in err_str or "unauthenticated" in err_str.lower() or "api key not valid" in err_str.lower()
        code_str = "401" if is_401 else "403"
        return {
            "error_code": code_str,
            "error_type": "INVALID_OR_UNAUTHORIZED_KEY" if is_401 else "PERMISSION_DENIED",
            "severity": "ERROR",
            "title": f"API Key Invalid / Unauthorized ({code_str})",
            "summary": f"Google Account Key #{key_index + 1} is invalid, expired, or lacks free-tier access ({code_str}).",
            "suggestion": f"Replace GEMINI_API_KEY{'' if key_index == 0 else f'_{key_index + 1}'} in .env / Render environment variables with a fresh AIzaSy... key from Google AI Studio."
        }
    elif isinstance(e, (asyncio.TimeoutError, TimeoutError)) or "timeout" in err_str.lower() or "timed out" in err_str.lower():
        return {
            "error_code": "408",
            "error_type": "API_TIMEOUT",
            "severity": "WARNING",
            "title": "Request Timed Out (408)",
            "summary": f"Model '{model_name}' did not respond within the timeout window and was skipped.",
            "suggestion": "Automatic failover switched immediately to the next fast Flash model so the mobile app does not time out."
        }
    else:
        clean_err = err_str.replace('\n', ' ').strip()
        if len(clean_err) > 180:
            clean_err = clean_err[:177] + "..."
        return {
            "error_code": "500",
            "error_type": "API_EXCEPTION",
            "severity": "ERROR",
            "title": "API Request Error",
            "summary": f"Error calling '{model_name}': {clean_err or type(e).__name__}",
            "suggestion": "Inspect the raw error traceback in View Details for connection, parameter, or formatting issues."
        }

def register_ai_error_listener(callback):
    """Registers an external listener (e.g. from main.py) to receive diagnostic events for database persistence."""
    if callback not in _ai_error_listeners:
        _ai_error_listeners.append(callback)

def record_ai_diagnostic_event(event: dict):
    """Appends diagnostic event to thread-safe ring buffer and notifies registered listeners."""
    if not event:
        return
    _recent_ai_errors.appendleft(event)
    for listener in _ai_error_listeners:
        try:
            listener(event)
        except Exception as ex:
            print(f"[AI Diagnostics Listener Error] {ex}")

def get_recent_ai_diagnostics(limit: int = 50) -> list:
    """Returns the most recent in-memory diagnostic events."""
    return list(_recent_ai_errors)[:limit]

def clear_recent_ai_diagnostics():
    """Clears in-memory diagnostic events."""
    _recent_ai_errors.clear()

def simulate_ai_diagnostic_error(
    error_type: str = "503",
    model_name: str = "gemini-3.5-flash",
    symptoms_text: str = "Sample: Patient reporting recurring migraine, fever, and nausea since yesterday."
) -> dict:
    """Generates a realistic simulated diagnostic event for testing admin error observability."""
    if error_type == "404":
        sim_exc = Exception(f"404: models/{model_name} is not found for API version v1beta. Please update to a newer model.")
    elif error_type == "429":
        sim_exc = Exception(f"429: Resource exhausted. Quota exceeded for quota metric 'GenerateContentRequestsPerMinute' and limit '15' for model '{model_name}'")
    elif error_type == "403":
        sim_exc = Exception("403: The caller does not have permission / API_KEY_INVALID")
    else:
        sim_exc = Exception(f"503: The model {model_name} is currently overloaded. Please try again later.")

    diag = classify_gemini_error(sim_exc, model_name, 0)
    event = {
        "id": str(uuid.uuid4())[:8],
        "user_prompt": symptoms_text,
        "user_email": "admin-simulation@symptoaid.local",
        "model_name": model_name,
        "key_index": 0,
        "raw_error": str(sim_exc),
        "status": "RECOVERED_BY_FALLBACK" if error_type == "503" else "FAILED",
        "recovered_by": "Account #1 (gemini-2.5-flash)" if error_type == "503" else None,
        "created_at": datetime.now().strftime("%Y-%m-%d %I:%M:%S %p"),
        **diag
    }
    record_ai_diagnostic_event(event)
    return event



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
def _load_ph_symptom_lexicon() -> list[tuple[str, str]]:
    """Loads Cebuano/Tagalog-to-clinical English symptom aliases (<1ms) so Random Forest reads local inputs."""
    import csv
    lex_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ph_symptom_lexicon.csv")
    entries: list[tuple[str, str]] = []
    if not os.path.exists(lex_path):
        return entries
    try:
        with open(lex_path, "r", encoding="utf-8") as f:
            for row in csv.DictReader(f):
                term = (row.get("local_term") or "").strip().lower()
                mapped = (row.get("mapped_symptoms") or "").strip().lower().replace("|", " ")
                if term and mapped:
                    entries.append((term, mapped))
    except Exception as e:
        print(f"[ML Engine] Lexicon load skipped: {e}")
    return entries

_PH_SYMPTOM_LEXICON = _load_ph_symptom_lexicon()


def _load_ph_fda_otc_dataset() -> list[dict]:
    """Loads curated Philippine FDA-registered OTC/HR products (<2ms) from ph_fda_otc_dataset.csv."""
    import csv
    fda_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "ph_fda_otc_dataset.csv")
    items: list[dict] = []
    if not os.path.exists(fda_path):
        return items
    try:
        with open(fda_path, "r", encoding="utf-8") as f:
            for row in csv.DictReader(f):
                cats = [c.strip().lower() for c in (row.get("symptom_categories") or "").split("|") if c.strip()]
                if not cats:
                    continue
                classification = (row.get("classification") or "").strip().lower()
                if "prescription" in classification or classification in {"rx", "prescription drug (rx)"}:
                    continue
                items.append({
                    "reg": (row.get("registration_number") or "").strip(),
                    "brand": (row.get("brand_name") or "").strip(),
                    "generic": (row.get("generic_name") or "").strip(),
                    "strength": (row.get("dosage_strength") or "").strip(),
                    "form": (row.get("dosage_form") or "").strip(),
                    "cats": set(cats),
                    "active_group": (row.get("active_group") or "").strip().lower(),
                    "age_group": (row.get("age_group") or "adult").strip().lower(),
                    "pregnancy_safe": (row.get("pregnancy_safe") or "no").strip().lower() == "yes",
                    "hypertension_safe": (row.get("hypertension_safe") or "yes").strip().lower() == "yes",
                    "hint": (row.get("usage_hint") or "").strip(),
                })
    except Exception as e:
        print(f"[OTC Engine] PH FDA OTC dataset load skipped: {e}")
    return items


_PH_FDA_OTC_ITEMS = _load_ph_fda_otc_dataset()

# --- 3B. TYPO, VOWEL-SWAP & DIALECT NORMALIZER (LAYER 1 + LAYER 2) ---
# Handles Bisaya/Tagalog vowel swaps (o<->u, e<->i), texting shortcuts, and built-in fuzzy edit-distance
# correction (<1ms, zero external API cost) across BOTH the 14 Auto-RED emergencies and regular symptoms.
_CLINICAL_SLANG_MAP: dict[str, str] = {
    # Breathing & airway
    "lisud": "lisod", "naglisud": "naglisod", "maglisud": "maglisod", "galisud": "naglisod",
    "galisod": "naglisod", "glisod": "naglisod", "glisud": "naglisod",
    "ginhwa": "ginhawa", "gnhawa": "ginhawa", "gnhwa": "ginhawa", "iginhwa": "iginhawa",
    "kagnhawa": "kaginhawa", "kginhawa": "kaginhawa", "kaginhwa": "kaginhawa",
    "hmnga": "huminga", "hminga": "huminga", "mkahinga": "makahinga", "mkhinga": "makahinga",
    "brething": "breathing", "breathng": "breathing", "brethe": "breathe",
    "hngak": "hangak", "hbak": "hubak",
    # Severity & chest
    "grabi": "grabe", "grbe": "grabe", "grbi": "grabe", "sobrng": "sobrang", "sbrang": "sobrang",
    "kaau": "kaayo", "kaayu": "kaayo", "kayu": "kaayo",
    "dughn": "dughan", "doghan": "dughan", "dugn": "dughan", "dbdib": "dibdib", "dibdb": "dibdib",
    "saket": "sakit", "sakt": "sakit", "msakit": "masakit", "mskit": "masakit",
    # Unconsciousness & fainting
    "kmata": "kamata", "mkmata": "makamata", "mkamata": "makamata",
    "mggising": "magising", "ngigising": "nagigising",
    "unconcious": "unconscious", "unconsious": "unconscious", "unresposive": "unresponsive",
    "nawadan": "nawad-an", "nwadan": "nawad-an", "nawad": "nawad-an",
    "panimuut": "panimuot", "panimoot": "panimuot", "pnimuot": "panimuot",
    "nakuyapn": "nakuyapan", "nkuyapan": "nakuyapan", "nhimatay": "nahimatay",
    # Seizure
    "kumbulsyon": "kombulsyon", "nagkumbulsyon": "nagkombulsyon", "gikumbulsyon": "gikombulsyon",
    "kombulson": "kombulsyon", "kumbulson": "kombulsyon", "nagkombulson": "nagkombulsyon",
    "nagkumbulson": "nagkombulsyon", "kombulsyun": "kombulsyon", "kumbulsyun": "kombulsyon",
    "kirig": "nagkombulsyon", "nagkirig": "nagkombulsyon", "gikirig": "nagkombulsyon",
    "seizre": "seizure", "siezure": "seizure", "convulson": "convulsion",
    # Stroke
    "nangaloya": "nangaluya", "ngluya": "nangaluya", "naloya": "naluya",
    "tabingi": "ngiwi", "hiwe": "hiwi", "nawng": "nawong", "nwong": "nawong",
    "paralyzd": "paralyzed", "slured": "slurred",
    # Anaphylaxis & choking
    "hobag": "hubag", "naghobag": "naghubag", "nghubag": "naghubag",
    "dela": "dila", "tutonlan": "tutunlan", "totonlan": "tutunlan", "tutnlan": "tutunlan",
    "llmunan": "lalamunan", "anaphylaxsis": "anaphylaxis",
    "natukan": "natuk-an", "ntukan": "natuk-an", "nabulnan": "nabulunan", "chokng": "choking",
    # Bleeding
    "muhunong": "mohunong", "mohunung": "mohunong", "muhunung": "mohunong", "mhunong": "mohunong",
    "muundang": "moundang", "moundng": "moundang", "dugu": "dugo", "pagdugu": "pagdugo",
    "pgdugo": "pagdugo", "pagdurugu": "pagdurugo", "bleedng": "bleeding",
    # Confusion
    "kabalo": "kahibalo", "kbalo": "kahibalo", "kahibalu": "kahibalo", "khibalo": "kahibalo",
    "khbalo": "kahibalo", "mkaila": "makaila", "confusd": "confused", "disorinted": "disoriented",
    # Cyanosis
    "nangalubug": "nangalubog", "nalubug": "nalubog", "lubug": "lubog",
    "nanglagum": "nanglagom", "lagum": "lagom", "nangitum": "nangitom",
    "ngabel": "ngabil", "ngabl": "ngabil",
    # Burn, poisoning, shock/trauma
    "nasunug": "nasunog", "nsunog": "nasunog", "npaso": "napaso",
    "nakatulun": "nakatulon", "nkatulon": "nakatulon", "nkainom": "nakainom",
    "daghn": "daghan", "dghang": "daghang", "tmbal": "tambal", "gamut": "gamot",
    "overdos": "overdose", "poision": "poison", "poisonng": "poisoning",
    "naaksidnti": "naaksidente", "aksidnti": "aksidente", "nabanga": "nabangga",
    "kahoyang": "kahuyang", "khuyang": "kahuyang", "nmutla": "namutla",
    # Common everyday Bisaya/Tagalog/English symptom shortcuts
    "ghilantan": "gihilantan", "gihilantn": "gihilantan", "hilnat": "hilanat", "hlnt": "hilanat",
    "nilalagnt": "nilalagnat", "lagnt": "lagnat", "faver": "fever", "fevr": "fever",
    "giubu": "giubo", "ubu": "ubo", "couhg": "cough",
    "sipun": "sipon", "gisipon": "gisip-on", "gisipun": "gisip-on", "sinisipun": "sinisipon",
    "malipng": "malipong", "malipung": "malipong", "nalipung": "nalipong",
    "kalipung": "kalipong", "lipung": "lipong", "nahihilu": "nahihilo", "hilu": "hilo",
    "dizines": "dizziness", "dizzyness": "dizziness",
    "nagkalibnga": "nagkalibanga", "kalibnga": "kalibanga", "diarhea": "diarrhea", "diarrea": "diarrhea",
    "nagsoka": "nagsuka", "ngsuka": "nagsuka", "kasukaun": "kasukaon", "ngsusuka": "nagsusuka",
    "vomitting": "vomiting",
    "gikabhi": "gikabuhi", "kabhi": "kabuhi", "kabuhin": "kabuhion",
    "sikmra": "sikmura", "tiyn": "tiyan", "stomachach": "stomachache", "stomache": "stomachache",
    "hedache": "headache", "headche": "headache", "migrane": "migraine",
    "ngipun": "ngipon", "ngpin": "ngipin", "toothach": "toothache",
    "bukubuko": "bukobuko", "likud": "likod", "katul": "katol",
    "akng": "akong", "imng": "imong", "iyng": "iyang", "nko": "nako", "kug": "kog",
}

_FUZZY_CLINICAL_VOCAB: tuple[str, ...] = (
    # Strictly long (>=8 chars) unmistakable 14-RED & PH clinical words for zero-false-positive fuzzy matching
    "kaginhawa", "iginhawa", "makahinga", "nahihirapan", "kinakapos",
    "breathing", "makamata", "magising", "nagigising", "unconscious",
    "unresponsive", "panimuot", "kombulsyon", "nagkombulsyon", "gikombulsyon", "nangingisay",
    "convulsion", "nangaluya", "nanghina", "paralyzed", "paralysis",
    "naghubag", "namamaga", "swelling", "tutunlan", "lalamunan", "anaphylaxis",
    "natuk-an", "nabulunan", "mohunong", "moundang", "tumitigil", "pagdurugo",
    "uncontrolled", "kahibalo", "confused", "confusion", "disoriented", "delirious",
    "nangalubog", "nanglagom", "nangitom", "cyanosis", "nakuyapan", "gikuyapan", "nahimatay",
    "nawad-an", "nakatulon", "nakainom", "overdose", "poisoning", "pesticide",
    "naaksidente", "aksidente", "nabangga", "naligsan", "kahuyang",
    "gihilantan", "hilantan", "nilalagnat", "headache", "migraine",
    "malipong", "nalipong", "kalipong", "nahihilo", "dizziness",
    "sinisipon", "kalibanga", "nagkalibanga", "diarrhea", "nagsusuka", "kasukaon",
    "vomiting", "gikabuhi", "stomachache", "toothache", "bukobuko", "allergic", "insomnia",
    "naglisod", "maraming",
)
_FUZZY_CLINICAL_VOCAB_SET: set[str] = set(_FUZZY_CLINICAL_VOCAB)

# Common safe everyday words that must NEVER be fuzzy-mutated into a clinical term (e.g., namula != namutla, cooking != choking)
_FUZZY_SKIP_WORDS: set[str] = {
    "namula", "mamula", "pulang", "cooking", "working", "walking", "breaking", "breeding",
    "drinking", "sleeping", "standing", "starting", "sweating", "speaking", "cleaning",
    "training", "studying", "learning", "thinking", "bringing", "watching", "swimming",
    "climbing", "building", "painting", "planning", "checking", "spending", "throwing",
    "catching", "morning", "feeling", "started", "kagahapon", "kumusta", "kamusta",
    "salamat", "palihug", "pagkaon", "makatulog",
}


def _normalize_clinical_typos(text: str) -> str:
    """
    Normalizes Bisaya/Tagalog vowel swaps (o<->u, e<->i), texting shortcuts, elongated letters,
    and close keyboard typos (via stdlib difflib) in <1ms without altering the user's original display text.
    """
    raw = re.sub(r'\s+', ' ', (text or "").strip().lower())
    if not raw:
        return ""
    # Collapse 3+ repeated letters (e.g. "lisuuuud" -> "lisud", "grabeee" -> "grabe")
    collapsed = re.sub(r'([a-z])\1{2,}', r'\1', raw)

    def _fix_token(match: re.Match) -> str:
        tok = match.group(0)
        if tok in _CLINICAL_SLANG_MAP:
            return _CLINICAL_SLANG_MAP[tok]
        if tok in _FUZZY_CLINICAL_VOCAB_SET or tok in _FUZZY_SKIP_WORDS:
            return tok
        # Try Bisaya/Tagalog o<->u normalization against exact clinical vocab/slang
        if "u" in tok:
            u_to_o = tok.replace("u", "o")
            if u_to_o in _CLINICAL_SLANG_MAP:
                return _CLINICAL_SLANG_MAP[u_to_o]
            if u_to_o in _FUZZY_CLINICAL_VOCAB_SET:
                return u_to_o
        # Built-in fuzzy edit-distance match ONLY for long (>=8 letters) words with strict cutoff & same starting letter
        if len(tok) >= 8:
            matches = difflib.get_close_matches(tok, _FUZZY_CLINICAL_VOCAB, n=1, cutoff=0.86)
            if matches and matches[0][0] == tok[0] and abs(len(matches[0]) - len(tok)) <= 2:
                return matches[0]
        return tok

    return re.sub(r"[a-z]+(?:-[a-z]+)?", _fix_token, collapsed)


def _select_ph_fda_otc_prompt_block(
    symptoms_text: str,
    predicted_disease: str = "",
    profile: Optional[dict] = None,
    history_text: str = "",
) -> str:
    """
    Fast (<0.3ms) lookup of up to 5 verified PH FDA OTC/HR options tailored to the patient's exact symptom,
    age group, pregnancy/hypertension safety, and prior history (preventing repetitive Biogesic/Hydrite output).
    """
    if not _PH_FDA_OTC_ITEMS:
        return ""

    sym_t = _normalize_clinical_typos(symptoms_text)
    p = profile or {}

    # Detect Pediatric (<12), Pregnancy/Breastfeeding, and Hypertension
    age_str = str(p.get("age", "")).lower()
    is_pediatric = bool(
        (p.get("is_dependent") and str(p.get("relationship", "")).lower() in {"child", "baby", "infant", "toddler", "son", "daughter", "kid"})
        or "month" in age_str
        or "mo" in age_str
    )
    if not is_pediatric:
        m_age = re.search(r"\b(\d+)\b", age_str)
        if m_age:
            try:
                is_pediatric = int(m_age.group(1)) < 12
            except Exception:
                pass

    preg_str = str(p.get("pregnancy_status", "")).lower()
    is_maternal = bool(
        (preg_str and preg_str not in {"none", "not applicable", "not specified", "no"})
        or re.search(r"\b(pregnant|buntis|mabdos|breastfeeding|nagpapasuso|nagpatotoy)\b", sym_t)
    )
    chronic_str = str(p.get("chronic_condition", "")).lower()
    has_htn = bool(re.search(r"\b(hypertension|high blood|bp|altapresyon)\b", chronic_str + " " + sym_t))

    # Map current complaint strictly to target FDA OTC category groups (including Bisaya/Tagalog verb prefixes).
    # Match strictly from the patient's reported symptoms FIRST so an uncertain ML label never contaminates OTC selection.
    def _extract_cat_groups(text: str) -> list[set[str]]:
        groups: list[set[str]] = []
        if re.search(r"\b(diarrhea|lbm|kalibanga|nagkalibanga|gikalibanga|nagkalibang|nagtatae|tatae|loose stool|watery stool|vomit|vomiting|suka|nagsuka|nagsusuka|kasukaon|dehydrat|heat exhaustion)\b", text):
            groups.append({"diarrhea"})
        if re.search(r"\b(singaw|canker|aphthous|mouth ulcer|mouth sore)\b", text):
            groups.append({"singaw"})
        if re.search(r"\b(sore eyes|conjunctivitis|red eye|pula ang mata|muta|nagmuta|itchy eye|dry eye|eye redness)\b", text):
            groups.append({"sore_eyes"})
        if re.search(r"\b(buni|alipunga|ringworm|athlete'?s foot|fungal|tinea)\b", text):
            groups.append({"fungal_skin"})
        if re.search(r"\b(constipat|tibi|hindi makadumi|lisod(?:\s+\w+){0,2}\s+kalibang|makalibang|hard stool)\b", text):
            groups.append({"constipation"})
        if re.search(r"\b(vertigo|spinning|dizzy|dizziness|hilo|nahihilo|kalipong|lipong|nalipong|malipong|gikalipong|galipong|motion sickness)\b", text):
            groups.append({"vertigo"})
        if re.search(r"\b(kabuhi|gikabuhi|ginakabuhi|kabuhion|acid|heartburn|gerd|esophagitis|gastritis|hyperacid|sikmura|sinisikmura|bloated|kabag|gas)\b", text):
            groups.append({"acid_kabuhi"})
        if re.search(r"\b(stomach\s*cramp|stomach\s*ache|stomachache|stomach\s*pain|abdominal\s*cramp|abdominal\s*pain|tummy\s*ache|tiyan|hilab|spasm|colic)\b", text):
            groups.append({"stomach_cramp"})
        if re.search(r"\b(sore throat|tonsill|strep|laryngitis|tutunlan|lalamunan|swallow|lunok)\b", text):
            groups.append({"sore_throat"})
        has_dry_c = bool(re.search(r"\b(dry cough|tuyo.*ubo|uga.*ubo|tickly cough|hacking cough)\b", text))
        has_wet_c = bool(re.search(r"\b(phlegm|plema|sputum|wet cough|chesty|productive cough|bronchitis)\b", text))
        if has_dry_c and has_wet_c:
            groups.append({"dry_cough", "wet_cough"})
        elif has_dry_c:
            groups.append({"dry_cough"})
        elif has_wet_c:
            groups.append({"wet_cough"})
        elif re.search(r"\b(cough|ubo|giubo|nag-ubo|inuubo)\b", text):
            groups.append({"wet_cough", "dry_cough"})
        if re.search(r"\b(cold|colds|sipon|sinisipon|sip-on|gisip-on|runny nose|stuffy|congestion|sinus|sneez|bahing)\b", text):
            groups.append({"colds"})
        if re.search(r"\b(allergy|allergic|rash|hives|itch|katol|kati|nangangati|pantal|eczema|dermatitis|insect bite)\b", text):
            groups.append({"allergy"})
        if re.search(r"\b(tooth|ngipin|ngipon|dental|bagang|gums)\b", text):
            groups.append({"toothache"})
        if re.search(r"\b(menstrual|regla|dysmenorrhea|puson|period cramp)\b", text):
            groups.append({"menstrual"})
        if re.search(r"\b(wound|cut|scrape|sugat|nasugatan|samad|nasamad|hiwa|gasgas|burn|napaso)\b", text):
            groups.append({"wound"})
        if re.search(r"\b(muscle|joint|back pain|likod|bukobuko|neck|leeg|liog|shoulder|sprain|strain|panuhot|piang|pilay|foot|leg|knee|gout|arthritis)\b", text):
            groups.append({"body_pain"})
        if re.search(r"\b(headache|migraine|labad|sakit.*ulo|masakit.*ulo|head\s+pain|head\s+hurts)\b", text):
            groups.append({"headache"})
        if re.search(r"\b(insomnia|sleepless|can't sleep|cant sleep|cannot sleep|trouble sleeping|dili katulog|diko katulog|hindi makatulog|lisod matulog|lisod katulog)\b", text):
            groups.append({"insomnia"})
        if re.search(r"\b(fever|hilanat|gihilantan|hilantan|lagnat|nilalagnat|chills|flu|influenza|dengue)\b", text):
            groups.append({"fever"})
        return groups

    cat_groups = _extract_cat_groups(sym_t)
    pred_clean = (predicted_disease or "").strip()
    if not cat_groups and pred_clean and pred_clean.lower() not in {"unknown/general symptom", "unknown", "none"}:
        cat_groups = _extract_cat_groups(pred_clean.lower())

    if not cat_groups:
        return ""

    target_age = "pediatric" if is_pediatric else "adult"
    hist_lower = (history_text or "").lower()
    cat_set = set().union(*cat_groups)
    iconic_priority = {
        "biogesic", "tempra", "calpol", "saridon", "medicol", "advil", "alaxan", "flanax",
        "skelan", "dolfenal", "solmux", "ascof", "mucosolvan", "robitussin", "sinecod",
        "neozep", "bioflu", "decolgen", "sinutab", "symdex", "disudrin", "alnix", "virlix",
        "allerta", "claritin", "benadryl", "allerkid", "kremil", "gaviscon", "maalox",
        "diatabs", "imodium", "hydrite", "pedialyte", "buscopan", "bonamine", "senokot", "dulcolax",
        "strepsils", "dequadin", "difflam", "bactidol", "daktarin", "betadine", "canesten",
        "calmoseptine", "caladryl", "salonpas", "voltaren", "eye mo", "tears naturale",
        "dolan", "restime", "nin jiom", "vicks", "plemex", "loviscol",
        "erceflora", "tuseran", "rexidol", "panadol", "midol", "katinko", "efficascent",
        "omega pain", "white flower", "nasatapp", "katialis", "bioderm", "fungisol",
        "c-lium", "visine", "sleepwell", "sleepasil", "myracof", "muconase", "drixine",
    }

    # Build sorted candidate buckets per matched symptom group so multi-symptom complaints get balanced OTC coverage
    group_buckets: list[list[dict]] = []
    for g in cat_groups:
        g_cands = []
        for item in _PH_FDA_OTC_ITEMS:
            if item["age_group"] != target_age:
                continue
            if not (item["cats"] & g):
                continue
            # STRICT HYDRITE/ORS GUARD: NEVER surface ORS unless diarrhea/vomiting/dehydration matched
            if item["active_group"] == "ors" and "diarrhea" not in cat_set:
                continue
            if is_maternal and not item["pregnancy_safe"]:
                continue
            if has_htn and not item["hypertension_safe"]:
                continue

            # Prioritize iconic PH household brands first; demote brands already recommended in recent history
            brand_l = item["brand"].lower()
            brand_root = brand_l.split()[0] if brand_l else ""
            is_iconic = 0 if any(ib in brand_l for ib in iconic_priority) else 1
            recently_used = 1 if (brand_root and len(brand_root) >= 4 and brand_root in hist_lower) else 0
            g_cands.append((recently_used, is_iconic, item["brand"], item))
        g_cands.sort(key=lambda x: (x[0], x[1], x[2]))
        if g_cands:
            group_buckets.append([x[3] for x in g_cands])

    # Round-robin pick up to 5 diverse options across matched symptom groups & distinct active_groups
    picked: list[dict] = []
    used_groups: set[str] = set()
    used_brands: set[str] = set()

    # Pass 1: Round-robin preferring distinct active_groups across every matched symptom group
    while len(picked) < 5:
        added_any = False
        for bucket in group_buckets:
            if len(picked) >= 5:
                break
            for it in bucket:
                b_key = it["brand"].lower()
                if b_key in used_brands:
                    continue
                if it["active_group"] in used_groups and len(picked) < 4:
                    continue
                picked.append(it)
                used_groups.add(it["active_group"])
                used_brands.add(b_key)
                added_any = True
                break
        if not added_any:
            break

    # Pass 2: Fill remaining slots round-robin so each matching dataset entry can be visible in the cards.
    while len(picked) < 5:
        added_any = False
        for bucket in group_buckets:
            if len(picked) >= 5:
                break
            for it in bucket:
                b_key = it["brand"].lower()
                if b_key in used_brands:
                    continue
                picked.append(it)
                used_brands.add(b_key)
                added_any = True
                break
        if not added_any:
            break

    if not picked:
        return ""

    lines = [
        f"     * VERIFIED PH FDA OTC OPTIONS FOR THIS SYMPTOM ({target_age.upper()}, FDA CPR Registry):"
    ]
    for it in picked:
        gen_clean = it["generic"][:52] + ("..." if len(it["generic"]) > 52 else "")
        str_clean = it["strength"][:32] + ("..." if len(it["strength"]) > 32 else "")
        strength_part = f" {str_clean}" if str_clean else ""
        form_part = f" [{it['form'][:28]}]" if it["form"] else ""
        lines.append(
            f"       - {it['brand']} ({gen_clean}{strength_part}){form_part} [FDA Reg: {it['reg']}] — {it['hint']}"
        )
    return "\n".join(lines)


def _append_verified_otc_dataset_matches(
    data: dict,
    symptoms_text: str,
    predicted_disease: str,
    profile: Optional[dict],
    history_text: str,
) -> None:
    """Put the selected CSV matches into the response cards so the dataset is visible in the app."""
    if data.get("triage_tier") == "RED" or data.get("is_auto_red_emergency"):
        return
    recs = data.get("recommendations")
    if not isinstance(recs, dict) or not isinstance(recs.get("otc_medications"), list):
        return

    prompt_block = _select_ph_fda_otc_prompt_block(
        symptoms_text,
        predicted_disease=predicted_disease,
        profile=profile,
        history_text=history_text,
    )
    existing = " ".join(str(item).lower() for item in recs["otc_medications"])
    for line in prompt_block.splitlines():
        line = line.strip()
        if not line.startswith("-"):
            continue
        entry = line[1:].strip()
        brand = entry.split(" (", 1)[0].strip()
        if brand and brand.lower() not in existing:
            recs["otc_medications"].append(f"{entry} [Verified dataset match]")
            existing = f"{existing} {brand.lower()}"

    # Keep the newly added catalog rows visible when another same-category brand fills the five-item limit.
    added_row_patterns = {
        "DR-XY35419": r"dry\s*eye|sore\s*eyes|red\s*eye|itchy\s*eye",
        "DR-XY42393": r"constipat|makalibang|lisod.*kalibang|hard\s*stool|tibi",
        "DR-XY34641": r"body\s*pain|headache|labad|sakit.*ulo|sakit.*lawas|fever|hilanat|menstrual|regla|tooth|ngipin|kalamnan",
        "DR-XY41760": r"body\s*pain|headache|labad|sakit.*ulo|sakit.*lawas|fever|hilanat|menstrual|regla|tooth|ngipin|kalamnan",
        "DR-XY35582": r"kabuhi|acid|heartburn|gerd|gastritis|hyperacid|sikmura|kabag",
        "DR-XY46608": r"sore\s*throat|tutunlan|lalamunan|singaw|mouth\s*sore",
        "DR-4619": r"allergy|allergic|rash|hives|itch|katol|kati|pantal|eczema",
        "DR-XY48384": r"kabuhi|acid|heartburn|gerd|gastritis|sikmura|stomach\s*cramp|tiyan|hilab",
        "DVR-7410": r"cold|colds|sipon|sip-on|sinisipon|runny\s*nose|stuffy|congestion|sinus|sneez|bahing",
    }
    if "(PEDIATRIC," in prompt_block:
        target_age = "PEDIATRIC"
    else:
        age_text = str((profile or {}).get("age", "")).lower()
        dependent = str((profile or {}).get("relationship", "")).lower()
        is_pediatric = any(word in dependent for word in ("child", "baby", "infant", "toddler", "kid"))
        is_pediatric = is_pediatric or "month" in age_text or "mo" in age_text
        age_match = re.search(r"\b(\d+)\b", age_text)
        if age_match:
            is_pediatric = is_pediatric or int(age_match.group(1)) < 12
        target_age = "PEDIATRIC" if is_pediatric else "ADULT"
    normalized_text = _normalize_clinical_typos(symptoms_text)
    for item in _PH_FDA_OTC_ITEMS:
        pattern = added_row_patterns.get(item["reg"])
        if not pattern or item["age_group"].upper() != target_age:
            continue
        if not re.search(pattern, normalized_text):
            continue
        if item["pregnancy_safe"] is False and re.search(r"pregnant|buntis|mabdos|breastfeeding|nagpapasuso", normalized_text):
            continue
        if item["hypertension_safe"] is False and re.search(r"hypertension|high blood|altapresyon|\bbp\b", normalized_text):
            continue
        if item["brand"].lower() in existing:
            continue
        generic = item["generic"][:52] + ("..." if len(item["generic"]) > 52 else "")
        strength = item["strength"][:32] + ("..." if len(item["strength"]) > 32 else "")
        strength_part = f" {strength}" if strength else ""
        form_part = f" [{item['form'][:28]}]" if item["form"] else ""
        entry = f"{item['brand']} ({generic}{strength_part}){form_part} [FDA Reg: {item['reg']}] — {item['hint']}"
        recs["otc_medications"].append(f"{entry} [Verified dataset match]")
        existing = f"{existing} {item['brand'].lower()}"

def extract_symptom_features(text: str):
    raw_l = (text or "").lower()
    norm_l = _normalize_clinical_typos(text)
    t = f"{raw_l} {norm_l}" if norm_l and norm_l != raw_l else raw_l
    if _PH_SYMPTOM_LEXICON:
        extras = [mapped for term, mapped in _PH_SYMPTOM_LEXICON if term in t]
        if extras:
            t = t + " " + " ".join(extras)
    features = [1 if sym in t else 0 for sym in SYMPTOMS]
    return np.array([features])


def predict_disease_with_confidence(features) -> tuple[str, str]:
    """
    Runs the Random Forest model with probability confidence gating.
    Returns (gated_disease_label, prompt_hint_text).
    Prevents low-confidence 1-2 symptom ML guesses (e.g., 2% 'Strep Throat' or 8% 'Gastritis')
    from misleading Gemini or contaminating OTC formulary selection.
    """
    low_conf_hint = (
        "Unknown/General Symptom (Low ML confidence — too few or overlapping symptoms for single-disease lock; "
        "base your clinical assessment strictly on the patient's exact reported symptoms and follow-up answers.)"
    )
    if features is None or len(features) == 0:
        return "Unknown/General Symptom", low_conf_hint

    n_active = int(sum(features[0]))
    if n_active < 2:
        return "Unknown/General Symptom", low_conf_hint

    model = ml_model
    expected_n = getattr(model, "n_features_in_", None)
    if expected_n is not None and features.shape[1] != expected_n:
        return "Unknown/General Symptom", low_conf_hint

    try:
        if hasattr(model, "predict_proba") and hasattr(model, "classes_"):
            probs = model.predict_proba(features)[0]
            top_indices = np.argsort(probs)[::-1]
            top1_idx = int(top_indices[0])
            top1_label = str(model.classes_[top1_idx])
            top1_prob = float(probs[top1_idx])
            top2_prob = float(probs[int(top_indices[1])]) if len(top_indices) > 1 else 0.0

            # Require meaningful confidence (>=11%) AND clear separation over runner-up (1.35x) or strong >=25%
            if top1_prob >= 0.11 and (top1_prob >= 0.25 or top1_prob >= top2_prob * 1.35):
                top_candidates = [
                    f"{model.classes_[int(i)]} {int(round(float(probs[int(i)]) * 100))}%"
                    for i in top_indices[:3]
                    if float(probs[int(i)]) >= 0.05
                ]
                cand_str = ", ".join(top_candidates) if top_candidates else f"{top1_label} {int(round(top1_prob * 100))}%"
                hint = (
                    f"{top1_label} (ML Confidence: {int(round(top1_prob * 100))}%; "
                    f"Top candidates: {cand_str} — verify against the patient's exact reported symptoms and follow-up answers)"
                )
                return top1_label, hint
            return "Unknown/General Symptom", low_conf_hint
    except Exception as e:
        print(f"[ML Engine] Confidence check fallback: {e}")

    return "Unknown/General Symptom", low_conf_hint

TAGALOG_WORDS = {
    'ay', 'dahil', 'kasi', 'hindi', 'meron', 'mayroon',
    'nito', 'dito', 'niyan', 'diyan', 'noon', 'doon', 'nandoon', 'nandito',
    'ano', 'sino', 'bakit', 'paano', 'kailan', 'nasaan', 'saan', 'alin',
    'opo', 'po', 'naman', 'talaga', 'sobra', 'sobrang',
    'masakit', 'sumasakit', 'kumikirot', 'lagnat', 'nilalagnat', 'inuubo',
    'sinisipon', 'nahihilo', 'hilo', 'gamot', 'uminom', 'inumin', 'pakiramdam',
    'maramdaman', 'leeg', 'likod', 'dibdib', 'katawan', 'bata',
    'matanda', 'buntis', 'baka', 'kailangan', 'maaari',
    'subalit', 'ngunit', 'tatae', 'pagduduwal', 'nagsusuka',
    'pababa', 'pataas', 'araw', 'gabi', 'kahapon', 'ngayon', 'bukas', 'simula',
    'aking', 'kanyang', 'aming', 'iyong', 'nilang', 'rin', 'din', 'sakin',
    'namamaga', 'lumala', 'nararamdaman', 'sumunod', 'sinunod', 'pagkatapos',
    'maligo', 'pahinga', 'nagpahinga', 'maayos', 'medyo', 'ganun', 'ganon'
}

BISAYA_WORDS = {
    'unsa', 'unsay', 'ngano', 'kanus-a', 'diin', 'asa', 'giunsa', 'pila', 'tagpila', 'kinsa',
    'naa', 'naay', 'aduna', 'dili', 'ayaw', 'walay', 'nako', 'nakog', 'kog', 'nimo', 'niya', 'namo',
    'nila', 'akoa', 'akong', 'imoha', 'imong', 'iyaha', 'iyang', 'amoa',
    'among', 'inyoha', 'ilaha', 'ilang', 'kini', 'kani', 'niini', 'niana',
    'kadto', 'dinhi', 'diri', 'diha', 'didto', 'kaayo', 'gyud', 'jud', 'pud', 'pod',
    'sad', 'bitaw', 'lagi', 'intawon', 'hilanat', 'gihilantan', 'hilantan', 'giubo',
    'kahuot', 'hangak', 'kasukaon', 'kalibanga', 'panuhot', 'tul-an', 'liog', 'bukobuko',
    'tiil', 'hawak', 'labad', 'pamati', 'gibati', 'karon', 'kagahapon', 'gahapon', 'kagabii', 'ganina',
    'kabuhi', 'gikabuhi', 'kabuhion', 'ginakabuhi',
    'ugma', 'motumar', 'tambal', 'tambalan', 'mainom', 'paimna', 'niinom', 'nakainom',
    'nagsugod', 'sugod', 'tungod', 'apan', 'lami', 'hilabihan', 'daghang', 'panahon', 'buhat', 'buhaton', 'kulang',
    'gaw', 'unya', 'ug', 'og', 'kay', 'sako', 'alsa', 'bug-at', 'gamay', 'gihapon',
    'maayo', 'maulian', 'nagpahulay', 'pahulay', 'nihubag', 'hubag', 'nisamot', 'niubos', 'nibutan',
    'sunda', 'nasunod', 'gisunod', 'nya', 'dayon', 'tudlo', 'dughan', 'tutunlan', 'kamot',
    'nalang', 'ra', 'ngipon', 'palihug', 'bag-o', 'bisan', 'paminaw',
    'samad', 'nasamad', 'nasamaran', 'napaso', 'bun-og', 'nabun-og', 'gipaak', 'pinaakan', 'garas', 'nagdugo'
}

ENGLISH_WORDS = {
    'the', 'be', 'to', 'of', 'and', 'a', 'in', 'that', 'have', 'has', 'had', 'i', 'it',
    'for', 'not', 'on', 'with', 'he', 'as', 'you', 'do', 'does', 'did', 'at', 'this',
    'but', 'his', 'by', 'from', 'they', 'we', 'say', 'her', 'she', 'or', 'an', 'will',
    'my', 'one', 'all', 'would', 'there', 'their', 'what', 'so', 'up', 'out', 'if',
    'about', 'who', 'get', 'which', 'go', 'me', 'when', 'make', 'can', 'cannot', 'cant',
    'like', 'time', 'no', 'yes', 'just', 'him', 'know', 'take', 'taking', 'took', 'people', 'into',
    'year', 'your', 'good', 'some', 'could', 'them', 'see', 'other', 'than', 'then',
    'now', 'look', 'only', 'come', 'its', 'over', 'think', 'also', 'back', 'after',
    'use', 'two', 'how', 'our', 'work', 'first', 'well', 'way', 'even', 'new', 'want',
    'because', 'any', 'these', 'give', 'day', 'days', 'most', 'us', 'feel', 'feeling',
    'felt', 'fever', 'feverish', 'cough', 'coughing', 'cold', 'colds', 'headache',
    'throat', 'sore', 'pain', 'stomach', 'ache', 'aches', 'started', 'today', 'yesterday',
    'scale', 'severe', 'severity', 'breathing', 'breathe', 'nose', 'nasal', 'congestion',
    'experience', 'experiencing', 'symptoms', 'symptom', 'medicine', 'meds', 'pill', 'pills',
    'body', 'head', 'chest', 'arm', 'leg', 'wrist', 'hand', 'hours', 'sleep', 'swollen', 'rash', 'vomit',
    'vomiting', 'nausea', 'dizzy', 'dizziness', 'diarrhea', 'flu', 'sick', 'doctor', 'doc',
    'questions', 'question', 'answers', 'answer', 'such', 'difficulty', 'hard', 'relief',
    'followed', 'follow', 'stopped', 'stop', 'lifting', 'lift', 'weight', 'weights',
    'better', 'worse', 'worsening', 'improving', 'improved', 'still', 'didnt', "didn't",
    'rest', 'resting', 'shower', 'exercise', 'should', 'okay'
}

def _detect_single_text_language(text: str) -> Optional[str]:
    tokens = re.findall(r"[a-zA-Z'-]+", (text or "").lower())
    if not tokens:
        return None

    en_matches = sum(1 for w in tokens if w in ENGLISH_WORDS)
    tl_matches = sum(1 for w in tokens if w in TAGALOG_WORDS)
    ceb_matches = sum(1 for w in tokens if w in BISAYA_WORDS)

    if en_matches == 0 and tl_matches == 0 and ceb_matches == 0:
        return None

    # Strong Bisaya / Tagalog check even when mixed with a few English loanwords (e.g. "wala sako nag lift kg weight")
    if ceb_matches > tl_matches and ceb_matches >= 1:
        if en_matches >= 2 and en_matches >= ceb_matches * 0.6:
            return "Bisaya-English mix"
        return "Bisaya"

    if tl_matches > ceb_matches and tl_matches >= 1:
        if en_matches >= 2 and en_matches >= tl_matches * 0.6:
            return "Taglish"
        return "Tagalog"

    if en_matches >= 1 and en_matches > tl_matches and en_matches > ceb_matches:
        return "English"

    if ceb_matches > 0:
        return "Bisaya"
    if tl_matches > 0:
        return "Tagalog"
    return None


def detect_user_language(
    text: str,
    chat_history: Optional[list] = None,
    recent_dialogue: Optional[list] = None,
) -> str:
    direct = _detect_single_text_language(text)

    # Check if the current message is ultra-short or ambiguous (e.g. "hello", "ok", "wala", "oo", "yes")
    # If so, inherit the established language from recent user messages in the conversation thread
    clean_tokens = re.findall(r"[a-zA-Z'-]+", (text or "").lower())
    is_ambiguous_short = (
        direct is None
        or (len(clean_tokens) <= 2 and all(w in {"hello", "hi", "hey", "ok", "okay", "oo", "wala", "yes", "no", "sige", "thanks", "thank", "you", "po"} for w in clean_tokens))
    )

    if not is_ambiguous_short and direct is not None:
        return direct

    # Scan recent user messages (most recent first) to preserve conversation language continuity
    candidate_texts: list[str] = []
    if recent_dialogue:
        for turn in reversed(recent_dialogue):
            if isinstance(turn, dict) and turn.get("role") == "user" and turn.get("text"):
                candidate_texts.append(str(turn["text"]))
    if chat_history:
        for h in reversed(chat_history):
            if h and str(h).strip():
                candidate_texts.append(str(h))

    for prev_msg in candidate_texts:
        prev_lang = _detect_single_text_language(prev_msg)
        if prev_lang:
            return prev_lang

    return direct or "English"

def sanitize_display_name(raw_name: str) -> str:
    """Cleans raw usernames and removes email domains so users are called by their clean display name."""
    if not raw_name:
        return ""
    name = str(raw_name).strip()
    if "@" in name:
        prefix = name.split("@")[0].strip()
        # Replace dots/underscores/hyphens with spaces for email prefixes like john.doe
        clean_prefix = re.sub(r'[._+\-]+', ' ', prefix).strip()
        return clean_prefix.title() if clean_prefix else prefix
    if name.lower() in ["unknown", "user", "patient", "none", "n/a", "null"]:
        return ""
    return name

def check_social_greeting_or_gratitude(
    text: str, 
    user_name: str = "", 
    recent_symptom: str = "",
    is_dependent: bool = False,
    dependent_name: str = "",
    dependent_rel: str = "",
    recent_is_offline: bool = False
) -> tuple[bool, str, str]:
    """
    Returns (is_social, category, response_text).
    category is 'greeting', 'gratitude', or 'closure'.
    """
    if not text:
        return False, "", ""
    t = text.strip().lower()

    # Symptom triggers in English, Tagalog, and Bisaya.
    # If the user says "hello, my stomach hurts", it is NOT a pure greeting.
    symptom_triggers = [
        # English
        "pain", "hurt", "hurts", "hurting", "sore", "ache", "aching", "fever", "feverish",
        "cough", "coughing", "cold", "colds", "headache", "migraine", "dizzy", "dizziness",
        "vertigo", "spinning", "vomit", "vomiting", "nausea", "nauseous", "stomach", "tummy",
        "belly", "diarrhea", "throat", "phlegm", "mucus", "congestion", "sneezing", "chest",
        "breath", "breathing", "rash", "itch", "itching", "swelling", "swollen", "fatigue",
        "tired", "weakness", "chills", "cramp", "cramps", "burn", "burning", "bleed", "bleeding",
        "infection", "allergy", "allergic", "sick", "ill", "sprain", "wound",
        # Tagalog
        "masakit", "sumasakit", "kumikirot", "kirot", "hapdi", "mahapdi", "lagnat", "nilalagnat",
        "mainit", "ubo", "inuubo", "sipon", "sinisipon", "plema", "hilo", "nahihilo", "tiyan",
        "sikmura", "sinisikmura", "kalamnan", "kasukasuan", "nagtatae", "tatae", "suka", "nagsusuka",
        "naduduwal", "duwal", "lalamunan", "ngipin", "leeg", "likod", "ulo", "dibdib", "kati",
        "nangangati", "pamamaga", "namamaga", "pantal", "singaw", "hingal", "hapo",
        # Bisaya
        "sakit", "labad", "hilanat", "hilantan", "giubo", "sip-on", "kalipong", "lipong",
        "kasukaon", "kalibanga", "tiil", "liog", "bukobuko", "hawak", "panuhot", "hangak",
        "kabuhi", "gikabuhi", "kabuhion", "ginakabuhi", "pitik-pitik", "nalipasan",
        "samad", "nasamad", "nasamaran", "sugat", "nasugatan", "napaso", "bun-og", "nabun-og",
        "gipaak", "pinaakan", "nagdugo", "nakuyapan", "gikuyapan", "kuyapan", "makuyapan",
        "nahimatay", "himatay", "faint", "fainted", "fainting", "unconscious", "hubak", "hika",
        "tutunlan", "dalunggan"
    ]
    for sym in symptom_triggers:
        if re.search(r'\b' + re.escape(sym) + r'\b', t):
            return False, "", ""

    clean = re.sub(r'[^a-zA-Z\s]', '', t).strip()
    words = clean.split()

    # 1. Greetings
    greetings = {
        "hello", "hi", "hey", "kamusta", "kumusta", "musta", "magandang umaga",
        "magandang araw", "magandang hapon", "magandang gabi", "good morning",
        "good afternoon", "good evening", "good day", "greetings", "yo", "yow", "yoo", "yooo", "sup",
        "wassup", "whats up", "what's up", "hello po", "hi po", "kamusta po", "kumusta po", "hello doc", "hi doc",
        "how are you", "how are you doing", "hello assistant", "good day po", "hola"
    }
    if clean in greetings or t in greetings or (len(words) <= 3 and any(w in ["hello", "hi", "hey", "kamusta", "kumusta"] for w in words)):
        if is_dependent and dependent_name:
            if recent_symptom:
                if recent_is_offline:
                    reply = (
                        f"Hello! Kamusta na po ang lagay ni {dependent_name}? "
                        f"Napansin ko na habang offline kayo kanina, nag-check kayo para sa kanyang **{recent_symptom}** — kamusta na po ang kanyang pakiramdam ngayon? "
                        f"Gusto po ba ninyo ng buong online AI assessment para dito, o may bago po ba kayong napapansing sintomas sa kanya?"
                    )
                else:
                    reply = (
                        f"Hello! Kamusta na po ang lagay ni {dependent_name}? "
                        f"Napansin ko ang inyong huling konsultasyon tungkol sa kanyang **{recent_symptom}** — kamusta na po ang kanyang pakiramdam ngayon? "
                        f"Bumaba na ba ang kanyang lagnat o karamdaman, o may bago po ba kayong napapansing sintomas sa kanya?"
                    )
            else:
                reply = (
                    f"Hello! Kumusta na po ang lagay ni {dependent_name}? "
                    f"Nandito ako upang tumulong sa pangangalaga sa kanyang kalusugan. "
                    f"May mga sintomas po ba siyang nararamdaman o kailangan ninyo ng tulong ngayon?"
                )
            return True, "greeting", reply

        clean_name = sanitize_display_name(user_name)
        name_str = f", {clean_name}" if clean_name else ""
        if recent_symptom:
            if recent_is_offline:
                reply = (
                    f"Hello{name_str}! I'm SymptoAid, your personal health assistant. "
                    f"I noticed that while you were offline earlier, you checked for **{recent_symptom}** — how are you feeling now? "
                    "Would you like a full online AI assessment for it, or are there any other symptoms you'd like to share today?"
                )
            else:
                reply = (
                    f"Hello{name_str}! I'm SymptoAid, your personal health assistant. "
                    f"I noticed your recent check-in regarding **{recent_symptom}** — are you feeling any better now? "
                    "How is it feeling, or are there any other health concerns you'd like to share today?"
                )
        else:
            reply = (
                f"Hello{name_str}! I'm SymptoAid, your personal health assistant. "
                "How are you feeling today? Please let me know any symptoms or health concerns you are experiencing."
            )
        return True, "greeting", reply

    # 2. Gratitude
    gratitude = {
        "thank you", "thanks", "salamat", "salamat po", "thank you po", "thanks po",
        "maraming salamat", "maraming salamat po", "daghang salamat", "thank you so much",
        "thanks a lot", "ty", "salamat doc", "thank you doc"
    }
    if clean in gratitude or (len(words) <= 4 and any(w in ["thanks", "thank", "salamat"] for w in words)):
        if is_dependent and dependent_name:
            reply = (
                f"Walang anuman po! Alagaan po nating mabuti si {dependent_name}. "
                f"Siguruhing nakakapagpahinga siya nang maayos at napapainom ng sapat na tubig o likido. "
                f"Kung may bago po kayong mapansin sa kanyang kalagayan o hindi bumababa ang lagnat/sintomas, kumonsulta agad sa pediatrician."
            )
        else:
            reply = (
                "You're very welcome! Please take good care of yourself, get plenty of rest, "
                "and stay well hydrated. If your symptoms change or worsen, feel free to reach out anytime or consult a doctor."
            )
        return True, "gratitude", reply

    # 3. Closure
    closure = {
        "bye", "goodbye", "paalam", "bye bye", "see you", "ingat", "take care",
        "bye po", "goodbye po", "paalam po", "see you po", "ingat po", "take care po"
    }
    if clean in closure or (len(words) <= 3 and any(w in ["bye", "goodbye", "paalam", "ingat"] for w in words)):
        if is_dependent and dependent_name:
            reply = (
                f"Maraming salamat! Ingatan po ninyo si {dependent_name}. "
                f"Bantayan po ang kanyang temperatura at ginhawa. Magpagaling sana siya agad!"
            )
        else:
            reply = (
                "Take care and stay safe! If you need any more health guidance or symptom checks, "
                "SymptoAid is always here for you."
            )
        return True, "closure", reply

    return False, "", ""

def _generate_default_intake_questions(symptoms_text: str, predicted_disease: str = "") -> list:
    """Generates 2 to 3 clinically targeted intake questions tailored to the root causes of the specific symptom."""
    def _match_intake_flags(t: str) -> dict[str, bool]:
        return {
            "is_digestive": bool(re.search(r'\b(vomit|vomiting|suka|nagsuka|nagsusuka|kasukaon|lbm|diarrhea|kalibanga|nagkalibanga|gikalibanga|nagkalibang|nagtatae|tatae|nausea|sikmura|sinisikmura|stomach|tiyan|acid|heartburn|bloated|food poison)\b', t)),
            "is_foot_leg": bool(re.search(r'\b(foot|feet|paa|tiil|leg|binti|heel|ankle|knee|tuhod|walk|walking|standing|lakad|sore foot)\b', t)),
            "is_back_neck": bool(re.search(r'\b(back|likod|bukobuko|neck|leeg|liog|shoulder|balikat|sprain|muscle|kalamnan|stiff)\b', t)),
            "is_headache": bool(re.search(r'\b(headache|migraine|ulo|labad|head pain|head hurts)\b', t)),
            "is_fever": bool(re.search(r'\b(fever|lagnat|nilalagnat|hilanat|gihilantan|hilantan|mainit|chills|giniginaw)\b', t)),
            "is_cough": bool(re.search(r'\b(cough|ubo|giubo|nag-ubo|inuubo|plema|phlegm|cold|colds|sipon|sinisipon|sip-on|gisip-on)\b', t)),
            "is_throat": bool(re.search(r'\b(throat|lalamunan|tutunlan|swallow|lunok|tonsil|tonsils|tonsillitis|namamaos|husky voice|sore throat)\b', t)),
            "is_chest": bool(re.search(r'\b(chest|dibdib|dughan|heart|palpitation|palpitations|tightness|tibok|paninikip|shortness of breath|hingal|hangak)\b', t)),
            "is_tooth": bool(re.search(r'\b(tooth|teeth|ngipin|ngipon|toothache|pangingilo|ngilo|gums|bagang|wisdom)\b', t)),
            "is_eye": bool(re.search(r'\b(eye|eyes|mata|sore eyes|red eye|mutang|muta|glare|nagluluha|blurry vision|malabong paningin)\b', t)),
            "is_ear": bool(re.search(r'\b(ear|ears|tainga|tenga|dalunggan|earache|tulak|swimmer|ear pain|pungot)\b', t)),
            "is_urinary": bool(re.search(r'\b(urinary|urine|ihi|umihi|mangihi|mahapdi ang ihi|hapdi umihi|uti|pantog|balasbas)\b', t)),
            "is_menstrual": bool(re.search(r'\b(period|regla|mens|menstruation|dysmenorrhea|puson|cramp|cramps|dalaw)\b', t)),
            "is_dizzy": bool(re.search(r'\b(dizzy|dizziness|vertigo|spinning|hilo|nahihilo|kalipong|lipong|malipong|nalipong|gikalipong|galipong)\b', t)),
            "is_rash": bool(re.search(r'\b(rash|itch|katol|kati|nangangati|pantal|allergy|allergic|hives)\b', t)),
            "is_animal_bite": bool(re.search(r'\b(animal|bite|bites|bitten|scratch|scratched|scratches|dog|dogs|puppy|puppies|cat|cats|kitten|kittens|aso|kagat ng aso|pusa|kagat ng pusa|kalmot|kinalmot|kinagat|gipaak|pinaakan|gikalmot|iro|iring|rabies|kagat|hayop)\b', t)),
            "is_wound": bool(re.search(r'\b(wound|wounds|cut|cuts|scrape|scrapes|graze|grazes|scratch|laceration|lacerations|puncture|punctured|bleeding|bleed|sugat|hiwa|gasgas|nasugatan|nahiwa|samad|nasamad|nasamaran|garas|nagasgas|nagdugo|pako|rusty|turok)\b', t)),
            "is_kabuhi": bool(re.search(r'\b(kabuhi|gikabuhi|kabuhion|ginakabuhi)\b', t)),
        }

    flags = _match_intake_flags(_normalize_clinical_typos(symptoms_text))
    pred_clean = (predicted_disease or "").strip()
    if not any(flags.values()) and pred_clean and pred_clean.lower() not in {"unknown/general symptom", "unknown", "none"}:
        flags = _match_intake_flags(pred_clean.lower())

    is_digestive = flags["is_digestive"]
    is_foot_leg = flags["is_foot_leg"]
    is_back_neck = flags["is_back_neck"]
    is_headache = flags["is_headache"]
    is_fever = flags["is_fever"]
    is_cough = flags["is_cough"]
    is_throat = flags["is_throat"]
    is_chest = flags["is_chest"]
    is_tooth = flags["is_tooth"]
    is_eye = flags["is_eye"]
    is_ear = flags["is_ear"]
    is_urinary = flags["is_urinary"]
    is_menstrual = flags["is_menstrual"]
    is_dizzy = flags["is_dizzy"]
    is_rash = flags["is_rash"]
    is_animal_bite = flags["is_animal_bite"]
    is_wound = flags["is_wound"]
    is_kabuhi = flags["is_kabuhi"]

    # 0a. Animal bites or scratches
    if is_animal_bite:
        return [
            {
                "id": 1,
                "question_text": "What animal caused it, and when did it happen?",
                "type": "multiple_choice",
                "options": [
                    "Dog or puppy (within 24 hours)",
                    "Cat or kitten (within 24 hours)",
                    "Stray / wild animal (unvaccinated)",
                    "Happened more than 24 hours ago"
                ]
            },
            {
                "id": 2,
                "question_text": "Did the bite or scratch break your skin?",
                "type": "multiple_choice",
                "options": [
                    "Yes, skin is broken and bleeding",
                    "Yes, scratch with minor bleeding / oozing",
                    "Red mark or bruise, skin intact",
                    "Saliva contact on existing open cut"
                ]
            },
            {
                "id": 3,
                "question_text": "Have you washed the wound with soap and running water?",
                "type": "multiple_choice",
                "options": [
                    "Washed immediately with soap & running water for 10-15 mins",
                    "Washed briefly with water only",
                    "Applied alcohol or Betadine only",
                    "Haven't washed or cleaned it yet"
                ]
            },
            {
                "id": 4,
                "question_text": "How severe is your pain from 1-10?",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 0b. Ordinary wounds
    elif is_wound:
        return [
            {
                "id": 1,
                "question_text": "What caused the wound?",
                "type": "multiple_choice",
                "options": [
                    "Clean cut (knife, tool, or glass)",
                    "Scrape or graze (fall on concrete / asphalt)",
                    "Dirty or rusty object (nail / metal)",
                    "Blunt bump or crush injury"
                ]
            },
            {
                "id": 2,
                "question_text": "Where is it, and does it look shallow or deep?",
                "type": "multiple_choice",
                "options": [
                    "Shallow surface scrape or scratch",
                    "Minor cut on hand, arm, or leg",
                    "Deep gaping cut (flesh/fat visible)",
                    "Puncture wound from sharp object"
                ]
            },
            {
                "id": 3,
                "question_text": "Is it still bleeding, or do you have numbness or difficulty moving the area?",
                "type": "multiple_choice",
                "options": [
                    "Bleeding has stopped with pressure",
                    "Still bleeding after 5-10 mins of firm pressure",
                    "Numbness, tingling, or hard to move joint",
                    "Minor oozing, no numbness"
                ]
            },
            {
                "id": 4,
                "question_text": "How severe is your pain from 1-10?",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 0c. Kabuhi / Epigastric Flutter / Fasting Gastritis vs Acid Reflux
    elif is_kabuhi:
        return [
            {
                "id": 1,
                "question_text": "What do you think triggered this kabuhi feeling?",
                "type": "multiple_choice",
                "options": [
                    "Skipped meal / empty stomach (nalipasan og kaon)",
                    "Drank too much coffee or caffeine on an empty stomach",
                    "Ate a heavy, oily, or spicy meal recently",
                    "Sudden nervousness, stress, or panic (kaba-kaba)"
                ]
            },
            {
                "id": 2,
                "question_text": "What specific sensations are you experiencing in your stomach or body?",
                "type": "multiple_choice",
                "options": [
                    "Pulsating or fluttering in upper stomach ('pitik-pitik')",
                    "Cold sweats, trembling hands/knees, or feeling faint (luya / panugnaw)",
                    "Burning stomach acid rising to chest (heartburn)",
                    "Gas bloating / stomach churning"
                ]
            },
            {
                "id": 3,
                "question_text": "Have you eaten or drank anything to relieve it today?",
                "type": "multiple_choice",
                "options": [
                    "Haven't eaten anything yet / empty stomach",
                    "Ate a light snack, biscuit, or warm soup",
                    "Drank warm water or sweet drink",
                    "Only coffee, energy drink, or soda"
                ]
            },
            {
                "id": 4,
                "question_text": "Rate your overall discomfort, flutter, or weakness from 1 to 10",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 1. Digestive / Vomit / LBM / Diarrhea
    elif is_digestive:
        return [
            {
                "id": 1,
                "question_text": "What food or drinks did you consume recently before this started?",
                "type": "multiple_choice",
                "options": ["Street food or outdoor dining", "Seafood, poultry, or dairy", "Leftover or unusual meal", "Home-cooked / standard meal"]
            },
            {
                "id": 2,
                "question_text": "Do you have any accompanying symptoms?",
                "type": "multi_select",
                "options": ["Diarrhea / LBM", "Vomiting", "Fever", "Bloating / gas (kabag)", "None, just stomach pain"]
            },
            {
                "id": 3,
                "question_text": "Are you able to keep water or fluids down without vomiting?",
                "type": "multiple_choice",
                "options": ["Yes, able to drink water/liquids", "Hard to keep liquids down", "Feeling very weak or dehydrated"]
            },
            {
                "id": 4,
                "question_text": "Rate your stomach cramping or discomfort from 1 to 10",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 2. Foot / Leg / Knee / Ankle / Walking pain
    elif is_foot_leg:
        return [
            {
                "id": 1,
                "question_text": "Do you walk, run, or stand for long hours every day?",
                "type": "multiple_choice",
                "options": ["Stand/walk a lot for work or school", "Did intense running or exercise", "Wore tight or unsupportive shoes", "Mostly sitting / sedentary"]
            },
            {
                "id": 2,
                "question_text": "Did you twist, bump, or injure your foot or leg recently?",
                "type": "multiple_choice",
                "options": ["No injury, pain started on its own", "Twisted or sprained ankle/knee", "Direct bump or impact", "Overuse / repetitive strain"]
            },
            {
                "id": 3,
                "question_text": "Do you have any accompanying symptoms?",
                "type": "multi_select",
                "options": ["Swelling", "Numbness / tingling", "Cannot bear weight", "Redness / warmth", "None, just pain"]
            },
            {
                "id": 4,
                "question_text": "Rate your foot/leg pain when walking from 1 to 10",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 3. Back / Neck / Shoulder / Muscle strain
    elif is_back_neck:
        return [
            {
                "id": 1,
                "question_text": "Did you lift heavy objects, sit for long hours, or sleep awkwardly?",
                "type": "multiple_choice",
                "options": ["Heavy lifting or physical labor", "Prolonged desk sitting / computer work", "Awkward sleeping posture / stiff neck", "No obvious physical strain"]
            },
            {
                "id": 2,
                "question_text": "Do you have any accompanying symptoms?",
                "type": "multi_select",
                "options": ["Numbness / tingling", "Stiff neck", "Leg pain (sciatica)", "Muscle spasms", "None, just muscle pain"]
            },
            {
                "id": 3,
                "question_text": "How long have you felt this muscle or back pain?",
                "type": "multiple_choice",
                "options": ["Just started today", "1 to 2 days", "3 or more days (Persistent)", "Recurring chronic flare-up"]
            },
            {
                "id": 4,
                "question_text": "Rate your back or muscle pain from 1 to 10",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 4. Headache / Migraine
    elif is_headache:
        return [
            {
                "id": 1,
                "question_text": "Where is the head pain located and does it throb?",
                "type": "multiple_choice",
                "options": ["One side of head (throbbing)", "Tight band across forehead/temples", "Behind the eyes or base of neck", "All over head / heavy pressure"]
            },
            {
                "id": 2,
                "question_text": "Do you have any accompanying symptoms?",
                "type": "multi_select",
                "options": ["Nausea", "Dizziness", "Light sensitivity", "Fever", "None, just headache"]
            },
            {
                "id": 3,
                "question_text": "Did you experience lack of sleep, high stress, or prolonged screen time?",
                "type": "multiple_choice",
                "options": ["Lack of sleep or fatigue", "Prolonged phone or monitor screen time", "Skipped meals or dehydration", "High stress or anxiety"]
            },
            {
                "id": 4,
                "question_text": "Rate your headache pain from 1 to 10",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 5. Fever / Chills
    elif is_fever:
        return [
            {
                "id": 1,
                "question_text": "What is your measured body temperature (or estimated feeling)?",
                "type": "multiple_choice",
                "options": ["Mild / Warm (37.5°C – 38.0°C)", "Moderate fever (38.1°C – 38.9°C)", "High fever (>39.0°C / Very hot)", "Haven't measured with thermometer"]
            },
            {
                "id": 2,
                "question_text": "Do you have any accompanying symptoms?",
                "type": "multi_select",
                "options": ["Chills", "Body aches", "Cough", "Headache", "None, just fever"]
            },
            {
                "id": 3,
                "question_text": "How many days have you had this fever, or recent mosquito/flood exposure?",
                "type": "multiple_choice",
                "options": ["Just started today (< 24 hours)", "1 to 2 days", "3 or more days (Persistent)", "Frequent mosquito bites or waded in floodwaters"]
            },
            {
                "id": 4,
                "question_text": "Rate your fever discomfort or body weakness from 1 to 10",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 6. Cough / Colds
    elif is_cough:
        return [
            {
                "id": 1,
                "question_text": "Is your cough dry, or does it produce phlegm / mucus?",
                "type": "multiple_choice",
                "options": ["Dry cough (walang plema)", "Wet cough with clear/white phlegm", "Wet cough with thick yellow/green phlegm", "Barking cough or throat tickle"]
            },
            {
                "id": 2,
                "question_text": "Do you have any accompanying symptoms?",
                "type": "multi_select",
                "options": ["Runny nose (sipon)", "Fever", "Sore throat", "Shortness of breath", "None, just cough"]
            },
            {
                "id": 3,
                "question_text": "Have you been exposed to dust, smoke, sudden cold rain, or someone sick?",
                "type": "multiple_choice",
                "options": ["Cold rain or sudden weather change", "Dust, pollution, or cigarette smoke", "Contact with someone who has flu/cough", "None of these"]
            },
            {
                "id": 4,
                "question_text": "Rate the cough severity or chest discomfort from 1 to 10",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 7. Sore Throat / Tonsillitis / Difficulty Swallowing
    elif is_throat:
        return [
            {
                "id": 1,
                "question_text": "Does it hurt when swallowing, and do you see white spots in your throat?",
                "type": "multiple_choice",
                "options": ["Painful when swallowing food/drinks", "Scratchy dry throat from colds/aircon", "Swollen tonsils with white spots", "Hoarse or lost voice"]
            },
            {
                "id": 2,
                "question_text": "Do you have any accompanying symptoms?",
                "type": "multi_select",
                "options": ["Fever", "Cough", "Runny nose (sipon)", "Swollen neck glands", "None, just sore throat"]
            },
            {
                "id": 3,
                "question_text": "Did this start after cold drinks, shouting, or being near someone sick?",
                "type": "multiple_choice",
                "options": ["Drank iced drinks or cold water", "Exposed to someone with flu/colds", "Started after shouting / vocal strain", "No obvious trigger"]
            },
            {
                "id": 4,
                "question_text": "Rate your throat pain or difficulty swallowing from 1 to 10",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 8. Chest Discomfort / Heart Palpitations
    elif is_chest:
        return [
            {
                "id": 1,
                "question_text": "Did the chest discomfort start during physical exertion, heavy meals, or at rest?",
                "type": "multiple_choice",
                "options": ["Started during physical activity/walking", "After a heavy, fatty, or spicy meal (Acid)", "At rest, with fast pounding heartbeat", "Triggered by stress, coffee, or panic"]
            },
            {
                "id": 2,
                "question_text": "Does the pain radiate to your left arm, jaw, neck, or back?",
                "type": "multiple_choice",
                "options": ["Radiates to arm, jaw, or back (Seek ER)", "Sharp pain when taking a deep breath", "Feels like burning/acid in center of chest", "No radiation, just muscle soreness"]
            },
            {
                "id": 3,
                "question_text": "Do you have any accompanying symptoms?",
                "type": "multi_select",
                "options": ["Shortness of breath", "Cold sweating", "Dizziness", "Nausea", "None of these"]
            },
            {
                "id": 4,
                "question_text": "Rate your chest discomfort or pressure from 1 to 10",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 9. Toothache / Dental / Swollen Gums
    elif is_tooth:
        return [
            {
                "id": 1,
                "question_text": "What triggers your tooth pain, and do you have a visible cavity or hole?",
                "type": "multiple_choice",
                "options": ["Triggered by hot, cold, or sweet drinks", "Sharp throbbing when chewing/biting", "Visible dark cavity or broken tooth", "Wisdom tooth area swelling at the back"]
            },
            {
                "id": 2,
                "question_text": "Is there noticeable swelling on your gums, jaw, or cheek?",
                "type": "multiple_choice",
                "options": ["Yes, swollen or bleeding gums", "Swollen cheek or face (Urgent)", "No swelling, pain inside tooth only"]
            },
            {
                "id": 3,
                "question_text": "Do you have any accompanying symptoms?",
                "type": "multi_select",
                "options": ["Fever", "Swollen cheek", "Headache", "Ear pain", "None, just toothache"]
            },
            {
                "id": 4,
                "question_text": "Rate your toothache pain from 1 to 10",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 10. Eye Pain / Redness / Irritation / Sore Eyes
    elif is_eye:
        return [
            {
                "id": 1,
                "question_text": "Do you have crusty/sticky eye discharge, redness, or a gritty feeling?",
                "type": "multiple_choice",
                "options": ["Woke up with sticky/crusty eyelids", "Feels like sand or dirt in the eye", "Red, itchy, and watery (Allergy)", "Eye strain after hours of screen use"]
            },
            {
                "id": 2,
                "question_text": "Are you experiencing blurred vision, light sensitivity, or pain moving your eye?",
                "type": "multiple_choice",
                "options": ["Sensitive to light or blurry vision", "Pain when moving eyes", "Normal vision, just red/irritated"]
            },
            {
                "id": 3,
                "question_text": "Do you have any accompanying symptoms?",
                "type": "multi_select",
                "options": ["Watery / itchy eye", "Blurred vision", "Light sensitivity", "Runny nose", "None of these"]
            },
            {
                "id": 4,
                "question_text": "Rate your eye discomfort from 1 to 10",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 11. Ear Pain / Earache / Discharge
    elif is_ear:
        return [
            {
                "id": 1,
                "question_text": "Did this start after swimming, cleaning with cotton buds, or a recent cold?",
                "type": "multiple_choice",
                "options": ["After swimming or water trapped in ear", "Poked with cotton buds / ear cleaner", "Following a recent cold or runny nose", "Felt sudden popping or ear pressure"]
            },
            {
                "id": 2,
                "question_text": "Do you have fluid draining from the ear, throbbing pain, or muffled hearing?",
                "type": "multiple_choice",
                "options": ["Fluid or pus draining from ear", "Muffled hearing / feeling blocked", "Sharp throbbing pain inside ear", "Itchy outer ear canal"]
            },
            {
                "id": 3,
                "question_text": "Do you have any accompanying symptoms?",
                "type": "multi_select",
                "options": ["Fever", "Dizziness", "Muffled hearing", "Fluid draining", "None, just ear pain"]
            },
            {
                "id": 4,
                "question_text": "Rate your ear pain from 1 to 10",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 12. Urinary / Burning Urination / UTI
    elif is_urinary:
        return [
            {
                "id": 1,
                "question_text": "Do you feel burning/pain when peeing, or an urge to pee frequently?",
                "type": "multiple_choice",
                "options": ["Sharp burning sensation when peeing", "Frequent urge with only little urine", "Cloudy or strong-smelling urine", "Urine looks pink or red (Blood in urine)"]
            },
            {
                "id": 2,
                "question_text": "What does your urine look like, and how is your daily water intake?",
                "type": "multiple_choice",
                "options": ["Dark concentrated yellow / Rarely drink water", "Cloudy or foul-smelling urine", "Pink, tea-colored, or visible blood", "Normal clear urine"]
            },
            {
                "id": 3,
                "question_text": "Do you have any accompanying symptoms?",
                "type": "multi_select",
                "options": ["Lower belly pain (puson)", "Lower back pain", "Fever", "Chills", "None, just burning urine"]
            },
            {
                "id": 4,
                "question_text": "Rate the burning or discomfort when urinating from 1 to 10",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 13. Menstrual Cramps / Dysmenorrhea
    elif is_menstrual:
        return [
            {
                "id": 1,
                "question_text": "Did your period just start, or is it expected within the next few days?",
                "type": "multiple_choice",
                "options": ["Started today or yesterday (Heavy flow)", "Expected in 1-3 days (PMS cramps)", "Mid-cycle / unexpected spotting"]
            },
            {
                "id": 2,
                "question_text": "Are the cramps accompanied by lower back pain, nausea, or diarrhea?",
                "type": "multiple_choice",
                "options": ["Severe cramping radiating to lower back", "With nausea, vomiting, or loose stools", "Tender breasts and bloated abdomen", "Manageable mild lower belly cramps"]
            },
            {
                "id": 3,
                "question_text": "Do you have unusually heavy flow, large clots, or extreme dizziness?",
                "type": "multiple_choice",
                "options": ["Soaking through pads every 1-2 hours", "Passing unusually large blood clots", "Feeling faint or very dizzy", "Normal manageable flow"]
            },
            {
                "id": 4,
                "question_text": "Rate your menstrual cramps from 1 to 10",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 14. Dizziness / Vertigo
    elif is_dizzy:
        return [
            {
                "id": 1,
                "question_text": "Does the dizziness feel like the room is spinning or lightheadedness?",
                "type": "multiple_choice",
                "options": ["Room is spinning around you (vertigo)", "Feeling faint or lightheaded", "Dizzy only when standing up abruptly"]
            },
            {
                "id": 2,
                "question_text": "Do you have any accompanying symptoms?",
                "type": "multi_select",
                "options": ["Nausea", "Cold sweats", "Headache", "Ringing in ears", "None, just dizzy"]
            },
            {
                "id": 3,
                "question_text": "Did you skip meals, lack sleep, or become dehydrated?",
                "type": "multiple_choice",
                "options": ["Skipped meals / low blood sugar", "Lack of water / hot weather dehydration", "Lack of sleep or extreme fatigue", "High blood pressure / anxiety"]
            },
            {
                "id": 4,
                "question_text": "Rate your dizziness severity from 1 to 10",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 15. Rash / Skin Allergy / Itch
    elif is_rash:
        return [
            {
                "id": 1,
                "question_text": "Did you recently eat seafood/nuts, touch new soaps, or get insect bites?",
                "type": "multiple_choice",
                "options": ["Ate seafood, eggs, or nuts", "Used new soap, perfume, or detergent", "Insect bite or outdoor plant exposure", "Started a new medication"]
            },
            {
                "id": 2,
                "question_text": "What does the rash look like and where is it located?",
                "type": "multiple_choice",
                "options": ["Raised red welts / hives (pantal)", "Tiny red itchy bumps (bungang araw)", "Dry, red, peeling skin patches", "Blisters or oozing fluid"]
            },
            {
                "id": 3,
                "question_text": "Do you have any accompanying symptoms?",
                "type": "multi_select",
                "options": ["Lip / face swelling", "Difficulty breathing", "Fever", "Spreading hives", "None, just mild rash"]
            },
            {
                "id": 4,
                "question_text": "Rate the itching or burning sensation from 1 to 10",
                "type": "slider",
                "min": 1,
                "max": 10
            }
        ]

    # 16. General fallback
    return [
        {
            "id": 1,
            "question_text": "How long have you been experiencing this discomfort?",
            "type": "multiple_choice",
            "options": ["Just started today", "1 to 2 days", "3 or more days (Persistent)"]
        },
        {
            "id": 2,
            "question_text": "Do you have any accompanying symptoms?",
            "type": "multi_select",
            "options": ["Fever", "Headache", "Nausea", "Body weakness", "None, just this discomfort"]
        },
        {
            "id": 3,
            "question_text": "Did this start after physical strain, specific food, or stress?",
            "type": "multiple_choice",
            "options": ["Physical strain or heavy activity", "After eating or drinking something", "Lack of sleep or intense stress", "Started suddenly without warning"]
        },
        {
            "id": 4,
            "question_text": "Rate the severity or discomfort from 1 to 10",
            "type": "slider",
            "min": 1,
            "max": 10
        }
    ]

def _sanitize_clarifying_questions(questions: list, symptoms_text: str = "", predicted_disease: str = "") -> list:
    """Ensures clarifying questions match the exact Quick Reply schema required by Flutter."""
    sanitized = []
    for idx, q in enumerate(questions, start=1):
        if not isinstance(q, dict):
            continue

        raw_id = q.get("id")
        try:
            q_id = int(raw_id) if raw_id is not None else idx
        except (ValueError, TypeError):
            q_id = idx

        q_text = str(q.get("question_text") or q.get("question") or f"Question {idx}").strip()
        if not q_text:
            continue

        q_type = str(q.get("type") or "multiple_choice").lower().strip()
        q_lower = q_text.lower()
        if "slider" in q_type or "scale" in q_type:
            q_type = "slider"
        elif "yes" in q_type or "boolean" in q_type or "binary" in q_type:
            q_type = "yes_no"
        elif (
            "multi_select" in q_type
            or "checkbox" in q_type
            or "multiselect" in q_type
            or any(k in q_lower for k in [
                "accompanying symptom",
                "other symptom",
                "associated symptom",
                "select all",
                "iba pang sintomas",
                "ubang sintomas",
            ])
        ):
            q_type = "multi_select"
        else:
            q_type = "multiple_choice"

        entry = {
            "id": q_id,
            "question_text": q_text,
            "type": q_type,
        }

        if q_type == "slider":
            entry["min"] = int(q.get("min", 1))
            entry["max"] = int(q.get("max", 10))
        elif q_type == "yes_no":
            raw_opts = q.get("options")
            if isinstance(raw_opts, list) and raw_opts:
                entry["options"] = [str(o) for o in raw_opts]
            else:
                entry["options"] = ["Yes", "No"]
        else:  # multiple_choice
            raw_opts = q.get("options")
            if isinstance(raw_opts, list) and len(raw_opts) >= 2:
                entry["options"] = [str(o) for o in raw_opts]
            else:
                entry["options"] = ["Just started (< 1 day)", "1 to 2 days", "3 or more days"]

        sanitized.append(entry)

    if len(sanitized) < 2:
        return _generate_default_intake_questions(symptoms_text, predicted_disease)

    return sanitized[:4]

def is_answering_clarifying_questions(
    symptoms_text: str, 
    chat_history: Optional[list] = None, 
    is_explicit_turn_2: Optional[bool] = None,
    skip_questions: Optional[bool] = False,
    recent_dialogue: Optional[list] = None,
) -> bool:
    """Detects whether the patient's message is answering clarifying questions (Turn 2)."""
    # 0. If user specifically requested to skip questions or pressed Quick Reply Submit, immediately treat as Turn 2
    if skip_questions or is_explicit_turn_2 is True:
        return True

    text = (symptoms_text or "").strip()
    text_lower = text.lower()

    # 1. Quick reply format check: contains "?:" or "? :" (the exact pattern produced by Quick Reply buttons in SymptoAid)
    if "?:" in text or "? :" in text:
        return True

    # Check if there are multiple lines where lines resemble Q&A (e.g. "Question: Answer")
    lines = [line.strip() for line in text.split('\n') if line.strip()]
    colon_lines = [l for l in lines if ':' in l and len(l.split(':', 1)[1].strip()) > 0]
    if len(colon_lines) >= 2:
        return True

    # Check if single line is "Question: Answer" format
    if len(lines) == 1 and ':' in lines[0]:
        parts = lines[0].split(':', 1)
        if any(w in parts[0].lower() for w in ['how long', 'rate', 'pain', 'fever', 'experience', 'severity', 'did you', 'what did', 'food', 'walk', '?']):
            return True

    # 1b. Check if the immediately preceding assistant message JUST asked clarifying questions
    # so manual chatbox replies (e.g. "6/10", "since yesterday, no cough", "38.5 C") NEVER loop back to Step 1!
    last_ai_asked_intake = False
    if recent_dialogue:
        for turn in reversed(recent_dialogue):
            if isinstance(turn, dict) and turn.get("role") == "assistant":
                last_ai_txt = str(turn.get("text") or "").lower()
                if any(
                    marker in last_ai_txt
                    for marker in [
                        "quick questions below",
                        "clarifying questions",
                        "questions below",
                        "mga pangutana sa ubos",
                        "katanungan sa ibaba",
                        "answer a few quick",
                        "palihug tubaga kining mga pangutana",
                        "pakisagot ang ilang katanungan",
                    ]
                ):
                    last_ai_asked_intake = True
                break

    survey_patterns = [
        "scale of 1 to 10", "1 to 10", "pain scale", "/10",
        "less than an hour", "more than 3 days", "3 or more days", "1-2 days", "1 to 2 days", "just started",
        "started today", "since yesterday", "days ago", "hours ago",
        "°c", "degrees", "37.", "38.", "39.", "40.",
        "none, just", "wala, ", "wala ra", "walang iba", "just mild", "moderate", "severe",
    ]
    short_answers = {"yes", "no", "oo", "hindi", "meron", "wala", "opo", "hindi po", "yes po", "no po", "dili", "wala man", "oo naa"}
    clean_text = re.sub(r'[^a-zA-Z\s]', '', text_lower).strip()

    if last_ai_asked_intake:
        if any(p in text_lower for p in survey_patterns) or clean_text in short_answers or re.fullmatch(r'\d{1,2}', text):
            return True
        # If the user typed a direct manual answer addressing the same symptom or answering without introducing a brand-new complaint
        prior_text = "\n".join(str(m.get("text", "")) for m in (recent_dialogue or [])[-4:] if isinstance(m, dict))
        prior_domains = _extract_symptom_domains(prior_text)
        curr_domains = _extract_symptom_domains(text)
        if not curr_domains or (prior_domains and curr_domains.issubset(prior_domains)):
            return True

    # 2. Check if message starts with an explicit symptom complaint -> Turn 1 (initial intake)
    symptom_starter_prefixes = [
        "i have", "i feel", "i am experiencing", "im feeling", "i am having",
        "masakit", "sumasakit", "mayroon akong", "meron akong", "nakakaramdam",
        "naninikip", "sinisikmura", "nahihilo", "hilo ako", "inuubo", "sinisipon",
        "nilalagnat", "my head", "my throat", "my chest", "my stomach", "my tooth",
        "my feet", "my foot", "my leg", "my ear", "my eye", "my back", "my neck",
        "nasugatan", "nahiwa", "nasamad", "nasamaran", "napaso", "nabun-og", "gipaak", "kinagat", "kinalmot", "kagat ng", "kalmot ng", "my wound"
    ]
    if any(text_lower.startswith(p) for p in symptom_starter_prefixes):
        return False

    # Check for direct symptom words (typo-normalized, e.g. toothache, fever/faver, headache/hedache, gihilantan, etc.)
    new_symptom_keywords = [
        "tooth", "teeth", "ngipin", "ngipon", "toothache", "headache", "migraine", "ulo", "labad",
        "fever", "lagnat", "hilanat", "gihilantan", "hilantan", "cough", "ubo", "giubo", "colds", "sipon", "sip-on", "gisip-on", "vomit", "suka", "nagsuka",
        "lbm", "diarrhea", "tatae", "kalibanga", "nagkalibanga", "stomach", "stomachache", "tiyan", "sikmura", "kabuhi", "gikabuhi", "foot", "feet",
        "paa", "leg", "binti", "back", "likod", "bukobuko", "neck", "leeg", "throat", "lalamunan", "tutunlan",
        "chest", "dibdib", "dughan", "ear", "tenga", "eye", "mata", "rash", "kati", "katol",
        "dizzy", "dizziness", "hilo", "lipong", "malipong", "nausea", "hurt", "hurts", "pain", "swollen",
        "wound", "wounds", "sugat", "samad", "nasamad", "nasamaran", "cut", "cuts",
        "napaso", "burn", "bun-og", "nabun-og", "bite", "bites", "scratch", "scratches",
        "kagat", "kalmot", "gipaak", "pinaakan", "rabies", "hayop"
    ]
    norm_text = _normalize_clinical_typos(text)
    if any(re.search(rf'\b{re.escape(kw)}\b', norm_text) for kw in new_symptom_keywords) or "toothurt" in text_lower or "toothache" in norm_text:
        return False

    # 3. Survey / Questionnaire patterns & short answers (checked even when Flutter sends is_explicit_turn_2=False)
    if any(p in text_lower for p in survey_patterns):
        return True

    if clean_text in short_answers:
        return True

    return False


_SYMPTOM_DOMAIN_PATTERNS = {
    "fever": r'\b(fever|feverish|lagnat|nilalagnat|hilanat|gihilantan|hilantan|chills|giniginaw)\b',
    "cough_cold": r'\b(cough|coughing|ubo|inuubo|giubo|cold|colds|sipon|sinisipon|sip-on|phlegm|plema|runny nose|sneezing|congestion)\b',
    "headache": r'\b(headache|migraine|ulo|labad|head pain|head hurts)\b',
    "stomach_gi": r'\b(stomach|tiyan|tummy|belly|diarrhea|lbm|kalibanga|nagtatae|tatae|vomit|vomiting|nagsusuka|suka|nausea|sikmura|sinisikmura|acid|heartburn|bloated|kabag|food poison)\b',
    "kabuhi": r'\b(kabuhi|gikabuhi|kabuhion|ginakabuhi|pitik-pitik)\b',
    "throat": r'\b(throat|lalamunan|tutunlan|tonsil|tonsils|tonsillitis|sore throat|swallow|lunok)\b',
    "tooth": r'\b(tooth|teeth|toothache|toothurt|ngipin|ngipon|gums|bagang|cavity)\b',
    "chest_heart": r'\b(chest|dibdib|dughan|palpitation|palpitations|heartburn|paninikip)\b',
    "breathing": r'\b(breath|breathing|shortness of breath|wheezing|hingal|hangak|hapo|kahuot|iginhawa|huminga)\b',
    "eye": r'\b(eye|eyes|mata|sore eyes|red eye|blurry vision)\b',
    "ear": r'\b(ear|ears|earache|tainga|tenga|dalunggan)\b',
    "urinary": r'\b(uti|urine|urinary|ihi|umihi|pantog)\b',
    "menstrual": r'\b(period|regla|mens|menstruation|dysmenorrhea|puson)\b',
    "skin_rash": r'\b(rash|rashes|itch|itching|kati|nangangati|pantal|hives|allergy|allergic)\b',
    "dizziness": r'\b(dizzy|dizziness|vertigo|spinning|hilo|nahihilo|kalipong|lipong)\b',
    "wound": r'\b(wound|wounds|sugat|nasugatan|samad|nasamad|nasamaran|cut|cuts|hiwa|nahiwa|scrape|gasgas|garas|nagasgas|bleed|bleeding|nagdugo|paso|napaso|burn|bun-og|nabun-og)\b',
    "animal_bite": r'\b(dog bite|cat bite|animal bite|kagat ng aso|kagat ng pusa|kagat|kalmot|kinagat|kinalmot|gipaak|pinaakan|gikalmot|rabies)\b',
    "wrist_hand_arm": r'\b(wrist|pulso|hand|kamot|finger|fingers|tudlo|daliri|arm|bukton|elbow|siko|forearm)\b',
    "foot_leg_knee": r'\b(foot|feet|paa|tiil|leg|binti|ankle|knee|tuhod|heel|calf)\b',
    "back_neck_shoulder": r'\b(back|likod|bukobuko|neck|leeg|liog|shoulder|balikat|hawak|spine)\b',
}


def _extract_symptom_domains(text: str) -> set:
    """Extracts canonical clinical symptom/body-part domains present in text."""
    t = (text or "").lower()
    domains = set()
    for domain, pat in _SYMPTOM_DOMAIN_PATTERNS.items():
        if re.search(pat, t):
            domains.add(domain)
    return domains


def classify_conversational_followup(
    symptoms_text: str,
    history_text: str = "",
    chat_history: Optional[list] = None,
    recent_dialogue: Optional[list] = None,
    is_social_chat: bool = False,
    is_turn_2: bool = False,
) -> str:
    """
    Classifies whether the user's message is a conversational follow-up on a prior consultation
    rather than a brand-new symptom intake.
    Returns:
      - "chat"     : Casual follow-up / adherence check / non-adherence / improving / care question (0 clarifying questions, 0 duplicate logs)
      - "escalate" : Follow-up reporting worsening or new warning signs on an existing symptom (0 clarifying questions, updated clinical advice)
      - ""         : Brand-new symptom intake (proceed to Step 1 Clarifying Questions)
    """
    if is_social_chat or is_turn_2:
        return ""

    text = (symptoms_text or "").strip()
    if not text:
        return ""
    t_lower = text.lower()

    # 1. Require prior consultation history or active chat context
    hist_lower = (history_text or "").lower()
    has_logged_history = bool(
        hist_lower.strip()
        and "no prior" not in hist_lower
        and "first recorded consultation" not in hist_lower
    )
    has_dialogue = bool(recent_dialogue and len(recent_dialogue) >= 2)
    has_chat_history = bool(chat_history and any(str(h).strip() for h in chat_history))
    if not (has_logged_history or has_dialogue or has_chat_history):
        return ""

    # 2. Gather prior clinical domains from recent history logs + recent dialogue
    prior_chunks = [history_text or ""]
    if recent_dialogue:
        prior_chunks.extend(str(m.get("text", "")) for m in recent_dialogue[-6:] if isinstance(m, dict))
    if chat_history:
        prior_chunks.extend(str(h) for h in chat_history[-4:] if h)
    prior_domains = _extract_symptom_domains("\n".join(prior_chunks))
    current_domains = _extract_symptom_domains(text)

    # Require actual prior clinical context (a logged consultation or a prior symptom in dialogue),
    # NOT merely a casual greeting like "hello" -> "nasamad ko".
    if not has_logged_history and not prior_domains:
        return ""

    # 3. Never treat true life-threatening red flags as casual follow-up chat
    emergency_red_flag_pats = [
        r'\b(crushing|squeezing)\b.*\b(chest|dibdib|dughan)\b',
        r'\b(chest|dibdib|dughan)\b.*\b(radiat|left arm|shortness of breath|difficulty breathing|cold sweat)\b',
        r'\b(shortness of breath|difficulty breathing|unable to breathe|gasping for air|lisod iginhawa|nahihirapan huminga|kinakapos ng hininga)\b',
        r'\b(vomiting blood|blood in vomit|blood in stool|black tarry|bleeding gums|fainting|fainted|passed out|unconscious|loss of consciousness|nakuyapan|gikuyapan|kuyapan|makuyapan|nahimatay|himatay|nawalan ng malay|walang malay|seizure|convulsion|kombulsyon|slurred speech|paralysis|sudden vision loss)\b',
        r'\b(deep gaping|still bleeding|unstoppable bleeding)\b',
        r'\b(dog bite|cat bite|animal bite|kagat ng aso|kagat ng pusa|kinagat|rabies)\b',
    ]
    has_emergency_red_flag = any(re.search(p, t_lower) for p in emergency_red_flag_pats)
    if has_emergency_red_flag:
        if current_domains and current_domains.issubset(prior_domains):
            return "escalate"
        return ""

    # 4. Detect follow-up intent signals
    # 4a. Adherence / non-adherence / action update / medication status
    adherence_or_action_pats = [
        r'\b(followed|follow|nasunod|gisunod|sunda|sinunod|sumunod|didnt follow|didn\'t follow|did not follow|wala nako nasunod|wala ko nasunod|wala niya|hindi ko nasunod|hindi ko sinunod)\b',
        r'\b(niinom|nakainom|uminom|took|taken|taking|inom|didnt take|didn\'t take|did not take|wala ko niinom|wala pa ko niinom|hindi ako uminom|hindi uminom)\b',
        r'\b(nagpahulay|pahulay|rested|resting|took a break|stopped|stop|paused|nag-rest|nagpahinga|pahinga|applied|nag-apply|ice pack|warm compress|cold compress)\b',
        r'\b(wala sako|wala sa ko|wala ko nag|dili una|di una|nag-lift|nag lift|nag alsa|nag-alsa|lifting|weights|weight)\b',
    ]
    has_adherence_or_action = any(re.search(p, t_lower) for p in adherence_or_action_pats)

    # 4b. Recovery / progress status
    progress_pats = [
        r'\b(better|improving|improved|relieved|gone|healed|okay na|ok na|maayo na|maayo-ayo|niubos|nibutan|nawala|medyo okay|medyo ok|gumaan|bumuti|gumaling|lumipas)\b',
        r'\b(still|gihapon|pa rin|pa gihapon|same|pareho|parehas|no change|walay kausaban|wala nagbag-o|not improving|no improvement|wala ni-epekto|wala niepekto|hindi umepekto)\b',
    ]
    has_progress_marker = any(re.search(p, t_lower) for p in progress_pats)

    # 4c. Follow-up care / lifestyle inquiry questions
    care_question_pats = [
        r'\b(pwede ba|puwede ba|can i|should i|is it okay|is it safe|ok ra ba|okay ra ba|maayo ba|dapat ba|kailangan ba)\b',
        r'\b(pila ka adlaw|ilang araw|how many days|how long should|when can i|kanus-a ko|kailan ako|unsay buhaton|ano gagawin|what should i do next|unsa sunod)\b',
    ]
    has_care_question = any(re.search(p, t_lower) for p in care_question_pats)

    # 4d. Worsening / new local warning signs
    worsening_pats = [
        r'\b(worse|worsening|worsened|getting worse|nisamot|samot|mas nisakit|mas sakit|lumala|lalong sumakit|mas masakit)\b',
        r'\b(nihubag|hubag|namamaga|swollen|swelling|namamanhid|manhid|numb|numbness|tingling|tusok-tusok)\b',
        r'\b(dili na malihok|cant move|can\'t move|cannot move|hindi maigalaw|sakit gihapon kaayo|still very painful|still hurts a lot)\b',
    ]
    has_worsening = any(re.search(p, t_lower) for p in worsening_pats)

    # 5. Check for brand-new unrelated symptom domains
    new_domains = current_domains - prior_domains
    if new_domains:
        # Exception: user explaining WHY they skipped a med (e.g. "wala ko niinom og medicol kay dali mag-acid akong tiyan")
        is_med_side_effect_reason = has_adherence_or_action and bool(
            re.search(r'\b(kay|because|kasi|dahil|due to)\b', t_lower)
        )
        if not is_med_side_effect_reason:
            return ""

    # 6. If current message mentions a symptom domain that WAS in prior history,
    # distinguish a FRESH new-episode intake (e.g. "I have a mild fever and headache since this morning")
    # from a FOLLOW-UP update on the prior episode.
    if current_domains:
        has_any_followup_signal = (
            has_adherence_or_action
            or has_progress_marker
            or has_care_question
            or has_worsening
        )
        if not has_any_followup_signal:
            return ""
        if has_worsening:
            return "escalate"
        return "chat"

    # 7. No symptom domain matched directly:
    # CRITICAL: NEVER blindly default to "chat" (which strips clarifying questions for new symptoms
    # expressed in dialect/colloquial words not in _SYMPTOM_DOMAIN_PATTERNS, e.g. "nasamad ko", "naa koy singaw").
    # Only treat as conversational follow-up when an EXPLICIT follow-up intent signal is present!
    vague_new_complaint = bool(
        re.search(
            r'\b(i feel sick|i am sick|feeling unwell|not feeling well|lain akong pamati|masama pakiramdam|masakit ang katawan|body ache|body aches|sakit akong lawas)\b',
            t_lower,
        )
    )
    if vague_new_complaint and not (has_adherence_or_action or has_progress_marker or has_care_question):
        return ""

    if has_worsening:
        return "escalate"

    if has_adherence_or_action or has_progress_marker or has_care_question:
        return "chat"

    # Default to brand-new Step 1 symptom intake so clarifying questions are ALWAYS shown!
    return ""


def _extract_user_slider_severity(symptoms_text: str) -> Optional[int]:
    """Extracts the exact 1-10 pain/severity score chosen by the user on the Quick Reply slider."""
    if not symptoms_text:
        return None

    for raw_line in symptoms_text.split('\n'):
        line = raw_line.strip()
        if not line:
            continue
        # Match Quick Reply slider lines such as:
        # "Rate your headache pain from 1 to 10: 6"
        # "How severe is your pain from 1-10?: 6"
        # "Rate the severity or discomfort from 1 to 10: 4"
        m = re.search(
            r'(?:1\s*(?:to|-|–)\s*10|rate\b.*?(?:pain|severity|discomfort|itching|burning|dizziness|weakness|cramp|pressure)|how\s+severe\b|pain\s+scale)[^:\n]*:\s*(\d{1,2})\b',
            line,
            flags=re.IGNORECASE,
        )
        if m:
            try:
                val = int(m.group(1))
                if 1 <= val <= 10:
                    return val
            except Exception:
                pass

        m_slash = re.search(r':\s*(\d{1,2})\s*/\s*10\b', line, flags=re.IGNORECASE)
        if m_slash:
            try:
                val = int(m_slash.group(1))
                if 1 <= val <= 10:
                    return val
            except Exception:
                pass

    return None


def detect_auto_red_emergency(symptoms_text: str) -> tuple[bool, str]:
    """
    Detects the 14 immediate life-threatening RED emergency categories across Bisaya, Tagalog, and English,
    tolerant of Bisaya vowel swaps (o<->u, e<->i), texting shortcuts, missing filler words, and keyboard typos.
    Returns (True, category_label) ONLY for unmistakable acute emergencies so Step 1 clarifying questions
    are immediately bypassed (zero delay) while ordinary GREEN/YELLOW complaints keep their normal follow-up flow.
    """
    t = _normalize_clinical_typos(symptoms_text)
    if not t:
        return False, ""

    # 1. Severe choking
    if re.search(
        r'\b(na\s*tuk-?an|nabulunan|choking|stuck\s+in\s+(?:my|his|her|the)\s+throat.{0,25}(?:breathe|ginhawa|hinga)|naa(?:y)?\s+nabara\s+sa\s+tutunlan)\b',
        t,
    ):
        return True, "Severe Choking"

    # 2. Severe allergic reaction (Anaphylaxis)
    if (
        re.search(r'\b(anaphylax\w*|severe\s+allergic\s+reaction|allergic\s+shock|throat\s+(?:is\s+)?closing)\b', t)
        or re.search(r'\b(?:nag\s*hubag|hubag|namamaga|maga|swollen|swelling)\b.{0,35}\b(?:dila|tutunlan|lalamunan|tongue|throat|airway)\b', t)
        or re.search(r'\b(?:dila|tutunlan|lalamunan|tongue|throat|airway)\b.{0,35}\b(?:nag\s*hubag|hubag|namamaga|maga|swollen|swelling|closing|huot\s+kaayo)\b', t)
        or re.search(
            r'\b(?:nag\s*hubag|hubag|namamaga|swollen|swelling)\b.{0,30}\b(?:ngabil|labi|nawong|mukha|lips?|face)\b.{0,45}\b(?:ginhawa|hinga|breath|rash|pantal|allergy|allergic|hives|katol|kati)\b',
            t,
        )
    ):
        return True, "Severe Allergic Reaction (Anaphylaxis)"

    # 3. Severe burn with breathing difficulty / airway or smoke inhalation
    if re.search(
        r'\b(na\s*sunog|na\s*paso|burn(?:ed|s|t)?|smoke\s+inhalation|nalanghap.{0,20}aso|nakalanghap.{0,20}aso)\b',
        t,
    ) and re.search(
        r'\b(ginhawa|iginhawa|kaginhawa|hinga|makahinga|huminga|breath|breathing|smoke\s+inhalation|aso|airway|severe\s+burn|3rd\s+degree|third[\s-]degree|charred|grabe\s+(?:ang\s+)?paso|tibook\s+lawas)\b',
        t,
    ):
        return True, "Severe Burn with Breathing Difficulty"

    # 4. Difficulty breathing (supports short forms like "lisud ginhawa", "di kaginhawa", "hirap huminga", guarded against negation)
    if re.search(
        r'(?<!\bno\s)(?<!\bnot\s)(?<!\bwala\s)(?<!\bwalang\s)(?<!\bwalay\s)\b('
        r'(?:nag\s*|mag\s*)?lisod\s+(?:(?:ko|kog|kaayo|og|ug|ang|siya|man|gyud|jud|na)\s+){0,3}(?:i?ginhawa|pagginhawa|ka\s*ginhawa)|'
        r'(?:dili|di|d)\s+(?:(?:ko|nako|siya|na|gyud|jud|man)\s+){0,3}(?:ka\s*ginhawa|ginhawa|makaginhawa)|'
        r'nahihirapan(?:g)?\s+(?:(?:po|ako|akong|siya|siyang|na)\s+){0,3}huminga|'
        r'hirap\s+(?:(?:na\s+hirap|ako|akong|siya|siyang|po)\s+){0,3}huminga|'
        r'(?:hindi|di)\s+(?:(?:ako|siya|na|po)\s+){0,3}(?:maka\s*hinga|kahinga)|'
        r'(?:kinakapos|kapos)\s+(?:(?:ako|siya|ng|sa)\s+){0,3}hininga|'
        r'difficulty\s+breathing|hard\s+to\s+breathe|trouble\s+breathing|'
        r'unable\s+to\s+breathe|can\'?t\s+breathe|cannot\s+breathe|cant\s+breathe|'
        r'gasping\s+for\s+air|short(?:ness)?\s+of\s+breath|struggling\s+to\s+breathe|'
        r'severe\s+wheezing|grabe\s+(?:ang\s+)?hangak|grabe\s+(?:ang\s+)?hubak)\b',
        t,
    ):
        return True, "Difficulty Breathing"

    # 5. Severe chest pain (plain/mild unspecified "sakit akong dughan" stays Step 1 intake)
    if re.search(r'\b(heart\s+attack|atake\s+sa\s+puso|atake\s+sa\s+kasingkasing|crushing\s+chest\s+pain|severe\s+chest\s+pain)\b', t) or (
        re.search(r'\b(chest|dibdib|dughan)\b', t)
        and re.search(
            r'\b(grabe|sobra|sobrang|severe|crushing|squeezing|unbearable|intense|worst|stabbing|piercing|matinding|'
            r'huot\s+kaayo|sakit\s+kaayo|masakit\s+kaayo|radiat\w*|left\s+arm|bukton|braso|jaw|panga|cold\s+sweat|bugnaw.{0,12}singot|malamig.{0,12}pawis)\b',
            t,
        )
    ):
        return True, "Severe Chest Pain"

    # 6. Unconsciousness / unresponsive
    if re.search(
        r'\b((?:wala|wa)\s+(?:(?:siya|na|gyud|jud|pa)\s+){0,2}kamata|'
        r'(?:dili|di)\s+(?:(?:na|siya|gyud|jud)\s+){0,2}(?:ma)?kamata(?!\s+sayo)|'
        r'(?:hindi|di)\s+(?:(?:siya|na|po)\s+){0,2}(?:ma|na)?gigising|'
        r'(?:hindi|di)\s+(?:(?:siya|na|po)\s+){0,2}magising|'
        r'won\'?t\s+wake\s+up|wont\s+wake\s+up|not\s+waking\s+up|can\'?t\s+wake\s+(?:up|him|her)|cant\s+wake\s+(?:up|him|her)|'
        r'unconscious|unresponsive|(?:walay|wa\s+nay|wala\s+nay)\s+panimuot|walang\s+malay|nawalan\s+ng\s+malay|loss\s+of\s+consciousness)\b',
        t,
    ):
        return True, "Unconsciousness"

    # 7. Active seizure
    if re.search(
        r'\b(seizures?|convuls(?:ing|ions?)|(?:nag\s*|gi\s*|ma\s*|ga\s*)?kombulsyon|'
        r'nangingisay|nagkikisay|having\s+a\s+fit|epileptic\s+fit)\b',
        t,
    ):
        return True, "Active Seizure"

    # 8. Stroke warning signs
    if (
        re.search(r'\b(stroke|na-?stroke)\b', t)
        or re.search(
            r'\b(nangaluya|naluya|luya|nanhuy-?o|nanghina|namamanhid|manhid|paralyzed|paralysis|weak(?:ness)?|numb(?:ness)?|dili\s+malihok|di\s+malihok|hindi\s+maigalaw)\b'
            r'.{0,35}\b(usa\s+ka\s+(?:side|kilid|bahin)|isang\s+(?:bahagi|gilid|side)|one\s+side|half\s+of\s+(?:my|his|her|the)\s+body|left\s+side|right\s+side)\b',
            t,
        )
        or re.search(
            r'\b(usa\s+ka\s+(?:side|kilid|bahin)|isang\s+(?:bahagi|gilid|side)|one\s+side|left\s+side|right\s+side)\b'
            r'.{0,35}\b(nangaluya|naluya|luya|nanghina|manhid|paralyzed|paralysis|weak|numb|dili\s+malihok|di\s+malihok|hindi\s+maigalaw)\b',
            t,
        )
        or re.search(
            r'\b(hiwi\s+(?:(?:ang|iyang)\s+)?(?:nawong|baba|ngabil)|ngiwi\s+(?:(?:ang|kanyang)\s+)?(?:mukha|bibig|nawong|baba)|'
            r'face\s+droop(?:ing)?|facial\s+droop|drooping\s+face|slurred\s+speech|bulol\s+(?:na\s+)?magsalita|'
            r'lisod\s+(?:kaayo\s+)?(?:mo)?sulti|kalit\s+(?:dili|di)\s+kasulti|biglang\s+hindi\s+makapagsalita|'
            r'sudden\s+(?:vision\s+loss|blindness)|kalit\s+nabuta)\b',
            t,
        )
    ):
        return True, "Stroke Warning Signs"

    # 9. Uncontrolled bleeding / vomiting or coughing blood
    if re.search(
        r'\b((?:dili|di)\s+(?:(?:siya|na)\s+)?(?:mo|ma)?(?:hunong|undang)\s+(?:ang\s+)?(?:pag)?dugo|'
        r'(?:hindi|di|ayaw)\s+tumitigil\s+(?:ang\s+)?(?:pag)?(?:durugo|dugo)|'
        r'uncontrolled\s+bleeding|won\'?t\s+stop\s+bleeding|wont\s+stop\s+bleeding|bleeding\s+won\'?t\s+stop|'
        r'heavy\s+bleeding|severe\s+bleeding|profuse\s+bleeding|'
        r'grabe\s+(?:(?:ang|kaayo|kaayo\s+ang)\s+)?(?:pag)?dugo|sobrang\s+pagdurugo|daghan(?:g)?\s+kaayo(?:ng)?\s+dugo|'
        r'gushing\s+blood|spurting\s+blood|vomiting\s+blood|nagsuka\s+(?:(?:og|ug|ng)\s+)?dugo|sumusuka\s+ng\s+dugo|'
        r'coughing\s+up\s+blood|giubo\s+(?:(?:og|ug|ng)\s+)?dugo|umuubo\s+ng\s+dugo)\b',
        t,
    ):
        return True, "Uncontrolled Bleeding"

    # 10. Severe confusion / acute disorientation
    if re.search(
        r'\b((?:wala|wa)\s+(?:(?:na|siya|ko)\s+){0,2}kahibalo\s+asa(?:\s+(?:siya|ko))?|'
        r'(?:dili|di)\s+(?:(?:na|siya)\s+){0,2}makaila|'
        r'(?:hindi|di)\s+(?:(?:na|siya)\s+){0,2}alam\s+(?:kung\s+)?nasaan|'
        r'(?:hindi|di)\s+(?:(?:na|siya)\s+){0,2}makakilala|kalit\s+(?:ra\s+)?naglibog\s+kaayo|'
        r'severe\s+confusion|sudden(?:ly)?\s+confused|very\s+confused|disoriented|delirious|'
        r'talking\s+nonsense|doesn\'?t\s+know\s+where\s+(?:he|she|they)\s+(?:is|are)|does\s+not\s+recognize)\b',
        t,
    ):
        return True, "Severe Confusion"

    # 11. Blue/gray lips or face (Cyanosis)
    if re.search(
        r'\b(nangalubog|nalubog|lubog|nanglagom|lagom|nangitom|nag-?asul|asul|blue|bluish|gray(?:ish)?|grey(?:ish)?|purple|purplish|cyanosis|cyanotic)\b'
        r'.{0,35}\b(ngabil|labi|lips?|nawong|mukha|face|panit|skin|kuko|nails?|fingers?)\b',
        t,
    ) or re.search(
        r'\b(ngabil|labi|lips?|nawong|mukha|face)\b'
        r'.{0,35}\b(nangalubog|nalubog|lubog|nanglagom|lagom|nangitom|asul|blue|bluish|gray(?:ish)?|grey(?:ish)?|purple|purplish|turning\s+blue)\b',
        t,
    ):
        return True, "Blue/Gray Lips or Face (Cyanosis)"

    # 12. Fainting with ongoing symptoms / acute syncope
    if re.search(
        r'\b(nawad-?an\s+(?:(?:ko|kog|siya|og|ug)\s+){0,2}panimuot|nakuyapan|gikuyapan|kuyapan|makuyapan|'
        r'nahimatay|himatay|fainted|passed\s+out|blacked\s+out)\b',
        t,
    ):
        return True, "Fainting / Loss of Consciousness"

    # 13. Suspected poisoning or overdose
    if re.search(r'\b(overdos(?:e|ed|ing)|poison(?:ed|ing)?|nahiloan|nalason|nag-?overdose)\b', t) or re.search(
        r'\b(naka\s*tulon|naka\s*inom|niinom|uminom|nilunok|swallowed|ingested|drank|took)\b'
        r'.{0,35}\b(daghan(?:g)?\s+tambal|maraming\s+gamot|too\s+many\s+(?:pills|tablets|meds|medicines?)|'
        r'hilo|lason|poison|bleach|zonrox|pesticide|insecticide|kerosene|gasolina|gaas|kemikal|chemical|detergent|sabon\s+panglaba|rat\s+poison|muriatic)\b',
        t,
    ):
        return True, "Suspected Poisoning or Overdose"

    # 14. Severe injury with signs of shock (or penetrating/major vehicular trauma)
    if re.search(r'\b(stab(?:bed|bing)?|gidunggab|nasaksak|gunshot|napusilan|naligsan|nasagasaan)\b', t) or (
        re.search(
            r'\b(na\s*aksidente|aksidente|nabangga|nahulog\s+sa\s+(?:taas|building|bubong|kahoy)|'
            r'severe\s+injury|major\s+trauma|car\s+(?:crash|accident)|motorcycle\s+(?:crash|accident)|head\s+injury|nabali\s+ang\s+bukog)\b',
            t,
        )
        and re.search(
            r'\b(kahuyang|grabe\s+(?:ang\s+)?luya|luya\s+kaayo|namutla|putla|pale|cold\s+sweat|'
            r'bugnaw\s+(?:nga\s+)?singot|malamig\s+(?:na\s+)?pawis|shock|unconscious|bleeding|dugo|'
            r'(?:dili|di)\s+kalihok|hindi\s+makagalaw|nagsuka|vomiting|confused|lipong\s+kaayo|severe\s+pain|grabe\s+(?:ang\s+)?sakit)\b',
            t,
        )
    ):
        return True, "Severe Injury with Signs of Shock"

    return False, ""


def _enforce_accurate_clinical_triage(
    data: dict,
    symptoms_text: str,
    full_context_text: str,
    profile: Optional[dict] = None,
) -> None:
    """
    Deterministic clinical triage & severity guardrail across ALL symptoms:
    1. Locks `severity_score` to the exact number the user chose on the 1-10 slider.
    2. Prevents false 'recurring' claims when the user answered 'Just started today' or '1 to 2 days'.
    3. Ensures `GREEN`, `YELLOW`, and `RED` tiers strictly follow clinical evidence across all symptoms.
    """
    ans_lower = (symptoms_text or "").lower()
    ctx_lower = (full_context_text or symptoms_text or "").lower()

    # 1. Lock severity_score to user's explicit slider answer if provided
    user_slider = _extract_user_slider_severity(symptoms_text)
    if user_slider is not None:
        sev = user_slider
        data["severity_score"] = sev
    else:
        try:
            sev = int(data.get("severity_score") or 0)
        except Exception:
            sev = 0
        if sev < 1 or sev > 10:
            raw_t = str(data.get("triage_tier", "GREEN")).upper()
            sev = 8 if "RED" in raw_t else (5 if "YELLOW" in raw_t else 2)
            data["severity_score"] = sev

    # 2. Prevent false "recurring" claims when patient explicitly stated acute onset
    is_acute_onset = any(
        phrase in ans_lower
        for phrase in [
            "just started today",
            "started today",
            "< 24 hours",
            "within 24 hours",
            "less than 24 hours",
            "less than an hour",
            "< 1 day",
            "1 to 2 days",
            "1-2 days",
        ]
    ) and not any(
        p in ans_lower for p in ["recurring", "3 or more days", "more than 3 days", "chronic"]
    )

    if is_acute_onset:
        if isinstance(data.get("reply"), str):
            rep = data["reply"]
            rep = re.sub(r'\brecurring\s+', '', rep, flags=re.IGNORECASE)
            rep = re.sub(r'\bchronic\s+and\s+recurring\s+', '', rep, flags=re.IGNORECASE)
            data["reply"] = rep
        if isinstance(data.get("behavioral_insight"), str) and "recurring" in data["behavioral_insight"].lower():
            data["behavioral_insight"] = "Acute symptom onset reported; no chronic recurring pattern."

    # 2b. Kabuhi / Epigastric Flutter: Clean up inappropriate "don't lie down after eating" if patient has empty stomach / coffee
    is_kabuhi_context = any(k in ctx_lower for k in ["kabuhi", "gikabuhi", "kabuhion", "ginakabuhi", "pitik-pitik", "nalipasan"])
    if is_kabuhi_context and isinstance(data.get("reply"), str):
        rep = data["reply"]
        inappropriate_postmeal_phrases = [
            r'likayi\s+(?:sa\s+)?ang\s+paghigda\s+(?:dayon\s+)?pagkahuman\s+og\s+kaon',
            r'likayi\s+ang\s+paghigda\s+human\s+og\s+kaon',
            r'iwasan\s+(?:ang\s+)?paghiga\s+(?:agad\s+)?pagkatapos\s+kumain',
            r'avoid\s+lying\s+down\s+(?:right\s+)?after\s+eating',
            r'do\s+not\s+lie\s+down\s+(?:right\s+)?after\s+eating',
        ]
        has_postmeal_advice = any(re.search(pat, rep, flags=re.IGNORECASE) for pat in inappropriate_postmeal_phrases)
        is_fasting_or_coffee = any(w in ctx_lower for w in ["kape", "coffee", "nalipasan", "wala", "gutom", "empty", "shaking", "kurog", "panugnaw", "sweat", "pitik", "fasting", "snack"]) or not any(w in ctx_lower for w in ["busog", "overeat", "heavy meal", "full stomach"])
        if has_postmeal_advice and is_fasting_or_coffee:
            for pat in inappropriate_postmeal_phrases:
                rep = re.sub(pat, "likayi ang pag-inom og kape nga walay sulod ang tiyan ug kaon og ginagmay o biskwit aron maulian ang imong lawas", rep, flags=re.IGNORECASE)
            data["reply"] = rep

    # 3. Check for pediatric < 3 months infant fever red flag
    p = profile or {}
    age_str = str(p.get("age", "")).lower()
    is_young_infant = False
    if "month" in age_str or "mo" in age_str:
        m_mo = re.search(r'\b(\d+)\b', age_str)
        if m_mo and int(m_mo.group(1)) <= 3:
            is_young_infant = True

    has_fever_word = bool(re.search(r'\b(fever|lagnat|hilanat|hilantan|38\.|39\.|40\.)\b', ctx_lower))

    # 4. Detect TRUE life-threatening emergency red flags in the current consultation
    red_flag_patterns = [
        # Cardiopulmonary / Airway
        r'radiates to arm, jaw, or back',
        r'radiat(?:es?|ing)\s+to\s+(?:the\s+|my\s+|your\s+)?(?:left\s+|right\s+)?(?:arm|jaw|back|shoulder)',
        r'shortness of breath or difficulty breathing',
        r'difficulty breathing or tight throat',
        r'unable to breathe',
        r'gasping for air',
        r'bluish lips',
        r'nahihirapan huminga',
        r'kinakapos ng hininga',
        r'lisod iginhawa',
        r'huot ang tutunlan',
        # Neurological / Meningitis / Stroke
        r'fever or stiff neck',
        r'stiff neck.*?\bfever\b',
        r'\bfever\b.*?stiff neck',
        r'\bconfusion\b',
        r'slurred speech',
        r'\bfainting\b',
        r'\b(?:fainted|passed\s+out|unconscious|nakuyapan|gikuyapan|kuyapan|makuyapan|nahimatay|himatay|nawalan\s+ng\s+malay|walang\s+malay)\b',
        r'loss of consciousness',
        r'\bseizure\b',
        r'\bconvulsion\b',
        r'\bparalysis\b',
        r'sudden vision loss',
        # Hemorrhagic / Dengue / Severe GI Bleeding
        r'rashes, bleeding gums, or pain behind eyes',
        r'bleeding gums',
        r'vomiting blood',
        r'blood in vomit',
        r'black tarry',
        r'blood in stool',
        # Anaphylaxis / Severe Allergic Reaction
        r'swelling of lips, eyes, or face',
        r'high fever with spreading rash',
        # Uncontrolled Bleeding / Deep Trauma / High-Risk Stray Rabies
        r'still bleeding after 5-10 mins of firm pressure',
        r'deep gaping cut',
    ]

    auto_red_hit, _ = detect_auto_red_emergency(symptoms_text)
    has_true_red_flag = auto_red_hit or any(re.search(pat, ans_lower) or re.search(pat, ctx_lower) for pat in red_flag_patterns)

    if is_young_infant and has_fever_word:
        has_true_red_flag = True

    # Combined red flags:
    # - Severe dehydration + inability to keep fluids down
    if "feeling very weak or dehydrated" in ans_lower and ("hard to keep liquids down" in ans_lower or sev >= 8):
        has_true_red_flag = True
    # - Stray/wild animal bite with broken bleeding skin or saliva on open cut
    if "stray / wild animal" in ans_lower and ("skin is broken and bleeding" in ans_lower or "saliva contact" in ans_lower):
        has_true_red_flag = True
    # - Facial cellulitis / dental abscess with systemic fever or trismus
    if "swollen cheek or face" in ans_lower and ("fever or body chills" in ans_lower or "difficulty opening mouth" in ans_lower or sev >= 8):
        has_true_red_flag = True
    # - Chest pain with crushing tightness, radiating pain, breathing difficulty, cold sweat, exertion, or fast pounding heartbeat
    if bool(re.search(r'\b(chest|dibdib|dughan)\b', ctx_lower)) and (
        bool(
            re.search(
                r'\b(crushing|squeezing|shortness of breath|difficulty breathing|trouble breathing)\b',
                ctx_lower,
            )
        )
        or "cold sweating, dizziness, or nausea" in ans_lower
        or ("at rest, with fast pounding heartbeat" in ans_lower and sev >= 7)
        or ("started during physical activity" in ans_lower and sev >= 7)
    ):
        has_true_red_flag = True
    # - High fever (>39.0C) with floodwater/dengue exposure or severe 9-10/10 prostration
    if "high fever (>39.0" in ans_lower and (
        "frequent mosquito bites or waded in floodwaters" in ans_lower or sev >= 8
    ):
        has_true_red_flag = True
    # - Extreme 9-10/10 pain on systemic/internal conditions (chest, breathing, head, stomach, fever, dizziness, deep cut)
    if sev >= 9 and bool(
        re.search(
            r'\b(chest|dibdib|breath|headache|migraine|ulo|labad|fever|lagnat|hilanat|stomach|tiyan|sikmura|vomit|suka|dizzy|hilo|vertigo|wound|bleeding)\b',
            ctx_lower,
        )
    ):
        has_true_red_flag = True

    # 5. Detect moderate clinical signs that warrant at least YELLOW TIER (Doctor/Clinic consult or close monitoring)
    yellow_clinical_patterns = [
        r'3 or more days',
        r'more than 3 days',
        r'recurring chronic flare-up',
        r'happened more than 24 hours ago',
        r'moderate fever \(38\.1',
        r'high fever \(>39\.0',
        r'frequent mosquito bites or waded in floodwaters',
        r'chills & severe muscle/body aches',
        r'nausea, vomiting, or sensitivity to light/sound',
        r'dizziness, eye strain, or blurred vision',
        r'thick yellow/green phlegm',
        r'shortness of breath or wheezing',
        r'swollen tonsils with white spots',
        r'swollen painful neck lymph nodes',
        r'watery loose stools',
        r'nausea or vomiting',
        r'hard to keep liquids down',
        r'feeling very weak or dehydrated',
        r'shooting pain down legs or buttocks',
        r'numbness, tingling',
        r'numbness or tingling',
        r'cannot bear weight or walk properly',
        r'visible swelling or warmth around joint',
        r'twisted or sprained',
        r'stiff neck unable to turn head',
        r'visible dark cavity or broken tooth',
        r'wisdom tooth area swelling',
        r'swollen or bleeding gums',
        r'swollen cheek or face',
        r'bad taste or pus draining from gums',
        r'sharp throbbing when chewing',
        r'woke up with sticky/crusty eyelids',
        r'sensitive to light or blurry vision',
        r'pain when moving eyes',
        r'fluid or pus draining from ear',
        r'muffled hearing',
        r'sharp throbbing pain inside ear',
        r'dirty or rusty object',
        r'puncture wound',
        r'dog or puppy',
        r'cat or kitten',
        r'stray / wild animal',
        r'skin is broken and bleeding',
        r'scratch with minor bleeding',
        r'saliva contact',
        r'blisters or oozing fluid',
    ]
    has_yellow_clinical_sign = any(re.search(pat, ans_lower) for pat in yellow_clinical_patterns)

    # Also check if symptom itself is an animal bite/scratch or UTI which always needs at least YELLOW clinic follow-up
    if bool(re.search(r'\b(dog bite|cat bite|animal bite|kagat ng aso|kagat ng pusa|rabies|uti|mahapdi ang ihi|hapdi umihi|blood in urine)\b', ctx_lower)):
        has_yellow_clinical_sign = True

    old_tier = str(data.get("triage_tier", "GREEN")).upper().strip()

    # 6. Assign accurate, medically consistent triage_tier
    if has_true_red_flag:
        new_tier = "RED"
        min_red_sev = 9 if auto_red_hit else 8
        if user_slider is None and sev < min_red_sev:
            data["severity_score"] = min_red_sev
    else:
        # No life-threatening red flag present -> NEVER allow false RED tier on 1-8/10 symptoms!
        if sev >= 9 and old_tier == "RED":
            new_tier = "RED"
        elif sev >= 5 or has_yellow_clinical_sign:
            new_tier = "YELLOW"
        elif sev == 4:
            # At 4/10: if user explicitly said "None, just..." and "Just started today", keep GREEN (Mild/Manageable);
            # otherwise if there are accompanying symptoms or Gemini chose YELLOW, use YELLOW.
            has_none_just = "none, just" in ans_lower or "muscle soreness only" in ans_lower or "no swelling" in ans_lower
            if has_none_just and is_acute_onset:
                new_tier = "GREEN"
            else:
                new_tier = "YELLOW" if old_tier in ("YELLOW", "RED") else "GREEN"
        else:
            # Severity 1 to 3 with no red/yellow clinical signs -> strictly GREEN (Mild / Self-Care)
            new_tier = "GREEN"

    data["triage_tier"] = new_tier

    # 7. If Gemini originally panicked with RED but clinical rules downgraded it to YELLOW or GREEN,
    # soften any panic/ER phrasing in the reply so the text matches the badge!
    if old_tier == "RED" and new_tier in ("YELLOW", "GREEN") and isinstance(data.get("reply"), str):
        rep = data["reply"]
        rep = re.sub(
            r'\b(?:please\s+)?(?:go\s+to|visit|seek|head\s+to)\s+(?:the\s+)?(?:nearest\s+)?(?:emergency\s+room|hospital\s+er|er)\s+immediately\b',
            'consult a doctor or visit a nearby clinic if your symptoms persist or worsen',
            rep,
            flags=re.IGNORECASE,
        )
        rep = re.sub(
            r'\bseek\s+immediate\s+emergency\s+(?:medical\s+)?care\b',
            'monitor your condition closely and consult a doctor if symptoms do not improve',
            rep,
            flags=re.IGNORECASE,
        )
        data["reply"] = rep


def _ensure_clinical_recommendations(data: dict, symptoms_text: str, predicted_disease: str, profile: Optional[dict] = None):
    """Guarantees that recommendations object has otc_medications, foods_to_eat, foods_to_avoid, and lifestyle_changes populated."""
    recs = data.setdefault("recommendations", {})
    if not isinstance(recs, dict):
        recs = {"otc_medications": [], "foods_to_eat": [], "foods_to_avoid": [], "lifestyle_changes": []}
        data["recommendations"] = recs

    sym_t = _normalize_clinical_typos(symptoms_text)
    tier = str(data.get("triage_tier", "GREEN")).upper()

    p = profile or {}
    age_str = str(p.get("age", "")).lower()
    is_pediatric = False
    if p.get("is_dependent") and str(p.get("relationship", "")).lower() in ["child", "baby", "infant", "toddler", "son", "daughter", "kid"]:
        is_pediatric = True
    elif "month" in age_str or "mo" in age_str:
        is_pediatric = True
    else:
        num_m = re.search(r'\b(\d+)\b', age_str)
        if num_m:
            try:
                if int(num_m.group(1)) < 12:
                    is_pediatric = True
            except Exception:
                pass

    def _match_rec_flags(t: str) -> dict[str, bool]:
        return {
            "has_dizzy": bool(re.search(r'\b(dizzy|dizziness|vertigo|spinning|hilo|nahihilo|kalipong|lipong|nalipong|malipong|gikalipong|galipong|lightheaded|nausea|unsteady)\b', t)),
            "has_headache": bool(re.search(r'\b(headache|migraine|ulo|labad)\b', t)) or bool(re.search(r'\bhead\s+pain\b|\bhead\s+hurts\b', t)),
            "has_fever": bool(re.search(r'\b(fever|chills|hilanat|gihilantan|hilantan|lagnat|nilalagnat|feverish)\b', t)),
            "has_cough": bool(re.search(r'\b(cough|coughing|ubo|inuubo|giubo|nag-ubo|plema|phlegm)\b', t)),
            "has_colds": bool(re.search(r'\b(cold|colds|runny|sipon|sinisipon|sip-on|gisip-on|sneezing|congestion)\b', t)),
            "has_stomach": bool(re.search(r'\b(stomach|acid|heartburn|tiyan|sikmura|sinisikmura|diarrhea|lbm|kalibanga|nagkalibanga|gikalibanga|nagkalibang|nagtatae|tatae|tummy|bloated|vomit|suka|nagsuka|nagsusuka|kasukaon)\b', t)),
            "has_fluid_loss": bool(re.search(r'\b(diarrhea|lbm|kalibanga|nagkalibanga|gikalibanga|nagkalibang|nagtatae|tatae|loose stool|watery stool|vomit|vomiting|suka|nagsuka|nagsusuka|dehydrat|heat exhaustion)\b', t)),
            "has_wet_cough": bool(re.search(r'\b(phlegm|plema|sputum|wet cough|productive cough|chesty|bronchitis)\b', t)),
            "has_dry_cough": bool(re.search(r'\b(dry cough|tuyo.*ubo|uga.*ubo|tickly|hacking)\b', t)),
            "has_singaw": bool(re.search(r'\b(singaw|canker|aphthous|mouth ulcer|mouth sore)\b', t)),
            "has_eye": bool(re.search(r'\b(sore eyes|conjunctivitis|red eye|pula ang mata|muta|itchy eye|dry eye|eye redness)\b', t)),
            "has_fungal": bool(re.search(r'\b(buni|alipunga|ringworm|athlete\'?s foot|fungal|tinea)\b', t)),
            "has_constipation": bool(re.search(r'\b(constipat|tibi|hindi makadumi|lisod kalibang|hard stool)\b', t)),
            "has_body_pain": bool(re.search(r'\b(foot|feet|paa|tiil|leg|binti|heel|ankle|knee|tuhod|back|likod|bukobuko|hawak|neck|leeg|liog|shoulder|balikat|wrist|pulso|muscle|joint|sprain|kalamnan)\b', t)),
            "has_throat": bool(re.search(r'\b(throat|lalamunan|tutunlan|tonsil|swallow|lunok|sore throat)\b', t)),
            "has_tooth": bool(re.search(r'\b(tooth|teeth|ngipin|ngipon|toothache|gums|bagang)\b', t)),
            "has_urinary": bool(re.search(r'\b(urinary|urine|ihi|umihi|mangihi|uti|hapdi umihi)\b', t)),
            "has_menstrual": bool(re.search(r'\b(period|regla|mens|dysmenorrhea|cramp|cramps|puson)\b', t)),
            "has_rash": bool(re.search(r'\b(rash|itch|katol|kati|pantal|allergy|allergic|hives)\b', t)),
            "has_kabuhi": bool(re.search(r'\b(kabuhi|gikabuhi|kabuhion|ginakabuhi)\b', t)),
            "has_insomnia": bool(re.search(r'\b(insomnia|sleepless|can\'t sleep|cant sleep|cannot sleep|trouble sleeping|hard to sleep|difficulty sleeping|katulog|matulog|pagtulog|tulog|puyat|hindi makatulog|di makatulog|diko katulog|dili katulog|lisod matulog|lisod katulog)\b', t)),
            "has_general_pain": bool(re.search(r'\b(pain|ache|aching|hurt|hurts|hurting|sore|cramp|cramps|sakit|masakit|sumasakit|kumikirot|kirot|ngalay|pamaol)\b', t)),
        }

    # Match strictly from reported symptoms FIRST so an uncertain ML label cannot override clinical recommendations
    rflags = _match_rec_flags(sym_t)
    pred_clean = (predicted_disease or "").strip()
    if not any(rflags.values()) and pred_clean and pred_clean.lower() not in {"unknown/general symptom", "unknown", "none"}:
        rflags = _match_rec_flags(pred_clean.lower())

    has_dizzy = rflags["has_dizzy"]
    has_headache = rflags["has_headache"]
    has_fever = rflags["has_fever"]
    has_cough = rflags["has_cough"]
    has_colds = rflags["has_colds"]
    has_stomach = rflags["has_stomach"]
    has_fluid_loss = rflags["has_fluid_loss"]
    has_wet_cough = rflags["has_wet_cough"]
    has_dry_cough = rflags["has_dry_cough"]
    has_singaw = rflags["has_singaw"]
    has_eye = rflags["has_eye"]
    has_fungal = rflags["has_fungal"]
    has_constipation = rflags["has_constipation"]
    has_body_pain = rflags["has_body_pain"]
    has_throat = rflags["has_throat"]
    has_tooth = rflags["has_tooth"]
    has_urinary = rflags["has_urinary"]
    has_menstrual = rflags["has_menstrual"]
    has_rash = rflags["has_rash"]
    has_kabuhi = rflags["has_kabuhi"]
    has_insomnia = rflags["has_insomnia"]
    has_general_pain = rflags["has_general_pain"]

    if "RED" in tier:
        # Strict Clinical Rule: For RED (Emergency) triage, NEVER recommend any Over-the-Counter (OTC) medications.
        # Always instruct the patient/caregiver to seek immediate Emergency Room (ER) or Doctor/Specialist care.
        if is_pediatric:
            recs["otc_medications"] = [
                "🚨 Urgent Medical Referral Only: Do NOT administer Over-the-Counter (OTC) medications for emergency (RED) symptoms. Bring the child immediately to the nearest Hospital Emergency Room (ER) or Pediatrician for urgent specialist care."
            ]
        else:
            recs["otc_medications"] = [
                "🚨 Urgent Medical Referral Only: Do NOT self-medicate with Over-the-Counter (OTC) drugs for emergency (RED) symptoms. Proceed immediately to the nearest Hospital Emergency Room (ER) or consult a licensed physician/medical specialist."
            ]
    elif not recs.get("otc_medications"):
        if is_pediatric:
            if has_fever or has_headache:
                recs["otc_medications"] = [
                    "Paracetamol Oral Suspension (Calpol / Tempra Drops 100mg/mL for infants, or Syrup 120mg/5mL or 250mg/5mL for children) dosed strictly at 10-15 mg/kg per dose every 4-6 hours (use calibrated syringe/dropper provided).",
                    "Cool water sponge bath on forehead and neck to help bring down temperature naturally.",
                    "⚠️ Strict Safety Rule: ABSOLUTELY NO Aspirin or adult cold tablets (fatal Reye's syndrome risk)."
                ]
            elif has_cough:
                recs["otc_medications"] = [
                    "Pediatric Carbocisteine (Solmux Pediatric Syrup 100mg/5mL or Infant Drops) dosed strictly per pediatrician instructions or weight chart.",
                    "Ensure frequent warm fluid intake (water, warm soup) to thin out mucus naturally."
                ]
            elif has_colds:
                recs["otc_medications"] = [
                    "Sterile Saline Nasal Drops/Spray (Sterimar Baby / Muconase) to safely soften and loosen nasal mucus.",
                    "Infant nasal aspirator bulb to gently clear congestion before feeding and sleep."
                ]
            elif has_kabuhi:
                recs["otc_medications"] = [
                    "Simethicone Pediatric Drops (Restime) for stomach gas, bloating, or discomfort (dosed strictly per pediatrician guidance).",
                    "Give small sips of warm water and a light biscuit or banana immediately if the child skipped a meal; consult pediatrician if child remains weak or pale."
                ]
            elif has_stomach:
                if has_fluid_loss:
                    recs["otc_medications"] = [
                        "Oral Rehydration Salts (Pedialyte 45) given in small, frequent sips to prevent dehydration from diarrhea or vomiting.",
                        "Continue breastmilk or regular feeding; consult pediatrician promptly if vomiting or watery stools persist."
                    ]
                else:
                    recs["otc_medications"] = [
                        "Simethicone Pediatric Drops (Restime) for trapped stomach gas or bloating (per pediatrician advice).",
                        "Offer small warm sips of water and bland soft foods; consult a pediatrician if stomach pain worsens."
                    ]
            elif has_insomnia:
                recs["otc_medications"] = [
                    "No OTC painkiller or sleep pill is needed for children — focus on a calm, screen-free bedtime routine.",
                    "Consult a pediatrician if sleep difficulty persists or affects daytime alertness."
                ]
            elif has_general_pain:
                recs["otc_medications"] = [
                    "Paracetamol Oral Suspension (Calpol / Tempra) dosed strictly at 10-15 mg/kg per dose if discomfort occurs.",
                    "Consult pediatrician before starting any new pediatric medication."
                ]
            else:
                recs["otc_medications"] = [
                    "No specific over-the-counter medication is required for this concern. Focus on comfort, hydration, and monitoring, and consult a pediatrician before giving any medicine."
                ]
        elif has_dizzy:
            recs["otc_medications"] = [
                "Meclizine HCl (Bonamine) 25mg chewable tablet for spinning dizziness (vertigo) or motion discomfort (may cause drowsiness; consult doctor if pregnant)",
                "Rest seated or lying still in a cool space and sip plain room-temperature water slowly"
            ]
        elif has_singaw:
            recs["otc_medications"] = [
                "Hexetidine (Bactidol) oral antiseptic gargle for 30 seconds twice daily after meals (do not swallow)",
                "Miconazole Oral Gel (Daktarin) or Benzydamine (Difflam) soothing spray/gel for painful mouth sores (singaw)"
            ]
        elif has_eye:
            recs["otc_medications"] = [
                "Lubricating Artificial Tears (Tears Naturale II / Eye Mo Moisturizing) — 1-2 drops as needed for gritty, dry, or irritated eyes",
                "Cetirizine (Alnix / Allerta) 10mg once daily ONLY if eye itchiness is triggered by allergies (never use steroid drops without a doctor)"
            ]
        elif has_fungal:
            recs["otc_medications"] = [
                "Clotrimazole Cream (Canesten 1%) — Apply a thin layer to clean, dry affected skin twice daily for ringworm (buni) or athlete's foot",
                "Keep skin area completely dry and clean; avoid sharing towels or footwear"
            ]
        elif has_constipation:
            recs["otc_medications"] = [
                "Sennosides (Senokot) or Bisacodyl (Bisacod / Dulcolax) — Short-term bedtime OTC relief for occasional constipation",
                "Increase water intake and high-fiber fruits (papaya, prunes, oats) before relying on stimulant laxatives"
            ]
        elif has_tooth:
            recs["otc_medications"] = [
                "Mefenamic Acid (Dolfenal) 500mg or Naproxen Sodium (Flanax) taken after meals for acute dental pain",
                "Warm saltwater mouth rinse (1/2 tsp salt in warm water) every 3-4 hours to soothe inflamed gums",
                "Consult a licensed dentist promptly for dental evaluation and treatment"
            ]
        elif has_throat:
            recs["otc_medications"] = [
                "Benzydamine (Difflam) or Strepsils / Dequadin lozenge dissolved slowly every 2-3 hours for throat pain",
                "Hexetidine (Bactidol) or Povidone-Iodine (Betadine) antiseptic throat gargle for 30 seconds twice daily (do not swallow)"
            ]
        elif has_body_pain:
            recs["otc_medications"] = [
                "Topical Relief: Salonpas Medicated Patch or Diclofenac (Voltaren Emulgel) applied directly over the sore muscle or joint",
                "Naproxen Sodium (Flanax) or Ibuprofen + Paracetamol (Alaxan FR) taken after meals if oral relief is needed (choose only ONE oral pain reliever)"
            ]
        elif has_headache:
            recs["otc_medications"] = [
                "Paracetamol (Biogesic / Tempra) 500mg or Saridon as needed for tension headache (max 4,000mg Paracetamol/24 hours)",
                "Ibuprofen (Advil / Medicol Advance) 200mg-400mg taken after meals for throbbing headache or migraine (choose only ONE pain reliever)"
            ]
        elif has_fever:
            recs["otc_medications"] = [
                "Paracetamol (Biogesic / Tempra) 500mg every 4-6 hours as needed for fever (max 4,000mg/day)"
            ]
        elif has_cough:
            if has_wet_cough:
                recs["otc_medications"] = [
                    "Vitex negundo L. (Ascof Lagundi) 600mg — DOH-recognized Philippine herbal cough relief",
                    "Carbocisteine (Solmux) 500mg or Ambroxol (Mucosolvan) to loosen and clear thick phlegm (choose ONE cough medicine)"
                ]
            elif has_dry_cough:
                recs["otc_medications"] = [
                    "Butamirate Citrate (Sinecod Forte) or Dextromethorphan (Robitussin DX) for persistent dry, hacking cough without phlegm",
                    "Nin Jiom Pei Pa Koa herbal soothing syrup or warm calamansi with honey for throat tickle"
                ]
            else:
                recs["otc_medications"] = [
                    "Vitex negundo L. (Ascof Lagundi) or Carbocisteine (Solmux) if cough has phlegm",
                    "Butamirate Citrate (Sinecod Forte) or Robitussin DX if cough is dry without phlegm (choose ONE matching your cough type)"
                ]
        elif has_colds:
            recs["otc_medications"] = [
                "Phenylephrine + Chlorphenamine + Paracetamol (Neozep Forte / Decolgen / Bioflu) for clogged nose and colds (avoid if hypertensive or pregnant)",
                "Cetirizine (Alnix / Virlix) or Loratadine (Allerta / Claritin) 10mg once daily for sneezing and allergic rhinitis"
            ]
        elif has_kabuhi:
            recs["otc_medications"] = [
                "Sodium Alginate + Sodium Bicarbonate (Gaviscon Double Action) — Fast-acting liquid or chewable tablet to coat and soothe stomach acid",
                "Aluminum Hydroxide + Magnesium Hydroxide + Simethicone (Kremil-S / Maalox) — Chew 1 tablet to neutralize excess stomach acid and gas (eat a light biscuit first)"
            ]
        elif has_stomach:
            if has_fluid_loss:
                recs["otc_medications"] = [
                    "Oral Rehydration Salts (Hydrite) — Essential fluid and electrolyte replacement specifically for diarrhea or vomiting",
                    "Loperamide (Diatabs / Imodium) — For acute non-bloody watery diarrhea in adults (avoid if high fever or blood in stool)"
                ]
            else:
                recs["otc_medications"] = [
                    "Sodium Alginate (Gaviscon Double Action) or Antacid (Maalox / Kremil-S) for hyperacidity, heartburn, and gas",
                    "Hyoscine-N-Butylbromide (Buscopan) 10mg if experiencing sharp stomach cramps or abdominal spasms"
                ]
        elif has_urinary:
            recs["otc_medications"] = [
                "Drink 2.5 to 3 liters of clean drinking water daily to help flush urinary tract bacteria",
                "Urgent clinical urinalysis test recommended for tailored prescription antibiotic treatment"
            ]
        elif has_menstrual:
            recs["otc_medications"] = [
                "Mefenamic Acid (Dolfenal) 500mg taken with meals at the first onset of menstrual cramps",
                "Ibuprofen (Medicol Advance) 200mg-400mg after meals to reduce uterine cramping"
            ]
        elif has_rash:
            recs["otc_medications"] = [
                "Cetirizine (Alnix / Virlix) 10mg once daily for allergic itch, bumps, and hives",
                "Calamine lotion applied topically over clean skin to soothe localized itching"
            ]
        elif has_insomnia:
            recs["otc_medications"] = [
                "No OTC pain reliever (such as Paracetamol/Biogesic) is needed for trouble sleeping — prioritize sleep hygiene and relaxation first.",
                "Melatonin (e.g., Sleepwell 3mg) — Optional short-term sleep-cycle supplement 30–60 minutes before bedtime (consult a doctor or pharmacist first if pregnant, breastfeeding, or taking other medications)."
            ]
        elif has_general_pain:
            recs["otc_medications"] = [
                "Paracetamol (Biogesic) 500mg as needed for mild to moderate pain or discomfort (max 4,000mg/day)",
                "Consult a licensed physician or pharmacist for tailored medication guidance."
            ]
        else:
            recs["otc_medications"] = [
                "No specific over-the-counter medication is required for this concern. Follow the diet and lifestyle care steps below, and consult a licensed physician or pharmacist if symptoms persist."
            ]

    if not recs.get("foods_to_eat"):
        if has_tooth:
            recs["foods_to_eat"] = [
                "Soft, lukewarm foods that require minimal chewing (lugaw, mashed potatoes, warm clear soup)",
                "Lukewarm water and non-acidic fruit smoothies"
            ]
        elif has_throat:
            recs["foods_to_eat"] = [
                "Warm soothing water with calamansi and a spoonful of honey",
                "Warm chicken broth, lugaw, and soft steamed vegetables",
                "Plenty of room-temperature clean drinking water"
            ]
        elif has_urinary:
            recs["foods_to_eat"] = [
                "Plenty of fresh clean drinking water (at least 8-10 glasses daily)",
                "Fresh coconut water (buko juice) and unsweetened cranberry juice",
                "Water-rich fruits like watermelon, cucumber, and melon"
            ]
        elif has_menstrual:
            recs["foods_to_eat"] = [
                "Warm herbal tea (ginger tea / chamomile) to soothe uterine spasms",
                "Magnesium and iron-rich foods (spinach, bananas, dark chocolate)",
                "Warm soup and plenty of hydration"
            ]
        elif has_dizzy or has_headache:
            recs["foods_to_eat"] = [
                "Plenty of clean drinking water and oral electrolyte fluids to prevent dehydration",
                "Light, easy-to-digest meals (oatmeal, bananas, whole-grain crackers)",
                "Warm soothing ginger tea (salabat) or clear broth"
            ]
        elif has_kabuhi:
            recs["foods_to_eat"] = [
                "Light carbohydrate snack (SkyFlakes, crackers, bread, or a ripe banana) to quickly restore blood sugar",
                "Warm lugaw (congee) or clear chicken broth to gently nourish an empty stomach",
                "Warm water or warm ginger tea (salabat) to ease stomach spasms and fluttering"
            ]
        elif has_stomach:
            recs["foods_to_eat"] = [
                "BRAT diet: Bananas, Rice porridge (lugaw), Applesauce, Toast",
                "Clear broth, warm water, and electrolyte replacement solutions",
                "Plain crackers and boiled potatoes"
            ]
        elif has_insomnia:
            recs["foods_to_eat"] = [
                "Warm milk or caffeine-free chamomile tea 30–60 minutes before bedtime",
                "Light sleep-friendly snacks (ripe banana, oats, or a small handful of almonds)",
                "Plenty of water earlier in the day (sip lightly at night to avoid waking up to urinate)"
            ]
        else:
            recs["foods_to_eat"] = [
                "Warm chicken soup or clear broth (tinola / sinigang broth)",
                "Fresh fruits rich in vitamin C (calamansi, oranges, papayas)",
                "Plenty of clean drinking water (at least 8-10 glasses daily)"
            ]

    if not recs.get("foods_to_avoid"):
        if has_tooth:
            recs["foods_to_avoid"] = [
                "Ice-cold drinks and extremely hot soups (temperature shock triggers)",
                "Sugary candies, sweet sodas, and hard crunchy foods that stress teeth"
            ]
        elif has_throat:
            recs["foods_to_avoid"] = [
                "Ice-cold beverages and icy desserts",
                "Spicy chili dishes, sour vinegars, and dry crunchy chips that scratch the throat"
            ]
        elif has_urinary:
            recs["foods_to_avoid"] = [
                "Coffee, commercial energy drinks, and highly caffeinated sodas",
                "Alcohol, spicy foods, and artificial sweeteners which irritate the bladder"
            ]
        elif has_menstrual:
            recs["foods_to_avoid"] = [
                "Excessive caffeine and commercial energy drinks (can worsen uterine cramping)",
                "High-sodium salty snacks which increase bloating and water retention"
            ]
        elif has_dizzy or has_headache:
            recs["foods_to_avoid"] = [
                "Excessive caffeine, coffee, and commercial energy drinks",
                "Alcoholic beverages and fermented drinks",
                "Salty, heavily processed foods and artificial sweeteners"
            ]
        elif has_kabuhi:
            recs["foods_to_avoid"] = [
                "Coffee, 3-in-1 coffee, energy drinks, and strong caffeine (especially on an empty stomach!)",
                "Carbonated sodas, sour vinegar dishes, and citrus juices",
                "Spicy or greasy foods that irritate an empty stomach lining",
                "Skipping meals or prolonging hunger ('pagpalipas sa gutom')"
            ]
        elif has_stomach:
            recs["foods_to_avoid"] = [
                "Spicy, oily, or deep-fried foods",
                "Carbonated sodas, citrus drinks, and sour vinegar dishes",
                "Dairy products like whole milk, cheese, and heavy cream"
            ]
        elif has_insomnia:
            recs["foods_to_avoid"] = [
                "Coffee, energy drinks, black/green tea, and caffeinated sodas after 2:00 PM",
                "Heavy, greasy, spicy, or high-sugar meals within 2–3 hours of bedtime",
                "Alcohol and nicotine (disrupt deep restorative sleep)"
            ]
        else:
            recs["foods_to_avoid"] = [
                "Oily, greasy, and hard-to-digest street foods",
                "Ice-cold drinks and high-sugar sodas",
                "Alcohol and smoking"
            ]

    if not recs.get("lifestyle_changes"):
        if has_tooth:
            recs["lifestyle_changes"] = [
                "Avoid chewing on the affected side of your mouth",
                "Rinse gently with warm saltwater; avoid poking cavities with toothpicks or needles",
                "Book an appointment with a licensed dentist for dental filling or evaluation"
            ]
        elif has_throat:
            recs["lifestyle_changes"] = [
                "Rest your vocal cords — avoid loud talking, shouting, or whispering",
                "Gargle with warm salt water or antiseptic mouthwash twice daily",
                "Avoid cigarette smoke, vaping, and dusty environments"
            ]
        elif has_body_pain:
            recs["lifestyle_changes"] = [
                "Apply cold pack for acute swelling within first 48 hours, or warm compress for chronic muscle stiffness",
                "Rest the affected limb; elevate your foot or leg when resting to reduce swelling",
                "Wear well-cushioned, supportive footwear and avoid prolonged continuous standing"
            ]
        elif has_urinary:
            recs["lifestyle_changes"] = [
                "Never hold your urine (ihi) — urinate promptly whenever you feel the urge",
                "Wipe from front to back after using the restroom to prevent bacterial contamination",
                "Get a routine urinalysis done at a local diagnostic clinic"
            ]
        elif has_menstrual:
            recs["lifestyle_changes"] = [
                "Place a warm compress or hot water bottle across your lower abdomen (puson)",
                "Engage in gentle stretching or rest with legs elevated",
                "Track your monthly cycle dates for patterns"
            ]
        elif has_headache:
            recs["lifestyle_changes"] = [
                "Rest in a quiet, dark, well-ventilated room with eyes closed",
                "Apply a cold cloth or ice pack wrapped in a towel to forehead and temples",
                "Take a break from computer monitors, smartphones, and harsh fluorescent lighting",
                "Seek immediate emergency care if headache is sudden, explosive, or accompanied by confusion"
            ]
        elif has_dizzy:
            recs["lifestyle_changes"] = [
                "Sit or lie down flat immediately until the spinning or lightheadedness passes",
                "Avoid sudden standing or abrupt head tilting movements",
                "Ensure your environment has good airflow and avoid hot, stuffy places",
                "Seek emergency medical evaluation if dizziness is accompanied by chest pain, limb numbness, or slurred speech"
            ]
        elif has_kabuhi:
            recs["lifestyle_changes"] = [
                "Eat small, frequent meals on regular hours — never let your stomach stay completely empty",
                "Never drink coffee or caffeine without eating breakfast or a snack first",
                "Rest in a comfortable, relaxed sitting position and take slow, deep breaths to calm abdominal fluttering and palpitations",
                "Consult a physician at a clinic or RHU if fluttering is accompanied by severe chest pressure, black tarry stools, or persistent vomiting"
            ]
        elif has_insomnia:
            recs["lifestyle_changes"] = [
                "Put away phones, TVs, and bright screens at least 30–60 minutes before bed",
                "Keep your room cool, dark, and quiet, and stick to a regular sleep/wake schedule",
                "Practice slow deep breathing (inhale 4s, hold 4s, exhale 6s) or gentle stretching to unwind",
                "Consult a doctor if trouble sleeping lasts more than 2 weeks or severely affects daytime function"
            ]
        else:
            recs["lifestyle_changes"] = [
                "Get at least 7-8 hours of restful, uninterrupted sleep",
                "Maintain proper hydration with at least 8 glasses of water daily",
                "Monitor your temperature and symptoms; consult a doctor if symptoms persist past 48 hours"
            ]

def _apply_prescription_safety_guard(
    data: dict,
    prescriptions_text: Optional[str],
    profile: Optional[dict] = None,
) -> None:
    """
    Deterministic clinical guardrail for saved Doctor Prescriptions:
    1. Strictly isolated from Dependent consultations and RED emergencies.
    2. Programmatically blocks duplicate/clashing OTC medications (NSAID overlap, Paracetamol overlap,
       and oral decongestants clashing with BP maintenance medications).
    3. Guarantees a visible Doctor Prescription Safety Note naming saved prescriptions so patients
       always see that their doctor prescriptions were checked.
    """
    p = profile or {}
    if p.get("is_dependent"):
        return
    rx_raw = (prescriptions_text or "").strip()
    if (
        not rx_raw
        or rx_raw.lower().startswith("no doctor prescriptions")
        or rx_raw.lower().startswith("not applicable")
    ):
        return

    tier = str(data.get("triage_tier") or "").upper().strip()
    if tier == "RED":
        return

    recs = data.get("recommendations")
    if not isinstance(recs, dict):
        return
    otc_list = recs.get("otc_medications")
    if not isinstance(otc_list, list):
        otc_list = []

    # Extract concise prescribed medicine names from structured context lines
    med_matches = re.findall(r"Prescribed Medicine:\s*([^|\n]+)", rx_raw, flags=re.IGNORECASE)
    meds_clean = [m.strip() for m in med_matches if m.strip() and m.strip().lower() != "not specified"]
    rx_lower = rx_raw.lower()

    nsaid_rx = ("mefenamic", "ibuprofen", "celecoxib", "naproxen", "aspirin", "diclofenac", "meloxicam", "ketorolac", "ponstan", "dolfenal", "medicol", "advil", "alaxan", "flanax")
    para_rx = ("paracetamol", "acetaminophen", "biogesic", "tempra", "bioflu", "neozep", "decolgen", "alaxan", "tuseran", "rexidol")
    bp_rx = ("losartan", "amlodipine", "metoprolol", "atenolol", "valsartan", "telmisartan", "nifedipine", "captopril", "enalapril", "hydrochlorothiazide", "carvedilol", "bisoprolol")

    has_nsaid_rx = any(k in rx_lower for k in nsaid_rx)
    has_para_rx = any(k in rx_lower for k in para_rx)
    has_bp_rx = any(k in rx_lower for k in bp_rx)

    otc_nsaid_block = ("ibuprofen", "medicol", "advil", "alaxan", "mefenamic", "dolfenal", "ponstan", "naproxen", "flanax", "aspirin")
    otc_para_block = ("paracetamol", "acetaminophen", "biogesic", "tempra", "bioflu", "neozep", "decolgen", "alaxan", "tuseran", "rexidol")
    otc_decong_block = ("neozep", "bioflu", "decolgen", "phenylephrine", "pseudoephedrine", "symdex")

    filtered_otc = []
    removed_reasons = []
    for item in otc_list:
        s = str(item)
        sl = s.lower()
        # Keep explicit safety/note lines intact
        if s.strip().startswith("⚠️") or s.strip().startswith("📋") or "note:" in sl or "do not" in sl:
            filtered_otc.append(s)
            continue
        if has_nsaid_rx and any(k in sl for k in otc_nsaid_block):
            removed_reasons.append("NSAID overlap")
            continue
        if has_para_rx and any(k in sl for k in otc_para_block):
            removed_reasons.append("Paracetamol overlap")
            continue
        if has_bp_rx and any(k in sl for k in otc_decong_block):
            removed_reasons.append("Blood-pressure decongestant clash")
            continue
        filtered_otc.append(s)

    # Remove dangling "Choose only ONE..." multi-pill warning if fewer than 2 actual medication items remain
    non_note_meds = [
        x for x in filtered_otc
        if not (x.strip().startswith("⚠️") or x.strip().startswith("📋") or "choose only one" in x.lower())
    ]
    if len(non_note_meds) < 2:
        filtered_otc = [x for x in filtered_otc if "choose only one" not in x.lower()]

    rx_summary = ", ".join(meds_clean[:3]) if meds_clean else "active doctor prescription on file"
    combined_otc_lower = " ".join(filtered_otc).lower()
    already_mentions_rx = (
        "prescription" in combined_otc_lower
        or "prescribed" in combined_otc_lower
        or any(m.lower().split()[0] in combined_otc_lower for m in meds_clean if len(m.split()[0]) >= 4)
    )

    if not already_mentions_rx:
        extra_warn = ""
        if has_nsaid_rx:
            extra_warn = " Other NSAIDs (like Ibuprofen/Alaxan FR) were filtered out to prevent double-dosing."
        elif has_para_rx:
            extra_warn = " Additional Paracetamol products were filtered out to prevent accidental overdose."
        elif has_bp_rx:
            extra_warn = " Oral decongestants (like Neozep/Bioflu) were avoided because they can raise blood pressure."
        filtered_otc.append(
            f"📋 Doctor Prescription Note: Factored in your saved prescription ({rx_summary}).{extra_warn} Do not stop prescribed medications or combine overlapping drugs without consulting your doctor."
        )

    recs["otc_medications"] = filtered_otc


_RESPIRATORY_RX_NAMES = re.compile(
    r"\b(?:salbutamol|needair|amoxi[cs]i[l]{1,2}in|cefuroxime|zinnat|"
    r"co[\s\-‑–]*amoxiclav|augmentin)\b", re.IGNORECASE
)


def _apply_respiratory_rx_note(data: dict, language: str, user_text: str = "") -> None:
    # [RX-01] Keep prescription medicines out of the OTC card. Put the notice in the chat reply.
    recs = data.get("recommendations")
    if isinstance(recs, dict) and isinstance(recs.get("otc_medications"), list):
        recs["otc_medications"] = [
            item for item in recs["otc_medications"] if not _RESPIRATORY_RX_NAMES.search(str(item))
        ]

    reply = data.get("reply")
    if data.get("triage_tier") == "RED" or data.get("is_auto_red_emergency") or not isinstance(reply, str):
        return

    name_aliases = {
        "salbutamol": "salbutamol",
        "needair": "salbutamol (Needair)",
        "amoxicillin": "amoxicillin",
        "amoxiciilin": "amoxicillin",
        "cefuroxime": "cefuroxime",
        "zinnat": "cefuroxime (Zinnat)",
        "co-amoxiclav": "co-amoxiclav",
        "co amoxiclav": "co-amoxiclav",
        "augmentin": "co-amoxiclav (Augmentin)",
    }
    source_text = f"{user_text} {reply}"
    found = []
    for match in _RESPIRATORY_RX_NAMES.finditer(source_text):
        key = re.sub(r"\s+", " ", match.group().lower()).strip()
        key = key.replace("‑", "-").replace("–", "-")
        found.append(name_aliases.get(key, key))
    user_lower = _normalize_clinical_typos(user_text)
    if not found and re.search(r"\b(gihubak|nag[- ]?hubak|hubak|asthma|hika|wheez\w*)\b", user_lower):
        found.append("salbutamol (Needair)")
    elif not found and re.search(
        r"\b(upper\s+respiratory|ubo.*sip[- ]?on|sip[- ]?on.*ubo|ubo.*hilanat|hilanat.*ubo|"
        r"sore\s+throat.*sip[- ]?on|sip[- ]?on.*sore\s+throat)\b",
        user_lower,
    ):
        found.extend(["amoxicillin", "cefuroxime (Zinnat)", "co-amoxiclav (Augmentin)"])
    names = ", ".join(dict.fromkeys(found))
    if not names:
        return
    lang = (language or "").lower()
    if "bisaya" in lang or "cebuano" in lang:
        if "salbutamol" in names.lower():
            note = f"Reference lang ang {names} para sa hubak. Kinahanglan og reseta ug assessment sa doktor."
        else:
            note = (
                f"Reference lang ang {names}. Ang symptoms dili pa makapamatuod nga bacterial infection. "
                "Kinahanglan nga doktor ang modesisyon kung kinahanglan ba ang antibiotic ug unsa ang angay nga reseta."
            )
    elif "tagalog" in lang or "filipino" in lang or "taglish" in lang:
        note = f"Sa Pilipinas, kailangan ng reseta ng doktor para sa {names}."
    else:
        note = f"In the Philippines, a doctor's prescription is required for {names}."
    if note not in reply:
        data["reply"] = f"{reply.rstrip()}\n\n{note}"


def _current_date_question_reply(
    message: str,
    language_preference: str,
    current_pht: datetime,
) -> Optional[str]:
    """Answer direct current-year/date questions from the backend clock, not model memory."""
    text = re.sub(r"[^a-z0-9\s]", " ", str(message or "").lower())
    text = re.sub(r"\s+", " ", text).strip()
    if not text:
        return None

    asks_year = bool(
        re.search(r"\bwhat(?: is| s)? (?:the )?(?:current )?year\b", text)
        or re.search(r"\bwhat year (?:is it|are we in|is it now|is now|today)\b", text)
        or re.search(r"\b(?:unsa|unsay) (?:na )?(?:year|tuig)(?: (?:karon|ron|karoon|today|now))?\b", text)
        or re.search(r"\b(?:anong|ano na) (?:taon|year)(?: (?:ngayon|today|now))?\b", text)
    )
    asks_date = bool(
        re.search(r"\bwhat(?: is| s)? (?:the )?(?:current )?date\b", text)
        or re.search(r"\bwhat date (?:is it|is it today|today|now)\b", text)
        or re.search(r"\b(?:unsa|unsay) (?:na )?(?:date|petsa)(?: (?:karon|ron|karoon|today|now))?\b", text)
        or re.search(r"\b(?:anong|ano na) (?:petsa|date)(?: (?:ngayon|today|now))?\b", text)
    )
    if not asks_year and not asks_date:
        return None

    year = current_pht.strftime("%Y")
    full_date = current_pht.strftime("%A, %B %d, %Y")
    preference = str(language_preference or "").lower()
    if "tagalog" in preference or "filipino" in preference or "anong " in text or "ngayon" in text:
        if asks_date:
            return f"Ang petsa ngayon sa Philippine Time ay {full_date}."
        return f"{year} na ang kasalukuyang taon sa Philippine Time."
    if "english" in preference or "what " in text or "today" in text or "now" in text:
        if asks_date:
            return f"The current date in Philippine Time is {full_date}."
        return f"The current year in Philippine Time is {year}."
    if asks_date:
        return f"Karon kay {full_date} sa Philippine Time (PHT)."
    return f"{year} na karon sa Philippine Time (PHT), bro."


async def call_gemini_analysis(
    symptoms_text: str, 
    profile: dict, 
    history_text: str, 
    language_preference: str,
    active_medication: Optional[str] = None,
    ai_mode: str = "deep",
    chat_history: Optional[list] = None,
    is_answering_questions: Optional[bool] = None,
    skip_questions: Optional[bool] = False,
    health_tracker_summary: Optional[str] = None,
    recent_dialogue: Optional[list] = None,
    prescriptions_text: Optional[str] = None,
) -> dict:
    p = profile or {}
    prof_name = p.get('full_name', '')

    # Use an authoritative date from the backend so the model cannot guess a stale year.
    pht_timezone = timezone(timedelta(hours=8), name="PHT")
    current_pht = datetime.now(pht_timezone)
    current_pht_text = current_pht.strftime("%A, %B %d, %Y %I:%M %p")
    date_reply = _current_date_question_reply(symptoms_text, language_preference, current_pht)
    if date_reply:
        return {
            "triage_tier": "MONITOR",
            "severity_score": 0,
            "reply": date_reply,
            "clarifying_questions": [],
            "behavioral_insight": "Answered using the current Philippine Time date.",
            "recommendations": {
                "otc_medications": [],
                "foods_to_eat": [],
                "foods_to_avoid": [],
                "lifestyle_changes": [],
            },
            "is_social": True,
        }

    # 0. Instant Social Fast-Path: Greetings, Gratitude, Closures (Zero Latency, Zero Rogue Cards, Zero Quota Consumption)
    is_dep = bool(p.get('is_dependent'))
    dep_rel = p.get('relationship', 'Dependent')
    recent_sym_found = ""
    recent_is_offline = False
    if history_text:
        first_hist_line = history_text.split('\n')[0]
        if "[Checked while Offline]" in first_hist_line or ("PRIOR CONSULTATION" in first_hist_line and len(history_text.split('\n')) > 1 and "[Checked while Offline]" in history_text.split('\n')[1]):
            recent_is_offline = True
        m = re.search(r'Symptom:\s*([^|\n]+)', history_text)
        if m:
            recent_sym_found = m.group(1).strip()
        else:
            m2 = re.search(r'Symptoms Reported:\s*([^|\n]+)', history_text)
            if m2:
                recent_sym_found = m2.group(1).strip()

    clean_display_user_name = sanitize_display_name(prof_name)
    prof_display_name = prof_name if is_dep else clean_display_user_name

    is_social_chat, social_cat, social_fallback_reply = check_social_greeting_or_gratitude(
        symptoms_text,
        user_name=clean_display_user_name,
        recent_symptom=recent_sym_found,
        is_dependent=is_dep,
        dependent_name=prof_name if is_dep else "",
        dependent_rel=dep_rel if is_dep else "",
        recent_is_offline=recent_is_offline
    )

    # ML Prediction with Confidence Guard (combine recent chat session context with current message so Turn 2 answers retain Turn 1 symptom context)
    prior_session_text = " ".join([str(h).strip() for h in (chat_history or [])[-2:] if h and str(h).strip()])
    full_symptom_context = f"{prior_session_text}\n{symptoms_text}".strip() if prior_session_text else symptoms_text
    features = extract_symptom_features(full_symptom_context)
    predicted_disease, ml_prompt_hint = predict_disease_with_confidence(features)
    detected_language = detect_user_language(
        symptoms_text,
        chat_history=chat_history,
        recent_dialogue=recent_dialogue,
    )
    
    language_instruction = f"Strict Language Rule: The user explicitly selected {language_preference}. You MUST reply entirely in {language_preference}."
    if language_preference == "Auto Detect":
        language_instruction = f"""
    Strict Language Rule: You MUST match the language and tone of the user's input and ongoing conversation thread. (DETECTED: {detected_language})
    - NEVER randomly switch from Bisaya to Tagalog (or vice versa) mid-conversation!
    - If the user types in English (or answers survey questions in English), you MUST reply entirely in English. NEVER reply in Tagalog or Bisaya if the user communicated in English.
    - If the user types in a mix of Tagalog and English (Taglish), reply in natural Taglish.
    - If the user types in a mix of Bisaya and Tagalog (Bisalog), reply in natural Bisalog.
    - If the user types in a mix of Bisaya and English, reply in natural everyday Bisaya-English mix (Everyday Bislish).
    - If the user types in Cebuano (Bisaya), reply in NATURAL, MODERN EVERYDAY CEBUANO (BISAYA). Avoid slipping Tagalog words like "kaya", "ngayon", "iyong", "hindi", or "paki-sagot" into Bisaya replies!
    - If the user types purely in Tagalog, reply entirely in Tagalog.
    - If the user types purely in English, reply entirely in English.

    CRITICAL MODERN BISAYA / CEBUANO CONVERSATIONAL CLINICAL RULES:
    * USE SIMPLE, EVERYDAY CEBUANO commonly spoken in casual conversations in the Philippines (Cebu, Bohol, Davao, Northern Mindanao). Sound like a real, caring, friendly clinic nurse or doctor.
    * ACCESSIBILITY FOR SENIORS: Make the language exceptionally easy for older adults, elderly patients, and people with limited education to understand. Prefer familiar everyday words and short, clear sentences.
    * NO INVENTED TRANSLATIONS: NEVER invent or coin strange literal translations from English. If a Cebuano word is uncertain, use familiar clinical loanwords alongside clear Cebuano (e.g. "magpa-checkup", "clinic", "dehydrated").
    * CLINICAL SAFETY: Preserve medical accuracy and never simplify away critical warnings, medication dosages, or red-flag emergency advice.
    * BANNED TRANSLATION MISTAKES & HALLUCINATIONS (STRICT):
      - NEVER say "nasubo ko nga nadungog" or "nasubo ko" for symptoms or illness (e.g. "Nasubo ko nga nadungog nga gihilantan ka"). "Subo" means mourning, deep sorrow, or grief like someone died! NEVER make dramatic customer service apologies. ALWAYS acknowledge naturally like a friendly clinic nurse or doctor: "Nakasabot ko nga gihilantan ka karon...", "Pasensya kaayo nga gihilantan ka...", or jump directly to the evaluation: "Aron matabangan ka sa hustong paagi, palihug tubaga kining mga pangutana sa ubos...".
      - NEVER say "Sabton nako..." (awkward literal phrasing). Use "Nakasabot ko..." instead.
      - NEVER say "magpatingog ka sa doktor" or "ipatingog sa doktor" (nonsense literal translation of 'sound out/call'). ALWAYS say "magpa-checkup ka sa doktor", "magpakonsulta ka sa doktor", or "moadto ka sa pinakaduol nga klinika o RHU".
      - NEVER say "dato og tubig" or "dato og bitamina" for "rich in water / rich in vitamins". "Dato" means wealthy with money! ALWAYS say "tubigon nga mga prutas" or "mga prutas nga daghan og tubig" (e.g. pakwan, melon, oranges), and "daghan og Vitamin C / bitamina".
      - NEVER say "kuhaa ang tambal" for "take medicine". ALWAYS say "imna ang tambal" (e.g. "Imna ang Biogesic 500mg pagkahuman og kaon"). IMPORTANT: "imna" means DRINK/SWALLOW — NEVER say "imna og tubig" for cleaning a wound! For wounds/cuts, ALWAYS say "hugasi og limpyo nga tubig ug sabon" (wash with clean water and soap).
      - NEVER use ancient or awkward words like "balatian" (use "sakit", "trangkaso", or "sintomas"), "pagpaalim" (use "aron maulian ka" or "para dali ka maayo"), "pahimangno" or "pahimangnoa" (use "pahinumdom", "bantayi kini", or "ingna ko"), "kapintas" (use "grabe ang kasakit"), "pagbug-at og butang" (use "pag-alsa og bug-at"), or "kaunuran" (use "muscle o kasukasuan").
      - NEVER say "kasingkasing" when discussing chest discomfort/pain. Say "huot o sakit sa dughan".
      - NEVER say "pahulay sa kalinaw" for resting (it sounds like RIP). Say "pahulay og maayo / tarong".
      - NEVER say "bugnaw nga pislit" for cold compress. Say "bugnaw nga panapton o bimpo sa agtang".
      - Freely and naturally use familiar clinical loanwords that all Bisaya speakers use: "hilanat / fever", "ubo", "sipon", "reseta", "doktor", "clinic / RHU", "dehydrated", "bimpo / ice pack", "dose", "checkup", "konsulta".

    * SPECIAL CLINICAL HANDLING FOR "KABUHI" / "GIKABUHI" (CRITICAL PHILIPPINE / VISAYAN SYNDROME):
      - In Visayan (Cebuano/Boholano/Ilonggo/Mindanao) and Filipino culture, "KABUHI" refers to TWO VERY DIFFERENT CLINICAL CONDITIONS. You MUST determine which one the patient is suffering from:
        1. CLASSIC "KABUHI" (Fasting / Skipped Meals / Coffee Jitters / Hypoglycemia / Epigastric Flutter):
           - PRIMARY TRIGGERS: Skipping meals ("nalipasan og kaon / nalipasan ng gutom"), drinking TOO MUCH COFFEE / CAFFEINE (especially 3-in-1 coffee or black coffee on an empty stomach), physical exhaustion, or sudden stress/anxiety ("kaba-kaba").
           - SYMPTOMS: A fluttering or pulsating sensation in the upper stomach / solar plexus ("nagpitik-pitik o nagkurog ang ulu-ulo sa tiyan"), cold sweats ("panugnaw / paningot og bugnaw"), shaking hands or knees, dizziness, sudden weakness ("luya / kalipong"), and hunger spasms.
           - CRITICAL RULE (WHAT NEVER TO SAY): NEVER tell a patient with classic kabuhi "likayi ang paghigda human og kaon" (avoid lying down after eating) or assume they overate! They usually have NOT eaten! Telling them not to lie down after eating is clinically absurd when they skipped a meal or drank coffee on an empty stomach.
           - CLINICAL ADVICE & TREATMENT:
             * Advise them to immediately eat a light, easy-to-digest carbohydrate snack (e.g. crackers, biscuit, warm lugaw/soup, or ripe banana) or sip warm water with a small amount of sugar to raise blood sugar.
             * Drink warm water or warm ginger tea (salabat) to soothe stomach spasms.
             * If stomach acid is burning from coffee or fasting, suggest a chewable antacid like Kremil-S or Gaviscon to neutralize acid.
             * Instruct them to strictly avoid coffee, caffeine, energy drinks, and soda on an empty stomach.
             * Advise resting in a comfortable sitting or semi-reclined position with deep, calm breaths.
        2. POST-MEAL DYSPEPSIA / ACID REFLUX:
           - PRIMARY TRIGGERS: Eating a very heavy, oily, or spicy meal, or lying down flat immediately after a full meal.
           - SYMPTOMS: Sour burping / regurgitation, burning sensation behind the breastbone (heartburn), post-meal bloating.
           - In this case only, advising not to lie down within 2-3 hours after eating is appropriate.
        """

    prof_gender = p.get('gender', 'Not specified')
    prof_pregnancy = p.get('pregnancy_status', 'None')
    prof_religion = p.get('religion', 'Not specified')
    prof_civil_status = p.get('civil_status', 'Not specified')
    prof_location = p.get('location', 'Not specified')
    prof_age = p.get('age', 'Not specified')
    prof_height = p.get('height', 'Not specified')
    prof_weight = p.get('weight', 'Not specified')
    prof_bmi = p.get('bmi', 'Not specified')
    prof_allergies = p.get('allergies', 'None')
    prof_chronic = p.get('chronic_condition', 'None')
    prof_meds = p.get('current_medications', 'None')
    active_tracker_text = active_medication if active_medication else "None currently running."
    prescriptions_block = (
        prescriptions_text.strip()
        if prescriptions_text and prescriptions_text.strip()
        else "No doctor prescriptions on file."
    )
    health_tracker_text = (
        health_tracker_summary.strip()
        if health_tracker_summary and health_tracker_summary.strip()
        else "No Health Tracker check-ins recorded yet."
    )

    is_turn_2 = is_answering_clarifying_questions(
        symptoms_text,
        chat_history,
        is_answering_questions,
        skip_questions,
        recent_dialogue=recent_dialogue,
    )
    # Instant Auto-RED Emergency Fast-Path (14 life-threatening categories):
    # Immediately bypass Step 1 clarifying questions without affecting regular GREEN/YELLOW symptom intake!
    is_auto_red, auto_red_reason = (False, "") if is_social_chat else detect_auto_red_emergency(symptoms_text)
    if is_auto_red:
        is_turn_2 = True
    followup_mode = classify_conversational_followup(
        symptoms_text=symptoms_text,
        history_text=history_text,
        chat_history=chat_history,
        recent_dialogue=recent_dialogue,
        is_social_chat=is_social_chat,
        is_turn_2=is_turn_2,
    )

    # Format full alternating conversation transcript (Patient + SymptoAid AI) if available; fallback to user-only chat_history
    chat_thread_context = ""
    if recent_dialogue:
        dialogue_lines = []
        for turn in recent_dialogue[-6:]:
            if not isinstance(turn, dict):
                continue
            role_lbl = "Patient" if turn.get("role") == "user" else "SymptoAid AI"
            turn_txt = str(turn.get("text", "")).strip()
            if turn_txt:
                if len(turn_txt) > 320:
                    turn_txt = turn_txt[:317] + "..."
                dialogue_lines.append(f"- {role_lbl}: \"{turn_txt}\"")
        if dialogue_lines:
            chat_thread_context = (
                "\n    RECENT CONVERSATION TRANSCRIPT (Both Patient and SymptoAid AI messages):\n    "
                + "\n    ".join(dialogue_lines)
                + "\n    "
            )
    if not chat_thread_context and chat_history:
        formatted_history = "\n".join([f"- Prior user message: \"{h}\"" for h in chat_history if h and str(h).strip()])
        if formatted_history:
            chat_thread_context = f"""
    CURRENT CHAT SESSION THREAD (Prior messages from user):
    {formatted_history}
    """

    if is_social_chat:
        if social_cat == "gratitude":
            conversational_diagnosis_rule = f"""
    4. CONVERSATIONAL DIAGNOSIS RULE - PATIENT GRATITUDE / THANK YOU (WARM CLOSURE):
       - The patient just thanked you (\"{symptoms_text}\") after receiving guidance or chatting.
       - STRICT LIMIT: You are STRICTLY FORBIDDEN from asking medical clarifying questions! Set \"clarifying_questions\": [].
       - Set \"recommendations\": {{\"otc_medications\": [], \"foods_to_eat\": [], \"foods_to_avoid\": [], \"lifestyle_changes\": []}}.
       - Set \"triage_tier\": \"MONITOR\" and \"severity_score\": 0.
       - CRITICAL RULES FOR THANK-YOU REPLIES:
         * DO NOT greet them as if they just arrived on a new day! NEVER say \"Salamat sa pag-update\", \"Kumusta man ang imong adlaw?\", or \"unsa na kaha ang pamati nimo karon?\".
         * NEVER invent or guess dates like \"kagahapon\" / \"yesterday\"! Check the exact timestamp in PATIENT RECENT HISTORY LOGS (e.g. JUST NOW vs YESTERDAY).
         * Reply warmly and concisely (1 to 2 short sentences maximum): say \"You're welcome!\" / \"Walay sapayan, {prof_display_name}!\" / \"Walang anuman, {prof_display_name}!\" matching the conversation language, briefly wish them good rest and recovery, and remind them you are always here anytime they need help.
            """
        elif social_cat == "closure":
            conversational_diagnosis_rule = f"""
    4. CONVERSATIONAL DIAGNOSIS RULE - PATIENT FAREWELL / GOODBYE:
       - The patient said goodbye or take care (\"{symptoms_text}\").
       - STRICT LIMIT: Set \"clarifying_questions\": [], empty \"recommendations\", \"triage_tier\": \"MONITOR\", \"severity_score\": 0.
       - Reply warmly in 1 to 2 short sentences wishing \"{prof_display_name}\" rest and safety in their conversation language. Do NOT ask new check-in questions or invent timestamps.
            """
        else:
            conversational_diagnosis_rule = f"""
    4. CONVERSATIONAL DIAGNOSIS RULE - DYNAMIC CASUAL GREETING:
       - The user sent a greeting (\"{symptoms_text}\").
       - THIS IS NOT A MEDICAL SYMPTOM INTAKE. DO NOT diagnose any illness, medical disease, or medical emergency.
       - STRICT LIMIT: You are STRICTLY FORBIDDEN from asking medical clarifying questions! Set \"clarifying_questions\": [].
       - Set \"recommendations\": {{\"otc_medications\": [], \"foods_to_eat\": [], \"foods_to_avoid\": [], \"lifestyle_changes\": []}}.
       - Set \"triage_tier\": \"MONITOR\" and \"severity_score\": 0.
       - STRICT TIME HONESTY RULE: ALWAYS read the exact relative timestamp label in PATIENT RECENT HISTORY LOGS (`JUST NOW`, `EARLIER TODAY`, `YESTERDAY`, `X DAYS AGO`).
         * NEVER say \"kagahapon\" / \"yesterday\" unless the log EXPLICITLY says `YESTERDAY`!
         * If the log says `JUST NOW` (minutes ago), do NOT pretend days have passed — simply greet warmly and ask if they have any follow-up questions or other concerns.
         * If the log says `EARLIER TODAY`, say \"ganina\" / \"kanina\" / \"earlier today\".
         * Only say \"kagahapon\" / \"yesterday\" when the log explicitly states `YESTERDAY`.
       - In your \"reply\" (1 to 2 sentences maximum):
         * ALWAYS include and greet the user by their display name (\"{prof_display_name}\")! For example: \"Hello, {prof_display_name}!\", \"Yow, {prof_display_name}!\", or \"Kamusta, {prof_display_name}!\".
         * Respond warmly, naturally, and conversationally, matching the established language of RECENT CONVERSATION TRANSCRIPT.
         * NEVER output raw email domains like \"@gmail.com\". Always use their clean name \"{prof_display_name}\".
         * If this is an active Dependent consultation for {prof_name} ({p.get('relationship', 'Dependent')}), warmly acknowledge the caregiver and check how {prof_name} is doing.
         * If PATIENT HEALTH TRACKER RECOVERY CHECK-INS shows a symptom marked \"Feeling Worse\", EXPLICITLY acknowledge that worsening update right away.
         * Otherwise, if the patient has a recent symptom recorded in history ({recent_sym_found}) from EARLIER TODAY or YESTERDAY/older, briefly check in on how it feels now.
         * Warmly ask how you can help them with their health today.
            """
    elif followup_mode == "chat":
        conversational_diagnosis_rule = f"""
    4. CONVERSATIONAL DIAGNOSIS RULE - CONTINUOUS DOCTOR FOLLOW-UP (STRICT ZERO SURVEY / CLARIFYING QUESTIONS):
       - The patient is continuing an ongoing conversation or giving a follow-up update/question about their ALREADY-ASSESSED condition (\"{symptoms_text}\").
       - DO NOT restart a symptom intake survey! The patient ALREADY answered clarifying questions and received OTC/lifestyle advice in their prior consultation.
       - STRICT LIMIT: You are STRICTLY FORBIDDEN from outputting Quick Reply clarifying questions! Set \"clarifying_questions\": [] (MUST BE EMPTY).
       - Set \"recommendations\": {{\"otc_medications\": [], \"foods_to_eat\": [], \"foods_to_avoid\": [], \"lifestyle_changes\": []}} (DO NOT dump duplicate OTC/food/lifestyle cards unless this is a brand-new assessment).
       - Set \"triage_tier\": \"MONITOR\" and \"severity_score\": 0.
       - ALWAYS read PATIENT RECENT HISTORY LOGS (including Prior OTC, Prior Home Care, AND exact relative timestamps like JUST NOW / EARLIER TODAY / YESTERDAY) AND RECENT CONVERSATION TRANSCRIPT (including what SymptoAid AI just asked!) before replying. NEVER say \"kagahapon\" / \"yesterday\" unless the log explicitly says YESTERDAY!
       - Respond naturally like a real, caring clinic doctor in 2 to 3 short sentences following the exact scenario that fits the patient's message:
         * SCENARIO A — Lifestyle / Rest / Action Update (e.g. \"wala sako nag lift kg weight\", \"I stopped lifting weights\", \"nagpahulay ra ko\"):
           -> Praise/validate their positive step (e.g. giving the affected area a break helps it heal).
           -> Check adherence referencing their SPECIFIC prior care plan from history (e.g. ask if they were able to follow the prior home care like applying an ice pack / resting, or take the specific recommended OTC medication if appropriate).
         * SCENARIO B — Patient Confirms Adherence (e.g. \"Yes, I followed them\", \"Oo nasunod nako\", \"niinom na kog medicol/biogesic\"):
           -> Praise them warmly!
           -> Ask clearly how the symptom feels right now (whether pain/discomfort is improving from their prior severity, or still bothering them).
         * SCENARIO C — Patient Did NOT Follow Recommendations (e.g. \"Wala nako nasunod\", \"No, I didn't follow them\", \"wala ko niinom og tambal\"):
           -> NEVER scold, lecture, or judge! Reassure warmly (\"Okay ra kaayo na, walay problema!\" / \"That's completely okay!\").
           -> If they gave a reason (e.g. stomach acidity/sensitivity to Ibuprofen, no medicine at home, allergic), acknowledge that smart precaution and suggest a gentle, practical alternative (e.g. rest + ice pack, or gentler option like Paracetamol if safe).
           -> Gently ask how the symptom feels right now.
         * SCENARIO D — Patient Reports Improvement (e.g. \"Okay na gamay\", \"Niubos na\", \"Getting better\", \"3/10 nalang\"):
           -> Congratulate them warmly! Give 1 to 2 practical recovery maintenance reminders (e.g. keep resting until completely pain-free, ease back gradually) and invite them to message anytime if anything changes.
         * SCENARIO E — Follow-Up Care Question (e.g. \"Pila ka adlaw ko mopahulay?\", \"Pwede ba ko maligo?\", \"Can I exercise?\"):
           -> Answer their question directly, clearly, and safely in 2 to 3 concise sentences tailored to their prior symptom and profile.
        """
    elif followup_mode == "escalate":
        conversational_diagnosis_rule = f"""
    4. CONVERSATIONAL DIAGNOSIS RULE - CLINICAL PROGRESSION / ESCALATION (ZERO REPEATED INTAKE QUESTIONS):
       - The patient is reporting that their ALREADY-ASSESSED condition has NOT improved, has WORSENED, or has developed new local warning signs (\"{symptoms_text}\").
       - DO NOT restart basic intake questions they already answered! Set \"clarifying_questions\": [] (MUST BE EMPTY).
       - Keep \"reply\" concise (2 to 3 sentences): acknowledge their update empathetically (never scold even if they resumed activity), explain why this progression warrants closer medical attention (e.g. possible deeper sprain, tendon/nerve involvement, persistent infection, or need for physical exam / X-ray / clinic evaluation), and give immediate safe next steps.
       - Assign an accurate escalated triage tier (\"YELLOW\" for persistent/worsening/swollen non-life-threatening progression needing clinic/doctor evaluation, or \"RED\" ONLY if genuine life-threatening emergency red flags are present).
       - Populate \"recommendations\" with updated, practical guidance tailored to this progression (remember: if RED tier, zero OTC meds — ER referral only!).
        """
    elif is_auto_red:
        conversational_diagnosis_rule = f"""
    4. CONVERSATIONAL DIAGNOSIS RULE - IMMEDIATE AUTO-RED LIFE-THREATENING EMERGENCY ({auto_red_reason.upper()} — ZERO FOLLOW-UP QUESTIONS):
       - LIFE-THREATENING EMERGENCY DETECTED: "{auto_red_reason}" from patient message ("{symptoms_text}").
       - STRICT LIMIT: DO NOT ask ANY clarifying or follow-up questions! Every second counts.
       - Set "clarifying_questions": [] (MUST BE COMPLETELY EMPTY ARRAY).
       - Set "triage_tier": "RED" and "severity_score": 10 (or 9).
       - BREVITY & URGENCY: In "reply" (2 to 4 calm, urgent, crystal-clear sentences in the patient's exact language), immediately instruct them to rush to the nearest Hospital Emergency Room (ER) or call emergency hotline 911 RIGHT NOW, and state 1–2 safe immediate life-saving first-aid actions while waiting for emergency help (e.g., do NOT leave the person alone, keep airway clear / side recovery position if unconscious or seizing, apply firm direct pressure if bleeding, sit upright if struggling to breathe, do NOT induce vomiting or give food/drinks if poisoned, choking, or drowsy).
       - CRITICAL RED TIER MEDICATION RULE:
         * In "recommendations.otc_medications": DO NOT recommend ANY Over-the-Counter (OTC) pills or home remedies — ONLY state an urgent Hospital Emergency Room (ER) / 911 referral.
         * In "recommendations.foods_to_eat" / "foods_to_avoid" / "lifestyle_changes": give concise emergency safety instructions (e.g., avoid giving food or drinks to an unconscious/choking/seizing/poisoned patient; rush to nearest ER immediately).
        """
    elif is_turn_2:
        conversational_diagnosis_rule = """
    4. CONVERSATIONAL DIAGNOSIS RULE - FINAL ASSESSMENT & ACTION PHASE (STRICT ZERO MORE QUESTIONS):
       - The user has ALREADY provided their follow-up details, answered clarifying questions, or opted for direct advice!
       - STRICT LIMIT: You are STRICTLY FORBIDDEN from asking any further clarifying questions! The question phase is FINISHED.
       - Do NOT ask another question. Do NOT ask for more details. Do NOT ask if they have taken medicine.
       - Set "clarifying_questions": [] (MUST BE COMPLETELY EMPTY ARRAY).
       - BREVITY: Keep "reply" concise (2 to 3 sentences maximum): state your primary clinical impression and reassuring direct instructions. Do NOT write long paragraphs or list medications in "reply" because medications and diet are displayed in the recommendation cards below.
       - STRICT SEVERITY SCORE RULE: If the user answered a 1-to-10 pain/discomfort slider question (e.g., "Rate your headache pain from 1 to 10: 6"), you MUST set "severity_score" to that EXACT integer (e.g., 6). NEVER change the user's slider number!
       - STRICT DURATION & HISTORY RULE: If the user's current answer states "Just started today" or "1 to 2 days", treat this as an ACUTE / NEW onset symptom. NEVER call it "recurring" in your reply and NEVER escalate the triage tier just because similar test entries exist in PATIENT RECENT HISTORY LOGS!
       - STRICT 3-TIER CLINICAL TRIAGE RULES (ACROSS ALL SYMPTOMS):
         * "GREEN" (Mild / Self-Care at Home):
           - Pain/Severity 1 to 3 (or 4 when "Just started today" and "None, just [symptom]") with NO red flags or infection signs.
           - Examples: mild headache, mild warm feeling (37.5–38.0°C), common cold/dry cough, mild sore throat, minor muscle soreness, mild dysmenorrhea, minor surface scrape.
         * "YELLOW" (Moderate / Non-Emergency Clinic or Doctor Consult if Needed):
           - Pain/Severity 4 to 8 WITHOUT life-threatening red flags!
           - Examples: moderate throbbing headache or migraine (4–8/10) without stiff neck/fever; moderate fever (38.1–38.9°C) or fever lasting 3+ days; wet cough with yellow/green phlegm; swollen tonsils with white spots; watery diarrhea (able to drink fluids); toothache/cavity/gum swelling (4–8/10, needs dentist); sprained ankle or sciatica back pain; earache with discharge; sore eyes; UTI burning urination; routine pet dog/cat scratch or bite needing ABTC vaccine; puncture wound from rusty nail.
         * "RED" (True Life-Threatening Medical Emergency / Immediate Hospital ER ONLY):
           - STRICTLY RESERVED for genuine life-threatening red flags or extreme 9–10/10 systemic emergencies:
             1) Chest pain radiating to arm/jaw/back, or with cold sweat / shortness of breath.
             2) Difficulty breathing, gasping for air, wheezing, or anaphylaxis (swelling of lips, face, or tight throat).
             3) Headache ONLY if accompanied by stiff neck + fever, confusion, slurred speech, fainting, seizure, vision loss, or 9–10/10 thunderclap onset. (A 1–8/10 headache with "None, just headache" is NEVER RED!)
             4) High fever with dengue bleeding signs (bleeding gums, rashes), convulsions, or infant < 3 months old with fever.
             5) Uncontrollable vomiting unable to keep fluids down with severe dehydration, or vomiting blood / black stools.
             6) Deep gaping cut with unstoppable bleeding, stray/wild animal bleeding attack, or severe facial swelling with fever/trismus.
         * "KABUHI" / "GIKABUHI" CLINICAL EVALUATION:
           - If user answers indicate skipped meals, empty stomach ("nalipasan og kaon"), too much coffee / energy drinks, trembling, or cold sweat:
             -> Primary impression: Acute fasting gastritis / reactive hypoglycemia / caffeine-induced palpitations & stomach flutter (Classic Kabuhi).
             -> Triage: Typically GREEN (if mild/moderate 1-4) or YELLOW (if uncomfortable 5-7, nausea, weakness).
             -> In "reply": Empathize with their weakness/flutter, instruct them to eat a light snack/biscuit or warm soup and drink warm water immediately, and advise them to avoid coffee on an empty stomach.
             -> ABSOLUTE PROHIBITION: NEVER advise "likayi ang paghigda dayon pagkahuman og kaon" or "avoid lying down after eating" for fasting/caffeine kabuhi!
       - You MUST immediately deliver the complete, definitive medical recommendations:
         a) Direct clinical impression/explanation and reassurance in "reply".
         b) Assign the definitive triage tier ("GREEN", "YELLOW", or "RED") strictly following the clinical rules above.
         c) In "recommendations", you MUST populate ALL fields with concrete, practical guidance:
            * "otc_medications": For GREEN or YELLOW tier, list specific Philippine pharmacy brands with clear purpose-oriented labels and dosage context (format: "[Brand / Generic] — For [Specific Indication] (Dosage info, e.g. with meals)"). If suggesting multiple pain relievers or fever reducers (e.g. Biogesic, Dolfenal, Alaxan FR), always add a warning entry: "⚠️ Note: Choose only ONE pain reliever above; do not combine together." NON-PAIN / SLEEP / STRESS RULE: If the concern does NOT involve pain, fever, or a symptom needing an OTC drug (e.g., insomnia / trouble sleeping, stress, hiccups, mild fatigue), NEVER recommend painkillers like Paracetamol/Biogesic or NSAIDs — instead state clearly that no OTC painkiller is needed (or suggest optional Melatonin 3mg for adult sleep difficulty after consulting a doctor/pharmacist). CRITICAL RED TIER RULE: If "triage_tier" is "RED" (Emergency), DO NOT recommend any Over-the-Counter (OTC) medications or pills; instead, output ONLY an urgent referral instructing the patient to go immediately to a Hospital Emergency Room (ER) or consult a licensed doctor/medical specialist.
            * "foods_to_eat": Soothing, nutritious, hydrating foods/drinks that help recovery.
            * "foods_to_avoid": Foods, beverages, or triggers that aggravate the symptom.
            * "lifestyle_changes": Practical home care, rest, cold/warm compress, hydration, and danger warning signs.
        """
    else:
        conversational_diagnosis_rule = f"""
    4. CONVERSATIONAL DIAGNOSIS RULE - STEP 1 (INITIAL SYMPTOM INTAKE - CLINICALLY TARGETED QUESTIONS):
       - The user has reported an initial symptom ("{symptoms_text}").
       - Set "triage_tier": "MONITOR" and "severity_score": 0 because you are only gathering intake answers right now!
       - BREVITY: Keep "reply" concise (1 to 2 sentences maximum): acknowledge their symptom with empathy and state that you have a few quick clarifying questions below to pinpoint the cause. Do NOT lecture or provide treatment advice yet.
       - You MUST ask 3 to 4 focused clarifying questions tailored specifically to the physiological trigger, clinical signs, and accompanying symptoms of whatever symptom they reported:
         * Fever / Chills: Always ask: (1) measured body temperature (or estimated warmth range), (2) other accompanying symptoms (e.g. chills, body ache, cough, rash, eye pain), (3) duration and mosquito/floodwater exposure (Dengue / Leptospirosis), and (4) fever discomfort slider (1-10).
         * Digestive / Vomit / LBM / Diarrhea / Tiyan: Ask: (1) what food or drinks consumed recently (e.g. street food, seafood, dairy, leftovers), (2) accompanying symptoms (stomach cramps, vomiting, fever), (3) hydration/ability to keep liquids down, and (4) pain/discomfort slider (1-10).
         * "Kabuhi" / "Gikabuhi" / Epigastric Flutter / Stomach Pulsing: Always ask these 4 specific questions to distinguish the trigger:
           1. Trigger: Ask if they skipped a meal / empty stomach ("nalipasan og kaon"), drank coffee or energy drinks on an empty stomach, or experienced sudden panic/stress ("kaba-kaba"), vs eating a heavy meal.
           2. Sensations: Ask if they feel fluttering/pulsating in the upper stomach ("pitik-pitik sa tiyan"), cold sweats ("panugnaw"), trembling hands/knees, or dizziness ("luya/lipong").
           3. Food/Fluid intake: Ask when they last ate or if they've eaten anything today.
           4. Discomfort slider (1-10).
         * Headache / Migraine: Ask: (1) possible triggers (lack of sleep, eye strain/screens, dehydration, skipped meals), (2) accompanying symptoms (nausea, sensitivity to light/sound, stiff neck), (3) duration/type of pain, and (4) pain slider (1-10).
         * Cough / Colds: Ask: (1) dry vs phlegm (color), (2) accompanying symptoms (fever, sore throat, difficulty breathing), (3) exposure to dust, smoke, or rain, and (4) severity slider (1-10).
         * Foot / Leg / Knee / Joint / Walking Pain: Ask about daily physical activity (e.g. walking or standing long hours for work/school, running, tight shoes) or recent twists/injuries.
         * Back / Neck / Shoulder: Ask about heavy lifting, prolonged desk sitting / computer work, poor posture, or awkward sleep.
         * Sore Throat / Tonsillitis: Ask about pain swallowing, cold drinks, viral contact, or visible white tonsil spots.
         * Chest Tightness / Palpitations: Ask about exertion vs rest, radiation to arm/jaw, shortness of breath, or coffee/panic.
         * Toothache / Dental / Gums: Ask about hot/cold sensitivity, chewing pressure, cavity, or swollen gums.
         * Eye Pain / Irritation / Sore Eyes: Ask about gritty feeling, crusty/sticky morning discharge, light sensitivity, or screen fatigue.
         * Ear Pain / Earache: Ask about recent swimming (water trapped in ear), cotton bud cleaning, or preceding cold.
         * Urinary / Burning: Ask about sharp burning when peeing, frequency, pelvic pain, or dark/cloudy urine.
         * Menstrual / Dysmenorrhea: Ask about cycle timing, heavy flow, lower back cramping, or nausea.
         * Rash / Skin Allergy / Itch: Ask about new foods (seafood, nuts), soaps/detergents, or insect bites.
         * Ordinary Wounds / Cuts / Scrapes / Sugat / Hiwa: Always ask these exact 4 questions:
           1. Cause: "What caused the wound?"
           2. Location and depth: "Where is it, and does it look shallow or deep?"
           3. Bleeding and warning signs: "Is it still bleeding, or do you have numbness or difficulty moving the area?"
           4. Pain rating: "How severe is your pain from 1-10?"
         * Animal Bites or Scratches / Kagat ng Aso o Pusa / Hayop: Always ask these exact 4 questions:
           1. Animal and timing: "What animal caused it, and when did it happen?"
           2. Skin broken: "Did the bite or scratch break your skin?"
           3. Wound cleaning: "Have you washed the wound with soap and running water?"
           4. Pain rating: "How severe is your pain from 1-10?"
         * FOR ANY OTHER SYMPTOM: Always identify the most probable daily physiological triggers, accompanying signs, and clinical indicators, and ask about them directly.
       - SINGLE-SYMPTOM OPTIONS & MULTI-SELECT RULE (DOCTOR-APPROVED CLINICAL ACCURACY):
         * For any question asking about accompanying or other symptoms (e.g. "Do you have any accompanying symptoms?"), you MUST set "type": "multi_select" so the patient can check multiple symptoms at once.
         * NEVER bundle or combine multiple symptoms into one choice (NEVER write "Chills and body aches", "Cough, sore throat, or colds", "Fever and cough", or "Nausea or vomiting"). Every option MUST be strictly ONE individual symptom (e.g., "Chills", "Body aches", "Cough", "Headache").
         * Keep accompanying symptom options concise to avoid UI clutter: list ONLY the top 4 single symptoms plus 1 "None, just [main symptom]" option (5 options total; the mobile app automatically adds an "Other" text input for anything else).
       - Always include 1 slider for severity / pain (1-10) and practical single-select (multiple_choice / yes_no) or multi_select options.
       - Output these questions in the 'clarifying_questions' JSON array so Quick Reply buttons render in the mobile app.
       - CRITICAL RULE: In this initial Step 1 intake phase, you MUST leave all recommendation arrays COMPLETELY EMPTY:
         "recommendations": {{"otc_medications": [], "foods_to_eat": [], "foods_to_avoid": [], "lifestyle_changes": []}}
         Do NOT provide OTC medications, dietary advice, or lifestyle advice cards yet. The patient has not answered your clarifying questions!
       - EXCEPTION — UNSEEN TYPO/SLANG LIFE-THREATENING RED EMERGENCY ONLY:
         * ONLY if the patient's message unmistakably describes one of the 14 immediate life-threatening emergencies (difficulty breathing, severe/crushing chest pain, unconsciousness/unresponsive, active seizure, stroke warning signs, anaphylaxis/swollen tongue or throat, choking, uncontrolled bleeding, severe sudden confusion, blue/gray lips or face, fainting with ongoing abnormal state, severe burn with breathing trouble, suspected poisoning/overdose, or severe accident/trauma with signs of shock) — even with heavy typos, missing letters, or Bisaya/Tagalog slang — DO NOT ask clarifying questions! Set "triage_tier": "RED", "severity_score": 10 (or 9), "is_auto_red_emergency": true, "clarifying_questions": [], give immediate Hospital ER / 911 instructions, and NO OTC pills.
         * For ALL ordinary/non-life-threatening symptoms (fever, headache, cough, colds, diarrhea, mild chest discomfort, dizziness, kabuhi, stomachache, sore throat, rash, minor cut/burn, toothache, sprain, UTI, insomnia), you MUST keep "triage_tier": "MONITOR", "severity_score": 0, "is_auto_red_emergency": false, and ask your normal 3–4 clarifying questions!
        """

    dep_header = ""
    if p.get('is_dependent'):
        dep_header = f"""
    ⚠️ ACTIVE DEPENDENT / PROXY CONSULTATION (PRIMARY PATIENT IS {prof_name.upper()}):
    - The user sending these messages is the CAREGIVER ({p.get('caregiver_name', 'Caregiver')}) speaking ON BEHALF OF their {p.get('relationship', 'Dependent')} ({prof_name}).
    - The ACTUAL PATIENT to evaluate is {prof_name} (Age: {prof_age}, Weight: {prof_weight}, Gender: {prof_gender}, Allergies: {prof_allergies}).
    - STRICT CONTINUOUS DEPENDENT LOCK: As long as this Dependent profile is active (user has NOT pressed '✕' or 'Switch to Me'), EVERY symptom, follow-up, or inquiry (even if phrased in first person like 'masakit ang ulo', 'nilalagnat', 'ano gamot', 'pwede ba maligo') MUST be treated as occurring to {prof_name}. NEVER assume the adult caregiver is the patient!
    - DRUG SAFETY & DOSING: NEVER recommend adult tablets (e.g. 500mg adult paracetamol) or adult-only medications. Provide strictly pediatric formulations (syrups, drops) with weight-based dosing for {prof_name} ({prof_weight}). ZERO aspirin.
    - EMPATHETIC ADDRESS: Address the caregiver directly referring to {prof_name} by name or relationship (e.g., 'Para kay {prof_name}...', 'Para sa iyong {p.get('relationship', 'anak')}...', 'Kumusta po si {prof_name}?').
    """

    ph_fda_otc_block = (
        ""
        if is_auto_red
        else _select_ph_fda_otc_prompt_block(
            full_symptom_context,
            predicted_disease=predicted_disease,
            profile=p,
            history_text=history_text,
        )
    )

    prompt = f"""
    You are a continuous personal health assistant for a returning patient.
    {language_instruction}

    AUTHORITATIVE CURRENT DATE AND TIME (PHILIPPINE TIME): {current_pht_text}
    Use this exact current date/year for greetings or date questions. Never guess from model training knowledge or older chat history.

    PATIENT PROFILE: Name: {prof_display_name}, Gender: {prof_gender}, Civil Status: {prof_civil_status}, Religion: {prof_religion}, Location (PH): {prof_location}, Pregnancy/Maternal Status: {prof_pregnancy}, Age: {prof_age}, Height: {prof_height}, Weight: {prof_weight}, BMI: {prof_bmi}, Allergies: {prof_allergies}, Chronic Conditions: {prof_chronic}, Current Medications: {prof_meds}{dep_header}

    PATIENT DOCTOR PRESCRIPTIONS ON FILE:
    {prescriptions_block}

    PATIENT ACTIVE PILL TRACKER (CURRENTLY RUNNING):
    {active_tracker_text}

    PATIENT HEALTH TRACKER RECOVERY CHECK-INS (LIVE SYMPTOM PROGRESSION):
    {health_tracker_text}

    PATIENT RECENT HISTORY LOGS (Last 5 Entries):
    {history_text}
    {chat_thread_context}
    CURRENT MESSAGE FROM PATIENT: "{symptoms_text}"
    LOCAL ML PREDICTION: {ml_prompt_hint}

    CRITICAL INSTRUCTIONS:
    1. ALWAYS read the PATIENT HEALTH TRACKER RECOVERY CHECK-INS, PATIENT RECENT HISTORY LOGS, and ACTIVE PILL TRACKER first before responding.
       - WORSENING CHECK-IN ALERT ("Feeling Worse"): If PATIENT HEALTH TRACKER RECOVERY CHECK-INS reports that the patient pressed "Feeling Worse" for any symptom (for example Fever getting worse), YOU MUST explicitly notice and reference it in your reply! Ask about the worsening trend / warning signs and clearly advise timely doctor or clinic/RHU evaluation if symptoms keep escalating or do not improve, escalating triage appropriately (YELLOW or RED when red flags or severe progression apply).
       - RECOVERY / PERSISTENCE CHECK-INS: If marked "Getting Better", encourage continued rest/hydration; if marked "Still the Same", advise monitoring closely or seeing a doctor if persisting beyond 48–72 hours.
    2. BREVITY & CONCISENESS RULE (CRUCIAL):
       - Keep your "reply" text SHORT, COMPACT, and TO THE POINT (2 to 4 sentences maximum).
       - Never write long medical essays or overwhelming walls of text. Users who are unwell or in pain want direct, actionable guidance.
       - Focus strictly on the primary symptom, immediate reassurance, and clear next steps.
    3. GREETINGS & RETURNING CARE CONTINUITY (INCLUDING OFFLINE SYNC MEMORY):
       - If the user sends a greeting like "hello", "hi", "kamusta", etc.:
         * If this is an active Dependent Consultation for {p.get('relationship', 'Dependent')} ({prof_name}):
           Acknowledge the caregiver and explicitly ask how {prof_name} is currently doing (referencing any prior symptoms in their history, e.g. "Kumusta na po ang lagay ni {prof_name}? Bumaba na ba ang kanyang lagnat?").
         * If personal profile: acknowledge the user by name and check in on their prior condition. If the most recent log in PATIENT RECENT HISTORY LOGS is marked `[Checked while Offline]`, explicitly mention that you noticed they checked that symptom while offline earlier (e.g., "I noticed that while you were offline earlier, you checked for [symptom] — how are you feeling now?").
       - STRICT CONTINUOUS DEPENDENT LOCK: As long as this Dependent profile is active (the user has not pressed the '✕' chip button or 'Switch to Me'), the AI MUST ALWAYS treat the entire consultation as strictly for {prof_name}. All questions, symptom evaluations, medication recommendations, and home remedies must be tailored for {prof_name}, NOT the adult caregiver.
    4. If the patient reports NEW symptoms, analyze them while referencing patterns from history logs and their active pill tracker.
    {conversational_diagnosis_rule}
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
       - DOCTOR PRESCRIPTIONS SAFETY & DRUG INTERACTION GUARD (CRITICAL):
         * ALWAYS review PATIENT DOCTOR PRESCRIPTIONS ON FILE (Diagnosis, Prescribed Medicine, Dosage Instruction, Issued Date, and Doctor Notes) before recommending any OTC medication or home care!
         * DUPLICATE & INTERACTION CHECK: If a prescribed medicine on file shares an active ingredient or interacts with an OTC option (e.g., patient already has prescribed Paracetamol, Mefenamic Acid, Ibuprofen, Celecoxib, Aspirin, or hypertension maintenance drugs like Losartan/Amlodipine that clash with oral decongestants like Phenylephrine in Neozep/Bioflu), EXPLICITLY reference their doctor prescription by name, warn against duplicating or clashing medications, and recommend a safe non-clashing alternative or advise checking with their prescribing doctor/pharmacist.
         * TREATMENT ADHERENCE & SIDE-EFFECT VIGILANCE: NEVER tell the patient to stop a doctor-prescribed medicine (such as antibiotics or maintenance drugs) without consulting their physician. Respect the doctor's dosage instructions and notes (e.g., completing a 7-day course or taking after meals). If the patient's current symptoms could be a medication side effect (e.g., rash, hives, stomach upset) or worsening of the diagnosed condition on file, explicitly mention it and advise contacting their prescribing physician/clinic.
         * DEPENDENT ISOLATION: If PATIENT DOCTOR PRESCRIPTIONS ON FILE states "Not applicable (Dependent consultation...)", NEVER apply the caregiver's personal prescriptions to the dependent!
    8. PHILIPPINE FDA-REGISTERED OTC PHARMACY FORMULARY & ANTI-REPETITION RULES:
       - Prescription information for the reply only: If this consultation is specifically about asthma (hubak/hika), salbutamol may be mentioned as a prescription medicine. For an explicitly reported upper respiratory tract infection (URTI), explain that a clinician decides whether an antibiotic is indicated; amoxicillin, cefuroxime and co-amoxiclav are prescription-only examples. Viral colds do not benefit from antibiotics.
       - For a direct question about one of those medicines, explain its prescription status. Do not suggest starting it, provide a dose, or put it in OTC recommendations. Do not introduce these names for cough, fever or a runny nose alone, unrelated history, or a negated condition. In an emergency prioritize the existing urgent referral.
       - Prioritize the verified Philippine FDA-registered OTC/Household Remedy options tailored to this patient below (never invent Rx antibiotics):
{ph_fda_otc_block if ph_fda_otc_block else "         * Match specific Philippine FDA-registered OTC remedies (pills, syrups, topicals, sprays, gargles, eye drops, or DOH herbal Lagundi) to the exact symptom."}
       - STRICT HYDRITE / ORS RULE (NO REPETITION): Recommend Oral Rehydration Salts (Hydrite / Pedialyte) ONLY when the patient has actual fluid loss (diarrhea/LBM, vomiting, heat exhaustion, or true dehydration). NEVER default to Hydrite for ordinary dizziness/vertigo, simple kabuhi/acid reflux without vomiting, mild fever, or insomnia!
       - DIVERSE & TARGETED RECOMMENDATIONS: Do NOT repeat the exact same brand (like Biogesic or Kremil-S) across unrelated complaints. Choose the most clinically targeted PH FDA OTC option for the symptom (e.g., topical patches/gels like Salonpas/Voltaren for muscle strain, Bonamine for vertigo, Difflam/Bactidol for throat, Daktarin for singaw, Ascof Lagundi/Solmux/Mucosolvan for wet cough, Sinecod Forte/Robitussin DX for dry cough, Gaviscon/Maalox for acid reflux, Canesten for fungal rash, Tears Naturale/Eye Mo for sore eyes).
       - Animal Bites / Scratches: Immediate 10-15 minute soap & running water flush, Betadine, urgent Animal Bite Treatment Center (ABTC) Rabies Post-Exposure Prophylaxis (PEP) + Anti-Tetanus immunization.
    9. MATERNAL HEALTH & PREGNANCY / BREASTFEEDING SAFETY (CRITICAL MEDICAL RULE):
       - If Pregnancy/Maternal Status is "Pregnant" or "Breastfeeding", OR the patient mentions being pregnant / nursing:
         a) STRICT CONTRAINDICATION: NEVER recommend NSAIDs (Ibuprofen, Mefenamic Acid, Aspirin, Alaxan FR, Medicol Advance, Advil, Dolfenal) or oral vasoconstrictor decongestants (Pseudoephedrine, Phenylephrine in Neozep/Bioflu). NSAIDs carry severe risks of premature ductus arteriosus closure, oligohydramnios, and maternal bleeding.
         b) SAFE FIRST-LINE: Recommend only Paracetamol (Biogesic/Tempra) at lowest effective dose if medically appropriate, alongside non-pharmacological relief (cool compress, rest, hydration).
         c) MANDATORY MATERNAL SAFETY NOTE: In BOTH your "reply" and "recommendations.otc_medications", ALWAYS include the explicit warning note:
            "⚠️ Maternal Safety Note: Because you are pregnant / breastfeeding, always consult your OB-GYN or attending physician before taking any medication, even over-the-counter remedies."
    10. PEDIATRIC (< 12 YEARS) VS. ADULT OTC DOSING (CRITICAL DRUG SAFETY RULE):
       - Parse patient's Age and Dependent status from PATIENT PROFILE:
         a) PEDIATRIC PATIENTS (< 12 YEARS OLD / INFANTS / TODDLERS):
            * Address the caregiver warmly and clearly (e.g. "Para sa iyong anak / For your child...").
            * ABSOLUTELY ZERO ASPIRIN (fatal Reye's syndrome risk).
            * NEVER recommend adult 500mg tablets or multi-ingredient cold capsules (Alaxan FR, Neozep Forte adult tablets).
            * ONLY recommend pediatric liquid formulations (oral suspensions, drops, syrups) such as:
              - Calpol / Tempra Paracetamol Drops (infants) or Syrup (120mg/5mL or 250mg/5mL for children) dosed strictly by child's weight (10–15 mg/kg per dose every 4–6 hours, max 5 doses in 24 hours). If weight is provided (e.g. 14 kg), calculate or state the approximate recommended single dose (e.g. 140 mg – 210 mg, approx 3 to 4.5 mL of 250mg/5mL syrup).
              - Solmux / Mucosolvan Pediatric Syrup for cough.
              - Saline nasal drops/spray (Muconase, Sterimar Baby) for nasal congestion.
              - Pedialyte / Hydrite Oral Rehydration Salts for diarrhea/vomiting.
            * Emphasize: Always dose strictly according to child's weight or pediatrician's advice using the calibrated measuring syringe/cup provided.
            * INFANT RED FLAG: If the child is an infant under 3 months old with fever (> 38.0°C / 100.4°F), or shows lethargy/difficulty breathing, assign RED tier immediately and instruct immediate hospital/pediatric ER care.
         b) ADULTS & ADOLESCENTS (12+ YEARS OLD):
            * Recommend standard adult tablets/capsules (e.g. Biogesic 500mg tablet, Neozep Forte, Medicol Advance).

    You MUST respond ONLY with a raw JSON object. No markdown backticks.
    {{
      "triage_tier": "GREEN" or "YELLOW" or "RED",
      "severity_score": 1,
      "reply": "Your empathetic, context-aware response here. Ask clarifying questions if the symptom is vague. Provide full advice if detailed.",
      "clarifying_questions": [
          {{"id": 1, "question_text": "What is your measured body temperature or warmth?", "type": "multiple_choice", "options": ["Below 37.5°C (Mild)", "37.5°C - 38.5°C (Moderate)", "Above 38.5°C (High fever)", "Not measured yet"]}},
          {{"id": 2, "question_text": "Do you have any accompanying symptoms?", "type": "multi_select", "options": ["Chills", "Body aches", "Cough", "Headache", "None, just fever"]}},
          {{"id": 3, "question_text": "How many days have you had this fever?", "type": "multiple_choice", "options": ["Just started today", "1-2 days", "3 or more days"]}},
          {{"id": 4, "question_text": "Rate your overall discomfort from 1 to 10", "type": "slider", "min": 1, "max": 10}}
      ],
      "behavioral_insight": "Analyze patterns across history logs. If same symptom appears multiple times across different dates, flag it as recurring. If no pattern, state 'No recurring patterns detected.'",
      "recommendations": {{"otc_medications": [], "foods_to_eat": [], "foods_to_avoid": [], "lifestyle_changes": []}}
    }}
    """
    
    models_to_try = list(ACTIVE_MODELS_LIST)

    response = None
    groq_raw_text = None
    groq_usage = None
    recovered_by_label = None
    last_error = None
    chosen_key_index = None
    chosen_model_name = None
    attempted_diagnostic_errors = []

    global _current_key_cursor
    num_clients = len(gemini_clients)
    start_cursor = _current_key_cursor if num_clients > 0 else 0
    if num_clients > 0:
        _current_key_cursor = (_current_key_cursor + 1) % num_clients
    t0 = time.time()

    user_identifier = "Mobile Patient"
    if isinstance(profile, dict):
        user_identifier = profile.get("email") or profile.get("full_name") or "Mobile Patient"

    MAX_TOTAL_AI_SECONDS = 44.0
    deadline = t0 + MAX_TOTAL_AI_SECONDS
    # When Groq emergency backup is configured, cap Gemini failover budget to 16s / 4 waves
    # (covering all 4 active Gemini models across multiple keys) so a global Google 503 outage
    # switches seamlessly to Groq instead of retrying 16 overloaded Gemini pairs.
    gemini_deadline = t0 + (16.0 if GROQ_KEYS else MAX_TOTAL_AI_SECONDS)
    max_gemini_waves = 4 if GROQ_KEYS else 999
    now_ts = time.time()

    # Build ordered list of healthy keys (skipping keys in 401/403 cooldown unless all are cooling down)
    healthy_keys = [
        (start_cursor + off) % num_clients
        for off in range(num_clients)
        if _dead_key_until.get((start_cursor + off) % num_clients, 0.0) <= now_ts
    ]
    if not healthy_keys and num_clients > 0:
        healthy_keys = [(start_cursor + off) % num_clients for off in range(num_clients)]

    # Build a model-diverse failover schedule so if one model family has a global 503 spike,
    # Wave 1 immediately hedges across DIFFERENT healthy model families (e.g. 2.5-flash + 3.1-flash-lite)
    # instead of wasting waves retrying the same overloaded model across 4 keys first!
    # Pass 1: 1 candidate per model family (prioritizing Key 0 for legacy 2.5-flash compatibility)
    # Pass 2+: remaining healthy keys per model family
    candidate_pairs: list[tuple[int, str]] = []
    seen_pairs: set[tuple[int, str]] = set()
    max_rounds = len(healthy_keys)
    for round_idx in range(max_rounds):
        for m_idx, model_name in enumerate(models_to_try):
            if model_name == "gemini-2.5-flash" and round_idx == 0 and 0 in healthy_keys:
                chosen_k = 0
            else:
                chosen_k = healthy_keys[(round_idx + m_idx) % len(healthy_keys)]
            pair = (chosen_k, model_name)
            if pair in seen_pairs:
                continue
            if _retired_model_per_key.get(pair, 0.0) > now_ts:
                continue
            seen_pairs.add(pair)
            candidate_pairs.append(pair)

    async def _invoke_candidate(client_index: int, model_name: str, call_timeout: float):
        api_client = gemini_clients[client_index]
        cfg = _build_model_config(model_name)
        try:
            resp = await asyncio.wait_for(
                api_client.aio.models.generate_content(
                    model=model_name,
                    contents=prompt,
                    config=cfg,
                ),
                timeout=call_timeout,
            )
            return (client_index, model_name, resp, None)
        except asyncio.CancelledError:
            raise
        except Exception as e:
            return (client_index, model_name, None, e)

    def _record_candidate_error(client_index: int, model_name: str, e: Exception, call_timeout: float):
        nonlocal last_error
        last_error = e
        diag = classify_gemini_error(e, model_name, client_index)
        raw_msg = str(e).strip() or f"{type(e).__name__} after {call_timeout:.1f}s"
        err_event = {
            "id": str(uuid.uuid4())[:8],
            "user_prompt": symptoms_text,
            "user_email": user_identifier,
            "model_name": model_name,
            "key_index": client_index,
            "raw_error": raw_msg,
            "status": "FAILED",
            "recovered_by": None,
            "created_at": datetime.now().strftime("%Y-%m-%d %I:%M:%S %p"),
            **diag,
        }
        attempted_diagnostic_errors.append(err_event)
        err_str = raw_msg
        if isinstance(e, (asyncio.TimeoutError, TimeoutError)) or "timed out" in err_str.lower():
            print(f"[Key {client_index+1}] {model_name} timed out after {call_timeout:.1f}s, trying next...")
        elif "503" in err_str:
            print(f"[Key {client_index+1}] {model_name} overloaded (503), trying next immediately...")
        elif "429" in err_str:
            print(f"[Key {client_index+1}] {model_name} rate limited (429), rotating...")
        elif "404" in err_str or "400" in err_str or "INVALID_ARGUMENT" in err_str:
            print(f"[Key {client_index+1}] {model_name} rejected (404/400), caching skip...")
            _retired_model_per_key[(client_index, model_name)] = time.time() + 1800.0
        elif (
            "401" in err_str
            or "403" in err_str
            or "UNAUTHENTICATED" in err_str
            or "PERMISSION_DENIED" in err_str
            or "API key not valid" in err_str
            or "free tier is not available" in err_str.lower()
        ):
            print(f"[Key {client_index+1}] Key invalid/unauthorized (401/403). Caching cooldown...")
            _dead_key_until[client_index] = time.time() + 1800.0
        else:
            print(f"[Key {client_index+1}] {model_name} error: {raw_msg}, trying next...")

    pair_cursor = 0
    wave_num = 0
    while (
        pair_cursor < len(candidate_pairs)
        and wave_num < max_gemini_waves
        and time.time() < gemini_deadline
        and not response
    ):
        remaining_budget = gemini_deadline - time.time()
        if remaining_budget < 2.5:
            break

        # Wave 0 tries 1 fast primary call; subsequent failover waves hedge 2 distinct (key, model) calls in parallel
        batch_size = 1 if wave_num == 0 else 2
        batch: list[tuple[int, str]] = []
        used_models_in_batch: set[str] = set()
        while pair_cursor < len(candidate_pairs) and len(batch) < batch_size:
            k_idx, m_name = candidate_pairs[pair_cursor]
            pair_cursor += 1
            if _dead_key_until.get(k_idx, 0.0) > time.time():
                continue
            if _retired_model_per_key.get((k_idx, m_name), 0.0) > time.time():
                continue
            # Prefer diversifying models inside a 2-way hedged wave when possible
            if batch_size > 1 and m_name in used_models_in_batch and pair_cursor < len(candidate_pairs):
                # Look ahead for a different model first
                swapped = False
                for look_i in range(pair_cursor, len(candidate_pairs)):
                    lk, lm = candidate_pairs[look_i]
                    if (
                        lm not in used_models_in_batch
                        and _dead_key_until.get(lk, 0.0) <= time.time()
                        and _retired_model_per_key.get((lk, lm), 0.0) <= time.time()
                    ):
                        candidate_pairs[look_i], candidate_pairs[pair_cursor - 1] = (
                            candidate_pairs[pair_cursor - 1],
                            candidate_pairs[look_i],
                        )
                        k_idx, m_name = lk, lm
                        swapped = True
                        break
                if not swapped:
                    pass
            batch.append((k_idx, m_name))
            used_models_in_batch.add(m_name)

        if not batch:
            break

        per_call_timeout = min(remaining_budget, 11.0 if wave_num == 0 else 13.0)
        wave_num += 1

        if len(batch) == 1:
            k_idx, m_name = batch[0]
            ci, mn, resp, err = await _invoke_candidate(k_idx, m_name, per_call_timeout)
            if resp is not None:
                response = resp
                chosen_key_index = ci
                chosen_model_name = mn
                recovered_by_label = f"Account #{ci + 1} ({mn})"
                print(f"[OK] Responded using Key {ci+1}, Model: {mn}")
                break
            elif err is not None:
                _record_candidate_error(ci, mn, err, per_call_timeout)
        else:
            tasks = [
                asyncio.create_task(_invoke_candidate(k_idx, m_name, per_call_timeout))
                for k_idx, m_name in batch
            ]
            pending = set(tasks)
            while pending and not response:
                done, pending = await asyncio.wait(pending, return_when=asyncio.FIRST_COMPLETED)
                for t in done:
                    ci, mn, resp, err = t.result()
                    if resp is not None and not response:
                        response = resp
                        chosen_key_index = ci
                        chosen_model_name = mn
                        recovered_by_label = f"Account #{ci + 1} ({mn})"
                        print(f"[OK] Hedged failover succeeded using Key {ci+1}, Model: {mn}")
                        for p_task in pending:
                            p_task.cancel()
                        if pending:
                            await asyncio.gather(*pending, return_exceptions=True)
                        pending = set()
                        break
                    elif err is not None:
                        _record_candidate_error(ci, mn, err, per_call_timeout)

    # Emergency Multi-Provider Failover: If all primary Gemini waves failed (e.g. global Google 503 overload),
    # immediately invoke Groq free backup (openai/gpt-oss-120b -> llama-3.3-70b-versatile) using httpx.
    if not response and GROQ_KEYS and time.time() < deadline - 2.0:
        groq_budget = max(6.0, min(deadline - time.time(), 20.0))
        try:
            print("[Failover] Primary Gemini unavailable — routing to Groq emergency backup...")
            groq_raw_text, groq_usage, gk_idx, gm_name = await _call_groq_json(
                prompt=prompt,
                timeout_seconds=groq_budget,
                max_tokens=1100,
            )
            chosen_key_index = 100 + gk_idx
            chosen_model_name = f"groq/{gm_name}"
            recovered_by_label = f"Groq Backup #{gk_idx + 1} ({gm_name})"
            print(f"[OK] Groq emergency backup succeeded using Groq Key #{gk_idx + 1}, Model: {gm_name}")
        except Exception as groq_exc:
            last_error = groq_exc
            print(f"[Failover] Groq emergency backup failed: {groq_exc}")

    succeeded = bool(response or groq_raw_text)

    # Record and finalize all diagnostic events
    if succeeded:
        for ev in attempted_diagnostic_errors:
            ev["status"] = "RECOVERED_BY_FALLBACK"
            ev["recovered_by"] = recovered_by_label or f"Account #{(chosen_key_index or 0) + 1} ({chosen_model_name})"
            record_ai_diagnostic_event(ev)
    else:
        for ev in attempted_diagnostic_errors:
            record_ai_diagnostic_event(ev)

    elapsed_ms = int((time.time() - t0) * 1000)

    if not succeeded:
        if is_social_chat:
            return {
                "triage_tier": "MONITOR",
                "severity_score": 0,
                "reply": social_fallback_reply or "Hello! I'm SymptoAid, your personal health assistant. How are you feeling today?",
                "clarifying_questions": [],
                "behavioral_insight": "Ready to assist.",
                "recommendations": {"otc_medications": [], "foods_to_eat": [], "foods_to_avoid": [], "lifestyle_changes": []},
                "is_social": True
            }
        raise last_error or RuntimeError("All AI providers (Gemini + Groq) failed.")

    raw_text = groq_raw_text.strip() if groq_raw_text else response.text.strip()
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

    if is_social_chat:
        # Guarantee no rogue medical questions, triage pill badge, or recommendation cards appear for a casual greeting
        data["clarifying_questions"] = []
        data["recommendations"] = {
            "otc_medications": [],
            "foods_to_eat": [],
            "foods_to_avoid": [],
            "lifestyle_changes": []
        }
        data["triage_tier"] = "MONITOR"
        data["severity_score"] = 0
        data["is_social"] = True
        data["is_intake_question"] = False
    elif followup_mode == "chat":
        # CONTINUOUS DOCTOR FOLLOW-UP: Zero repeated clarifying questions, zero duplicate cards, zero duplicate history logs
        data["clarifying_questions"] = []
        data["recommendations"] = {
            "otc_medications": [],
            "foods_to_eat": [],
            "foods_to_avoid": [],
            "lifestyle_changes": []
        }
        data["triage_tier"] = "MONITOR"
        data["severity_score"] = 0
        data["is_social"] = True
        data["is_followup"] = True
        data["is_intake_question"] = False
    elif followup_mode == "escalate":
        # CLINICAL PROGRESSION / ESCALATION: Zero repeated intake questions, updated clinical triage & advice
        data["clarifying_questions"] = []
        data["is_intake_question"] = False
        data["is_followup"] = True
        escalate_context = f"{history_text}\n{full_symptom_context}".strip()
        _enforce_accurate_clinical_triage(data, symptoms_text, escalate_context, profile)
        if str(data.get("triage_tier", "")).upper() == "GREEN":
            data["triage_tier"] = "YELLOW"
        if int(data.get("severity_score") or 0) < 5:
            data["severity_score"] = 6
        _ensure_clinical_recommendations(data, escalate_context, predicted_disease, profile)
        _append_verified_otc_dataset_matches(data, escalate_context, predicted_disease, profile, history_text)
        _apply_prescription_safety_guard(data, prescriptions_block, profile)
    elif is_turn_2:
        # STEP 2: FINAL DIAGNOSIS & COMPLETE RECOMMENDATIONS
        # 1. Programmatic guarantee: NEVER allow another round of questions (Breaks question loop!)
        data["clarifying_questions"] = []
        data["is_intake_question"] = False
        # 2. Enforce exact user slider severity (e.g. 6 stays 6) and clinical triage accuracy across all symptoms
        _enforce_accurate_clinical_triage(data, symptoms_text, full_symptom_context, profile)
        # 3. Ensure all recommendation cards are fully populated
        _ensure_clinical_recommendations(data, full_symptom_context, predicted_disease, profile)
        _append_verified_otc_dataset_matches(data, full_symptom_context, predicted_disease, profile, history_text)
        _apply_prescription_safety_guard(data, prescriptions_block, profile)
    else:
        # STEP 1: INITIAL SYMPTOM INTAKE (with Triple-Locked Layer-3 AI Escape Hatch for unseen typo/slang 14 RED emergencies)
        try:
            _step1_sev = int(data.get("severity_score") or 0)
        except Exception:
            _step1_sev = 0
        ai_flagged_auto_red = (
            str(data.get("triage_tier", "")).upper().strip() == "RED"
            and data.get("is_auto_red_emergency") is True
            and _step1_sev >= 9
        )
        if ai_flagged_auto_red:
            data["triage_tier"] = "RED"
            data["severity_score"] = max(9, min(10, _step1_sev))
            data["clarifying_questions"] = []
            data["is_intake_question"] = False
            _ensure_clinical_recommendations(data, full_symptom_context, predicted_disease, profile)
            _append_verified_otc_dataset_matches(data, full_symptom_context, predicted_disease, profile, history_text)
            _apply_prescription_safety_guard(data, prescriptions_block, profile)
        else:
            # 1. Programmatic guarantee: No premature triage tier badge or severity score before answers are given!
            data["triage_tier"] = "MONITOR"
            data["severity_score"] = 0
            data["is_intake_question"] = True
            # 2. Programmatic guarantee: Empty all recommendation arrays so NO cards appear in Flutter yet
            data["recommendations"] = {
                "otc_medications": [],
                "foods_to_eat": [],
                "foods_to_avoid": [],
                "lifestyle_changes": []
            }
            # 3. Programmatic guarantee: ALWAYS provide valid clarifying questions for Quick Reply buttons
            questions = data.get("clarifying_questions")
            if not isinstance(questions, list) or len(questions) < 2:
                data["clarifying_questions"] = _generate_default_intake_questions(symptoms_text, predicted_disease)
            else:
                data["clarifying_questions"] = _sanitize_clarifying_questions(questions, symptoms_text, predicted_disease)

    # Sanitize any accidental clinical or translation artifacts in reply
    if isinstance(data.get("reply"), str):
        rep = data["reply"]
        rep = re.sub(r'\b[Nn]asubo ko nga nadungog nga\b', 'Nakasabot ko nga', rep)
        rep = re.sub(r'\b[Nn]asubo ko nga\b', 'Nakasabot ko nga', rep)
        rep = re.sub(r'\b[Ss]abton nako nga\b', 'Nakasabot ko nga', rep)
        rep = re.sub(r'\bpahimangnoa ko\b', 'ingna ko', rep, flags=re.IGNORECASE)
        rep = re.sub(r'\bmagpatingog ka sa doktor\b', 'magpa-checkup ka sa doktor', rep, flags=re.IGNORECASE)
        rep = re.sub(r'\bipatingog sa doktor\b', 'ipakonsulta sa doktor', rep, flags=re.IGNORECASE)
        data["reply"] = rep

    _apply_respiratory_rx_note(
        data,
        detected_language if language_preference == "Auto Detect" else language_preference,
        user_text=symptoms_text,
    )

    # Extract token usage metadata from Gemini or Groq response
    prompt_tokens = 0
    candidates_tokens = 0
    total_tokens = 0
    if groq_usage and isinstance(groq_usage, dict):
        prompt_tokens = int(groq_usage.get("prompt_tokens") or 0)
        candidates_tokens = int(groq_usage.get("completion_tokens") or 0)
        total_tokens = int(groq_usage.get("total_tokens") or (prompt_tokens + candidates_tokens))
    elif response is not None and hasattr(response, 'usage_metadata') and response.usage_metadata:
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
        "model_name": chosen_model_name or ACTIVE_MODELS_LIST[0],
        "prompt_tokens": int(prompt_tokens),
        "candidates_tokens": int(candidates_tokens),
        "total_tokens": int(total_tokens),
        "response_ms": int(elapsed_ms)
    }

    return data


async def stream_gemini_analysis(
    symptoms_text: str, 
    profile: dict, 
    history_text: str, 
    language_preference: str,
    active_medication: Optional[str] = None,
    ai_mode: str = "deep",
    chat_history: Optional[list] = None,
    is_answering_questions: Optional[bool] = None,
    skip_questions: Optional[bool] = False,
    health_tracker_summary: Optional[str] = None
):
    """
    Async generator that streams the AI reply token by token.
    Yields plain text chunks, then a final special JSON line with metadata.
    """
    p = profile or {}
    prof_name = p.get('full_name', '')

    # 0. Instant Social Fast-Path: Greetings, Gratitude, Closures
    is_social, social_cat, social_reply = check_social_greeting_or_gratitude(symptoms_text, prof_name)
    if is_social:
        yield ("text", social_reply)
        yield ("metadata", {
            "triage_tier": "GREEN",
            "severity_score": 0,
            "reply": social_reply,
            "clarifying_questions": [],
            "behavioral_insight": "Ready to assist.",
            "recommendations": {
                "otc_medications": [],
                "foods_to_eat": [],
                "foods_to_avoid": [],
                "lifestyle_changes": []
            },
            "is_social": True,
            "_usage": {
                "key_index": 0,
                "model_name": "local-social-fastpath",
                "prompt_tokens": 10,
                "candidates_tokens": max(1, len(social_reply) // 4),
                "total_tokens": 10 + max(1, len(social_reply) // 4),
                "response_ms": 1
            }
        })
        return

    # Run ML prediction synchronously with Confidence Guard (it's fast)
    prior_session_text = " ".join([str(h).strip() for h in (chat_history or [])[-2:] if h and str(h).strip()])
    full_symptom_context = f"{prior_session_text}\n{symptoms_text}".strip() if prior_session_text else symptoms_text
    features = extract_symptom_features(full_symptom_context)
    predicted_disease, ml_prompt_hint = predict_disease_with_confidence(features)
    detected_language = detect_user_language(symptoms_text)

    language_instruction = f"Strict Language Rule: The user explicitly selected {language_preference}. You MUST reply entirely in {language_preference}."
    if language_preference == "Auto Detect":
        language_instruction = f"""
    Strict Language Rule: You MUST match the language and tone of the user's input. (DETECTED: {detected_language})
    - If the user types in English (or answers survey questions in English), you MUST reply entirely in English. NEVER reply in Tagalog or Bisaya if the user communicated in English.
    - If the user types in a mix of Tagalog and English (Taglish), reply in natural Taglish.
    - If the user types in a mix of Bisaya and Tagalog (Bisalog), reply in natural Bisalog.
    - If the user types in a mix of Bisaya and English, reply in natural everyday Bisaya-English mix (Everyday Bislish).
    - If the user types in Cebuano (Bisaya), reply in NATURAL, MODERN EVERYDAY CEBUANO (BISAYA).
    - If the user types purely in Tagalog, reply entirely in Tagalog.
    - If the user types purely in English, reply entirely in English.

    CRITICAL MODERN BISAYA / CEBUANO CONVERSATIONAL CLINICAL RULES:
    * USE SIMPLE, EVERYDAY CEBUANO commonly spoken in casual conversations in the Philippines (Cebu, Bohol, Davao, Northern Mindanao). Sound like a real, caring, friendly clinic nurse or doctor.
    * ACCESSIBILITY FOR SENIORS: Make the language exceptionally easy for older adults, elderly patients, and people with limited education to understand. Prefer familiar everyday words and short, clear sentences.
    * NO INVENTED TRANSLATIONS: NEVER invent or coin strange literal translations from English. If a Cebuano word is uncertain, use familiar clinical loanwords alongside clear Cebuano (e.g. "magpa-checkup", "clinic", "dehydrated").
    * CLINICAL SAFETY: Preserve medical accuracy and never simplify away critical warnings, medication dosages, or red-flag emergency advice.
    * BANNED TRANSLATION MISTAKES & HALLUCINATIONS (STRICT):
      - NEVER say "nasubo ko nga nadungog" or "nasubo ko" for symptoms or illness (e.g. "Nasubo ko nga nadungog nga gihilantan ka"). "Subo" means mourning, deep sorrow, or grief like someone died! NEVER make dramatic customer service apologies. ALWAYS acknowledge naturally like a friendly clinic nurse or doctor: "Sabton nako nga gihilantan ka karon...", "Pasensya kaayo nga gihilantan ka...", or jump directly to the evaluation: "Aron matabangan ka sa hustong paagi, palihug tubaga kining mga pangutana sa ubos...".
      - NEVER say "magpatingog ka sa doktor" or "ipatingog sa doktor" (nonsense literal translation of 'sound out/call'). ALWAYS say "magpa-checkup ka sa doktor", "magpakonsulta ka sa doktor", or "moadto ka sa pinakaduol nga klinika o RHU".
      - NEVER say "dato og tubig" or "dato og bitamina" for "rich in water / rich in vitamins". "Dato" means wealthy with money! ALWAYS say "tubigon nga mga prutas" or "mga prutas nga daghan og tubig" (e.g. pakwan, melon, oranges), and "daghan og Vitamin C / bitamina".
      - NEVER say "kuhaa ang tambal" for "take medicine". ALWAYS say "imna ang tambal" (e.g. "Imna ang Biogesic 500mg pagkahuman og kaon"). IMPORTANT: "imna" means DRINK/SWALLOW — NEVER say "imna og tubig" for cleaning a wound! For wounds/cuts, ALWAYS say "hugasi og limpyo nga tubig ug sabon" (wash with clean water and soap).
      - NEVER use ancient or awkward words like "balatian" (use "sakit", "trangkaso", or "sintomas"), "pagpaalim" (use "aron maulian ka" or "para dali ka maayo"), "pahimangno" or "pahimangnoa" (use "pahinumdom", "bantayi kini", or "ingna ko"), "kapintas" (use "grabe ang kasakit"), "pagbug-at og butang" (use "pag-alsa og bug-at"), or "kaunuran" (use "muscle o kasukasuan").
      - NEVER say "kasingkasing" when discussing chest discomfort/pain. Say "huot o sakit sa dughan".
      - NEVER say "pahulay sa kalinaw" for resting (it sounds like RIP). Say "pahulay og maayo / tarong".
      - NEVER say "bugnaw nga pislit" for cold compress. Say "bugnaw nga panapton o bimpo sa agtang".
      - Freely and naturally use familiar clinical loanwords that all Bisaya speakers use: "hilanat / fever", "ubo", "sipon", "reseta", "doktor", "clinic / RHU", "dehydrated", "bimpo / ice pack", "dose", "checkup", "konsulta".

    * SPECIAL CLINICAL HANDLING FOR "KABUHI" / "GIKABUHI" (CRITICAL PHILIPPINE / VISAYAN SYNDROME):
      - In Visayan (Cebuano/Boholano/Ilonggo/Mindanao) and Filipino culture, "KABUHI" refers to TWO VERY DIFFERENT CLINICAL CONDITIONS. You MUST determine which one the patient is suffering from:
        1. CLASSIC "KABUHI" (Fasting / Skipped Meals / Coffee Jitters / Hypoglycemia / Epigastric Flutter):
           - PRIMARY TRIGGERS: Skipping meals ("nalipasan og kaon / nalipasan ng gutom"), drinking TOO MUCH COFFEE / CAFFEINE (especially 3-in-1 coffee or black coffee on an empty stomach), physical exhaustion, or sudden stress/anxiety ("kaba-kaba").
           - SYMPTOMS: A fluttering or pulsating sensation in the upper stomach / solar plexus ("nagpitik-pitik o nagkurog ang ulu-ulo sa tiyan"), cold sweats ("panugnaw / paningot og bugnaw"), shaking hands or knees, dizziness, sudden weakness ("luya / kalipong"), and hunger spasms.
           - CRITICAL RULE (WHAT NEVER TO SAY): NEVER tell a patient with classic kabuhi "likayi ang paghigda human og kaon" (avoid lying down after eating) or assume they overate! They usually have NOT eaten! Telling them not to lie down after eating is clinically absurd when they skipped a meal or drank coffee on an empty stomach.
           - CLINICAL ADVICE & TREATMENT:
             * Advise them to immediately eat a light, easy-to-digest carbohydrate snack (e.g. crackers, biscuit, warm lugaw/soup, or ripe banana) or sip warm water with a small amount of sugar to raise blood sugar.
             * Drink warm water or warm ginger tea (salabat) to soothe stomach spasms.
             * If stomach acid is burning from coffee or fasting, suggest a chewable antacid like Kremil-S or Gaviscon to neutralize acid.
             * Instruct them to strictly avoid coffee, caffeine, energy drinks, and soda on an empty stomach.
             * Advise resting in a comfortable sitting or semi-reclined position with deep, calm breaths.
        2. POST-MEAL DYSPEPSIA / ACID REFLUX:
           - PRIMARY TRIGGERS: Eating a very heavy, oily, or spicy meal, or lying down flat immediately after a full meal.
           - SYMPTOMS: Sour burping / regurgitation, burning sensation behind the breastbone (heartburn), post-meal bloating.
           - In this case only, advising not to lie down within 2-3 hours after eating is appropriate.
        """

    prof_gender = p.get('gender', 'Not specified')
    prof_pregnancy = p.get('pregnancy_status', 'None')
    prof_religion = p.get('religion', 'Not specified')
    prof_civil_status = p.get('civil_status', 'Not specified')
    prof_location = p.get('location', 'Not specified')
    prof_age = p.get('age', 'Not specified')
    prof_height = p.get('height', 'Not specified')
    prof_weight = p.get('weight', 'Not specified')
    prof_bmi = p.get('bmi', 'Not specified')
    prof_allergies = p.get('allergies', 'None')
    prof_chronic = p.get('chronic_condition', 'None')
    prof_meds = p.get('current_medications', 'None')
    health_tracker_text = (
        health_tracker_summary.strip()
        if health_tracker_summary and health_tracker_summary.strip()
        else "No Health Tracker check-ins recorded yet."
    )

    is_turn_2 = is_answering_clarifying_questions(symptoms_text, chat_history, is_answering_questions, skip_questions)
    is_auto_red, auto_red_reason = (False, "") if is_social_chat else detect_auto_red_emergency(symptoms_text)
    if is_auto_red:
        is_turn_2 = True

    chat_thread_context = ""
    if chat_history:
        formatted_history = "\n".join([f"- Prior user message: \"{h}\"" for h in chat_history if h and str(h).strip()])
        if formatted_history:
            chat_thread_context = f"""
    CURRENT CHAT SESSION THREAD (Prior messages from user):
    {formatted_history}
    """

    if is_social_chat:
        conversational_diagnosis_rule = f"""
    4. CONVERSATIONAL DIAGNOSIS RULE - DYNAMIC CASUAL / SOCIAL INTERACTION:
       - The user sent a casual greeting, gratitude, or conversational remark (\"{symptoms_text}\").
       - THIS IS NOT A MEDICAL SYMPTOM INTAKE. DO NOT diagnose any illness, medical disease, or medical emergency.
       - STRICT LIMIT: You are STRICTLY FORBIDDEN from asking medical clarifying questions! Set \"clarifying_questions\": [].
       - Set \"recommendations\": {{\"otc_medications\": [], \"foods_to_eat\": [], \"foods_to_avoid\": [], \"lifestyle_changes\": []}}.
       - Set \"triage_tier\": \"GREEN\" and \"severity_score\": 0.
       - In your \"reply\" (1 to 2 sentences maximum):
         * ALWAYS include and greet the user by their display name (\"{prof_display_name}\")! For example: \"Hello, {prof_display_name}!\", \"Yow, {prof_display_name}!\", or \"Kamusta, {prof_display_name}!\".
         * Respond warmly, naturally, and conversationally, directly matching the user's greeting, vibe, and tone (e.g., if they say \"yow\" or \"sup\", match that friendly informal energy with their name; if they say \"good morning\", be warm and polite; if Tagalog or Bisaya, reply naturally in kind).
         * NEVER output raw email domains like \"@gmail.com\". Always use their clean name \"{prof_display_name}\".
         * If this is an active Dependent consultation for {prof_name} ({p.get('relationship', 'Dependent')}), warmly acknowledge the caregiver and check how {prof_name} is doing.
         * If PATIENT HEALTH TRACKER RECOVERY CHECK-INS shows a symptom marked "Feeling Worse", EXPLICITLY acknowledge that worsening update right away (asking how their fever/symptom is now and advising clinic/doctor care if it continues worsening).
         * Otherwise, if the patient has a recent symptom recorded in history ({recent_sym_found}), briefly check in on their recovery.
         * Warmly ask how you can help them with their health or what symptoms they'd like help checking today.
        """
    elif is_auto_red:
        conversational_diagnosis_rule = f"""
    4. CONVERSATIONAL DIAGNOSIS RULE - IMMEDIATE AUTO-RED LIFE-THREATENING EMERGENCY ({auto_red_reason.upper()} — ZERO FOLLOW-UP QUESTIONS):
       - LIFE-THREATENING EMERGENCY DETECTED: "{auto_red_reason}" from patient message ("{symptoms_text}").
       - STRICT LIMIT: DO NOT ask ANY clarifying or follow-up questions! Every second counts.
       - Set "clarifying_questions": [] (MUST BE COMPLETELY EMPTY ARRAY).
       - Set "triage_tier": "RED" and "severity_score": 10 (or 9).
       - BREVITY & URGENCY: In "reply" (2 to 4 calm, urgent, crystal-clear sentences in the patient's exact language), immediately instruct them to rush to the nearest Hospital Emergency Room (ER) or call emergency hotline 911 RIGHT NOW, and state 1–2 safe immediate life-saving first-aid actions while waiting for emergency help (e.g., do NOT leave the person alone, keep airway clear / side recovery position if unconscious or seizing, apply firm direct pressure if bleeding, sit upright if struggling to breathe, do NOT induce vomiting or give food/drinks if poisoned, choking, or drowsy).
       - CRITICAL RED TIER MEDICATION RULE:
         * In "recommendations.otc_medications": DO NOT recommend ANY Over-the-Counter (OTC) pills or home remedies — ONLY state an urgent Hospital Emergency Room (ER) / 911 referral.
         * In "recommendations.foods_to_eat" / "foods_to_avoid" / "lifestyle_changes": give concise emergency safety instructions (e.g., avoid giving food or drinks to an unconscious/choking/seizing/poisoned patient; rush to nearest ER immediately).
        """
    elif is_turn_2:
        conversational_diagnosis_rule = """
    4. CONVERSATIONAL DIAGNOSIS RULE - STEP 2 (FINAL ASSESSMENT & ACTION PHASE - ZERO FURTHER QUESTIONS):
       - The user has ALREADY provided their follow-up details, answered clarifying questions, or opted for direct advice!
       - STRICT LIMIT: You are STRICTLY FORBIDDEN from asking any further clarifying questions! The question phase is 100% FINISHED.
       - Do NOT ask another question. Do NOT ask for more details. Do NOT ask if they have taken medicine.
       - Set "clarifying_questions": [] (MUST BE COMPLETELY EMPTY ARRAY).
       - BREVITY: Keep "reply" concise (2 to 3 sentences maximum): state your primary clinical impression and reassuring direct instructions. Do NOT write long paragraphs or list medications in "reply" because medications and diet are displayed in the recommendation cards below.
       - You MUST immediately deliver the complete, definitive medical recommendations:
         a) Direct clinical impression/explanation and reassurance in "reply". (NOTE: For "Kabuhi" / "Gikabuhi" caused by skipped meals or coffee on empty stomach, advise immediate light food/biscuit/warm soup and NEVER say "avoid lying down after eating"!).
         b) Assign the definitive triage tier ("GREEN", "YELLOW", or "RED").
         c) In "recommendations", you MUST populate ALL 4 fields with concrete, practical guidance:
            * "otc_medications": For GREEN or YELLOW tier, list specific Philippine pharmacy brands with dosage context (e.g. Paracetamol (Biogesic) 500mg, Medicol Advance 200mg-400mg, Alaxan FR, Solmux, Neozep, Kremil-S, Bonamine). CRITICAL RED TIER RULE: If "triage_tier" is "RED" (Emergency), DO NOT recommend any Over-the-Counter (OTC) medications or pills; instead, output ONLY an urgent referral instructing the patient to go immediately to a Hospital Emergency Room (ER) or consult a licensed doctor/medical specialist.
            * "foods_to_eat": Soothing, nutritious, hydrating foods/drinks that help recovery.
            * "foods_to_avoid": Foods, beverages, or triggers that aggravate the symptom.
            * "lifestyle_changes": Practical home care, rest, cold/warm compress, hydration, and danger warning signs.
        """
    else:
        conversational_diagnosis_rule = f"""
    4. CONVERSATIONAL DIAGNOSIS RULE - STEP 1 (INITIAL SYMPTOM INTAKE - CLINICALLY TARGETED QUESTIONS):
       - The user has reported an initial symptom ("{symptoms_text}").
       - BREVITY: Keep "reply" concise (1 to 2 sentences maximum): acknowledge their symptom with empathy and state that you have a few quick clarifying questions below to pinpoint the cause. Do NOT lecture or provide treatment advice yet.
       - You MUST ask 3 to 4 focused clarifying questions tailored specifically to the physiological trigger, clinical signs, and accompanying symptoms of whatever symptom they reported:
         * Fever / Chills: Always ask: (1) measured body temperature (or estimated warmth range), (2) other accompanying symptoms (e.g. chills, body ache, cough, rash, eye pain), (3) duration and mosquito/floodwater exposure (Dengue / Leptospirosis), and (4) fever discomfort slider (1-10).
         * Digestive / Vomit / LBM / Diarrhea / Tiyan: Ask: (1) what food or drinks consumed recently (e.g. street food, seafood, dairy, leftovers), (2) accompanying symptoms (stomach cramps, vomiting, fever), (3) hydration/ability to keep liquids down, and (4) pain/discomfort slider (1-10).
         * "Kabuhi" / "Gikabuhi" / Epigastric Flutter / Stomach Pulsing: Always ask these 4 specific questions to distinguish the trigger:
           1. Trigger: Ask if they skipped a meal / empty stomach ("nalipasan og kaon"), drank coffee or energy drinks on an empty stomach, or experienced sudden panic/stress ("kaba-kaba"), vs eating a heavy meal.
           2. Sensations: Ask if they feel fluttering/pulsating in the upper stomach ("pitik-pitik sa tiyan"), cold sweats ("panugnaw"), trembling hands/knees, or dizziness ("luya/lipong").
           3. Food/Fluid intake: Ask when they last ate or if they've eaten anything today.
           4. Discomfort slider (1-10).
         * Headache / Migraine: Ask: (1) possible triggers (lack of sleep, eye strain/screens, dehydration, skipped meals), (2) accompanying symptoms (nausea, sensitivity to light/sound, stiff neck), (3) duration/type of pain, and (4) pain slider (1-10).
         * Cough / Colds: Ask: (1) dry vs phlegm (color), (2) accompanying symptoms (fever, sore throat, difficulty breathing), (3) exposure to dust, smoke, or rain, and (4) severity slider (1-10).
         * Foot / Leg / Knee / Joint / Walking Pain: Ask about daily physical activity (e.g. walking or standing long hours for work/school, running, tight shoes) or recent twists/injuries.
         * Back / Neck / Shoulder: Ask about heavy lifting, prolonged desk sitting / computer work, poor posture, or awkward sleep.
         * Sore Throat / Tonsillitis: Ask about pain swallowing, cold drinks, viral contact, or visible white tonsil spots.
         * Chest Tightness / Palpitations: Ask about exertion vs rest, radiation to arm/jaw, shortness of breath, or coffee/panic.
         * Toothache / Dental / Gums: Ask about hot/cold sensitivity, chewing pressure, cavity, or swollen gums.
         * Eye Pain / Irritation / Sore Eyes: Ask about gritty feeling, crusty/sticky morning discharge, light sensitivity, or screen fatigue.
         * Ear Pain / Earache: Ask about recent swimming (water trapped in ear), cotton bud cleaning, or preceding cold.
         * Urinary / Burning: Ask about sharp burning when peeing, frequency, pelvic pain, or dark/cloudy urine.
         * Menstrual / Dysmenorrhea: Ask about cycle timing, heavy flow, lower back cramping, or nausea.
         * Rash / Skin Allergy / Itch: Ask about new foods (seafood, nuts), soaps/detergents, or insect bites.
         * Ordinary Wounds / Cuts / Scrapes / Sugat / Hiwa: Always ask these exact 4 questions:
           1. Cause: "What caused the wound?"
           2. Location and depth: "Where is it, and does it look shallow or deep?"
           3. Bleeding and warning signs: "Is it still bleeding, or do you have numbness or difficulty moving the area?"
           4. Pain rating: "How severe is your pain from 1-10?"
         * Animal Bites or Scratches / Kagat ng Aso o Pusa / Hayop: Always ask these exact 4 questions:
           1. Animal and timing: "What animal caused it, and when did it happen?"
           2. Skin broken: "Did the bite or scratch break your skin?"
           3. Wound cleaning: "Have you washed the wound with soap and running water?"
           4. Pain rating: "How severe is your pain from 1-10?"
         * FOR ANY OTHER SYMPTOM: Always identify the most probable daily physiological triggers, accompanying signs, and clinical indicators, and ask about them directly.
       - SINGLE-SYMPTOM OPTIONS & MULTI-SELECT RULE (DOCTOR-APPROVED CLINICAL ACCURACY):
         * For any question asking about accompanying or other symptoms (e.g. "Do you have any accompanying symptoms?"), you MUST set "type": "multi_select" so the patient can check multiple symptoms at once.
         * NEVER bundle or combine multiple symptoms into one choice (NEVER write "Chills and body aches", "Cough, sore throat, or colds", "Fever and cough", or "Nausea or vomiting"). Every option MUST be strictly ONE individual symptom (e.g., "Chills", "Body aches", "Cough", "Headache").
         * Keep accompanying symptom options concise to avoid UI clutter: list ONLY the top 4 single symptoms plus 1 "None, just [main symptom]" option (5 options total; the mobile app automatically adds an "Other" text input for anything else).
       - Always include 1 slider for severity / pain (1-10) and practical single-select (multiple_choice / yes_no) or multi_select options.
       - Output these questions in the 'clarifying_questions' JSON array so Quick Reply buttons render in the mobile app.
       - CRITICAL RULE: In this initial Step 1 intake phase, you MUST leave all recommendation arrays COMPLETELY EMPTY:
         "recommendations": {{"otc_medications": [], "foods_to_eat": [], "foods_to_avoid": [], "lifestyle_changes": []}}
         Do NOT provide OTC medications, dietary advice, or lifestyle advice cards yet. The patient has not answered your clarifying questions!
       - EXCEPTION — UNSEEN TYPO/SLANG LIFE-THREATENING RED EMERGENCY ONLY:
         * ONLY if the patient's message unmistakably describes one of the 14 immediate life-threatening emergencies (difficulty breathing, severe/crushing chest pain, unconsciousness/unresponsive, active seizure, stroke warning signs, anaphylaxis/swollen tongue or throat, choking, uncontrolled bleeding, severe sudden confusion, blue/gray lips or face, fainting with ongoing abnormal state, severe burn with breathing trouble, suspected poisoning/overdose, or severe accident/trauma with signs of shock) — even with heavy typos, missing letters, or Bisaya/Tagalog slang — DO NOT ask clarifying questions! Set "triage_tier": "RED", "severity_score": 10 (or 9), "is_auto_red_emergency": true, "clarifying_questions": [], give immediate Hospital ER / 911 instructions, and NO OTC pills.
         * For ALL ordinary/non-life-threatening symptoms (fever, headache, cough, colds, diarrhea, mild chest discomfort, dizziness, kabuhi, stomachache, sore throat, rash, minor cut/burn, toothache, sprain, UTI, insomnia), you MUST keep "triage_tier": "MONITOR", "severity_score": 0, "is_auto_red_emergency": false, and ask your normal 3–4 clarifying questions!
        """

    prompt = f"""
    You are a continuous personal health assistant for a returning patient.
    {language_instruction}

    PATIENT PROFILE: Name: {prof_name}, Gender: {prof_gender}, Civil Status: {prof_civil_status}, Religion: {prof_religion}, Location (PH): {prof_location}, Pregnancy/Maternal Status: {prof_pregnancy}, Age: {prof_age}, Height: {prof_height}, Weight: {prof_weight}, BMI: {prof_bmi}, Allergies: {prof_allergies}, Chronic Conditions: {prof_chronic}, Current Medications: {prof_meds}

    PATIENT HEALTH TRACKER RECOVERY CHECK-INS (LIVE SYMPTOM PROGRESSION):
    {health_tracker_text}

    PATIENT RECENT HISTORY LOGS (Last 5 Entries):
    {history_text}
    {chat_thread_context}
    CURRENT MESSAGE FROM PATIENT: "{symptoms_text}"
    LOCAL ML PREDICTION: {ml_prompt_hint}

    CRITICAL INSTRUCTIONS:
    1. ALWAYS read the PATIENT HEALTH TRACKER RECOVERY CHECK-INS and PATIENT RECENT HISTORY LOGS first before responding.
       - WORSENING CHECK-IN ALERT ("Feeling Worse"): If PATIENT HEALTH TRACKER RECOVERY CHECK-INS reports "Feeling Worse" for any symptom, explicitly notice it in your reply, ask about worsening signs, and advise doctor/clinic evaluation if escalating.
    2. BREVITY & CONCISENESS RULE (CRUCIAL):
       - Keep your "reply" text SHORT, COMPACT, and TO THE POINT (2 to 4 sentences maximum).
       - Never write long medical essays or overwhelming walls of text. Users who are unwell or in pain want direct, actionable guidance.
       - Focus strictly on the primary symptom, immediate reassurance, and clear next steps.
    3. If the patient sends a greeting like "hello", "hi", etc., acknowledge them by name of their last reported condition and ask for a follow-up update.
    4. If the patient reports NEW symptoms, analyze them while referencing patterns from history logs.
    {conversational_diagnosis_rule}
    5. Always assign a triage tier based on the FULL picture (current message + history combined).
    6. ALWAYS factor in the PATIENT PROFILE details when analyzing symptoms, assigning tiers, or suggesting OTC medications.
    7. MATERNAL HEALTH & PREGNANCY / BREASTFEEDING SAFETY (CRITICAL MEDICAL RULE):
       - If Pregnancy/Maternal Status is "Pregnant" or "Breastfeeding", OR the patient states they are pregnant / nursing:
         a) STRICT CONTRAINDICATION: NEVER recommend NSAIDs (Ibuprofen, Mefenamic Acid, Aspirin, Alaxan FR, Medicol Advance, Advil, Dolfenal) or oral vasoconstrictor decongestants (Pseudoephedrine, Phenylephrine in Neozep/Bioflu). NSAIDs carry severe risks of premature ductus arteriosus closure, oligohydramnios, and maternal bleeding.
         b) SAFE FIRST-LINE: Recommend only Paracetamol (Biogesic/Tempra) at lowest effective dose if medically appropriate, alongside non-pharmacological relief (cool compress, rest, hydration).
         c) MANDATORY MATERNAL SAFETY NOTE: In BOTH your "reply" and "recommendations.otc_medications", ALWAYS include the explicit warning note:
            "⚠️ Maternal Safety Note: Because you are pregnant / breastfeeding, always consult your OB-GYN or attending physician before taking any medication, even over-the-counter remedies."
    8. PEDIATRIC (< 12 YEARS) VS. ADULT OTC DOSING (CRITICAL DRUG SAFETY RULE):
       - Parse patient's Age from PATIENT PROFILE or message:
         a) PEDIATRIC PATIENTS (< 12 YEARS OLD):
            * ABSOLUTELY ZERO ASPIRIN (fatal Reye's syndrome risk).
            * NEVER recommend adult 500mg tablets or multi-ingredient cold capsules (Alaxan FR, Neozep Forte adult tablets).
            * ONLY recommend pediatric liquid formulations (oral suspensions, drops, syrups) such as:
              - Calpol / Tempra Paracetamol Drops (infants) or Syrup (120mg/5mL or 250mg/5mL for children) dosed strictly by child's weight/age every 4–6 hours.
              - Solmux / Mucosolvan Pediatric Syrup for cough.
              - Saline nasal drops/spray (Muconase, Sterimar Baby) for nasal congestion.
              - Pedialyte / Hydrite Oral Rehydration Salts for diarrhea/vomiting.
            * Emphasize: Always dose strictly according to child's weight or pediatrician's advice using the calibrated measuring syringe/cup provided.
         b) ADULTS & ADOLESCENTS (12+ YEARS OLD):
            * Recommend standard adult tablets/capsules (e.g. Biogesic 500mg tablet, Neozep Forte, Medicol Advance).

    You MUST respond ONLY with a raw JSON object. No markdown backticks.
    {{
      "triage_tier": "GREEN" or "YELLOW" or "RED",
      "severity_score": 1,
      "reply": "Your empathetic, context-aware response here. Ask clarifying questions if the symptom is vague. Provide full advice if detailed.",
      "clarifying_questions": [
          {{"id": 1, "question_text": "What is your measured body temperature or warmth?", "type": "multiple_choice", "options": ["Below 37.5°C (Mild)", "37.5°C - 38.5°C (Moderate)", "Above 38.5°C (High fever)", "Not measured yet"]}},
          {{"id": 2, "question_text": "Do you have any accompanying symptoms?", "type": "multi_select", "options": ["Chills", "Body aches", "Cough", "Headache", "None, just fever"]}},
          {{"id": 3, "question_text": "How many days have you had this fever?", "type": "multiple_choice", "options": ["Just started today", "1-2 days", "3 or more days"]}},
          {{"id": 4, "question_text": "Rate your overall discomfort from 1 to 10", "type": "slider", "min": 1, "max": 10}}
      ],
      "behavioral_insight": "Analyze patterns across history logs. If same symptom appears multiple times across different dates, flag it as recurring. If no pattern, state 'No recurring patterns detected.'",
      "recommendations": {{"otc_medications": [], "foods_to_eat": [], "foods_to_avoid": [], "lifestyle_changes": []}}
    }}
    """

    models_to_try = list(ACTIVE_MODELS_LIST)
    full_text = ""
    last_error = None
    chosen_key_index = None
    chosen_model_name = None
    attempted_diagnostic_errors = []

    global _current_key_cursor
    num_clients = len(gemini_clients)
    start_cursor = _current_key_cursor
    _current_key_cursor = (_current_key_cursor + 1) % num_clients
    t0 = time.time()

    user_identifier = "Mobile Patient"
    if isinstance(p, dict):
        user_identifier = p.get("email") or p.get("full_name") or "Mobile Patient"

    for offset in range(num_clients):
        client_index = (start_cursor + offset) % num_clients
        api_client = gemini_clients[client_index]
        key_is_dead = False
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

                    if is_social_chat:
                        parsed["clarifying_questions"] = []
                        parsed["recommendations"] = {
                            "otc_medications": [],
                            "foods_to_eat": [],
                            "foods_to_avoid": [],
                            "lifestyle_changes": []
                        }
                        parsed["triage_tier"] = "GREEN"
                        parsed["severity_score"] = 0
                        parsed["is_social"] = True
                    elif is_turn_2:
                        parsed["clarifying_questions"] = []
                        parsed["is_intake_question"] = False
                        _enforce_accurate_clinical_triage(parsed, symptoms_text, full_symptom_context, profile)
                        _ensure_clinical_recommendations(parsed, full_symptom_context, predicted_disease, profile)
                    else:
                        try:
                            _stream_sev = int(parsed.get("severity_score") or 0)
                        except Exception:
                            _stream_sev = 0
                        if (
                            str(parsed.get("triage_tier", "")).upper().strip() == "RED"
                            and parsed.get("is_auto_red_emergency") is True
                            and _stream_sev >= 9
                        ):
                            parsed["triage_tier"] = "RED"
                            parsed["severity_score"] = max(9, min(10, _stream_sev))
                            parsed["clarifying_questions"] = []
                            parsed["is_intake_question"] = False
                            _ensure_clinical_recommendations(parsed, full_symptom_context, predicted_disease, profile)
                        else:
                            parsed["triage_tier"] = "MONITOR"
                            parsed["severity_score"] = 0
                            parsed["is_intake_question"] = True
                            parsed["recommendations"] = {
                                "otc_medications": [],
                                "foods_to_eat": [],
                                "foods_to_avoid": [],
                                "lifestyle_changes": []
                            }
                            questions = parsed.get("clarifying_questions")
                            if not isinstance(questions, list) or len(questions) < 2:
                                parsed["clarifying_questions"] = _generate_default_intake_questions(symptoms_text, predicted_disease)
                            else:
                                parsed["clarifying_questions"] = _sanitize_clarifying_questions(questions, symptoms_text, predicted_disease)

                    # Sanitize any accidental clinical or translation artifacts in reply
                    if isinstance(parsed.get("reply"), str):
                        rep = parsed["reply"]
                        rep = re.sub(r'\b[Nn]asubo ko nga nadungog nga\b', 'Sabton nako nga', rep)
                        rep = re.sub(r'\b[Nn]asubo ko nga\b', 'Sabton nako nga', rep)
                        rep = re.sub(r'\bmagpatingog ka sa doktor\b', 'magpa-checkup ka sa doktor', rep, flags=re.IGNORECASE)
                        rep = re.sub(r'\bipatingog sa doktor\b', 'ipakonsulta sa doktor', rep, flags=re.IGNORECASE)
                        parsed["reply"] = rep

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

                    # Record recovered diagnostic errors
                    for ev in attempted_diagnostic_errors:
                        ev["status"] = "RECOVERED_BY_FALLBACK"
                        ev["recovered_by"] = f"Account #{chosen_key_index + 1} ({chosen_model_name})"
                        record_ai_diagnostic_event(ev)

                    yield ("metadata", parsed)
                    return
                except Exception as e:
                    last_error = e
                    diag = classify_gemini_error(e, model_name, client_index)
                    err_event = {
                        "id": str(uuid.uuid4())[:8],
                        "user_prompt": symptoms_text,
                        "user_email": user_identifier,
                        "model_name": model_name,
                        "key_index": client_index,
                        "raw_error": str(e),
                        "status": "FAILED",
                        "recovered_by": None,
                        "created_at": datetime.now().strftime("%Y-%m-%d %I:%M:%S %p"),
                        **diag
                    }
                    attempted_diagnostic_errors.append(err_event)

                    err_str = str(e)
                    if "503" in err_str:
                        print(f"[Key {client_index+1}] {model_name} overloaded (503), trying next model immediately...")
                        break
                    elif "429" in err_str:
                        print(f"[Key {client_index+1}] {model_name} rate limited (429), trying next model...")
                        await asyncio.sleep(0.5)
                        break
                    elif "404" in err_str:
                        print(f"[Key {client_index+1}] {model_name} not found (404), trying next model...")
                        break
                    elif (
                        "401" in err_str
                        or "403" in err_str
                        or "UNAUTHENTICATED" in err_str
                        or "PERMISSION_DENIED" in err_str
                        or "API key not valid" in err_str
                    ):
                        print(f"[Key {client_index+1}] Key invalid/unauthorized (401/403). Skipping entire key...")
                        key_is_dead = True
                        break
                    else:
                        print(f"[Key {client_index+1}] {model_name} stream error: {e}, trying next...")
                        break
            if key_is_dead:
                break
            if full_text:
                break
        if full_text:
            break

    # Record failed diagnostic errors if stream failed
    for ev in attempted_diagnostic_errors:
        record_ai_diagnostic_event(ev)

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


def ensure_offline_multi_pill_warning(otc_meds: list, is_kids: bool = False) -> list:
    """
    Ensures offline OTC medication lists include a clear multiple-pill / overdose prevention
    warning whenever 2 or more oral medications (or overlapping Paracetamol/NSAID drugs)
    are listed without an existing anti-combine safety note.
    """
    items = [str(m).strip() for m in (otc_meds or []) if str(m).strip()]
    if not items:
        return items

    def _is_warning(line: str) -> bool:
        low = line.lower()
        return (
            line.startswith("⚠️")
            or line.startswith("🚨")
            or low.startswith("note:")
            or low.startswith("important:")
            or low.startswith("urgent:")
        )

    warnings = [m for m in items if _is_warning(m)]
    already_warned = any(
        any(
            phrase in w.lower()
            for phrase in (
                "choose only one",
                "multiple",
                "combine",
                "together",
                "overdose",
                "double-dose",
                "double up",
                "do not take both",
            )
        )
        for w in warnings
    )
    if already_warned:
        return items

    non_oral_keywords = (
        "band-aid",
        "bandage",
        "gauze",
        "antiseptic",
        "povidone",
        "betadine",
        "ointment",
        "cream",
        "lotion",
        "compress",
        "saline",
        "nasal spray",
        "mouth rinse",
        "salt water",
        "gargle",
        "lozenge",
        "strepsils",
        "difflam",
        "vaporub",
        "vicks",
        "balm",
        "hydrite",
        "pedialyte",
        "oral rehydration",
        "ors",
        "calamansi",
        "honey",
        "ginger",
        "salabat",
        "rest in ",
        "sterile ",
        "humidifier",
        "steam inhalation",
        "probiotic",
        "bulb syringe",
    )

    oral_meds = [
        m for m in items
        if not _is_warning(m) and not any(kw in m.lower() for kw in non_oral_keywords)
    ]

    if len(oral_meds) < 2:
        return items

    if is_kids:
        return items + [
            "⚠️ Pediatric Multi-Medicine Note: Choose only ONE appropriate pediatric syrup/drops option unless directed by a pediatrician; NEVER double-dose or combine multiple medicines together."
        ]

    paracetamol_terms = (
        "paracetamol", "acetaminophen", "biogesic", "bioflu", "neozep",
        "decolgen", "alaxan", "tuseran", "tempra", "calpol", "panadol", "rexidol",
    )
    nsaid_terms = (
        "ibuprofen", "advil", "medicol", "alaxan", "mefenamic",
        "ponstan", "dolfenal", "gardan", "naproxen", "flanax", "aspirin", "celecoxib",
    )

    para_count = sum(1 for m in oral_meds if any(t in m.lower() for t in paracetamol_terms))
    nsaid_count = sum(1 for m in oral_meds if any(t in m.lower() for t in nsaid_terms))

    if para_count >= 2:
        warning = "⚠️ Multi-Pill Overdose Warning: Multiple medicines above contain Paracetamol. Choose only ONE option and NEVER combine them together to avoid liver damage or overdose."
    elif nsaid_count >= 2:
        warning = "⚠️ Multi-NSAID Warning: Choose only ONE NSAID pain reliever above; NEVER take multiple NSAIDs together to prevent stomach bleeding or ulcers."
    else:
        warning = "⚠️ Medication Safety Note: Choose only ONE appropriate oral medicine above at a time. NEVER combine or take multiple pills together without doctor's advice to avoid accidental overdose."

    return items + [warning]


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
    - MEDICATIONS ("otc_meds" FOR ADULTS 12+, AND "otc_meds_kids" FOR CHILDREN < 12): 
      * Adult medications ("otc_meds"): Recommend standard adult Over-the-Counter (OTC) non-prescription medicines (e.g., Paracetamol 500mg tablet, Ibuprofen 200mg, Mefenamic Acid 500mg, Cetirizine 10mg, Antacids, ORS). ABSOLUTELY NO ANTIBIOTICS (e.g. Amoxicillin), NO STEROIDS, and NO PRESCRIPTION DRUGS.
      * Kids medications ("otc_meds_kids"): Recommend safe pediatric liquid formulations (pediatric syrups, drops, oral suspensions like Calpol / Tempra Paracetamol syrup or drops, Solmux pediatric syrup, Saline nasal drops, Hydrite / Pedialyte).
      * PEDIATRIC SAFETY: In "otc_meds_kids", ABSOLUTELY ZERO ASPIRIN (fatal Reye's syndrome risk). Always append a clear pediatric warning:
        "⚠️ Pediatric Safety Warning: NEVER give Aspirin to children due to the risk of fatal Reye's Syndrome. Always use a calibrated measuring cup or dropper."
      * MANDATORY PURPOSE-SPECIFIC LABELS: Do NOT list bare medicine names. Every single medicine MUST have an explicit purpose label:
        Format: "[Brand / Generic (Strength or Form)] — For [Specific Purpose] (Dosing & timing instructions)"
      * MANDATORY MULTI-PILL & OVERDOSE WARNING: Whenever 2 or more oral OTC options (pills, tablets, capsules, or oral syrups — such as pain relievers, fever reducers, cold/decongestant tablets, cough medicines, antihistamines, or antacids) are listed in "otc_meds", you MUST append a clear warning line starting with "⚠️ Note:":
        "⚠️ Note: Choose only ONE appropriate oral medicine above at a time; NEVER combine or take multiple pills together without doctor's advice to avoid overdose!"
      * If "otc_meds_kids" lists 2 or more oral pediatric syrups/drops, also include a note reminding caregivers not to combine multiple pediatric medicines together without pediatrician guidance.
    - KEYWORDS: Provide 8 to 15 lowercase keywords in English, Tagalog, and colloquial slang (e.g. for Stiff Neck: "stiff neck", "neck pain", "sore neck", "leeg", "paninigas ng leeg", "masakit leeg", "ngalay leeg").
    - TRIAGE TIER: Must be strictly one of: "GREEN", "YELLOW", "RED" (Default to "GREEN" for standard self-care / mild symptoms; only use "YELLOW" if clinic visit needed or "RED" if emergency).
    - CLARIFYING QUESTIONS: Always leave as an empty list []. Offline symptoms provide immediate, complete guidance without back-and-forth interactive questions.

    You MUST output ONLY a valid, raw JSON object with this exact structure:
    {{
      "symptom_name": "{clean_name}",
      "slug": "{slug}",
      "keywords": ["keyword1", "keyword2", "tagalog1", "tagalog2"],
      "reply": "Clean formatted clinical response following the template above...",
      "triage_tier": "GREEN",
      "severity_score": 4,
      "otc_meds": [
        "Adult Brand/Generic (500mg Tablet) — For [Specific Role] (dose guidance)",
        "Alternative Brand/Generic — For [Specific Role] (dose guidance)",
        "⚠️ Note: Choose only ONE pain reliever above; never take or combine them together!"
      ],
      "otc_meds_kids": [
        "Pediatric Brand/Generic (Syrup/Drops) — For [Specific Role in Children] (dosing by child's weight/age every 4–6 hours)",
        "⚠️ Pediatric Safety Warning: NEVER give Aspirin to children due to fatal Reye's Syndrome risk. Always use a calibrated dropper or cup."
      ],
      "foods_to_eat": ["Recommended food 1", "Recommended food 2"],
      "foods_to_avoid": ["Food to avoid 1", "Food to avoid 2"],
      "lifestyle_changes": ["Self-care tip 1", "Self-care tip 2"],
      "clarifying_questions": [],
      "medical_source": "Philippine DOH & WHO Clinical Guidelines"
    }}
    """

    models_to_try = list(ACTIVE_MODELS_LIST)
    response = None
    groq_raw_text = None
    groq_usage = None
    last_error = None
    chosen_key_index = None
    chosen_model_name = None

    global _current_key_cursor
    num_clients = len(gemini_clients)
    start_cursor = _current_key_cursor if num_clients > 0 else 0
    if num_clients > 0:
        _current_key_cursor = (_current_key_cursor + 1) % num_clients
    t0 = time.time()

    now_ts = time.time()
    candidate_offsets = [
        off for off in range(num_clients)
        if _dead_key_until.get((start_cursor + off) % num_clients, 0.0) <= now_ts
    ]
    if not candidate_offsets and num_clients > 0:
        candidate_offsets = list(range(num_clients))

    gemini_draft_deadline = t0 + (16.0 if GROQ_KEYS else 40.0)

    for offset in candidate_offsets:
        if time.time() >= gemini_draft_deadline:
            break
        client_index = (start_cursor + offset) % num_clients
        api_client = gemini_clients[client_index]
        key_is_dead = False
        for model_name in models_to_try:
            if time.time() >= gemini_draft_deadline:
                break
            if _retired_model_per_key.get((client_index, model_name), 0.0) > time.time():
                continue
            try:
                response = await asyncio.wait_for(
                    api_client.aio.models.generate_content(
                        model=model_name,
                        contents=prompt,
                        config=_build_model_config(model_name),
                    ),
                    timeout=min(12.0, max(3.0, gemini_draft_deadline - time.time())),
                )
            except Exception as e:
                last_error = e
                err_str = str(e)
                if "404" in err_str or "400" in err_str or "INVALID_ARGUMENT" in err_str:
                    _retired_model_per_key[(client_index, model_name)] = time.time() + 1800.0
                elif (
                    "401" in err_str
                    or "403" in err_str
                    or "UNAUTHENTICATED" in err_str
                    or "PERMISSION_DENIED" in err_str
                    or "free tier is not available" in err_str.lower()
                ):
                    _dead_key_until[client_index] = time.time() + 1800.0
                    key_is_dead = True
            if key_is_dead:
                break
            if response:
                chosen_key_index = client_index
                chosen_model_name = model_name
                break
        if response:
            print(f"[OK] Drafted symptom '{clean_name}' using Key {client_index+1}, Model: {chosen_model_name}")
            break

    if not response and GROQ_KEYS:
        try:
            print(f"[Failover] Drafting '{clean_name}' via Groq emergency backup...")
            groq_raw_text, groq_usage, gk_idx, gm_name = await _call_groq_json(
                prompt=prompt,
                timeout_seconds=20.0,
                max_tokens=1400,
            )
            chosen_key_index = 100 + gk_idx
            chosen_model_name = f"groq/{gm_name}"
            print(f"[OK] Drafted symptom '{clean_name}' via Groq Key #{gk_idx+1}, Model: {gm_name}")
        except Exception as groq_exc:
            last_error = groq_exc
            print(f"[Failover] Groq draft backup failed: {groq_exc}")

    if not response and not groq_raw_text:
        raise last_error or RuntimeError("Could not generate offline symptom draft.")

    raw_text = groq_raw_text.strip() if groq_raw_text else response.text.strip()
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
    if str(data.get("triage_tier", "")).upper().strip() == "RED":
        data["otc_meds"] = [
            "🚨 Urgent Medical Referral Only: Do NOT self-medicate with Over-the-Counter (OTC) drugs for emergency (RED) symptoms. Proceed immediately to the nearest Hospital Emergency Room (ER) or consult a licensed physician/medical specialist."
        ]
        data["otc_meds_kids"] = [
            "🚨 Urgent Medical Referral Only: Do NOT administer Over-the-Counter (OTC) medications for emergency (RED) symptoms. Bring the child immediately to the nearest Hospital Emergency Room (ER) or Pediatrician."
        ]
    else:
        data.setdefault("otc_meds", ["Paracetamol (500mg every 4–6 hours as needed)"])
        data.setdefault("otc_meds_kids", [
            "Paracetamol Pediatric Oral Suspension / Drops (Calpol / Tempra) — Dosed strictly by child's weight & age every 4–6 hours as needed",
            "⚠️ Pediatric Safety Warning: NEVER give Aspirin to children due to the risk of fatal Reye's Syndrome. Always use a calibrated measuring dropper or cup."
        ])
        data["otc_meds"] = ensure_offline_multi_pill_warning(data.get("otc_meds", []), is_kids=False)
        data["otc_meds_kids"] = ensure_offline_multi_pill_warning(data.get("otc_meds_kids", []), is_kids=True)
    data.setdefault("foods_to_eat", ["Water and clear fluids", "Soft nutritious meals"])
    data.setdefault("foods_to_avoid", ["Excessive caffeine", "Alcohol", "Very spicy foods"])
    data.setdefault("lifestyle_changes", ["Rest in a comfortable environment", "Monitor symptoms"])
    data["clarifying_questions"] = []
    data.setdefault("medical_source", "Philippine DOH & WHO Clinical Guidelines")

    elapsed_ms = int((time.time() - t0) * 1000)

    # Extract token usage metadata from Gemini or Groq response
    prompt_tokens = 0
    candidates_tokens = 0
    total_tokens = 0
    if groq_usage and isinstance(groq_usage, dict):
        prompt_tokens = int(groq_usage.get("prompt_tokens") or 0)
        candidates_tokens = int(groq_usage.get("completion_tokens") or 0)
        total_tokens = int(groq_usage.get("total_tokens") or (prompt_tokens + candidates_tokens))
    elif response is not None and hasattr(response, 'usage_metadata') and response.usage_metadata:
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
        "model_name": chosen_model_name or ACTIVE_MODELS_LIST[0],
        "prompt_tokens": int(prompt_tokens),
        "candidates_tokens": int(candidates_tokens),
        "total_tokens": int(total_tokens),
        "response_ms": int(elapsed_ms)
    }

    return data
