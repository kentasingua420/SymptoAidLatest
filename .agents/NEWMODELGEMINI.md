# 🤖 Guide: Adding New Gemini AI Models Safely

> **Purpose:** Step-by-step instructions on how to add, upgrade, or test Gemini AI models in `ai_engine.py` without causing 404 errors, 30s delays, or app crashes.

---

## 🛑 What Causes Model Errors?

When you add an unreleased or misspelled model name (e.g. `gemini-3.5-flash` or `gemini-3.6-flash`), Google's API returns:
```
404: models/gemini-3.5-flash is not found for API version v1beta
```
If the backend tries to retry a 404 model across multiple API keys, it wastes **15–20 seconds** of network retry time, causing the Flutter mobile app to time out and say *"Connection error. Ensure your backend is running."*

---

## 📋 Current Valid Google Gemini Models

| Model Name | Tier | Speed | Best For | Status |
| :--- | :--- | :--- | :--- | :--- |
| `gemini-2.5-flash` | Flash | ⚡ Fast (~6s) | Medical reasoning, complex JSON, multi-language | **Recommended Primary** ⭐ |
| `gemini-2.0-flash` | Flash | ⚡ Very Fast (~5s) | General diagnostics, high throughput | **Recommended Fallback 1** |
| `gemini-1.5-flash` | Flash | ⚡ Fast (~6s) | Proven stability, high quota availability | **Recommended Fallback 2** |
| `gemini-2.0-flash-lite` | Flash Lite | 🚀 Ultra Fast (~3s) | Simple greetings, lightweight classification | Optional Backup |

> [!WARNING]
> **Never use placeholder or guessed version numbers** such as `gemini-3.0`, `gemini-3.5`, or `gemini-3.6` until Google officially announces and releases them in their documentation.

---

## 🛠️ Step-by-Step: How to Add a New Model

### Step 1: Verify the Model Name First
Before changing any code in `ai_engine.py`, test the model with a quick script to make sure it exists and responds.

Create a test script or run in terminal:
```python
import os
from dotenv import load_dotenv
from google import genai

load_dotenv()
client = genai.Client(api_key=os.getenv("GEMINI_API_KEY"))

# Test the new model name
model_name = "gemini-2.5-flash"  # Replace with the new model you want to test

try:
    response = client.models.generate_content(
        model=model_name,
        contents="Say 'OK' if you are working."
    )
    print(f"✅ SUCCESS: {model_name} is active and responded: {response.text.strip()}")
except Exception as e:
    print(f"❌ FAILED: {model_name} cannot be used. Error: {e}")
```

---

### Step 2: Update `models_to_try` in `ai_engine.py`

Open `sympto_backend/ai_engine.py` and locate `models_to_try`:

```python
# In ai_engine.py (around line 158)
models_to_try = [
    "gemini-2.5-flash",    # Primary Model (Tries this first)
    "gemini-2.0-flash",    # Fallback 1 (If primary is rate-limited or busy)
    "gemini-1.5-flash",    # Fallback 2 (If fallback 1 is rate-limited or busy)
]
```

### Golden Rules for the Model List:
1. **Best Model at Index 0**: The first model in the list handles 99% of user requests.
2. **Always Keep 2 Fallbacks**: If your primary key hits a temporary 429 rate limit (15 requests/min), the code automatically rolls over to Fallback 1 and Fallback 2 without the user noticing.
3. **No 404 Retries**: On HTTP 404, the loop immediately breaks to the next model with zero wait time.

---

## 🔄 API Key Rotation Best Practice

In `sympto_backend/.env`, you can have up to 3 keys:
```env
GEMINI_API_KEY = "AIzaSy..."
GEMINI_API_KEY_2 = "AIzaSy..."
GEMINI_API_KEY_3 = "AIzaSy..."
```
`ai_engine.py` automatically loads all valid keys into a rotation pool:
* If Key 1 gets rate-limited (429), it switches to Key 2.
* If Key 2 gets rate-limited (429), it switches to Key 3.
* Total available free quota = **45 requests per minute** across 3 keys!

---

## 📋 Pre-Deployment Model Checklist

Before deploying changes:
- [ ] Ran the quick test script to confirm model name returns HTTP 200.
- [ ] Verified `models_to_try` list has no misspelled names.
- [ ] Tested symptom check with a sample query ("my back hurts").
- [ ] Confirmed response time is under 10 seconds.
