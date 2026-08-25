# 📱 SymptoAid — Public APK Download Website Plan

> **Purpose:** Create a free public website where users can download the SymptoAid Android app (.apk) without needing Google Play Store ($25 fee avoided).

---

## 🏗️ Architecture Overview

```mermaid
graph TD
    A["🌐 Public Landing Page<br/>https://your-domain.com/"] --> B["⬇️ Download APK<br/>(GitHub Releases)"]
    A --> C["📱 App Screenshots<br/>& Feature Showcase"]
    
    D["🔒 Admin Dashboard<br/>https://your-domain.com/admin/"] --> E["🔑 2-Step Auth<br/>Password + PIN"]
    
    F["📡 FastAPI Backend<br/>(Same Server)"] --> A
    F --> D
    F --> G["📊 API Endpoints<br/>/api/..."]
    
    style A fill:#10B981,color:#fff
    style D fill:#EF4444,color:#fff
    style F fill:#0052CC,color:#fff
```

**Everything runs on ONE server — no extra hosting needed.**

---

## 🔐 Security: Public vs Admin Separation

| Aspect | Public Landing Page | Admin Dashboard |
| :--- | :--- | :--- |
| **URL** | `https://your-domain.com/` | `https://your-domain.com/admin/` |
| **Who can see it** | Everyone (public) | Only you (Super Admin) |
| **Link on public page?** | ✅ Yes — it IS the public page | ❌ No link anywhere |
| **Authentication** | None needed | Password + 4-digit PIN |
| **Database needed?** | ❌ No | ✅ Yes (existing MySQL) |

> [!IMPORTANT]
> The public landing page will **NOT** contain any link or reference to the admin portal.
> Even if someone guesses `/admin/`, they face 2-step authentication (Password + PIN) and encrypted Bearer Token validation on every API call.

---

## 📂 File Structure

```
sympto_backend/
├── main.py                          # FastAPI server (already exists)
├── database.py                      # DB connection (already exists)
├── ai_engine.py                     # AI module (already exists)
├── admin_dashboard/                 # 🔒 Admin Portal (already exists)
│   ├── index.html
│   ├── login.html
│   ├── app.js
│   ├── style.css
│   └── logo.png
├── public_site/                     # 🌐 NEW: Public Landing Page
│   ├── index.html                   # Main landing page
│   ├── style.css                    # Landing page styles
│   ├── logo.png                     # App logo (copy from admin_dashboard)
│   ├── screenshots/                 # App screenshots for showcase
│   │   ├── home.png
│   │   ├── chat.png
│   │   └── history.png
│   └── install-guide.html           # Optional: Step-by-step install guide
└── downloads/                       # Optional: Local APK storage (if not using GitHub)
    └── symptoaid-v1.0.apk
```

---

## 🚀 Implementation Steps

### Phase 1: Build the Release APK

```bash
# In the Flutter project root (sympto_aid/)
flutter clean
flutter build apk --release
```

- Output file: `build/app/outputs/flutter-apk/app-release.apk`
- Rename to: `symptoaid-v1.0.apk`

---

### Phase 2: Host the APK File

#### ⭐ Option A: GitHub Releases (Recommended — Free & Fast)

1. Go to your GitHub repo → **Releases** → **Create a new release**
2. Tag: `v1.0.0`, Title: `SymptoAid v1.0`
3. Drag & drop `symptoaid-v1.0.apk` into the release assets
4. Publish → Copy the direct download URL
5. Use that URL as the download button link on the landing page

> [!TIP]
> GitHub Releases provide **unlimited bandwidth** and **fast CDN downloads worldwide** — completely free.

#### Option B: Serve from FastAPI (Backup)

Add a download route in `main.py`:

```python
@app.get("/download/app")
async def download_apk():
    apk_path = os.path.join("downloads", "symptoaid-v1.0.apk")
    if os.path.exists(apk_path):
        return FileResponse(apk_path, filename="SymptoAid.apk", media_type="application/vnd.android.package-archive")
    raise HTTPException(status_code=404, detail="APK not found")
```

---

### Phase 3: Create the Public Landing Page

Create `public_site/index.html` with:

