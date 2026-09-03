# APK Build & Website Download Deployment Guide

## Problem Context
When the mobile app is deployed for online testing/production, users download the `.apk` directly from the SymptoAid web portal (`https://symptoaid.onrender.com`) via the **Download APK** button.

The backend endpoint `/download/app` in `sympto_backend/main.py` serves the binary stored at:
```
sympto_backend/downloads/SymptoAid.apk
```

**Common Trap:**
Building a release APK with `flutter build apk --release` only outputs the binary to `sympto_aid/build/app/outputs/flutter-apk/app-release.apk`.
If this file is **not copied** to `sympto_backend/downloads/SymptoAid.apk` and pushed to GitHub for Render, the website will continue serving the **outdated previous APK**, leading to users testing old code on their phones.

---

## Step-by-Step Deployment Checklist

Whenever changes are made to Flutter code and need to be released online:

### 1. Bump the App Version in `pubspec.yaml`
In `sympto_aid/pubspec.yaml`, increment both the version and the build number (e.g., from `1.0.1+2` to `1.0.2+3`):
```yaml
version: 1.0.2+3
```
> **Why:** Android's Package Manager checks the `versionCode` (`+3`). If the version code does not increase, Android may refuse to overwrite the installed app or fail to apply UI updates.

### 2. Verify Production Backend URL
In `sympto_aid/lib/constants.dart`, ensure the cloud production URL is active:
```dart
const String backendUrl = 'https://symptoaid.onrender.com';
// const String backendUrl = 'http://192.168.1.5:8000';
```

### 3. Build the Release APK
In `sympto_aid/`, run:
```powershell
flutter build apk --release
```

### 4. Copy the New APK to the Backend Downloads Directory
**CRITICAL STEP**: Copy the newly built release APK over the backend download file:
```powershell
Copy-Item -Path "c:\Users\kenta\Flutterfile\SymptoAid\sympto_aid\build\app\outputs\flutter-apk\app-release.apk" -Destination "c:\Users\kenta\Flutterfile\SymptoAid\sympto_backend\downloads\SymptoAid.apk" -Force
```

### 5. Commit and Push to GitHub
Commit the new APK along with your backend and frontend changes:
```powershell
git add sympto_backend/downloads/SymptoAid.apk sympto_aid/pubspec.yaml
git commit -m "Update SymptoAid.apk to latest release"
git push origin main
```

### 6. Verify Deployment on Render
Check that Render has finished deploying and is serving the exact new file size:
```powershell
py -c "import urllib.request; req = urllib.request.Request('https://symptoaid.onrender.com/download/app', headers={'User-Agent': 'Mozilla/5.0'}); res = urllib.request.urlopen(req); print('Live Content-Length:', res.headers.get('Content-Length'))"
```
Compare `Live Content-Length` with the local file length of `sympto_backend/downloads/SymptoAid.apk`.

---

## User Instructions for Clean Phone Installation
When downloading on a physical device:
1. Delete any older `SymptoAid.apk` or `SymptoAid (1).apk` files in the phone's **Downloads** folder.
2. Uninstall the current SymptoAid app from **Settings -> Apps**.
3. Open `https://symptoaid.onrender.com` in the mobile browser and tap **Download APK**.
4. Tap the downloaded file to install.