- ✅ Hero section with logo, app name, tagline
- ✅ Feature cards (AI Health Analysis, Offline Symptom Library, Medical History)
- ✅ App screenshots carousel
- ✅ Prominent **"Download for Android"** button
- ✅ **"How to Install"** section (for sideloading instructions)
- ✅ Footer with version info and privacy note
- ❌ NO link to `/admin/` anywhere

---

### Phase 4: Mount the Public Site in FastAPI

Add to `main.py` (before the admin mount):

```python
# Public landing page (served at root "/")
os.makedirs("public_site", exist_ok=True)
app.mount("/", StaticFiles(directory="public_site", html=True), name="public")
```

> [!WARNING]
> The public site mount (`/`) must be placed **AFTER** all API routes and **AFTER** the admin mount in `main.py`, because FastAPI processes routes in order. API routes (`/api/...`) and admin (`/admin/...`) take priority, then the catch-all public site serves everything else.

---

### Phase 5: Deployment

#### Free Hosting Options

| Platform | Free Tier | Best For |
| :--- | :--- | :--- |
| **Render** | 750 hrs/month free | Easy deploy from GitHub |
| **Railway** | $5 free credit/month | Fast setup |
| **Oracle Cloud** | Always Free VPS (ARM) | Full control, permanent |
| **PythonAnywhere** | Free tier available | Simple Python hosting |

#### Deploy Checklist

- [ ] Set environment variables (`.env` values) on the hosting platform
- [ ] Configure MySQL database (PlanetScale free tier or Railway MySQL)
- [ ] Upload or connect GitHub repo
- [ ] Set start command: `uvicorn main:app --host 0.0.0.0 --port $PORT`
- [ ] Verify public page loads at root URL
- [ ] Verify admin portal loads at `/admin/`
- [ ] Verify API endpoints respond correctly
- [ ] Test APK download link works

---

## 📋 Landing Page Content Outline

```
┌──────────────────────────────────────────────────┐
│                   [LOGO]                         │
│              SymptoAid                           │
│    "Your AI-Powered Health Companion"            │
│                                                  │
│       [ ⬇️ Download for Android ]                 │
│              Free • v1.0                         │
├──────────────────────────────────────────────────┤
│                                                  │
│  🤖 AI Health Analysis    📚 Offline Library     │
│  Get instant symptom      Works without          │
│  assessments powered      internet with 20+      │
│  by Gemini AI             common conditions      │
│                                                  │
│  📊 Medical History       🔔 Health Reminders    │
│  Track all your past      Daily notifications    │
│  consultations and        to stay healthy        │
│  recommendations                                 │
│                                                  │
├──────────────────────────────────────────────────┤
│                                                  │
│  📱 App Screenshots (Carousel)                   │
│  [Home] [Chat] [History] [Profile]               │
│                                                  │
├──────────────────────────────────────────────────┤
│                                                  │
│  📖 How to Install                               │
│  1. Tap "Download for Android"                   │
│  2. Open the downloaded .apk file                │
│  3. If prompted, tap "Install Anyway"            │
│  4. Allow "Install from Unknown Sources"         │
│  5. Open SymptoAid and create your account!      │
│                                                  │
├──────────────────────────────────────────────────┤
│  © 2026 SymptoAid • University of Cebu           │
│  Built with Flutter & Gemini AI                  │
└──────────────────────────────────────────────────┘
```

---

## ⏱️ Estimated Implementation Time

| Task | Time |
| :--- | :--- |
| Build Release APK | 5 min |
| Upload to GitHub Releases | 5 min |
| Create Landing Page (HTML/CSS) | 30-45 min |
| Mount in FastAPI + test | 10 min |
| Deploy to hosting platform | 20-30 min |
| **Total** | **~1.5 hours** |

---

## 📌 Summary

> **When you're ready to implement, tell me: "Let's build the download website"**

- ✅ Use existing `SymptoAid` repo — no new project needed
- ✅ No extra database needed for the landing page
- ✅ Admin portal remains hidden and fully protected (Password + PIN)
- ✅ APK hosted free on GitHub Releases (unlimited bandwidth)
- ✅ Everything deploys as one single server
- ✅ Total cost: **$0**
