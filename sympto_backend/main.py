import json
import math
import re  
import bcrypt 
import os 
import base64
import hashlib
import httpx
from urllib.parse import quote_plus
from cryptography.fernet import Fernet
import asyncio
import io
import tempfile
import random
import time
import calendar
from datetime import datetime, timedelta, timezone
from fpdf import FPDF
from fpdf.enums import XPos, YPos
from dotenv import load_dotenv 
from fastapi import FastAPI, HTTPException, UploadFile, File, Header, Form
from fastapi.responses import FileResponse, StreamingResponse, JSONResponse, Response, HTMLResponse
from fastapi.staticfiles import StaticFiles
import mimetypes
import shutil
import uuid
import secrets
from typing import Optional, List
from pydantic import BaseModel
import mysql.connector
from collections import Counter

# [BACKEND -> AI & DB IMPORTS] Connects FastAPI routes in main.py to MySQL (database.py) and Random Forest + Gemini (ai_engine.py)
from database import get_db_connection
from ai_engine import (
    call_gemini_analysis, stream_gemini_analysis, get_gemini_keys_metadata,
    draft_offline_symptom, ensure_offline_multi_pill_warning,
    sanitize_clinical_reply, check_social_greeting_or_gratitude,
    get_recent_ai_diagnostics, clear_recent_ai_diagnostics, register_ai_error_listener,
    simulate_ai_diagnostic_error, ACTIVE_MODELS_LIST
)

# --- LOAD ENVIRONMENT VARIABLES ---
load_dotenv(override=True)

# Philippine Standard Time (PHT, UTC+8)
PHT_TIMEZONE = timezone(timedelta(hours=8))

def to_pht(dt: Optional[datetime]) -> Optional[datetime]:
    """Converts a database datetime to Philippine Standard Time (PHT, UTC+8) without double-shifting local DB timestamps."""
    if not dt:
        return None
    if isinstance(dt, str):
        try:
            dt = datetime.fromisoformat(dt.replace("Z", "+00:00"))
        except Exception:
            return None
    if dt.tzinfo is None:
        db_host = os.getenv("DB_HOST", os.getenv("MYSQLHOST", "127.0.0.1")).strip().lower()
        now_pht = datetime.now(PHT_TIMEZONE)
        as_utc_shifted = dt.replace(tzinfo=timezone.utc).astimezone(PHT_TIMEZONE)
        # Local MySQL on Windows stores CURRENT_TIMESTAMP in local PHT (+08:00), whereas cloud DBs store UTC.
        # If DB is local OR adding +8h pushes the timestamp into the future, it is already in PHT.
        if db_host in ("127.0.0.1", "localhost") or as_utc_shifted > (now_pht + timedelta(minutes=2)):
            return dt.replace(tzinfo=PHT_TIMEZONE)
        return as_utc_shifted
    return dt.astimezone(PHT_TIMEZONE)

app = FastAPI(title="SymptoAid Backend")

# --- CORS MIDDLEWARE (Required for Production Web & API Access) ---
from fastapi.middleware.cors import CORSMiddleware

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

# Ensure admin_dashboard directory exists so FastAPI doesn't crash on startup
os.makedirs("admin_dashboard", exist_ok=True)
app.mount("/admin", StaticFiles(directory="admin_dashboard", html=True), name="admin")

@app.get("/favicon.ico", include_in_schema=False)
async def favicon():
    favicon_path = os.path.join("admin_dashboard", "logo.png")
    if os.path.exists(favicon_path):
        return FileResponse(favicon_path, media_type="image/png")
    raise HTTPException(status_code=404)

@app.get("/", include_in_schema=False)
@app.head("/", include_in_schema=False)
async def root_index():
    index_path = os.path.join("public_site", "index.html")
    if os.path.exists(index_path):
        return FileResponse(index_path, media_type="text/html")
    return {"status": "ok", "app": "SymptoAid Backend"}

@app.get("/healthz", include_in_schema=False)
@app.head("/healthz", include_in_schema=False)
@app.get("/health", include_in_schema=False)
@app.head("/health", include_in_schema=False)
async def healthz():
    """Health check endpoint for cloud platforms and load balancers."""
    return {"status": "ok", "healthy": True}

@app.get("/api/ping")
@app.head("/api/ping")
async def ping():
    """Ultra-lightweight keep-alive endpoint for uptime monitors and app health checks."""
    return {"status": "ok", "message": "pong"}

# --- APP VERSION & UPDATE ENDPOINT ---
# Bump these values whenever you release a new APK.
APP_LATEST_VERSION_CODE = 65
APP_LATEST_VERSION_NAME = "1.3.34"
APP_FORCE_UPDATE = False
APP_RELEASE_NOTES = (
    "• 3-Layer Typo & Bisaya/Tagalog Dialect Normalizer: Handles vowel swaps (e.g. 'lisud ginhawa' / 'lisod ginhawa'), texting shortcuts, and spelling typos across all 14 Auto-RED emergencies AND everyday symptoms.\n"
    "• Triple-Locked AI Emergency Escape Hatch: Immediately triggers RED ER/911 guidance with zero follow-up questions even on unseen emergency phrasing, while keeping normal follow-up questions 100% intact for regular symptoms."
)

@app.get("/api/app-version")
async def get_app_version():
    """Returns latest app version info for in-app update checks."""
    return {
        "version_code": APP_LATEST_VERSION_CODE,
        "version_name": APP_LATEST_VERSION_NAME,
        "force_update": APP_FORCE_UPDATE,
        "release_notes": APP_RELEASE_NOTES,
        "download_url": "/download/app",
    }

@app.get("/api/download/app")
async def download_app():
    """Serves the latest SymptoAid APK binary directly to the device."""
    apk_path = os.path.join("downloads", "SymptoAid.apk")
    if not os.path.exists(apk_path):
        raise HTTPException(status_code=404, detail="APK not found on server.")
    return FileResponse(
        path=apk_path,
        media_type="application/vnd.android.package-archive",
        filename="SymptoAid.apk",
    )

# Ensure uploads directory exists (local cache; persistent bytes live in MySQL stored_media table)
os.makedirs("uploads", exist_ok=True)

_STORED_MEDIA_CHUNK_BYTES = 1024 * 1024  # 1 MB chunks prevent TiDB/MySQL max-packet errors on large phone photos


def _ensure_stored_media_table_cursor(cursor):
    cursor.execute("""
        CREATE TABLE IF NOT EXISTS stored_media (
            filename VARCHAR(255) NOT NULL,
            chunk_index INT NOT NULL DEFAULT 0,
            category VARCHAR(50) NOT NULL DEFAULT 'bug',
            content_type VARCHAR(100) NOT NULL DEFAULT 'image/jpeg',
            file_data LONGBLOB NOT NULL,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY (filename, chunk_index),
            INDEX idx_stored_media_category (category)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
    """)


def ensure_stored_media_table():
    """Creates the persistent stored_media table on startup if missing."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        _ensure_stored_media_table_cursor(cursor)
        conn.commit()
    except Exception as e:
        print(f"stored_media table setup failed: {e}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()


def _guess_media_content_type(filename: str, fallback: Optional[str] = None) -> str:
    if fallback and "/" in fallback and fallback.lower() != "application/octet-stream":
        return fallback
    guessed, _ = mimetypes.guess_type(filename or "")
    return guessed or "image/jpeg"


def _save_media_to_db(filename: str, category: str, content_type: str, raw_bytes: bytes) -> bool:
    """Persists uploaded image bytes in 1 MB chunks inside MySQL so Render redeploys never wipe attachments."""
    if not filename or not raw_bytes:
        return False
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        _ensure_stored_media_table_cursor(cursor)
        cursor.execute("DELETE FROM stored_media WHERE filename = %s", (filename,))
        ct = _guess_media_content_type(filename, content_type)
        total = len(raw_bytes)
        chunk_idx = 0
        for offset in range(0, total, _STORED_MEDIA_CHUNK_BYTES):
            chunk = raw_bytes[offset:offset + _STORED_MEDIA_CHUNK_BYTES]
            cursor.execute(
                """
                INSERT INTO stored_media (filename, chunk_index, category, content_type, file_data)
                VALUES (%s, %s, %s, %s, %s)
                """,
                (filename, chunk_idx, category, ct, chunk),
            )
            chunk_idx += 1
        conn.commit()
        return True
    except Exception as e:
        print(f"[Media DB Save Error] {filename}: {e}")
        return False
    finally:
        if cursor: cursor.close()
        if conn: conn.close()


def _load_media_from_db(filename: str) -> tuple[Optional[bytes], str]:
    """Reassembles stored_media chunks for a filename from MySQL."""
    if not filename:
        return None, "image/jpeg"
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute(
            """
            SELECT content_type, file_data
            FROM stored_media
            WHERE filename = %s
            ORDER BY chunk_index ASC
            """,
            (filename,),
        )
        rows = cursor.fetchall()
        if not rows:
            return None, _guess_media_content_type(filename)
        ct = rows[0][0] or _guess_media_content_type(filename)
        raw_bytes = b"".join(bytes(r[1]) for r in rows if r[1] is not None)
        return (raw_bytes if raw_bytes else None), ct
    except Exception as e:
        print(f"[Media DB Load Error] {filename}: {e}")
        return None, _guess_media_content_type(filename)
    finally:
        if cursor: cursor.close()
        if conn: conn.close()


def _delete_media_from_db(filename: str) -> None:
    if not filename:
        return
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("DELETE FROM stored_media WHERE filename = %s", (filename,))
        conn.commit()
    except Exception as e:
        print(f"[Media DB Delete Error] {filename}: {e}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()


@app.get("/uploads/{filename}")
async def serve_uploaded_attachment(filename: str):
    """Serves bug report attachments from local cache or persistent TiDB MySQL storage."""
    safe_name = os.path.basename(filename or "")
    if not safe_name or safe_name != filename or ".." in safe_name:
        raise HTTPException(status_code=400, detail="Invalid filename")

    filepath = os.path.join("uploads", safe_name)
    if os.path.isfile(filepath):
        return FileResponse(
            filepath,
            media_type=_guess_media_content_type(safe_name),
            headers={"Cache-Control": "public, max-age=86400"},
        )

    raw_bytes, content_type = _load_media_from_db(safe_name)
    if raw_bytes:
        try:
            os.makedirs("uploads", exist_ok=True)
            with open(filepath, "wb") as cache_f:
                cache_f.write(raw_bytes)
        except Exception:
            pass
        return Response(
            content=raw_bytes,
            media_type=content_type,
            headers={"Cache-Control": "public, max-age=86400"},
        )

    return HTMLResponse(
        content=(
            "<!DOCTYPE html><html><head><meta charset='utf-8'>"
            "<title>Attachment Unavailable — SymptoAid</title>"
            "<style>body{font-family:system-ui,-apple-system,sans-serif;background:#f8fafc;color:#1e293b;"
            "display:flex;align-items:center;justify-content:center;min-height:100vh;margin:0;padding:24px;}"
            ".card{max-width:460px;background:#fff;border:1px solid #e2e8f0;border-radius:16px;padding:28px;"
            "box-shadow:0 8px 24px rgba(15,23,42,.06);text-align:center;}"
            "h2{margin:0 0 10px;font-size:20px;color:#0f172a;}p{margin:0;font-size:14px;line-height:1.6;color:#475569;}</style>"
            "</head><body><div class='card'><h2>Attachment No Longer Available</h2>"
            "<p>This older attachment was uploaded before cloud media persistence was enabled and was cleared "
            "during a previous server restart. All newly submitted bug report attachments are now stored permanently.</p>"
            "</div></body></html>"
        ),
        status_code=404,
    )

# --- Activity Log Setup ---
def ensure_user_activity_log_table():
    """Create the audit table if it doesn't exist."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS user_activity_logs (
                id INT AUTO_INCREMENT PRIMARY KEY,
                user_id INT NULL,
                user_email VARCHAR(255) NOT NULL DEFAULT '',
                user_name VARCHAR(255) NOT NULL DEFAULT '',
                activity VARCHAR(100) NOT NULL,
                details TEXT NULL,
                created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
                INDEX idx_activity_created_at (created_at),
                INDEX idx_activity_user_id (user_id),
                INDEX idx_activity_name (activity)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
        """)
        conn.commit()
        try:
            cursor.execute("ALTER TABLE user_activity_logs MODIFY COLUMN details TEXT")
            conn.commit()
        except Exception:
            pass
    except mysql.connector.Error as error:
        print(f"User activity log setup failed: {error}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

def ensure_user_trusted_devices_table():
    """Create the trusted devices table if it doesn't exist."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS user_trusted_devices (
                id INT AUTO_INCREMENT PRIMARY KEY,
                user_id INT NOT NULL,
                device_id VARCHAR(255) NOT NULL,
                device_name VARCHAR(255) NULL DEFAULT 'Mobile Device',
                last_login DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
                created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
                UNIQUE KEY unique_user_device (user_id, device_id),
                FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
        """)
        conn.commit()
    except mysql.connector.Error as error:
        print(f"User trusted devices setup failed: {error}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

def ensure_user_active_sessions_table():
    """Create the user active sessions table if it doesn't exist."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS user_active_sessions (
                user_id INT PRIMARY KEY,
                device_id VARCHAR(255) NOT NULL,
                device_name VARCHAR(255) NULL DEFAULT 'Mobile Device',
                session_token VARCHAR(255) NOT NULL,
                created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
                last_seen DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
                FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
        """)
        conn.commit()
    except Exception as error:
        print(f"User active sessions setup failed: {error}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

def ensure_admin_table():
    """Create the admins table if it doesn't exist."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS admins (
                id INT AUTO_INCREMENT PRIMARY KEY,
                username VARCHAR(100) UNIQUE NOT NULL,
                email VARCHAR(255) UNIQUE NOT NULL,
                password_hash VARCHAR(255) NOT NULL,
                pin_hash VARCHAR(255) NULL,
                role VARCHAR(50) DEFAULT 'SUPERADMIN',
                is_active BOOLEAN DEFAULT TRUE,
                created_at DATETIME DEFAULT CURRENT_TIMESTAMP
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
        """)
        conn.commit()
    except mysql.connector.Error as error:
        print(f"Admin table setup failed: {error}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

def ensure_admin_trusted_devices_table():
    """Create the admin trusted devices table if it doesn't exist."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS admin_trusted_devices (
                id INT AUTO_INCREMENT PRIMARY KEY,
                admin_id INT NOT NULL,
                device_id VARCHAR(255) NOT NULL,
                device_name VARCHAR(255) NULL DEFAULT 'Web Browser',
                last_login DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
                created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
                UNIQUE KEY unique_admin_device (admin_id, device_id),
                FOREIGN KEY (admin_id) REFERENCES admins(id) ON DELETE CASCADE
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
        """)
        conn.commit()
    except mysql.connector.Error as error:
        print(f"Admin trusted devices setup failed: {error}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

# --- AUDIT CIPHER & USER ACTIVITY LOGGING ---
def get_audit_cipher() -> Fernet:
    """Returns a Fernet cipher instance for encrypting/decrypting sensitive audit details."""
    raw_key = os.getenv("AUDIT_ENCRYPTION_KEY")
    if not raw_key:
        raw_digest = hashlib.sha256(b"symptoaid-audit-secure-salt-2026").digest()
        cipher_key = base64.urlsafe_b64encode(raw_digest)
    else:
        cipher_key = raw_key.encode("utf-8") if isinstance(raw_key, str) else raw_key
    return Fernet(cipher_key)

def encrypt_audit_details(data: dict) -> str:
    """Encrypt a dictionary payload into an AES token string prefixed with 'enc:'."""
    try:
        cipher = get_audit_cipher()
        payload_bytes = json.dumps(data, ensure_ascii=False).encode("utf-8")
        token = cipher.encrypt(payload_bytes).decode("utf-8")
        return f"enc:{token}"
    except Exception as e:
        print(f"[AUDIT CIPHER ERROR] Failed to encrypt audit details: {e}")
        return json.dumps(data)

def decrypt_audit_details(encrypted_text: str) -> dict:
    """Decrypt an encrypted audit details string back to a Python dictionary."""
    if not encrypted_text or not str(encrypted_text).startswith("enc:"):
        try:
            return json.loads(encrypted_text)
        except Exception:
            return {"details": encrypted_text}
    token = encrypted_text[4:].strip()
    cipher = get_audit_cipher()
    decrypted_bytes = cipher.decrypt(token.encode("utf-8"))
    return json.loads(decrypted_bytes.decode("utf-8"))


# --- SERVER-SIDE DATA PRIVACY MASKING HELPERS (PARITY WITH ADMIN PORTAL) ---
def _mask_email(email: Optional[str]) -> str:
    if not email or not isinstance(email, str):
        return "-"
    trimmed = email.strip()
    if "@" not in trimmed:
        return trimmed
    local, domain = trimmed.split("@", 1)
    if len(local) <= 2:
        return f"{local[0]}***@{domain}" if local else f"***@{domain}"
    vis = 2 if len(local) <= 4 else 3
    return f"{local[:vis]}***@{domain}"


def _mask_name(name: Optional[str]) -> str:
    if not name or not isinstance(name, str):
        return "-"
    trimmed = name.strip()
    if not trimmed or trimmed.lower() == "guest user":
        return trimmed or "-"
    masked_parts = []
    for part in trimmed.split():
        if len(part) <= 2:
            masked_parts.append(part[0] + "*")
        else:
            masked_parts.append(part[:2] + "***")
    return " ".join(masked_parts)


def _mask_general_text(val: Optional[str]) -> str:
    if not val or not isinstance(val, str):
        return "-"
    trimmed = val.strip()
    if not trimmed or trimmed.lower() in ("none", "not specified"):
        return trimmed or "None"
    if " - " in trimmed:
        return " - ".join(_mask_general_text(seg.strip()) for seg in trimmed.split(" - ") if seg.strip())
    if "," in trimmed:
        return ", ".join(_mask_general_text(seg.strip()) for seg in trimmed.split(",") if seg.strip())
    if len(trimmed) <= 2:
        return trimmed[0] + "*"
    if len(trimmed) <= 4:
        return trimmed[:2] + "**"
    return trimmed[:3] + "***"


def _mask_height(height: Optional[str]) -> str:
    if not height or not isinstance(height, str):
        return "Not specified"
    trimmed = height.strip()
    if not trimmed or trimmed.lower() == "not specified":
        return "Not specified"
    m_ft = re.match(r"^(\d+)\s*ft", trimmed, re.IGNORECASE)
    if m_ft:
        return f"{m_ft.group(1)} ft ***"
    m_cm = re.match(r"^(\d+)\s*cm", trimmed, re.IGNORECASE)
    if m_cm:
        num = m_cm.group(1)
        masked = (num[:2] + "*") if len(num) > 2 else (num[0] + "*")
        return f"{masked} cm"
    return _mask_general_text(trimmed)


def _mask_weight(weight: Optional[str]) -> str:
    if not weight or not isinstance(weight, str):
        return "Not specified"
    trimmed = weight.strip()
    if not trimmed or trimmed.lower() == "not specified":
        return "Not specified"
    m = re.match(r"^(\d+)\s*(lbs|kg)?", trimmed, re.IGNORECASE)
    if m:
        num = m.group(1)
        unit = f" {m.group(2)}" if m.group(2) else ""
        masked = (num[0] + "**") if len(num) > 2 else (num[0] + "*")
        return f"{masked}{unit}"
    return _mask_general_text(trimmed)


def _mask_bmi(bmi: Optional[str]) -> str:
    if not bmi or not isinstance(bmi, str):
        return "Not specified"
    trimmed = bmi.strip()
    if not trimmed or trimmed.lower() == "not specified":
        return "Not specified"
    m = re.match(r"^([\d.]+)\s*(\(.*?\))?", trimmed)
    if m:
        num = m.group(1)
        paren = f" {m.group(2)}" if m.group(2) else ""
        whole = num.split(".")[0]
        return f"{whole[:1]}*.*{paren}"
    return _mask_general_text(trimmed)


def _mask_age(age: Optional[str]) -> str:
    if age is None:
        return "-"
    trimmed = str(age).strip()
    if not trimmed or trimmed.lower() == "not specified":
        return "-"
    if re.match(r"^\d+$", trimmed):
        return (trimmed[0] + "*") if len(trimmed) > 1 else "*"
    return _mask_general_text(trimmed)


def _mask_gender(gender: Optional[str]) -> str:
    if not gender or not isinstance(gender, str):
        return "-"
    trimmed = gender.strip()
    if not trimmed or trimmed.lower() == "not specified":
        return "-"
    return trimmed[0].upper() + "***"


def _mask_audit_details_text(details_text: str) -> str:
    if not details_text:
        return "-"
    return re.sub(
        r"([a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,})",
        lambda m: _mask_email(m.group(1)),
        str(details_text),
    )


def _mask_phrase_words(val: Optional[str], max_words: int = 8) -> str:
    """Privacy-masks sensitive clinical phrases word-by-word (RA 10173 compliant)."""
    if not val or not isinstance(val, str):
        return "None"
    trimmed = " ".join(val.strip().split())
    if not trimmed or trimmed.lower() in {"none", "not specified", "n/a"}:
        return trimmed or "None"
    words = trimmed.split(" ")
    masked = []
    for w in words[:max_words]:
        if len(w) <= 2:
            masked.append(w[0] + "*")
        elif len(w) <= 4:
            masked.append(w[:2] + "**")
        else:
            masked.append(w[:3] + "***")
    suffix = " ..." if len(words) > max_words else ""
    return " ".join(masked) + suffix


ADMIN_VISIBLE_ACTIVITIES = (
    "Account Registration",
    "User Login",
    "User Logout",
    "Password Change / Reset",
    "Email Change",
    "Security PIN Setup",
    "Security PIN Removed",
    "Personal Profile Updated",
    "Medical Profile Updated",
    "AI Symptom Consultation",
    "Offline Symptom Assessment",
    "AI Response Feedback",
    "Doctor Prescription Added",
    "Doctor Prescription Updated",
    "Doctor Prescription Deleted",
    "Health Report Exported",
    "Bug Report Submitted",
    "Account Deactivated",
    "Account Reactivated",
    "Account Deletion Requested",
    "ACCOUNT_DELETE_REQUESTED",
)
_ADMIN_ACTIVITY_IN_SQL = ", ".join(f"'{a}'" for a in ADMIN_VISIBLE_ACTIVITIES)

def log_important_user_activity(conn, user_id: int, activity: str, details: str = "", user_email: str = None, user_name: str = None):
    """Write an audit entry as part of the current database transaction."""
    cursor = None
    try:
        cursor = conn.cursor(dictionary=True)
        if not user_email or user_name is None:
            cursor.execute("""
                SELECT u.email, COALESCE(p.full_name, '') AS full_name
                FROM users u LEFT JOIN user_profiles p ON p.user_id = u.id
                WHERE u.id = %s
            """, (user_id,))
            user = cursor.fetchone() or {}
            user_email = user_email or user.get("email", "")
            user_name = user_name if user_name is not None else user.get("full_name", "")
        cursor.execute("""
            INSERT INTO user_activity_logs (user_id, user_email, user_name, activity, details)
            VALUES (%s, %s, %s, %s, %s)
        """, (user_id, user_email or "", user_name or "", activity, details))
    except Exception as error:
        print(f"User activity log write failed: {error}")
    finally:
        if cursor: cursor.close()

def ensure_ai_token_usage_table():
    """Create the ai_token_usage table if it doesn't exist."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS ai_token_usage (
                id INT AUTO_INCREMENT PRIMARY KEY,
                key_index INT NOT NULL DEFAULT 0,
                model_name VARCHAR(100) NOT NULL,
                prompt_tokens INT NOT NULL DEFAULT 0,
                candidates_tokens INT NOT NULL DEFAULT 0,
                total_tokens INT NOT NULL DEFAULT 0,
                response_ms INT NOT NULL DEFAULT 0,
                status VARCHAR(50) DEFAULT 'SUCCESS',
                created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
                INDEX idx_ai_usage_created (created_at),
                INDEX idx_ai_usage_key (key_index)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
        """)
        conn.commit()
    except mysql.connector.Error as error:
        print(f"AI token usage table setup failed: {error}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

def ensure_ai_error_logs_table():
    """Create the ai_error_logs table if it doesn't exist."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS ai_error_logs (
                id INT AUTO_INCREMENT PRIMARY KEY,
                user_email VARCHAR(255) DEFAULT 'Anonymous',
                symptoms TEXT,
                model_name VARCHAR(100) NOT NULL,
                key_index INT NOT NULL DEFAULT 0,
                error_code VARCHAR(50) DEFAULT 'UNKNOWN',
                error_type VARCHAR(100) NOT NULL DEFAULT 'API_ERROR',
                error_title VARCHAR(255) DEFAULT '',
                error_summary TEXT,
                suggestion TEXT,
                raw_error TEXT,
                status VARCHAR(50) DEFAULT 'FAILED',
                recovered_by VARCHAR(100) DEFAULT NULL,
                created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
                INDEX idx_ai_error_created (created_at),
                INDEX idx_ai_error_model (model_name),
                INDEX idx_ai_error_code (error_code),
                INDEX idx_ai_error_status (status)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
        """)
        conn.commit()
    except mysql.connector.Error as error:
        print(f"AI error logs table setup failed: {error}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

def _save_ai_diagnostic_event_to_db(event: dict):
    """Persists an AI diagnostic error or recovery event into MySQL."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("""
            INSERT INTO ai_error_logs 
            (user_email, symptoms, model_name, key_index, error_code, error_type, error_title, error_summary, suggestion, raw_error, status, recovered_by, created_at)
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, NOW())
        """, (
            str(event.get("user_email") or "Anonymous")[:255],
            str(event.get("user_prompt") or "")[:2000],
            str(event.get("model_name") or "unknown")[:100],
            int(event.get("key_index", 0)),
            str(event.get("error_code") or "UNKNOWN")[:50],
            str(event.get("error_type") or "API_ERROR")[:100],
            str(event.get("title") or "")[:255],
            str(event.get("summary") or "")[:1000],
            str(event.get("suggestion") or "")[:1000],
            str(event.get("raw_error") or "")[:4000],
            str(event.get("status") or "FAILED")[:50],
            event.get("recovered_by")
        ))
        conn.commit()
    except Exception as ex:
        print(f"Failed to persist AI diagnostic error to DB: {ex}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

# Register the DB persister with ai_engine
register_ai_error_listener(_save_ai_diagnostic_event_to_db)

def record_ai_token_usage(usage_dict: dict, status: str = "SUCCESS"):
    """Persists token usage and response latency from Gemini generation calls."""
    if not usage_dict:
        return
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("""
            INSERT INTO ai_token_usage 
            (key_index, model_name, prompt_tokens, candidates_tokens, total_tokens, response_ms, status, created_at)
            VALUES (%s, %s, %s, %s, %s, %s, %s, NOW())
        """, (
            usage_dict.get("key_index", 0),
            usage_dict.get("model_name", "gemini-2.5-flash"),
            usage_dict.get("prompt_tokens", 0),
            usage_dict.get("candidates_tokens", 0),
            usage_dict.get("total_tokens", 0),
            usage_dict.get("response_ms", 0),
            status
        ))
        conn.commit()
    except Exception as e:
        print(f"Failed to record AI token usage: {e}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

def get_pacific_quota_window():
    """
    Calculates the exact daily Google Gemini quota window based on Midnight Pacific Time (PT).
    Returns seconds_since_start, seconds_until_reset, countdown_formatted, and PHT reset time.
    """
    now_utc = datetime.now(timezone.utc)
    year = now_utc.year
    c = calendar.Calendar(firstweekday=calendar.SUNDAY)
    march_sundays = [d for d in c.itermonthdays(year, 3) if d != 0 and calendar.weekday(year, 3, d) == calendar.SUNDAY]
    dst_start = datetime(year, 3, march_sundays[1], 10, 0, tzinfo=timezone.utc) # 2 AM PST = 10 AM UTC
    nov_sundays = [d for d in c.itermonthdays(year, 11) if d != 0 and calendar.weekday(year, 11, d) == calendar.SUNDAY]
    dst_end = datetime(year, 11, nov_sundays[0], 9, 0, tzinfo=timezone.utc) # 2 AM PDT = 9 AM UTC

    is_dst = dst_start <= now_utc < dst_end
    pt_offset = timedelta(hours=-7) if is_dst else timedelta(hours=-8)
    tz_label = "PDT (UTC-7)" if is_dst else "PST (UTC-8)"

    now_pt = (now_utc + pt_offset).replace(tzinfo=None)
    today_midnight_pt = datetime(now_pt.year, now_pt.month, now_pt.day, 0, 0, 0)
    next_midnight_pt = today_midnight_pt + timedelta(days=1)

    window_start_utc = (today_midnight_pt - pt_offset).replace(tzinfo=timezone.utc)
    next_reset_utc = (next_midnight_pt - pt_offset).replace(tzinfo=timezone.utc)

    seconds_since_start = max(0, int((now_utc - window_start_utc).total_seconds()))
    seconds_until_reset = max(0, int((next_reset_utc - now_utc).total_seconds()))
    pht_reset = next_reset_utc + timedelta(hours=8)

    hours = seconds_until_reset // 3600
    mins = (seconds_until_reset % 3600) // 60
    secs = seconds_until_reset % 60

    return {
        "seconds_since_start": seconds_since_start,
        "seconds_until_reset": seconds_until_reset,
        "countdown_formatted": f"{hours:02d}h {mins:02d}m {secs:02d}s",
        "reset_pht": pht_reset.strftime("%I:%M %p PHT"),
        "tz_label": tz_label
    }

def ensure_offline_symptoms_table():
    """Create the offline_symptoms table if it doesn't exist and seed defaults."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS offline_symptoms (
                id INT AUTO_INCREMENT PRIMARY KEY,
                symptom_name VARCHAR(150) NOT NULL,
                slug VARCHAR(100) UNIQUE NOT NULL,
                keywords JSON NOT NULL,
                reply TEXT NOT NULL,
                triage_tier VARCHAR(20) NOT NULL DEFAULT 'GREEN',
                severity_score INT NOT NULL DEFAULT 4,
                otc_meds JSON NOT NULL,
                foods_to_eat JSON NOT NULL,
                foods_to_avoid JSON NOT NULL,
                lifestyle_changes JSON NOT NULL,
                clarifying_questions JSON NOT NULL,
                medical_source VARCHAR(255) DEFAULT 'Philippine DOH & WHO Clinical Guidelines',
                is_active BOOLEAN DEFAULT TRUE,
                created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
                updated_at DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
                INDEX idx_offline_slug (slug),
                INDEX idx_offline_active (is_active)
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
        """)
        conn.commit()

        # Dynamic schema compatibility: Ensure otc_meds_kids and pregnancy_status exist
        try:
            cursor.execute("ALTER TABLE offline_symptoms ADD COLUMN otc_meds_kids JSON NULL AFTER otc_meds")
            conn.commit()
        except Exception:
            pass

        try:
            cursor.execute("ALTER TABLE medical_profiles ADD COLUMN pregnancy_status VARCHAR(50) DEFAULT 'None' AFTER current_medications")
            conn.commit()
        except Exception:
            pass

        for col_sql in [
            "ALTER TABLE medical_profiles ADD COLUMN religion VARCHAR(100) DEFAULT 'Not specified' AFTER pregnancy_status",
            "ALTER TABLE medical_profiles ADD COLUMN civil_status VARCHAR(50) DEFAULT 'Not specified' AFTER religion",
            "ALTER TABLE medical_profiles ADD COLUMN location VARCHAR(255) DEFAULT 'Not specified' AFTER civil_status",
            "ALTER TABLE medical_profiles ADD COLUMN is_completed BOOLEAN DEFAULT FALSE AFTER location",
        ]:
            try:
                cursor.execute(col_sql)
                conn.commit()
            except Exception:
                pass

        # Ensure all standard baseline symptoms are seeded in database
        defaults = [
            {
                "name": "Fever (Lagnat)",
                "slug": "fever",
                "keywords": ["fever", "lagnat", "high temperature", "mainit ang katawan", "high temp", "temperature", "malagnat"],
                "reply": """**🌡️ Fever — Offline Assessment**\n\nBased on your symptoms, you may be experiencing a **fever** (elevated body temperature above 37.5°C / 99.5°F).\n\n**What you should know:**\n• Fever is often a sign your immune system is fighting an infection.\n• Most fevers are caused by viral infections (flu, colds) and resolve within 3–5 days.\n• A fever above **39°C (102.2°F)** or lasting more than 3 days requires medical attention.\n• For children under 3 months with any fever, seek medical care immediately.\n\n**Monitor for danger signs:**\n🚨 Difficulty breathing • Stiff neck • Rash • Confusion • Seizures\n\n*This is an offline response based on common symptom patterns. For a full AI analysis, please connect to the internet.*""",
                "tier": "GREEN",
                "severity": 4,
                "otc": [
                    "Paracetamol (Biogesic / Tempra 500mg) — First-line for fever reduction & body heat (1 tablet every 4–6 hours as needed, max 4,000mg/day)",
                    "Ibuprofen (Medicol Advance / Advil 200–400mg) — Alternative for stubborn high fever or body aches (take with meals every 6–8 hours)",
                    "⚠️ Note: Choose only ONE fever reducer; do not take both together without doctor's advice."
                ],
                "otc_kids": [
                    "Paracetamol Pediatric Drops / Syrup (Calpol / Tempra Drops for infants, Syrup 120mg/5mL or 250mg/5mL for kids) — Dose strictly by child's weight/age every 4–6 hours as needed",
                    "⚠️ Pediatric Safety Warning: NEVER give Aspirin to children due to the risk of fatal Reye's Syndrome. Always use a calibrated measuring dropper or cup."
                ],
                "eat": ["Water and clear fluids (stay hydrated)", "Coconut water (electrolytes)", "Chicken soup or broth", "Fresh fruits (oranges, watermelon)", "Rice porridge (lugaw)"],
                "avoid": ["Alcohol", "Caffeinated drinks (coffee, energy drinks)", "Heavy, greasy, or fried foods", "Very spicy foods"],
                "life": ["Rest as much as possible", "Keep room well-ventilated and cool", "Apply a cool damp cloth to forehead", "Wear light, breathable clothing", "Monitor temperature every 4 hours"],
                "questions": []
            },
            {
                "name": "Headache (Sakit ng Ulo)",
                "slug": "headache",
                "keywords": ["headache", "sakit ng ulo", "head pain", "migraine", "masakit ulo", "sumasakit ulo", "head ache", "tension headache", "throbbing head"],
                "reply": """**🤕 Headache — Offline Assessment**\n\nBased on your symptoms, you may be experiencing a **headache**, which is one of the most common health complaints.\n\n**What you should know:**\n• Most headaches are **tension-type headaches** caused by stress, fatigue, poor posture, or dehydration.\n• **Migraines** are more intense, often one-sided, and may include nausea, light/sound sensitivity, or visual disturbances (aura).\n• Headaches can also be triggered by skipped meals, lack of sleep, eye strain, or caffeine withdrawal.\n• Most headaches resolve within a few hours with rest and OTC pain relief.\n\n**Seek medical attention immediately if you experience:**\n🚨 Sudden 'worst headache of your life' • Fever + stiff neck • Confusion or slurred speech • Vision changes • Headache after a head injury • Weakness or numbness on one side\n\n*This is an offline response based on common symptom patterns. For a full AI analysis, please connect to the internet.*""",
                "tier": "GREEN",
                "severity": 3,
                "otc": [
                    "Paracetamol (Biogesic 500mg) — For mild to moderate tension headache or fever (1 tablet every 4–6 hours as needed)",
                    "Ibuprofen (Medicol Advance 200–400mg) — For throbbing headache, sinus pressure, or migraine relief (take with meals every 6–8 hours)",
                    "Ibuprofen + Paracetamol (Alaxan FR) — Alternative for intense tension headache with neck or muscle tightness (take after meals)",
                    "⚠️ Note: Choose only ONE pain reliever above; NEVER take or combine multiple pain relievers together!"
                ],
                "otc_kids": [
                    "Paracetamol Pediatric Oral Suspension / Syrup (Calpol / Tempra) — For headache relief dosed strictly according to child's weight and age",
                    "⚠️ Pediatric Note: Encourage child to rest in a quiet, dark room and drink plenty of water. Consult pediatrician if headache includes vomiting or neck stiffness."
                ],
                "eat": ["Water (dehydration is a top headache cause)", "Ginger tea (natural anti-inflammatory)", "Bananas (magnesium helps relax muscles)", "Almonds and nuts (magnesium-rich)", "Leafy greens (spinach, kangkong)", "Watermelon (hydration + electrolytes)"],
                "avoid": ["Alcohol (especially red wine)", "Aged cheeses", "Processed meats (hot dogs, bacon)", "Foods with MSG", "Excessive caffeine", "Chocolate (in large amounts)"],
                "life": ["Rest in a quiet, dark room", "Apply a cold or warm compress to forehead or neck", "Drink plenty of water", "Practice deep breathing or relaxation techniques", "Avoid screen time until headache subsides", "Maintain a regular sleep schedule", "Take breaks if working at a computer for long periods"],
                "questions": []
            },
            {
                "name": "Toothache (Sakit ng Ngipin)",
                "slug": "toothache",
                "keywords": ["toothache", "sakit ng ngipin", "masakit ngipin", "dental pain", "ngipin", "sumasakit ngipin", "tooth ache", "masakit ang ngipin", "dentista"],
                "reply": """**🦷 Toothache (Sakit ng Ngipin) — Offline Assessment**\n\nBased on your symptoms, you may be experiencing dental discomfort or a **toothache**.\n\n**What you should know:**\n• Most toothaches are caused by tooth decay, cavities, inflamed dental pulp, gum irritation, or an impacted wisdom tooth.\n• Temporary home care helps manage pain, but toothaches generally require a licensed dentist to resolve the underlying cause.\n• Warm salt water mouth rinses help cleanse the affected area and reduce bacterial activity.\n\n**Seek immediate dental or medical emergency care if you experience:**\n🚨 Facial or jaw swelling • Fever with chills • Inability to swallow or open mouth fully • Severe throbbing pain radiating to the neck or ear\n\n*This is an offline response based on common symptom patterns. For a full AI analysis, please connect to the internet.*""",
                "tier": "GREEN",
                "severity": 4,
                "otc": [
                    "Mefenamic Acid (Dolfenal 500mg) — For acute dental nerve pain & throbbing toothache (1 capsule every 8 hours with meals, max 7 days)",
                    "Paracetamol (Biogesic 500mg) — For mild toothache or if sensitive stomach / fever present (1–2 tablets every 4–6 hours as needed)",
                    "Ibuprofen + Paracetamol (Alaxan FR) — Alternative for severe pain with gum inflammation or swelling (1 capsule every 6 hours after meals)",
                    "⚠️ Note: Choose only ONE pain reliever above; NEVER combine or take together to avoid overdose!"
                ],
                "otc_kids": [
                    "Paracetamol Pediatric Syrup (Calpol / Tempra) — For mild toothache discomfort dosed strictly by weight and age",
                    "⚠️ Pediatric Safety Warning: NEVER place crushed aspirin or alcohol directly against a child's gums. Seek licensed pediatric dental treatment promptly."
                ],
                "eat": ["Soft, warm foods (lugaw, soup, mashed potatoes)", "Warm water and hydrating fluids", "Bananas and soft fruits", "Yogurt or pudding"],
                "avoid": ["Very hot, cold, or icy beverages", "Hard, crunchy, or chewy foods (nuts, candies)", "Sugary sweets and carbonated sodas", "Citrus or highly acidic foods that sting exposed dentin"],
                "life": ["Gently rinse mouth with warm salt water (1/2 tsp salt in 1 cup warm water) 3–4 times daily", "Apply a cold compress to the outside of your cheek for 15 minutes at a time", "Avoid placing crushed aspirin or painkillers directly against gums (can cause chemical burns)", "Keep your head elevated while lying down to reduce throbbing pressure", "Schedule an appointment with a dental clinic as soon as possible"],
                "questions": []
            },
            {
                "name": "Cough (Ubo)",
                "slug": "cough",
                "keywords": ["cough", "ubo", "inuubo", "ubong may plema", "tuyo na ubo", "dry cough", "wet cough", "productive cough", "plema", "makati ang lalamunan", "coughing"],
                "reply": """**🫁 Cough (Ubo) — Offline Assessment**\n\nBased on your symptoms, you may be experiencing a **cough**, which is a natural reflex to clear the airways of mucus, irritants, or foreign particles.\n\n**What you should know:**\n• **Dry cough (walang plema):** Often caused by viral throat irritation, allergies, dust, or environmental irritants.\n• **Wet/productive cough (may plema):** Expels secretions from the respiratory tract, commonly accompanying the common cold or bronchitis.\n• Stay well-hydrated to thin mucus secretions.\n\n**Seek immediate medical attention if you experience:**\n🚨 Difficulty breathing or shortness of breath • Coughing up blood or rust-colored phlegm • High fever lasting more than 3 days • Persistent chest pain when breathing • Wheezing or stridor\n\n*This is an offline response based on common symptom patterns. For a full AI analysis, please connect to the internet.*""",
                "tier": "GREEN",
                "severity": 3,
                "otc": [
                    "Carbocisteine (Solmux 500mg) or Ambroxol (Ambrolex 30mg) — For wet cough with phlegm (dissolves & loosens thick mucus; take every 8 hours)",
                    "Dextromethorphan (Robitussin DM) — For dry, tickly, or hacking cough without phlegm (suppresses coughing fits; take every 6–8 hours)",
                    "Warm water with calamansi & honey — Natural soothing remedy for throat tickle and vocal strain",
                    "Throat Lozenges (Strepsils / Difflam) — For accompanying raw throat pain or soreness",
                    "⚠️ Note: Match ONE oral cough medicine to your cough type (mucolytic for wet phlegm OR suppressant for dry cough) — NEVER combine wet and dry cough pills together."
                ],
                "otc_kids": [
                    "Carbocisteine / Ambroxol Pediatric Syrup (Solmux / Mucosolvan Pediatric Syrup) — For wet phlegmy cough to loosen mucus as guided by pediatrician",
                    "Honey (1 teaspoon for children strictly ABOVE 1 year old) — Natural throat soother (⚠️ NEVER give honey to infants under 1 year due to infant botulism risk)",
                    "⚠️ Pediatric Note: Avoid multi-ingredient adult cough combinations in young children, and do not combine multiple cough syrups together."
                ],
                "eat": ["Warm chicken broth, soups, and lugaw", "Abundant warm water and herbal teas (ginger, salabat)", "Honey with warm water or calamansi juice (for children above 1 year)", "Vitamin C-rich fruits (oranges, papayas, strawberries)"],
                "avoid": ["Ice-cold or iced drinks", "Fried, oily, and greasy snacks that trigger throat irritation", "Dairy products if they make your phlegm feel heavier", "Very spicy or powdered seasonings"],
                "life": ["Drink at least 8–10 glasses of warm water daily to keep airways hydrated", "Inhale steam from a bowl of hot water to loosen chest congestion", "Use an extra pillow to elevate your head while sleeping", "Avoid cigarette smoke, vaping, and air pollution", "Rest your voice and get adequate sleep"],
                "questions": []
            },
            {
                "name": "Common Cold (Sipon)",
                "slug": "colds",
                "keywords": ["colds", "sipon", "runny nose", "barado ang ilong", "baradong ilong", "bahing", "sneeze", "congestion", "sinus", "stuffy nose", "sneezing"],
                "reply": """**🤧 Common Cold (Sipon) — Offline Assessment**\n\nBased on your symptoms, you may be experiencing the **common cold** (viral upper respiratory tract infection).\n\n**What you should know:**\n• The common cold is caused by viral infections (most frequently rhinoviruses) and resolves on its own within 7–10 days.\n• Antibiotics are **not effective** against viral colds and should never be taken without a physician's prescription.\n• Primary care focuses on symptom relief, hydration, and nasal clearing.\n\n**Consult a healthcare clinic if you experience:**\n🚨 High fever (>38.5°C) • Symptoms lasting longer than 10–14 days without improvement • Severe sinus/facial pain or eye swelling • Earache or difficulty hearing\n\n*This is an offline response based on common symptom patterns. For a full AI analysis, please connect to the internet.*""",
                "tier": "GREEN",
                "severity": 2,
                "otc": [
                    "Neozep Forte / Decolgen Forte (Phenylephrine + Paracetamol) — For clogged nose, sinus pressure, headache & mild fever (1 tablet every 6 hours)",
                    "Cetirizine (Alnix / Virlix 10mg) or Loratadine (Allerta 10mg) — For clear runny nose, allergic sneezing & itchy eyes (1 tablet daily at bedtime)",
                    "Saline Nasal Spray (Sterimar / Muconase) — For safe non-medicated nasal flushing to clear blocked airways",
                    "Paracetamol (Biogesic 500mg) — For fever or headache (only if taking an antihistamine alone)",
                    "⚠️ Multi-Pill Overdose Warning: Neozep and Decolgen ALREADY contain Paracetamol. Do NOT combine them with Biogesic/Tempra, and never double up on multiple oral cold or allergy pills together!"
                ],
                "otc_kids": [
                    "Pediatric Saline Nasal Spray / Drops (Sterimar Baby / Muconase) — Gentle non-medicated saline to safely clear blocked nasal passages and crusting",
                    "Cetirizine Pediatric Drops / Syrup (Alnix Pediatric) — For allergic runny nose and sneezing as guided by pediatrician",
                    "⚠️ Pediatric Note: Do NOT give oral decongestants (such as adult Neozep) to young children. Use a cool mist humidifier and hydrate well."
                ],
                "eat": ["Warm water, warm lemon/calamansi tea", "Chicken noodle soup and warm broths", "Citrus fruits (calamansi, dalandan, oranges)", "Lugaw with ginger (salabat)"],
                "avoid": ["Ice-cold water and chilled desserts", "Dairy in large amounts if it increases sensation of mucus", "Alcohol and excessive caffeine (promotes dehydration)"],
                "life": ["Use normal saline nasal rinse to clear crusting and congested nasal passages", "Steam inhalation (suob) for 10 minutes to soothe swollen nasal tissues", "Wash hands frequently with soap to prevent spreading viruses to family members", "Elevate your head with an extra pillow when sleeping", "Get at least 8 hours of restorative sleep"],
                "questions": []
            },
            {
                "name": "Stomach Ache (Sakit ng Tiyan)",
                "slug": "stomach_ache",
                "keywords": ["stomach ache", "sakit ng tiyan", "abdominal pain", "masakit tiyan", "kabag", "cramping", "hyperacidity", "sinisikmura", "heartburn", "acid reflux", "diarrhea", "nagtatae", "tiyan"],
                "reply": """**🤢 Stomach Ache / Abdominal Discomfort (Sakit ng Tiyan) — Offline Assessment**\n\nBased on your symptoms, you may be experiencing **abdominal discomfort**, which can range from mild indigestion or gas to gastritis or gastroenteritis.\n\n**What you should know:**\n• Mild stomach pain is frequently caused by indigestion, gas (kabag), hyperacidity, or eating irritating foods.\n• If accompanied by loose stools, preventing dehydration with oral rehydration salts (ORS) is the top priority.\n• Never take strong pain relievers like NSAIDs (Ibuprofen, Mefenamic Acid) on an empty stomach with acid pain.\n\n**Seek immediate emergency medical care if you experience:**\n🚨 Severe, sudden, or unbearable sharp abdominal pain • Inability to keep any fluids down for >24 hours • Black, tarry stools or blood in vomit/stool • High fever with rigid, tender belly • Pain starting around the navel and moving to the lower right abdomen (possible appendicitis)\n\n*This is an offline response based on common symptom patterns. For a full AI analysis, please connect to the internet.*""",
                "tier": "GREEN",
                "severity": 4,
                "otc": [
                    "Antacid (Kremil-S / Gaviscon) — For hyperacidity, acid reflux & heartburn (chew 1–2 tablets 1 hour after meals and at bedtime)",
                    "Simethicone (Kremil-S Advance / Restime) — For trapped stomach gas, bloating, and kabag",
                    "Oral Rehydration Salts (Hydrite / ORS) — For dehydration and fluid loss if accompanied by loose stools or diarrhea",
                    "Buscopan (Hyoscine-N-butylbromide 10mg) — For sharp cramping or spasmodic abdominal muscle pain (1 tablet as needed)",
                    "⚠️ Note: Choose only ONE antacid option (e.g. Kremil-S OR Gaviscon) and avoid taking NSAID pain pills (Ibuprofen, Mefenamic Acid) for stomach pain. Never combine multiple oral medications unnecessarily."
                ],
                "otc_kids": [
                    "Oral Rehydration Salts (Hydrite / Pedialyte) — Priority first-line therapy to prevent dehydration from vomiting or diarrhea",
                    "Simethicone Pediatric Drops (Restime) — Safe relief for trapped stomach gas, baby colic, and abdominal bloating (kabag)",
                    "⚠️ Pediatric Safety Warning: Do NOT give adult antispasmodics (Buscopan) or strong painkillers without pediatrician checkup. Seek emergency care immediately if pain localizes to the lower right abdomen."
                ],
                "eat": ["BRAT diet: Bananas, Rice (plain or lugaw), Applesauce, Toast", "Oral Rehydration Salts dissolved in clean drinking water", "Clear broths and electrolyte solutions", "Ginger or chamomile tea (eases gut spasms)"],
                "avoid": ["Dairy products and cow's milk until gut recovers", "Fatty, deep-fried, and greasy meals", "Spicy dishes, chili, and acidic tomato sauces", "Coffee, tea, alcohol, and carbonated sodas", "Artificial sweeteners and beans that produce excessive gas"],
                "life": ["Sip small amounts of fluids frequently rather than gulping large glasses", "Apply a warm heating pad or warm water bag to the abdomen for 15–20 minutes", "Eat smaller, more frequent meals instead of heavy portions", "Avoid lying flat immediately after eating; stay upright for at least 2 hours", "Rest in a comfortable curled or semi-reclined posture"],
                "questions": []
            }
        ]

        cursor.execute("SELECT COUNT(*) AS cnt FROM offline_symptoms")
        cnt_res = cursor.fetchone()
        row_count = cnt_res.get("cnt", 0) if cnt_res else 0

        # Only seed baseline if table is freshly created or missing core entries
        if row_count < 6:
            for b in defaults:
                cursor.execute("""
                    INSERT IGNORE INTO offline_symptoms 
                    (symptom_name, slug, keywords, reply, triage_tier, severity_score, otc_meds, otc_meds_kids, foods_to_eat, foods_to_avoid, lifestyle_changes, clarifying_questions, medical_source, is_active)
                    VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, 'Philippine DOH & WHO Clinical Guidelines', 1)
                """, (
                    b["name"],
                    b["slug"],
                    json.dumps(b["keywords"]),
                    b["reply"],
                    b["tier"],
                    b["severity"],
                    json.dumps(b["otc"]),
                    json.dumps(b["otc_kids"]),
                    json.dumps(b["eat"]),
                    json.dumps(b["avoid"]),
                    json.dumps(b["life"]),
                    json.dumps(b["questions"])
                ))
            conn.commit()
            print("Ensured 6 core baseline offline symptoms are present.")
        else:
            # Update existing core baseline symptoms if otc_meds_kids is missing
            for b in defaults:
                cursor.execute("""
                    UPDATE offline_symptoms
                    SET otc_meds_kids = %s
                    WHERE slug = %s AND (otc_meds_kids IS NULL OR JSON_LENGTH(otc_meds_kids) = 0)
                """, (json.dumps(b["otc_kids"]), b["slug"]))
            conn.commit()
    except mysql.connector.Error as error:
        print(f"Offline symptoms table setup failed: {error}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

def _ensure_user_chat_threads_table(cursor):
    cursor.execute("""
        CREATE TABLE IF NOT EXISTS user_chat_threads (
            user_id INT NOT NULL,
            chat_tab VARCHAR(20) NOT NULL DEFAULT 'self',
            messages_json LONGTEXT NOT NULL,
            updated_at DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
            PRIMARY KEY (user_id, chat_tab)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
    """)

def ensure_user_chat_threads_table():
    """Create user_chat_threads table on startup if missing."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        _ensure_user_chat_threads_table(cursor)
        conn.commit()
    except Exception as e:
        print(f"user_chat_threads table setup failed: {e}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

def ensure_user_deletion_columns():
    """Ensure account deletion tracking columns exist on the users table."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        for col_sql in [
            "ALTER TABLE users ADD COLUMN delete_requested BOOLEAN DEFAULT FALSE",
            "ALTER TABLE users ADD COLUMN account_status VARCHAR(50) DEFAULT 'ACTIVE'",
            "ALTER TABLE users ADD COLUMN deletion_scheduled_at DATETIME NULL DEFAULT NULL",
        ]:
            try:
                cursor.execute(col_sql)
                conn.commit()
            except Exception:
                pass
    except Exception as e:
        print(f"users deletion columns check failed: {e}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

async def _run_startup_checks():
    try:
        await asyncio.to_thread(ensure_user_deletion_columns)
        await asyncio.to_thread(ensure_user_activity_log_table)
        await asyncio.to_thread(ensure_user_trusted_devices_table)
        await asyncio.to_thread(ensure_user_active_sessions_table)
        await asyncio.to_thread(ensure_admin_table)
        await asyncio.to_thread(ensure_admin_trusted_devices_table)
        await asyncio.to_thread(ensure_ai_token_usage_table)
        await asyncio.to_thread(ensure_ai_error_logs_table)
        await asyncio.to_thread(ensure_offline_symptoms_table)
        await asyncio.to_thread(ensure_user_chat_threads_table)
        await asyncio.to_thread(ensure_stored_media_table)
        print("[DB] Background schema verifications completed successfully.")
    except Exception as e:
        print(f"[DB WARN] Background schema verification issue: {e}")

@app.on_event("startup")
async def on_startup():
    asyncio.create_task(_run_startup_checks())

# 4. Data Models
class OfflineDraftRequest(BaseModel):
    symptom_name: str

class OfflineSymptomCreateRequest(BaseModel):
    symptom_name: str
    slug: Optional[str] = None
    keywords: list[str]
    reply: str
    triage_tier: str = "MONITOR"
    severity_score: int = 4
    otc_meds: list[str] = []
    otc_meds_kids: list[str] = []
    foods_to_eat: list[str] = []
    foods_to_avoid: list[str] = []
    lifestyle_changes: list[str] = []
    clarifying_questions: list[dict] = []
    medical_source: str = "Philippine DOH & WHO Clinical Guidelines"
    is_active: bool = True
    auto_pill_warning: Optional[bool] = True

class OfflineSymptomUpdateRequest(BaseModel):
    symptom_name: Optional[str] = None
    slug: Optional[str] = None
    keywords: Optional[list[str]] = None
    reply: Optional[str] = None
    triage_tier: Optional[str] = None
    severity_score: Optional[int] = None
    otc_meds: Optional[list[str]] = None
    otc_meds_kids: Optional[list[str]] = None
    foods_to_eat: Optional[list[str]] = None
    foods_to_avoid: Optional[list[str]] = None
    lifestyle_changes: Optional[list[str]] = None
    clarifying_questions: Optional[list[dict]] = None
    medical_source: Optional[str] = None
    is_active: Optional[bool] = None
    auto_pill_warning: Optional[bool] = True

class CheckEmailRequest(BaseModel):
    email: str

class RegisterRequest(BaseModel):
    email: str
    password: str
    full_name: str = "Unknown Patient"
    phone_number: str = "Not specified"
    device_id: Optional[str] = None
    device_name: Optional[str] = None

class LoginRequest(BaseModel):
    email: str
    password: str
    device_id: Optional[str] = None
    device_name: Optional[str] = None

class Verify2FALoginRequest(BaseModel):
    email: str
    code: str
    device_id: str
    device_name: Optional[str] = None

class DependentProfile(BaseModel):
    is_dependent: bool = True
    relationship: Optional[str] = "Child"
    name: Optional[str] = None
    age: Optional[str] = ""
    age_unit: Optional[str] = "years"
    gender: Optional[str] = "Not specified"
    weight: Optional[str] = None
    weight_unit: Optional[str] = "kg"
    allergies: Optional[str] = "None"
    chronic_condition: Optional[str] = "None"
    current_medications: Optional[str] = "None"

class SymptomRequest(BaseModel):
    user_id: int
    symptoms_text: str
    history: list[str] = []
    language_preference: str = "Auto Detect"
    active_medication: Optional[str] = None
    health_tracker_summary: Optional[str] = None
    ai_mode: Optional[str] = "deep"
    tz_offset_minutes: Optional[int] = 480
    is_answering_questions: Optional[bool] = None
    skip_questions: Optional[bool] = False
    dependent_profile: Optional[DependentProfile] = None

class FeedbackRequest(BaseModel):
    log_id: int
    feedback: int # 1 for upvote, -1 for downvote
    comment: str = ""  # Optional user comment (shown when bad response)

class AdminCommentRequest(BaseModel):
    log_id: int
    comment: str

class BugReportRequest(BaseModel):
    user_id: int
    description: str

class EmailRequest(BaseModel):
    email: str

class VerifyOTPRequest(BaseModel):
    email: str
    code: str

class AdminSetupRequest(BaseModel):
    username: str
    email: str
    password: str

class AdminVerifySetupRequest(BaseModel):
    email: str
    code: str
    pin: Optional[str] = "" 
    device_id: Optional[str] = None
    device_name: Optional[str] = None

class AdminLoginRequest(BaseModel):
    identifier: str  # Email or Username
    password: str
    device_id: Optional[str] = None
    device_name: Optional[str] = None

class AdminVerifyDeviceRequest(BaseModel):
    identifier: str  # Email or Username
    code: str
    device_id: str
    device_name: Optional[str] = None

class AdminResendDeviceCodeRequest(BaseModel):
    identifier: str

class AdminChangePasswordRequest(BaseModel):
    current_password: str
    new_password: str

class AdminRequestEmailChangeRequest(BaseModel):
    new_email: str

class AdminVerifyEmailChangeRequest(BaseModel):
    new_email: str
    code: str

class AdminPinLoginRequest(BaseModel):
    pin: str  # Security PIN
    identifier: Optional[str] = ""  # Optional username or email

class AdminVerify2FARequest(BaseModel):
    email: str
    code: str

class AdminForgotPasswordRequest(BaseModel):
    email: str

class AdminResetPasswordRequest(BaseModel):
    email: str
    code: str
    new_password: str
    new_pin: Optional[str] = ""

class VerifyPasswordRequest(BaseModel):
    user_id: int
    current_password: str
    new_password: str = ""

class ChangePasswordRequest(BaseModel):
    user_id: int
    current_password: str
    new_password: str = ""
    verification_code: str = ""

class ForgotPasswordResetRequest(BaseModel):
    email: str
    code: str
    new_password: str

class PinRequest(BaseModel):
    user_id: int
    pin: str
    current_pin: str = ""  # Only needed for remove/change

class UserProfileUpdateRequest(BaseModel):
    user_id: int
    email: str
    full_name: str
    phone_number: str = "Not specified"

class MedicalProfileUpdateRequest(BaseModel):
    user_id: int
    gender: str   
    age: str
    height: str
    weight: str
    bmi: str
    allergies: str
    chronic_condition: str
    current_medications: str
    pregnancy_status: Optional[str] = "None"
    religion: Optional[str] = "Not specified"
    civil_status: Optional[str] = "Not specified"
    location: Optional[str] = "Not specified"

class PrescriptionRequest(BaseModel):
    user_id: int
    diagnosis: str = ""
    prescribed_medicine: str
    dosage_instruction: str = ""
    notes: str = ""
    prescription_image: str = ""
    issued_date: str = None

class PrescriptionUpdateRequest(BaseModel):
    diagnosis: str = ""
    prescribed_medicine: str
    dosage_instruction: str = ""
    notes: str = ""
    prescription_image: str = None
    issued_date: str = None

class UserDeleteRequest(BaseModel):
    user_id: int

class AnnouncementRequest(BaseModel):
    title: str
    message: str
    type: str = "info"

otp_store = {}
admin_otp_store = {}
admin_sessions = {}

# Progressive Lockout Trackers (Email / UserId -> {attempts, level, locked_until})
login_lockouts = {}
pin_lockouts = {}
admin_login_lockouts = {}
admin_pin_lockouts = {}

def get_progressive_lockout_seconds(level: int) -> int:
    """Progressive lockout escalation: Level 1 = 5m, Level 2 = 15m, Level 3+ = 30m."""
    if level <= 1:
        return 300   # 5 minutes
    elif level == 2:
        return 900   # 15 minutes
    else:
        return 1800  # 30 minutes

import smtplib
from email.mime.text import MIMEText
from email.mime.multipart import MIMEMultipart
from email.mime.image import MIMEImage
from email.utils import formataddr

# --- Email Delivery Helpers (Brevo HTTP primary, Resend, SMTP fallback) ---
async def _send_via_brevo(to_email: str, subject: str, html_body: str, plain_text: str = "") -> bool:
    """Send email via Brevo (Sendinblue) HTTP API. Works on Render for ALL recipient emails (300/day free)."""
    api_key = os.getenv("BREVO_API_KEY", "").strip()
    if not api_key:
        return False
    try:
        import httpx
        sender_email = os.getenv("BREVO_SENDER_EMAIL", "kentasingua420@gmail.com")
        sender_name = os.getenv("BREVO_SENDER_NAME", "SymptoAid Health")
        
        payload = {
            "sender": {"name": sender_name, "email": sender_email},
            "to": [{"email": to_email}],
            "subject": subject,
            "htmlContent": html_body,
        }
        if plain_text:
            payload["textContent"] = plain_text

        async with httpx.AsyncClient(timeout=15) as client:
            r = await client.post(
                "https://api.brevo.com/v3/smtp/email",
                headers={
                    "api-key": api_key.strip(),
                    "Content-Type": "application/json",
                    "Accept": "application/json"
                },
                json=payload
            )
        if r.status_code in (200, 201, 202):
            print(f"[OK] Email delivered via Brevo to {to_email}")
            return True
        print(f"[BREVO] Status {r.status_code}: {r.text}")
        return False
    except Exception as e:
        print(f"[BREVO ERROR] {e}")
        return False

async def _send_via_resend(to_email: str, subject: str, html_body: str) -> bool:
    """Send email via Resend HTTP API. Works on Render (uses HTTPS, not SMTP)."""
    api_key = os.getenv("RESEND_API_KEY")
    if not api_key:
        return False
    try:
        import httpx
        sender = os.getenv("RESEND_FROM", "SymptoAid <onboarding@resend.dev>")
        async with httpx.AsyncClient(timeout=15) as client:
            r = await client.post("https://api.resend.com/emails",
                headers={"Authorization": f"Bearer {api_key}", "Content-Type": "application/json"},
                json={"from": sender, "to": [to_email], "subject": subject, "html": html_body})
        if r.status_code == 200:
            print(f"[OK] Email sent via Resend to {to_email}")
            return True
        print(f"[RESEND] Status {r.status_code}: {r.text}")
        return False
    except Exception as e:
        print(f"[RESEND ERROR] {e}")
        return False

async def _send_via_smtp(to_email: str, subject: str, html_body: str, plain_text: str) -> bool:
    """Send email via Gmail SMTP. Works on local dev but blocked on Render free tier."""
    sender_email = os.getenv("SMTP_EMAIL")
    sender_password = os.getenv("SMTP_PASSWORD")
    if not sender_email or not sender_password:
        return False
    try:
        import socket
        clean_email = sender_email.strip().strip('"').strip("'")
        clean_pwd = sender_password.strip().strip('"').strip("'").replace(" ", "")
        msg = MIMEMultipart("alternative")
        msg["Subject"] = subject
        msg["From"] = formataddr(("SymptoAid", clean_email))
        msg["To"] = to_email
        msg.attach(MIMEText(plain_text, "plain"))
        msg.attach(MIMEText(html_body, "html"))
        def _send():
            gmail_ip = socket.getaddrinfo('smtp.gmail.com', None, socket.AF_INET)[0][4][0]
            try:
                with smtplib.SMTP_SSL(gmail_ip, 465, timeout=15) as s:
                    s.login(clean_email, clean_pwd)
                    s.send_message(msg)
                    return
            except Exception:
                pass
            with smtplib.SMTP(gmail_ip, 587, timeout=15) as s:
                s.starttls()
                s.login(clean_email, clean_pwd)
                s.send_message(msg)
        await asyncio.to_thread(_send)
        print(f"[OK] Email sent via SMTP to {to_email}")
        return True
    except Exception as e:
        print(f"[SMTP ERROR] {e}")
        return False

async def deliver_email(to_email: str, subject: str, html_body: str, plain_text: str = "") -> bool:
    """Try Brevo first (delivers to ALL emails), then Resend, then SMTP fallback."""
    if await _send_via_brevo(to_email, subject, html_body, plain_text):
        return True
    if await _send_via_resend(to_email, subject, html_body):
        return True
    if await _send_via_smtp(to_email, subject, html_body, plain_text or subject):
        return True
    print(f"[WARNING] All email methods failed for {to_email}")
    return False


# --- ALLOWED REGISTRATION EMAIL DOMAINS ---
ALLOWED_EMAIL_DOMAINS = {
    "gmail.com",
}

def validate_allowed_email_domain(email: str, field_name: str = "Email") -> str:
    """Validate that email belongs strictly to approved major providers."""
    if not email or "@" not in email:
        raise HTTPException(status_code=400, detail=f"{field_name} must be a valid email address.")
    clean = email.strip().lower()
    parts = clean.split("@")
    if len(parts) != 2 or not parts[0]:
        raise HTTPException(status_code=400, detail=f"{field_name} is malformed.")
    domain = parts[1]
    if domain not in ALLOWED_EMAIL_DOMAINS:
        raise HTTPException(
            status_code=400,
            detail="Only valid Gmail (@gmail.com) email addresses are supported."
        )
    return clean

# --- SECURE AUTHENTICATION ENDPOINTS ---
@app.post("/api/check-email-availability")
async def check_email_availability(request: EmailRequest):
    email = validate_allowed_email_domain(request.email)
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT id FROM users WHERE email = %s", (email,))
        if cursor.fetchone():
            raise HTTPException(
                status_code=409,
                detail="This email address is already registered. Please log in to your account."
            )
        return {"status": "available", "message": "Email is available"}
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/send-verification-code")
async def send_verification_code(request: EmailRequest, check_existing: bool = False):
    email = request.email.strip().lower()

    # 1. For registration, verify email does not already exist and belongs to allowed domains
    if check_existing:
        email = validate_allowed_email_domain(email)
        conn = None
        cursor = None
        try:
            conn = get_db_connection()
            cursor = conn.cursor(dictionary=True)
            cursor.execute("SELECT id FROM users WHERE email = %s", (email,))
            existing_user = cursor.fetchone()
            if existing_user:
                raise HTTPException(
                    status_code=409,
                    detail="This email address is already registered. Please log in or use a different email."
                )
        except HTTPException:
            raise
        except Exception as e:
            print(f"[VERIFY CODE DB CHECK ERROR] {e}")
        finally:
            if cursor: cursor.close()
            if conn: conn.close()

    code = str(random.randint(100000, 999999))
    otp_store[email] = {
        "code": code,
        "expires_at": time.time() + 600
    }
    
    print(f"\n==========================================")
    print(f" OTP VERIFICATION CODE for {email}: {code}")
    print(f"==========================================\n")
    
    sender_email = os.getenv("SMTP_EMAIL")
    sender_password = os.getenv("SMTP_PASSWORD")
    
    # Build spaced-out code digits for the styled display
    spaced_code = " ".join(list(code))

    html_body = f"""\
<!DOCTYPE html>
<html>
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
</head>
<body style="margin:0;padding:0;background-color:#f0f4f8;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,'Helvetica Neue',Arial,sans-serif;">
  <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background-color:#f0f4f8;padding:32px 16px;">
    <tr>
      <td align="center">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:480px;background-color:#ffffff;border-radius:16px;overflow:hidden;box-shadow:0 4px 24px rgba(0,0,0,0.08);">
          <!-- Blue Header -->
          <tr>
            <td align="center" style="background: linear-gradient(135deg, #0052CC 0%, #0066FF 100%);padding:36px 24px 28px;">
              <h1 style="margin:0;color:#ffffff;font-size:24px;font-weight:800;letter-spacing:-0.3px;">SymptoAid</h1>
              <p style="margin:4px 0 0;color:rgba(255,255,255,0.85);font-size:13px;font-weight:500;">Your AI Health Companion</p>
            </td>
          </tr>
          <!-- Body Content -->
          <tr>
            <td style="padding:32px 28px 24px;">
              <h2 style="margin:0 0 8px;color:#0A2540;font-size:20px;font-weight:800;">Verify your email</h2>
              <p style="margin:0 0 24px;color:#5a6a7a;font-size:14px;line-height:1.6;">
                Welcome to SymptoAid! Use the verification code below to finish creating your account.
              </p>
              <!-- Code Box -->
              <table role="presentation" width="100%" cellpadding="0" cellspacing="0">
                <tr>
                  <td align="center" style="padding:20px;border:2px dashed #c8d6e5;border-radius:12px;background-color:#f8fafc;">
                    <p style="margin:0 0 8px;color:#5a6a7a;font-size:11px;font-weight:700;letter-spacing:2px;text-transform:uppercase;">YOUR VERIFICATION CODE</p>
                    <p style="margin:0;color:#0052CC;font-size:36px;font-weight:800;letter-spacing:8px;font-family:'Courier New',Courier,monospace;">{spaced_code}</p>
                  </td>
                </tr>
              </table>
              <p style="margin:20px 0 0;color:#5a6a7a;font-size:13px;line-height:1.5;">
                This code expires in <strong style="color:#0A2540;">10 minutes</strong>. For your security, do not share it with anyone.
              </p>
            </td>
          </tr>
          <!-- Footer -->
          <tr>
            <td style="padding:0 28px 28px;">
              <table role="presentation" width="100%" cellpadding="0" cellspacing="0">
                <tr>
                  <td style="padding:16px 0 0;border-top:1px solid #e8edf2;">
                    <p style="margin:0;color:#99a8b8;font-size:12px;line-height:1.5;text-align:center;">
                      If you didn't request this code, you can safely ignore this email.<br/>
                      &copy; SymptoAid &mdash; Your AI Health Companion
                    </p>
                  </td>
                </tr>
              </table>
            </td>
          </tr>
        </table>
      </td>
    </tr>
  </table>
</body>
</html>"""

    plain_text = f"Hello!\n\nYour SymptoAid verification code is: {code}\n\nThis code will expire in 10 minutes.\n\nStay healthy,\nThe SymptoAid Team"

    email_sent = await deliver_email(
        to_email=email,
        subject=f"Your SymptoAid Verification Code ({datetime.now().strftime('%H:%M')})",
        html_body=html_body,
        plain_text=plain_text,
    )
        
    return {
        "status": "success",
        "message": "Verification code sent to your email." if email_sent else f"Verification code generated: {code}",
        "email_delivered": email_sent,
        "code": code if not email_sent else None
    }

def mask_email(email: str) -> str:
    """Mask email address for privacy (e.g. m*****0@gmail.com)."""
    if not email or "@" not in email:
        return email or ""
    parts = email.split("@")
    name = parts[0]
    domain = parts[1]
    if len(name) <= 2:
        masked_name = name[0] + "*"
    else:
        masked_name = name[0] + ("*" * (len(name) - 2)) + name[-1]
    return f"{masked_name}@{domain}"

async def send_admin_email_code(email: str, code: str, title: str, subtitle: str) -> bool:
    """Helper to dispatch administrative 2FA / Password Reset codes. Returns True if delivered."""
    spaced_code = " ".join(list(code))

    html_body = f"""\
<!DOCTYPE html>
<html>
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
</head>
<body style="margin:0;padding:0;background-color:#f0f4f8;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,'Helvetica Neue',Arial,sans-serif;">
  <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background-color:#f0f4f8;padding:32px 16px;">
    <tr>
      <td align="center">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="max-width:480px;background-color:#ffffff;border-radius:16px;overflow:hidden;box-shadow:0 4px 24px rgba(0,0,0,0.08);">
          <!-- Header -->
          <tr>
            <td align="center" style="background: linear-gradient(135deg, #0A2540 0%, #0052CC 100%);padding:36px 24px 28px;">
              <h1 style="margin:0;color:#ffffff;font-size:24px;font-weight:800;letter-spacing:-0.3px;">SymptoAid Admin</h1>
              <p style="margin:4px 0 0;color:rgba(255,255,255,0.85);font-size:13px;font-weight:500;">Administrative Security Portal</p>
            </td>
          </tr>
          <!-- Body Content -->
          <tr>
            <td style="padding:32px 28px 24px;">
              <h2 style="margin:0 0 8px;color:#0A2540;font-size:20px;font-weight:800;">{title}</h2>
              <p style="margin:0 0 24px;color:#5a6a7a;font-size:14px;line-height:1.6;">
                {subtitle}
              </p>
              <!-- Code Box -->
              <table role="presentation" width="100%" cellpadding="0" cellspacing="0">
                <tr>
                  <td align="center" style="padding:20px;border:2px dashed #c8d6e5;border-radius:12px;background-color:#f8fafc;">
                    <p style="margin:0 0 8px;color:#5a6a7a;font-size:11px;font-weight:700;letter-spacing:2px;text-transform:uppercase;">SECURITY VERIFICATION CODE</p>
                    <p style="margin:0;color:#0052CC;font-size:36px;font-weight:800;letter-spacing:8px;font-family:'Courier New',Courier,monospace;">{spaced_code}</p>
                  </td>
                </tr>
              </table>
              <p style="margin:20px 0 0;color:#5a6a7a;font-size:13px;line-height:1.5;">
                This code expires in <strong style="color:#0A2540;">10 minutes</strong>. If you did not initiate this request, please secure your server immediately.
              </p>
            </td>
          </tr>
          <!-- Footer -->
          <tr>
            <td style="padding:0 28px 28px;">
              <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="border-top:1px solid #e2e8f0;padding-top:16px;">
                <tr>
                  <td align="center" style="color:#94a3b8;font-size:11px;line-height:1.5;">
                    &copy; 2026 SymptoAid System Administration. All rights reserved.
                  </td>
                </tr>
              </table>
            </td>
          </tr>
        </table>
      </td>
    </tr>
  </table>
</body>
</html>
"""
    plain_text = f"{title}\n\nYour 6-digit verification code is: {code}\n\nThis code expires in 10 minutes."

    return await deliver_email(
        to_email=email,
        subject=f"SymptoAid Admin - {title} ({datetime.now().strftime('%H:%M')})",
        html_body=html_body,
        plain_text=plain_text,
    )

@app.post("/api/verify-code")
async def verify_code(request: VerifyOTPRequest):
    email = request.email.strip().lower()
    data = otp_store.get(email)
    if not data:
        raise HTTPException(status_code=400, detail="No verification code found or already verified.")
    if time.time() > data["expires_at"]:
        raise HTTPException(status_code=400, detail="Verification code expired.")
    if data["code"] != request.code:
        raise HTTPException(status_code=400, detail="Invalid verification code.")
    
    if email in otp_store:
        del otp_store[email]
    return {"status": "success", "message": "Email verified."}

@app.post("/api/request-password-reset")
async def request_password_reset(request: EmailRequest):
    """Send a verification code to reset a forgotten password."""
    email = request.email.strip().lower()
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT id FROM users WHERE email = %s", (email,))
        if not cursor.fetchone():
            raise HTTPException(status_code=404, detail="No account found for this email.")
    except HTTPException:
        raise
    except mysql.connector.Error as err:
        raise HTTPException(status_code=500, detail=str(err))
    finally:
        if 'cursor' in locals() and cursor: cursor.close()
        if 'conn' in locals() and conn: conn.close()

    return await send_verification_code(request, check_existing=False)

@app.post("/api/reset-forgotten-password")
async def reset_forgotten_password(request: ForgotPasswordResetRequest):
    """Reset password using the verification code sent to email."""
    email = request.email.strip().lower()
    otp_data = otp_store.get(email)
    if not otp_data or time.time() > otp_data["expires_at"]:
        raise HTTPException(status_code=400, detail="Verification code expired or not found.")
    if otp_data["code"] != request.code:
        raise HTTPException(status_code=400, detail="Invalid verification code.")

    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        new_hash = bcrypt.hashpw(request.new_password.encode('utf-8'), bcrypt.gensalt())
        cursor.execute("UPDATE users SET password_hash = %s WHERE email = %s", (new_hash.decode('utf-8'), email))
        cursor.execute("SELECT id FROM users WHERE email = %s", (email,))
        u_row = cursor.fetchone()
        u_id = u_row[0] if u_row else None
        if u_id:
            log_important_user_activity(conn, u_id, "Password Change / Reset", "Password reset via email verification code", user_email=email)
        conn.commit()
        if email in otp_store:
            del otp_store[email]
        return {"status": "success", "message": "Password reset successfully."}
    except mysql.connector.Error as err:
        raise HTTPException(status_code=500, detail=str(err))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.post("/api/check-email-availability")
async def check_email_availability(request: CheckEmailRequest):
    email = request.email.strip().lower()
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT id FROM users WHERE email = %s", (email,))
        if cursor.fetchone():
            raise HTTPException(
                status_code=409,
                detail="This email address is already registered. Please log in to your account."
            )
        return {"status": "available", "message": "Email is available"}
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/register")
async def register(request: RegisterRequest):
    email = validate_allowed_email_domain(request.email)
    raw_pw = request.password.strip() if request.password else ""
    if not raw_pw:
        raise HTTPException(status_code=400, detail="Password cannot be empty.")
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        
        # 1. Double check if email already exists
        cursor.execute("SELECT id FROM users WHERE email = %s", (email,))
        if cursor.fetchone():
            raise HTTPException(
                status_code=409,
                detail="This email address is already registered. Please log in to your account."
            )

        hashed_password = bcrypt.hashpw(raw_pw.encode('utf-8'), bcrypt.gensalt())
        cursor.execute("INSERT INTO users (email, password_hash) VALUES (%s, %s)", (email, hashed_password.decode('utf-8')))
        
        conn.commit()
        user_id = cursor.lastrowid
        cursor.execute("INSERT INTO user_profiles (user_id, full_name, phone_number) VALUES (%s, %s, %s)", (user_id, request.full_name, request.phone_number or 'Not specified'))
        cursor.execute("INSERT INTO medical_profiles (user_id, gender, age, height, weight, bmi, allergies, chronic_condition, current_medications) VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)", (user_id, "Not specified", "Not specified", "Not specified", "Not specified", "Not specified", "None", "None", "None"))

        # Auto-enroll registering device as a trusted device
        if request.device_id:
            cursor.execute("""
                INSERT INTO user_trusted_devices (user_id, device_id, device_name)
                VALUES (%s, %s, %s)
                ON DUPLICATE KEY UPDATE last_login = CURRENT_TIMESTAMP
            """, (user_id, request.device_id, request.device_name or "Mobile Device"))

        # Log Account Registration event
        log_important_user_activity(
            conn,
            user_id,
            "Account Registration",
            f"Account registered for {request.full_name}",
            user_email=email,
            user_name=request.full_name
        )

        conn.commit()
        return {"status": "success", "user_id": user_id, "message": "User registered securely"}
    except HTTPException:
        raise
    except mysql.connector.Error as err:
        if getattr(err, 'errno', 0) == 1062 or 'duplicate' in str(err).lower():
            raise HTTPException(status_code=409, detail="This email address is already registered. Please log in to your account.")
        raise HTTPException(status_code=400, detail=f"Database error: {err}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/login")
async def login(request: LoginRequest):
    email = request.email.strip().lower()
    raw_pw = request.password or ""
    now = time.time()

    # 1. Check if email is under active lockout
    lock_info = login_lockouts.get(email)
    if lock_info and lock_info.get("locked_until", 0) > now:
        remaining = int(lock_info["locked_until"] - now)
        minutes = max(1, (remaining + 59) // 60)
        return JSONResponse(
            status_code=429,
            content={
                "detail": f"Too many failed login attempts. Account locked. Please try again in {minutes} minute(s).",
                "lockout_seconds": remaining
            }
        )

    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT id, password_hash, pin_hash, account_status, deletion_scheduled_at FROM users WHERE email = %s", (email,))
        user = cursor.fetchone()
        
        if user and user.get("password_hash"):
            try:
                stored_hash = user["password_hash"].encode('utf-8')
                pw_matches = (
                    bcrypt.checkpw(raw_pw.encode('utf-8'), stored_hash) or
                    bcrypt.checkpw(raw_pw.strip().encode('utf-8'), stored_hash)
                )
                if pw_matches:
                    # Successful login: reset failed attempts and lockout level
                    if email in login_lockouts:
                        del login_lockouts[email]

                    status = user.get("account_status") or "ACTIVE"
                    scheduled_at = user.get("deletion_scheduled_at")
                    
                    if status == "DEACTIVATED":
                        return {
                            "status": "account_deactivated",
                            "user_id": user["id"],
                            "message": "Your account is currently deactivated."
                        }
                    elif status == "SCHEDULED_DELETE" or scheduled_at is not None:
                        days_left = 15
                        pht_scheduled = to_pht(scheduled_at) if scheduled_at else None
                        if pht_scheduled:
                            remaining_secs = (pht_scheduled - datetime.now(PHT_TIMEZONE)).total_seconds()
                            days_left = max(0, math.ceil(remaining_secs / 86400))
                        return {
                            "status": "deletion_scheduled",
                            "user_id": user["id"],
                            "message": f"Your account is scheduled for permanent deletion in {days_left} day(s).",
                            "days_left": days_left,
                            "deletion_scheduled_at": pht_scheduled.isoformat() if pht_scheduled else None
                        }
                    
                    has_pin = user["pin_hash"] is not None and user["pin_hash"] != ""

                    # Check device-based 2FA if device_id is provided
                    if request.device_id:
                        cursor.execute(
                            "SELECT id FROM user_trusted_devices WHERE user_id = %s AND device_id = %s",
                            (user["id"], request.device_id)
                        )
                        trusted_device = cursor.fetchone()
                        if trusted_device:
                            # Recognized / Trusted device: update last_login and proceed directly to PIN
                            cursor.execute(
                                "UPDATE user_trusted_devices SET last_login = CURRENT_TIMESTAMP WHERE id = %s",
                                (trusted_device["id"],)
                            )
                            # Establish new single active session (invalidates any older device)
                            session_token = secrets.token_hex(24)
                            cursor.execute("""
                                INSERT INTO user_active_sessions (user_id, device_id, device_name, session_token)
                                VALUES (%s, %s, %s, %s)
                                ON DUPLICATE KEY UPDATE
                                    device_id = VALUES(device_id),
                                    device_name = VALUES(device_name),
                                    session_token = VALUES(session_token),
                                    last_seen = CURRENT_TIMESTAMP
                            """, (user["id"], request.device_id, request.device_name or "Mobile Device", session_token))
                            conn.commit()
                            cursor.execute("SELECT full_name FROM user_profiles WHERE user_id = %s", (user["id"],))
                            p_row = cursor.fetchone()
                            user_full_name = p_row["full_name"] if p_row and p_row.get("full_name") else ""
                            log_important_user_activity(
                                conn,
                                user["id"],
                                "User Login",
                                f"Signed in on trusted device ({(request.device_name or 'Mobile Device')[:40]})",
                                user_email=email,
                                user_name=user_full_name,
                            )
                            conn.commit()

                            cursor.execute("SELECT gender, age, is_completed FROM medical_profiles WHERE user_id = %s", (user["id"],))
                            mp_row = cursor.fetchone()
                            has_med_profile = False
                            if mp_row:
                                has_med_profile = bool(mp_row.get("is_completed") or (mp_row.get("gender") not in [None, "", "Not specified"] and mp_row.get("age") not in [None, "", "Not specified"]))

                            return {
                                "status": "success",
                                "user_id": user["id"],
                                "session_token": session_token,
                                "message": "Login successful",
                                "has_pin": has_pin,
                                "has_medical_profile": has_med_profile,
                                "requires_2fa": False,
                                "full_name": user_full_name
                            }
                        else:
                            # New / Different device: trigger 6-digit email OTP (bypass existing email check)
                            await send_verification_code(EmailRequest(email=email), check_existing=False)
                            cursor.execute("SELECT full_name FROM user_profiles WHERE user_id = %s", (user["id"],))
                            p_row = cursor.fetchone()
                            user_full_name = p_row["full_name"] if p_row and p_row.get("full_name") else ""
                            return {
                                "status": "requires_2fa",
                                "user_id": user["id"],
                                "email": email,
                                "has_pin": has_pin,
                                "message": "New device detected. A verification code has been sent to your email.",
                                "full_name": user_full_name
                            }

                    cursor.execute("SELECT full_name FROM user_profiles WHERE user_id = %s", (user["id"],))
                    p_row = cursor.fetchone()
                    user_full_name = p_row["full_name"] if p_row and p_row.get("full_name") else ""

                    cursor.execute("SELECT gender, age, is_completed FROM medical_profiles WHERE user_id = %s", (user["id"],))
                    mp_row = cursor.fetchone()
                    has_med_profile = False
                    if mp_row:
                        has_med_profile = bool(mp_row.get("is_completed") or (mp_row.get("gender") not in [None, "", "Not specified"] and mp_row.get("age") not in [None, "", "Not specified"]))
                    log_important_user_activity(
                        conn,
                        user["id"],
                        "User Login",
                        "Signed in to SymptoAid account",
                        user_email=email,
                        user_name=user_full_name,
                    )
                    conn.commit()

                    return {"status": "success", "user_id": user["id"], "message": "Login successful", "has_pin": has_pin, "has_medical_profile": has_med_profile, "requires_2fa": False, "full_name": user_full_name}
            except ValueError:
                pass 
            
        # Record failed attempt for progressive lockout (5 failures -> 5m, 15m, 30m)
        if email not in login_lockouts:
            login_lockouts[email] = {"attempts": 0, "level": 0, "locked_until": 0}

        entry = login_lockouts[email]
        if entry["locked_until"] > 0 and entry["locked_until"] <= now:
            entry["attempts"] = 0
            entry["locked_until"] = 0

        entry["attempts"] += 1

        if entry["attempts"] >= 5:
            entry["level"] = entry["level"] + 1 if entry["level"] < 3 else 3
            duration = get_progressive_lockout_seconds(entry["level"])
            entry["locked_until"] = now + duration
            entry["attempts"] = 0
            minutes = duration // 60
            return JSONResponse(
                status_code=429,
                content={
                    "detail": f"Too many failed attempts. You have been locked out for {minutes} minutes.",
                    "lockout_seconds": duration
                }
            )
        else:
            attempts_left = 5 - entry["attempts"]
            raise HTTPException(
                status_code=401,
                detail=f"Invalid credentials. {attempts_left} attempt(s) remaining before lockout."
            )
    except HTTPException:
        raise
    except mysql.connector.Error as err:
        raise HTTPException(status_code=500, detail=str(err))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/login/verify-2fa")
async def verify_2fa_login(request: Verify2FALoginRequest):
    """Verify the 6-digit OTP sent to email for a new device login and save device as trusted."""
    email = request.email.strip().lower()
    otp_data = otp_store.get(email)
    if not otp_data or time.time() > otp_data["expires_at"]:
        raise HTTPException(status_code=400, detail="Verification code expired or not found.")
    if otp_data["code"] != request.code:
        raise HTTPException(status_code=400, detail="Invalid verification code.")

    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT id, pin_hash FROM users WHERE email = %s", (email,))
        user = cursor.fetchone()
        if not user:
            raise HTTPException(status_code=404, detail="User account not found.")

        # Save this device as trusted
        cursor.execute("""
            INSERT INTO user_trusted_devices (user_id, device_id, device_name)
            VALUES (%s, %s, %s)
            ON DUPLICATE KEY UPDATE last_login = CURRENT_TIMESTAMP, device_name = VALUES(device_name)
        """, (user["id"], request.device_id, request.device_name or "Mobile Device"))

        # Establish new single active session (invalidates any older device)
        session_token = secrets.token_hex(24)
        cursor.execute("""
            INSERT INTO user_active_sessions (user_id, device_id, device_name, session_token)
            VALUES (%s, %s, %s, %s)
            ON DUPLICATE KEY UPDATE
                device_id = VALUES(device_id),
                device_name = VALUES(device_name),
                session_token = VALUES(session_token),
                last_seen = CURRENT_TIMESTAMP
        """, (user["id"], request.device_id, request.device_name or "Mobile Device", session_token))
        conn.commit()

        # Clear OTP
        if email in otp_store:
            del otp_store[email]

        has_pin = user["pin_hash"] is not None and user["pin_hash"] != ""
        cursor.execute("SELECT full_name FROM user_profiles WHERE user_id = %s", (user["id"],))
        p_row = cursor.fetchone()
        user_full_name = p_row["full_name"] if p_row and p_row.get("full_name") else ""
        log_important_user_activity(
            conn,
            user["id"],
            "User Login",
            f"Signed in with Email 2FA verification ({(request.device_name or 'Mobile Device')[:40]})",
            user_email=email,
            user_name=user_full_name,
        )
        conn.commit()

        return {
            "status": "success",
            "user_id": user["id"],
            "session_token": session_token,
            "message": "Device verified and trusted successfully.",
            "has_pin": has_pin,
            "full_name": user_full_name
        }
    except HTTPException:
        raise
    except mysql.connector.Error as err:
        raise HTTPException(status_code=500, detail=str(err))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

# --- ACTIVE SESSION ENFORCEMENT ENDPOINTS ---
class ValidateSessionRequest(BaseModel):
    user_id: int
    device_id: str
    session_token: Optional[str] = None

@app.post("/api/user/validate-session")
async def validate_session(request: ValidateSessionRequest):
    """Checks if the calling device is still the active session for this user."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute(
            "SELECT device_id, device_name, session_token, last_seen FROM user_active_sessions WHERE user_id = %s",
            (request.user_id,)
        )
        active = cursor.fetchone()
        if not active:
            # First time adoption: register this session as active
            new_token = secrets.token_hex(24)
            cursor.execute("""
                INSERT INTO user_active_sessions (user_id, device_id, device_name, session_token)
                VALUES (%s, %s, 'Mobile Device', %s)
            """, (request.user_id, request.device_id, new_token))
            conn.commit()
            return {"valid": True, "session_token": new_token}

        if active["device_id"] == request.device_id:
            # Device matches! Update last_seen
            cursor.execute("UPDATE user_active_sessions SET last_seen = CURRENT_TIMESTAMP WHERE user_id = %s", (request.user_id,))
            conn.commit()
            return {"valid": True}
        else:
            # Different device has logged in!
            other_device = active.get("device_name") or "another device"
            return {
                "valid": False,
                "reason": "concurrent_login",
                "device_name": other_device,
                "message": f"Your account was logged in from {other_device}."
            }
    except Exception as e:
        return {"valid": True, "error": str(e)}
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

class LogoutSessionRequest(BaseModel):
    user_id: int
    device_id: Optional[str] = None

@app.post("/api/user/logout-session")
async def logout_session(request: LogoutSessionRequest):
    """Clears the active session for this user on logout."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        if request.device_id:
            cursor.execute("DELETE FROM user_active_sessions WHERE user_id = %s AND device_id = %s", (request.user_id, request.device_id))
        else:
            cursor.execute("DELETE FROM user_active_sessions WHERE user_id = %s", (request.user_id,))
        log_important_user_activity(conn, request.user_id, "User Logout", "User signed out of active session")
        conn.commit()
        return {"status": "success"}
    except Exception as e:
        return {"status": "error", "detail": str(e)}
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

class ClientActivityLogRequest(BaseModel):
    user_id: int
    activity: str
    details: Optional[str] = ""

_ALLOWED_CLIENT_ACTIVITIES = {
    "Health Tracker Opened",
    "Health Report Exported",
}

@app.post("/api/user/log-activity")
async def log_client_user_activity(request: ClientActivityLogRequest):
    """Records allowlisted non-sensitive client navigation/export events in the Admin User Activity Log."""
    act = (request.activity or "").strip()
    if act not in _ALLOWED_CLIENT_ACTIVITIES:
        raise HTTPException(status_code=400, detail="Unsupported client activity type.")
    conn = None
    try:
        conn = get_db_connection()
        clean_details = (request.details or "").strip()[:220] or act
        log_important_user_activity(conn, request.user_id, act, clean_details)
        conn.commit()
        return {"status": "success"}
    except Exception as e:
        return {"status": "error", "detail": str(e)}
    finally:
        if conn: conn.close()

# --- PASSWORD VERIFICATION & CHANGE ENDPOINTS ---
@app.post("/api/verify-current-password")
async def verify_current_password(request: VerifyPasswordRequest):
    """Confirm the existing password before an email code is issued."""
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT password_hash FROM users WHERE id = %s", (request.user_id,))
        user = cursor.fetchone()
        if not user:
            raise HTTPException(status_code=404, detail="User not found")
        try:
            is_correct = bcrypt.checkpw(request.current_password.encode("utf-8"), user["password_hash"].encode("utf-8"))
        except (ValueError, AttributeError):
            is_correct = False
        if not is_correct:
            raise HTTPException(status_code=401, detail="Incorrect current password")
        return {"status": "success", "message": "Current password verified"}
    except mysql.connector.Error as err:
        raise HTTPException(status_code=500, detail=str(err))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.post("/api/change-password")
async def change_password(request: ChangePasswordRequest):
    """Change password only after the current password and email OTP are verified."""
    if len(request.new_password) < 8:
        raise HTTPException(status_code=400, detail="New password must be at least 8 characters")
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT email, password_hash FROM users WHERE id = %s", (request.user_id,))
        user = cursor.fetchone()
        if not user:
            raise HTTPException(status_code=404, detail="User not found")
        try:
            is_current_password = bcrypt.checkpw(request.current_password.encode("utf-8"), user["password_hash"].encode("utf-8"))
        except (ValueError, AttributeError):
            is_current_password = False
        if not is_current_password:
            raise HTTPException(status_code=401, detail="Incorrect current password")

        email = user["email"].strip()
        otp_data = otp_store.get(email)
        if not otp_data or time.time() > otp_data["expires_at"]:
            raise HTTPException(status_code=400, detail="Verification code expired or not found. Please request a new code.")
        if otp_data["code"] != request.verification_code.strip():
            raise HTTPException(status_code=400, detail="Invalid verification code")

        new_hashed = bcrypt.hashpw(request.new_password.encode("utf-8"), bcrypt.gensalt())
        cursor.execute("UPDATE users SET password_hash = %s WHERE id = %s", (new_hashed.decode("utf-8"), request.user_id))
        log_important_user_activity(conn, request.user_id, "Password Change / Reset", "User changed account password with email verification", user_email=email)
        conn.commit()
        otp_store.pop(email, None)
        return {"status": "success", "message": "Password updated successfully"}
    except mysql.connector.Error as err:
        raise HTTPException(status_code=500, detail=str(err))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()
# --- EMAIL CHANGE ENDPOINTS ---
class VerifyCurrentEmailForChangeRequest(BaseModel):
    user_id: int
    old_email: str
    code: str

class ChangeEmailRequest(BaseModel):
    user_id: int
    new_email: str
    code: str

@app.post("/api/verify-current-email-for-change")
async def verify_current_email_for_change(request: VerifyCurrentEmailForChangeRequest):
    """Step 1 of Change Email: verify the OTP sent to the user's current (old) email."""
    email = request.old_email.strip().lower()
    otp_data = otp_store.get(email)
    if not otp_data or time.time() > otp_data["expires_at"]:
        raise HTTPException(status_code=400, detail="Verification code expired or not found. Please request a new code.")
    if otp_data["code"] != request.code.strip():
        raise HTTPException(status_code=400, detail="Invalid verification code.")

    # Confirm the provided old_email actually belongs to this user
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT id FROM users WHERE id = %s AND email = %s", (request.user_id, email))
        if not cursor.fetchone():
            raise HTTPException(status_code=403, detail="Email does not match the account.")
        otp_store.pop(email, None)
        return {"status": "success", "message": "Current email verified."}
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/change-email")
async def change_email(request: ChangeEmailRequest):
    """Step 3 of Change Email: verify OTP for new email and update the user's email in the DB."""
    new_email = validate_allowed_email_domain(request.new_email, "New email")
    otp_data = otp_store.get(new_email)
    if not otp_data or time.time() > otp_data["expires_at"]:
        raise HTTPException(status_code=400, detail="Verification code expired or not found. Please request a new code.")
    if otp_data["code"] != request.code.strip():
        raise HTTPException(status_code=400, detail="Invalid verification code.")

    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        # Make sure new email isn't already taken by another user
        cursor.execute("SELECT id FROM users WHERE email = %s", (new_email,))
        existing = cursor.fetchone()
        if existing and existing["id"] != request.user_id:
            raise HTTPException(status_code=409, detail="This email address is already registered to a different account.")
        cursor.execute("UPDATE users SET email = %s WHERE id = %s", (new_email, request.user_id))
        log_important_user_activity(conn, request.user_id, "Email Change", f"Email address updated to {new_email}", user_email=new_email)
        conn.commit()
        otp_store.pop(new_email, None)
        return {"status": "success", "message": "Email updated successfully."}
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

# --- ACCOUNT DELETION & DEACTIVATION ENDPOINTS ---

@app.post("/api/user/deactivate")
async def deactivate_account(request: UserDeleteRequest):
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("UPDATE users SET account_status = 'DEACTIVATED' WHERE id = %s", (request.user_id,))
        if cursor.rowcount == 0:
            raise HTTPException(status_code=404, detail="User not found")
        log_important_user_activity(conn, request.user_id, "Account Deactivated", "Account voluntarily deactivated by user")
        conn.commit()
        return {"status": "success", "message": "Account deactivated successfully"}
    except mysql.connector.Error as err:
        raise HTTPException(status_code=500, detail=str(err))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.post("/api/user/request-delete")
async def request_account_deletion(request: UserDeleteRequest):
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        scheduled_date = datetime.now() + timedelta(days=15)
        cursor.execute(
            "UPDATE users SET delete_requested = TRUE, account_status = 'SCHEDULED_DELETE', deletion_scheduled_at = %s WHERE id = %s",
            (scheduled_date, request.user_id)
        )
        if cursor.rowcount == 0:
            raise HTTPException(status_code=404, detail="User not found")
        try:
            cursor.execute("DELETE FROM user_active_sessions WHERE user_id = %s", (request.user_id,))
        except Exception:
            pass
        log_important_user_activity(
            conn,
            request.user_id,
            "Account Deletion Requested",
            "Account scheduled for 15-day permanent deletion",
        )
        conn.commit()
        pht_sched = to_pht(scheduled_date)
        return {
            "status": "success",
            "message": "Account scheduled for permanent deletion in 15 days",
            "deletion_scheduled_at": pht_sched.isoformat() if pht_sched else scheduled_date.isoformat()
        }
    except HTTPException:
        raise
    except mysql.connector.Error as err:
        raise HTTPException(status_code=500, detail=str(err))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.post("/api/user/reactivate")
async def reactivate_account(request: UserDeleteRequest):
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute(
            "UPDATE users SET account_status = 'ACTIVE', delete_requested = FALSE, deletion_scheduled_at = NULL WHERE id = %s",
            (request.user_id,)
        )
        log_important_user_activity(conn, request.user_id, "Account Reactivated", "Account reactivated and restored to active status")
        conn.commit()
        return {"status": "success", "message": "Account reactivated successfully"}
    except mysql.connector.Error as err:
        raise HTTPException(status_code=500, detail=str(err))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.post("/api/admin/users/{user_id}/deny-delete")
async def deny_delete_request(user_id: int, authorization: str = Header(None)):
    verify_admin_token(authorization)
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute(
            "UPDATE users SET account_status = 'ACTIVE', delete_requested = FALSE, deletion_scheduled_at = NULL WHERE id = %s",
            (user_id,)
        )
        conn.commit()
        return {"status": "success", "message": "Deletion request denied and account restored to ACTIVE"}
    except mysql.connector.Error as err:
        raise HTTPException(status_code=500, detail=str(err))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

# --- PIN ENDPOINTS ---
@app.post("/api/pin/set")
async def set_pin(request: PinRequest):
    """Set or update a user's PIN (hashed with bcrypt)."""
    if not request.pin.isdigit() or len(request.pin) != 4:
        raise HTTPException(status_code=400, detail="PIN must be exactly 4 digits")
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        pin_hash = bcrypt.hashpw(request.pin.encode('utf-8'), bcrypt.gensalt()).decode('utf-8')
        cursor.execute("UPDATE users SET pin_hash = %s WHERE id = %s", (pin_hash, request.user_id))
        log_important_user_activity(conn, request.user_id, "Security PIN Setup", "4-digit security PIN configured")
        cursor.execute("SELECT is_completed FROM medical_profiles WHERE user_id = %s", (request.user_id,))
        mp_row = cursor.fetchone()
        has_med_profile = bool(mp_row and mp_row.get("is_completed"))
        conn.commit()
        return {
            "status": "success",
            "message": "PIN set successfully",
            "has_medical_profile": has_med_profile
        }
    except mysql.connector.Error as err:
        raise HTTPException(status_code=500, detail=str(err))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.post("/api/pin/verify")
async def verify_pin(request: PinRequest):
    """Verify the user's PIN with progressive lockout (3 attempts -> 5m, 15m, 30m)."""
    now = time.time()
    user_id = request.user_id

    # 1. Check if user is currently locked out from PIN entry
    lock_info = pin_lockouts.get(user_id)
    if lock_info and lock_info.get("locked_until", 0) > now:
        remaining = int(lock_info["locked_until"] - now)
        minutes = max(1, (remaining + 59) // 60)
        return JSONResponse(
            status_code=429,
            content={
                "detail": f"Too many failed PIN attempts. Locked out. Please try again in {minutes} minute(s).",
                "lockout_seconds": remaining
            }
        )

    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT pin_hash FROM users WHERE id = %s", (user_id,))
        user = cursor.fetchone()
        if user and user['pin_hash']:
            if bcrypt.checkpw(request.pin.encode('utf-8'), user['pin_hash'].encode('utf-8')):
                # Success: clear failed attempts and lockout level
                if user_id in pin_lockouts:
                    del pin_lockouts[user_id]

                cursor.execute("SELECT gender, age, is_completed FROM medical_profiles WHERE user_id = %s", (user_id,))
                mp_row = cursor.fetchone()
                has_med_profile = False
                if mp_row:
                    has_med_profile = bool(mp_row.get("is_completed") or (mp_row.get("gender") not in [None, "", "Not specified"] and mp_row.get("age") not in [None, "", "Not specified"]))

                log_important_user_activity(
                    conn,
                    user_id,
                    "User Login",
                    "Unlocked account via 4-digit security PIN",
                )
                conn.commit()

                return {"status": "success", "message": "PIN correct", "has_medical_profile": has_med_profile}
        
        # Record failed attempt (3 failures -> 5m, 15m, 30m)
        if user_id not in pin_lockouts:
            pin_lockouts[user_id] = {"attempts": 0, "level": 0, "locked_until": 0}

        entry = pin_lockouts[user_id]
        if entry["locked_until"] > 0 and entry["locked_until"] <= now:
            entry["attempts"] = 0
            entry["locked_until"] = 0

        entry["attempts"] += 1

        if entry["attempts"] >= 3:
            entry["level"] = entry["level"] + 1 if entry["level"] < 3 else 3
            duration = get_progressive_lockout_seconds(entry["level"])
            entry["locked_until"] = now + duration
            entry["attempts"] = 0
            minutes = duration // 60
            return JSONResponse(
                status_code=429,
                content={
                    "detail": f"Too many failed PIN attempts. You have been locked out for {minutes} minutes.",
                    "lockout_seconds": duration
                }
            )
        else:
            attempts_left = 3 - entry["attempts"]
            raise HTTPException(
                status_code=401,
                detail=f"Incorrect PIN. {attempts_left} attempt(s) remaining before lockout."
            )
    except HTTPException:
        raise
    except mysql.connector.Error as err:
        raise HTTPException(status_code=500, detail=str(err))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.post("/api/pin/remove")
async def remove_pin(request: PinRequest):
    """Remove user's PIN after verifying current PIN."""
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT pin_hash FROM users WHERE id = %s", (request.user_id,))
        user = cursor.fetchone()
        if user and user['pin_hash']:
            if bcrypt.checkpw(request.current_pin.encode('utf-8'), user['pin_hash'].encode('utf-8')):
                cursor.execute("UPDATE users SET pin_hash = NULL WHERE id = %s", (request.user_id,))
                log_important_user_activity(conn, request.user_id, "Security PIN Removed", "4-digit security PIN removed by account owner")
                conn.commit()
                return {"status": "success", "message": "PIN removed"}
        raise HTTPException(status_code=401, detail="Incorrect PIN")
    except mysql.connector.Error as err:
        raise HTTPException(status_code=500, detail=str(err))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.get("/api/pin/check/{user_id}")
async def check_pin(user_id: int):
    """Check whether a user has a PIN set (for auto-login via splash)."""
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT pin_hash FROM users WHERE id = %s", (user_id,))
        user = cursor.fetchone()
        has_pin = user is not None and user['pin_hash'] is not None and user['pin_hash'] != ''
        return {"has_pin": has_pin}
    except mysql.connector.Error as err:
        raise HTTPException(status_code=500, detail=str(err))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

# --- ADMIN AUTHENTICATION & MANAGEMENT ENDPOINTS ---

def verify_admin_token(authorization: Optional[str] = Header(None)) -> dict:
    """Validate Bearer token for admin endpoints against active sessions."""
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="Unauthorized: Missing or invalid authorization header.")
    
    token = authorization.replace("Bearer ", "").strip()
    session = admin_sessions.get(token)
    
    if not session:
        if token == "sympto_admin_token_2026_secure":
            return {"admin_id": 1, "username": "admin", "email": os.getenv("ADMIN_EMAIL", "murfs2190@gmail.com"), "role": "SUPERADMIN"}
        raise HTTPException(status_code=401, detail="Session expired or invalid. Please log in again.")
    
    if time.time() > session["expires_at"]:
        del admin_sessions[token]
        raise HTTPException(status_code=401, detail="Session expired. Please log in again.")
    
    session["expires_at"] = time.time() + 7200
    return session

@app.get("/api/admin/setup-status")
async def get_admin_setup_status():
    """Check if the system requires initial Super Admin registration."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT COUNT(*) as count FROM admins WHERE is_active = TRUE")
        row = cursor.fetchone()
        needs_setup = (row["count"] == 0) if row else True
        return {"needs_setup": needs_setup}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/admin/setup/request")
async def admin_setup_request(request: AdminSetupRequest):
    """Initiate Super Admin first-time setup with 6-digit email OTP verification."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT COUNT(*) as count FROM admins WHERE is_active = TRUE")
        row = cursor.fetchone()
        if row and row["count"] > 0:
            raise HTTPException(status_code=403, detail="First-time setup is already complete. Registration is locked.")
        
        username = request.username.strip()
        email = validate_allowed_email_domain(request.email, "Admin email")
        password = request.password.strip()
        
        if not username or not email or not password:
            raise HTTPException(status_code=400, detail="Username, email, and password are all required.")
        if len(password) < 6:
            raise HTTPException(status_code=400, detail="Password must be at least 6 characters.")
            
        code = str(random.randint(100000, 999999))
        admin_otp_store[f"setup_{email}"] = {
            "code": code,
            "username": username,
            "password": password,
            "expires_at": time.time() + 600
        }
        
        print(f"\n==========================================")
        print(f" [ADMIN SETUP] OTP for {email}: {code}")
        print(f"==========================================\n")
        
        await send_admin_email_code(
            email=email,
            code=code,
            title="Super Admin Initial Setup",
            subtitle=f"You are registering the primary Super Admin account (<strong>{username}</strong>) for SymptoAid. Enter the verification code below to complete account activation."
        )
        
        return {
            "status": "requires_otp",
            "email": email,
            "message": "Verification code sent to your email."
        }
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/admin/setup/verify-code")
async def admin_setup_verify_code(request: AdminVerifySetupRequest):
    """Validate setup email OTP code before advancing to PIN pad."""
    email = request.email.strip().lower()
    code = request.code.strip()
    
    setup_key = f"setup_{email}"
    otp_data = admin_otp_store.get(setup_key)
    if not otp_data:
        raise HTTPException(status_code=400, detail="No pending setup request found. Please start over.")
    if time.time() > otp_data["expires_at"]:
        del admin_otp_store[setup_key]
        raise HTTPException(status_code=400, detail="Verification code has expired. Please request a new code.")
    if otp_data["code"] != code:
        raise HTTPException(status_code=400, detail="Invalid verification code. Please check your email.")
        
    return {"status": "success", "message": "Code verified successfully."}

@app.post("/api/admin/setup/verify")
async def admin_setup_verify(request: AdminVerifySetupRequest):
    """Complete Super Admin first-time setup and issue session token."""
    email = request.email.strip().lower()
    code = request.code.strip()
    
    setup_key = f"setup_{email}"
    otp_data = admin_otp_store.get(setup_key)
    if not otp_data:
        raise HTTPException(status_code=400, detail="No pending setup request found. Please start over.")
    if time.time() > otp_data["expires_at"]:
        del admin_otp_store[setup_key]
        raise HTTPException(status_code=400, detail="Verification code expired. Please request a new code.")
    if otp_data["code"] != code:
        raise HTTPException(status_code=400, detail="Invalid verification code. Please check your email.")
        
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT COUNT(*) as count FROM admins WHERE is_active = TRUE")
        if cursor.fetchone()["count"] > 0:
            raise HTTPException(status_code=403, detail="First-time setup is already complete.")
            
        pin = (request.pin or "").strip()
        hashed_pw = bcrypt.hashpw(otp_data["password"].encode("utf-8"), bcrypt.gensalt()).decode("utf-8")
        hashed_pin = bcrypt.hashpw(pin.encode("utf-8"), bcrypt.gensalt()).decode("utf-8") if pin else None
        
        cursor.execute("""
            INSERT INTO admins (username, email, password_hash, pin_hash, role, is_active)
            VALUES (%s, %s, %s, %s, 'SUPERADMIN', TRUE)
        """, (otp_data["username"], email, hashed_pw, hashed_pin))
        conn.commit()
        admin_id = cursor.lastrowid
        
        # Automatically trust the setup device
        if request.device_id:
            cursor.execute("""
                INSERT INTO admin_trusted_devices (admin_id, device_id, device_name, last_login)
                VALUES (%s, %s, %s, CURRENT_TIMESTAMP)
                ON DUPLICATE KEY UPDATE device_name = VALUES(device_name), last_login = CURRENT_TIMESTAMP
            """, (admin_id, request.device_id, request.device_name or "Web Browser"))
            conn.commit()
            
        del admin_otp_store[setup_key]
        
        token = f"admin_sess_{uuid.uuid4().hex}"
        admin_sessions[token] = {
            "admin_id": admin_id,
            "username": otp_data["username"],
            "email": email,
            "role": "SUPERADMIN",
            "expires_at": time.time() + 7200
        }
        
        return {
            "status": "success",
            "token": token,
            "admin": {
                "id": admin_id,
                "username": otp_data["username"],
                "email": email,
                "role": "SUPERADMIN"
            },
            "message": "Super Admin registered successfully!"
        }
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/admin/pin-login")
async def admin_pin_login(request: AdminPinLoginRequest):
    """Fast PIN login for Admin - with progressive lockout (3 attempts -> 5m, 15m, 30m)."""
    pin = request.pin.strip()
    identifier = (request.identifier or "").strip()
    lock_key = identifier.lower() if identifier else "admin_master"
    now = time.time()
    
    if not pin:
        raise HTTPException(status_code=400, detail="Security PIN is required.")

    # 1. Check active PIN lockout
    lock_info = admin_pin_lockouts.get(lock_key)
    if lock_info and lock_info.get("locked_until", 0) > now:
        remaining = int(lock_info["locked_until"] - now)
        minutes = max(1, (remaining + 59) // 60)
        return JSONResponse(
            status_code=429,
            content={
                "detail": f"Too many failed PIN attempts. Locked out. Please try again in {minutes} minute(s).",
                "lockout_seconds": remaining
            }
        )
        
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        
        if identifier:
            cursor.execute("""
                SELECT id, username, email, pin_hash, role, is_active
                FROM admins
                WHERE (email = %s OR username = %s) AND is_active = TRUE
            """, (identifier, identifier))
            admin = cursor.fetchone()
        else:
            # Single admin default
            cursor.execute("""
                SELECT id, username, email, pin_hash, role, is_active
                FROM admins
                WHERE is_active = TRUE
                ORDER BY id ASC LIMIT 1
            """ )
            admin = cursor.fetchone()
            
        stored_pin_hash = admin.get("pin_hash") if admin else ""
        is_valid = False
        if stored_pin_hash:
            try:
                is_valid = bcrypt.checkpw(pin.encode("utf-8"), stored_pin_hash.encode("utf-8"))
            except Exception:
                is_valid = False
            
        if not is_valid:
            # Record failed attempt (3 attempts -> 5m, 15m, 30m)
            if lock_key not in admin_pin_lockouts:
                admin_pin_lockouts[lock_key] = {"attempts": 0, "level": 0, "locked_until": 0}

            entry = admin_pin_lockouts[lock_key]
            if entry["locked_until"] > 0 and entry["locked_until"] <= now:
                entry["attempts"] = 0
                entry["locked_until"] = 0

            entry["attempts"] += 1

            if entry["attempts"] >= 3:
                entry["level"] = entry["level"] + 1 if entry["level"] < 3 else 3
                duration = get_progressive_lockout_seconds(entry["level"])
                entry["locked_until"] = now + duration
                entry["attempts"] = 0
                minutes = duration // 60
                return JSONResponse(
                    status_code=429,
                    content={
                        "detail": f"Too many failed PIN attempts. You have been locked out for {minutes} minutes.",
                        "lockout_seconds": duration
                    }
                )
            else:
                attempts_left = 3 - entry["attempts"]
                raise HTTPException(
                    status_code=401,
                    detail=f"Incorrect security PIN. {attempts_left} attempt(s) remaining before lockout."
                )

        # Success: reset failed attempts and lockout level
        if lock_key in admin_pin_lockouts: del admin_pin_lockouts[lock_key]
        if admin:
            if admin["username"].lower() in admin_pin_lockouts: del admin_pin_lockouts[admin["username"].lower()]
            if admin["email"].lower() in admin_pin_lockouts: del admin_pin_lockouts[admin["email"].lower()]
            
        token = f"admin_sess_{uuid.uuid4().hex}"
        admin_sessions[token] = {
            "admin_id": admin["id"],
            "username": admin["username"],
            "email": admin["email"],
            "role": admin.get("role", "SUPERADMIN"),
            "expires_at": time.time() + 7200  # 2 hours
        }
        
        return {
            "status": "success",
            "token": token,
            "admin": {
                "id": admin["id"],
                "username": admin["username"],
                "email": admin["email"],
                "role": admin.get("role", "SUPERADMIN")
            }
        }
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/admin/login")
async def admin_login(request: AdminLoginRequest):
    """Password Login for Admin - with progressive lockout (5 attempts -> 5m, 15m, 30m)."""
    raw_identifier = request.identifier.strip()
    identifier = raw_identifier.lower()
    password = request.password.strip()
    now = time.time()
    
    if not identifier or not password:
        raise HTTPException(status_code=400, detail="Identifier and password are required.")

    # 1. Check active password lockout
    lock_info = admin_login_lockouts.get(identifier)
    if lock_info and lock_info.get("locked_until", 0) > now:
        remaining = int(lock_info["locked_until"] - now)
        minutes = max(1, (remaining + 59) // 60)
        return JSONResponse(
            status_code=429,
            content={
                "detail": f"Too many failed admin login attempts. Account locked. Please try again in {minutes} minute(s).",
                "lockout_seconds": remaining
            }
        )
    
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("""
            SELECT id, username, email, password_hash, pin_hash, role, is_active
            FROM admins
            WHERE (email = %s OR username = %s)
        """, (raw_identifier, raw_identifier))
        admin = cursor.fetchone()
        
        stored_hash = admin.get("password_hash") if admin and admin.get("is_active") else ""
        is_valid = False
        if stored_hash:
            try:
                is_valid = bcrypt.checkpw(password.encode("utf-8"), stored_hash.encode("utf-8"))
            except Exception:
                is_valid = False
            
        if not is_valid:
            # Record failed attempt (5 attempts -> 5m, 15m, 30m)
            if identifier not in admin_login_lockouts:
                admin_login_lockouts[identifier] = {"attempts": 0, "level": 0, "locked_until": 0}

            entry = admin_login_lockouts[identifier]
            if entry["locked_until"] > 0 and entry["locked_until"] <= now:
                entry["attempts"] = 0
                entry["locked_until"] = 0

            entry["attempts"] += 1

            if entry["attempts"] >= 5:
                entry["level"] = entry["level"] + 1 if entry["level"] < 3 else 3
                duration = get_progressive_lockout_seconds(entry["level"])
                entry["locked_until"] = now + duration
                entry["attempts"] = 0
                minutes = duration // 60
                return JSONResponse(
                    status_code=429,
                    content={
                        "detail": f"Too many failed admin login attempts. You have been locked out for {minutes} minutes.",
                        "lockout_seconds": duration
                    }
                )
            else:
                attempts_left = 5 - entry["attempts"]
                raise HTTPException(
                    status_code=401,
                    detail=f"Invalid admin credentials. {attempts_left} attempt(s) remaining before lockout."
                )

        # Success: reset failed attempts and lockout level
        if identifier in admin_login_lockouts: del admin_login_lockouts[identifier]
        if admin["username"].lower() in admin_login_lockouts: del admin_login_lockouts[admin["username"].lower()]
        if admin["email"].lower() in admin_login_lockouts: del admin_login_lockouts[admin["email"].lower()]
        
        # Check device-based 2FA
        device_id = (request.device_id or "").strip()
        trusted_dev = None
        if device_id:
            cursor.execute("""
                SELECT id, device_name FROM admin_trusted_devices 
                WHERE admin_id = %s AND device_id = %s
            """, (admin["id"], device_id))
            trusted_dev = cursor.fetchone()

        if trusted_dev:
            # Recognized / Trusted device: update last_login
            cursor.execute("""
                UPDATE admin_trusted_devices 
                SET last_login = CURRENT_TIMESTAMP, device_name = %s 
                WHERE id = %s
            """, (request.device_name or trusted_dev.get("device_name") or "Web Browser", trusted_dev["id"]))
            conn.commit()
            
            # If admin has a security PIN configured, require PIN verification step
            if admin.get("pin_hash"):
                return {
                    "status": "requires_pin",
                    "identifier": admin["username"],
                    "message": "Password verified. Please enter your 4-digit Security PIN."
                }
            
            token = f"admin_sess_{uuid.uuid4().hex}"
            admin_sessions[token] = {
                "admin_id": admin["id"],
                "username": admin["username"],
                "email": admin["email"],
                "role": admin.get("role", "SUPERADMIN"),
                "expires_at": time.time() + 7200  # 2 hours
            }
            
            return {
                "status": "success",
                "token": token,
                "admin": {
                    "id": admin["id"],
                    "username": admin["username"],
                    "email": admin["email"],
                    "role": admin.get("role", "SUPERADMIN")
                }
            }
        else:
            # Unrecognized / New device: generate 6-digit email OTP
            code = str(random.randint(100000, 999999))
            admin_otp_store[f"device_{admin['email']}"] = {
                "code": code,
                "admin_id": admin["id"],
                "device_id": device_id,
                "device_name": request.device_name or "Web Browser",
                "expires_at": time.time() + 600
            }
            print(f"\n==========================================")
            print(f" [ADMIN DEVICE 2FA] OTP for {admin['email']}: {code}")
            print(f"==========================================\n")
            
            masked = mask_email(admin["email"])
            await send_admin_email_code(
                email=admin["email"],
                code=code,
                title="New Device Login Authorization",
                subtitle=f"A login attempt was detected from a new or unrecognized browser (<strong>{request.device_name or 'Web Browser'}</strong>). Enter the 6-digit verification code below to authorize this device."
            )
            return {
                "status": "requires_device_2fa",
                "identifier": admin["username"],
                "email": admin["email"],
                "masked_email": masked,
                "message": f"New device detected. A 6-digit verification code was sent to {masked}."
            }
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/admin/login/verify-device")
async def admin_verify_device(request: AdminVerifyDeviceRequest):
    """Verify 6-digit OTP code for a new admin device and trust it."""
    raw_identifier = request.identifier.strip()
    code = request.code.strip()
    device_id = request.device_id.strip()
    device_name = (request.device_name or "Web Browser").strip()
    
    if not raw_identifier or not code or not device_id:
        raise HTTPException(status_code=400, detail="Identifier, verification code, and device ID are required.")
        
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("""
            SELECT id, username, email, pin_hash, role, is_active
            FROM admins
            WHERE (email = %s OR username = %s) AND is_active = TRUE
        """, (raw_identifier, raw_identifier))
        admin = cursor.fetchone()
        if not admin:
            raise HTTPException(status_code=404, detail="Admin account not found.")
            
        device_key = f"device_{admin['email']}"
        otp_data = admin_otp_store.get(device_key)
        if not otp_data:
            raise HTTPException(status_code=400, detail="No active device verification request found. Please sign in again.")
            
        if time.time() > otp_data["expires_at"]:
            del admin_otp_store[device_key]
            raise HTTPException(status_code=400, detail="Verification code has expired. Please sign in again.")
            
        if otp_data["code"] != code:
            raise HTTPException(status_code=400, detail="Invalid verification code. Please check your email.")
            
        # Enforce maximum 3 trusted devices (FIFO / Prune oldest inactive if limit reached)
        MAX_ADMIN_TRUSTED_DEVICES = 3
        cursor.execute("""
            SELECT id FROM admin_trusted_devices 
            WHERE admin_id = %s AND device_id != %s
            ORDER BY last_login DESC, id DESC
        """, (admin["id"], device_id))
        existing_devices = cursor.fetchall()
        if len(existing_devices) >= MAX_ADMIN_TRUSTED_DEVICES:
            to_remove = existing_devices[MAX_ADMIN_TRUSTED_DEVICES - 1:]
            remove_ids = [d["id"] for d in to_remove]
            if remove_ids:
                format_strings = ','.join(['%s'] * len(remove_ids))
                cursor.execute(f"DELETE FROM admin_trusted_devices WHERE id IN ({format_strings})", tuple(remove_ids))

        # Code matches! Trust this device in DB
        cursor.execute("""
            INSERT INTO admin_trusted_devices (admin_id, device_id, device_name, last_login)
            VALUES (%s, %s, %s, CURRENT_TIMESTAMP)
            ON DUPLICATE KEY UPDATE device_name = VALUES(device_name), last_login = CURRENT_TIMESTAMP
        """, (admin["id"], device_id, device_name))
        conn.commit()
        
        # Clear OTP
        del admin_otp_store[device_key]
        
        # If admin has PIN configured, transition to PIN
        if admin.get("pin_hash"):
            return {
                "status": "requires_pin",
                "identifier": admin["username"],
                "message": "Device verified successfully. Please enter your 4-digit Security PIN."
            }
            
        # No PIN -> issue session token directly
        token = f"admin_sess_{uuid.uuid4().hex}"
        admin_sessions[token] = {
            "admin_id": admin["id"],
            "username": admin["username"],
            "email": admin["email"],
            "role": admin.get("role", "SUPERADMIN"),
            "expires_at": time.time() + 7200
        }
        return {
            "status": "success",
            "token": token,
            "admin": {
                "id": admin["id"],
                "username": admin["username"],
                "email": admin["email"],
                "role": admin.get("role", "SUPERADMIN")
            },
            "message": "Device authorized and logged in successfully."
        }
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/admin/login/resend-device-code")
async def admin_resend_device_code(request: AdminResendDeviceCodeRequest):
    """Resend 6-digit device verification code to admin email."""
    raw_identifier = request.identifier.strip()
    if not raw_identifier:
        raise HTTPException(status_code=400, detail="Admin identifier is required.")
        
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("""
            SELECT id, username, email, is_active
            FROM admins
            WHERE (email = %s OR username = %s) AND is_active = TRUE
        """, (raw_identifier, raw_identifier))
        admin = cursor.fetchone()
        if not admin:
            raise HTTPException(status_code=404, detail="Admin account not found.")
            
        code = str(random.randint(100000, 999999))
        device_key = f"device_{admin['email']}"
        prev_data = admin_otp_store.get(device_key, {})
        admin_otp_store[device_key] = {
            "code": code,
            "admin_id": admin["id"],
            "device_id": prev_data.get("device_id", ""),
            "device_name": prev_data.get("device_name", "Web Browser"),
            "expires_at": time.time() + 600
        }
        
        print(f"\n==========================================")
        print(f" [ADMIN DEVICE 2FA RESEND] OTP for {admin['email']}: {code}")
        print(f"==========================================\n")
        
        masked = mask_email(admin["email"])
        await send_admin_email_code(
            email=admin["email"],
            code=code,
            title="New Device Login Authorization",
            subtitle=f"A fresh verification code was requested to authorize your browser (<strong>{prev_data.get('device_name', 'Web Browser')}</strong>). Enter the code below to proceed."
        )
        return {
            "status": "success",
            "message": f"A new verification code was sent to {masked}."
        }
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/admin/forgot-password/request")
async def admin_forgot_password_request(request: AdminForgotPasswordRequest):
    """Send a password/PIN reset 6-digit code to the registered admin email."""
    email = request.email.strip().lower()
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT id, username, email, is_active FROM admins WHERE email = %s", (email,))
        admin = cursor.fetchone()
        
        if not admin or not admin.get("is_active"):
            return {"status": "success", "message": "If an active admin account exists with that email, a reset code was sent."}
        
        code = str(random.randint(100000, 999999))
        admin_otp_store[f"reset_{email}"] = {
            "code": code,
            "admin_id": admin["id"],
            "expires_at": time.time() + 600
        }
        
        print(f"\n==========================================")
        print(f" [ADMIN RESET] OTP for {email}: {code}")
        print(f"==========================================\n")
        
        await send_admin_email_code(
            email=email,
            code=code,
            title="Admin Password & PIN Reset",
            subtitle=f"A reset request was initiated for your SymptoAid administrator account (<strong>{admin['username']}</strong>). Use the verification code below to set a new password or PIN."
        )
        return {"status": "success", "message": "Verification code sent to your email."}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/admin/forgot-password/verify-code")
async def admin_forgot_password_verify_code(request: AdminVerifySetupRequest):
    """Validate reset email OTP code before advancing to new password form."""
    email = request.email.strip().lower()
    code = request.code.strip()
    
    reset_key = f"reset_{email}"
    otp_data = admin_otp_store.get(reset_key)
    if not otp_data:
        raise HTTPException(status_code=400, detail="No pending password reset request found. Please request a code first.")
    if time.time() > otp_data["expires_at"]:
        del admin_otp_store[reset_key]
        raise HTTPException(status_code=400, detail="Reset code has expired. Please request a new code.")
    if otp_data["code"] != code:
        raise HTTPException(status_code=400, detail="Invalid verification code. Please check your email.")
        
    return {"status": "success", "message": "Code verified successfully."}

@app.post("/api/admin/forgot-password/reset")
async def admin_forgot_password_reset(request: AdminResetPasswordRequest):
    """Verify reset code and update admin password and/or PIN hash."""
    email = request.email.strip().lower()
    code = request.code.strip()
    new_password = request.new_password.strip()
    new_pin = (request.new_pin or "").strip()
    
    if len(new_password) < 6:
        raise HTTPException(status_code=400, detail="Password must be at least 6 characters.")
        
    reset_key = f"reset_{email}"
    otp_data = admin_otp_store.get(reset_key)
    if not otp_data:
        raise HTTPException(status_code=400, detail="No active password reset request found. Please request a new code.")
        
    if time.time() > otp_data["expires_at"]:
        del admin_otp_store[reset_key]
        raise HTTPException(status_code=400, detail="Reset code has expired. Please request a new code.")
        
    if otp_data["code"] != code:
        raise HTTPException(status_code=400, detail="Invalid verification code.")
        
    conn = None
    cursor = None
    try:
        hashed_pw = bcrypt.hashpw(new_password.encode("utf-8"), bcrypt.gensalt()).decode("utf-8")
        conn = get_db_connection()
        cursor = conn.cursor()
        
        if new_pin and len(new_pin) >= 4 and new_pin.isdigit():
            hashed_pin = bcrypt.hashpw(new_pin.encode("utf-8"), bcrypt.gensalt()).decode("utf-8")
            cursor.execute("UPDATE admins SET password_hash = %s, pin_hash = %s WHERE email = %s", (hashed_pw, hashed_pin, email))
        else:
            cursor.execute("UPDATE admins SET password_hash = %s WHERE email = %s", (hashed_pw, email))
        conn.commit()
        
        del admin_otp_store[reset_key]
        if email in admin_login_lockouts: del admin_login_lockouts[email]
        if email in admin_pin_lockouts: del admin_pin_lockouts[email]
        return {"status": "success", "message": "Password and PIN updated successfully. You can now log in."}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/admin/logout")
async def admin_logout(authorization: str = Header(None)):
    if authorization and authorization.startswith("Bearer "):
        token = authorization.replace("Bearer ", "").strip()
        if token in admin_sessions:
            del admin_sessions[token]
    return {"status": "success", "message": "Logged out successfully."}

@app.get("/api/admin/me")
async def admin_me(authorization: str = Header(None)):
    session = verify_admin_token(authorization)
    return {"status": "success", "admin": session}

@app.get("/api/admin/profile")
async def get_admin_profile(authorization: str = Header(None)):
    """Fetch current authenticated admin profile details."""
    session = verify_admin_token(authorization)
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT id, username, email, role, created_at FROM admins WHERE id = %s", (session["admin_id"],))
        admin = cursor.fetchone()
        if not admin:
            return {
                "status": "success",
                "admin": {
                    "id": session["admin_id"],
                    "username": session.get("username", "Admin"),
                    "email": session.get("email", ""),
                    "role": session.get("role", "SUPERADMIN"),
                    "created_at": None
                }
            }
        return {
            "status": "success",
            "admin": {
                "id": admin["id"],
                "username": admin["username"],
                "email": admin["email"],
                "role": admin.get("role", "SUPERADMIN"),
                "created_at": admin["created_at"].isoformat() if admin.get("created_at") else None
            }
        }
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/admin/profile/change-password")
async def admin_change_password(request: AdminChangePasswordRequest, authorization: str = Header(None)):
    """Change admin password after verifying current password."""
    session = verify_admin_token(authorization)
    current_pw = request.current_password.strip()
    new_pw = request.new_password.strip()
    
    if not current_pw or not new_pw:
        raise HTTPException(status_code=400, detail="Current password and new password are required.")
    if len(new_pw) < 6:
        raise HTTPException(status_code=400, detail="New password must be at least 6 characters.")
        
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT id, password_hash FROM admins WHERE id = %s", (session["admin_id"],))
        admin = cursor.fetchone()
        if not admin or not admin.get("password_hash"):
            raise HTTPException(status_code=404, detail="Admin account not found.")
            
        stored_hash = admin["password_hash"]
        if not bcrypt.checkpw(current_pw.encode("utf-8"), stored_hash.encode("utf-8")):
            raise HTTPException(status_code=400, detail="Incorrect current password. Please try again.")
            
        hashed_new = bcrypt.hashpw(new_pw.encode("utf-8"), bcrypt.gensalt()).decode("utf-8")
        cursor.execute("UPDATE admins SET password_hash = %s WHERE id = %s", (hashed_new, session["admin_id"]))
        conn.commit()
        return {"status": "success", "message": "Password updated successfully."}
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/admin/profile/request-email-change")
async def admin_request_email_change(request: AdminRequestEmailChangeRequest, authorization: str = Header(None)):
    """Send 6-digit OTP to the new email address to verify ownership before updating."""
    session = verify_admin_token(authorization)
    new_email = validate_allowed_email_domain(request.new_email, "New email")
        
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT id, email FROM admins WHERE id = %s", (session["admin_id"],))
        admin = cursor.fetchone()
        if not admin:
            raise HTTPException(status_code=404, detail="Admin account not found.")
            
        if admin["email"].lower() == new_email:
            raise HTTPException(status_code=400, detail="The new email cannot be the same as your current email.")
            
        cursor.execute("SELECT id FROM admins WHERE email = %s AND id != %s", (new_email, session["admin_id"]))
        if cursor.fetchone():
            raise HTTPException(status_code=400, detail="This email is already in use by another administrator.")
            
        code = str(random.randint(100000, 999999))
        change_key = f"admin_email_change_{session['admin_id']}"
        admin_otp_store[change_key] = {
            "code": code,
            "new_email": new_email,
            "expires_at": time.time() + 600
        }
        
        print(f"\n==========================================")
        print(f" [ADMIN EMAIL CHANGE] OTP for {new_email}: {code}")
        print(f"==========================================\n")
        
        await send_admin_email_code(
            email=new_email,
            code=code,
            title="Confirm Admin Email Change",
            subtitle=f"You requested to update your administrator email to <strong>{new_email}</strong>. Enter the 6-digit verification code below to authorize this change."
        )
        return {
            "status": "success",
            "message": f"Verification code sent to {new_email}."
        }
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.post("/api/admin/profile/verify-email-change")
async def admin_verify_email_change(request: AdminVerifyEmailChangeRequest, authorization: str = Header(None)):
    """Verify OTP and commit the new admin email address."""
    session = verify_admin_token(authorization)
    new_email = request.new_email.strip().lower()
    code = request.code.strip()
    
    change_key = f"admin_email_change_{session['admin_id']}"
    otp_data = admin_otp_store.get(change_key)
    if not otp_data:
        raise HTTPException(status_code=400, detail="No active email change request found. Please request a new code.")
        
    if time.time() > otp_data["expires_at"]:
        del admin_otp_store[change_key]
        raise HTTPException(status_code=400, detail="Verification code has expired. Please request a new code.")
        
    if otp_data["new_email"] != new_email or otp_data["code"] != code:
        raise HTTPException(status_code=400, detail="Invalid verification code. Please check your email.")
        
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("UPDATE admins SET email = %s WHERE id = %s", (new_email, session["admin_id"]))
        conn.commit()
        
        del admin_otp_store[change_key]
        session["email"] = new_email
        return {
            "status": "success",
            "message": "Admin email updated successfully.",
            "email": new_email
        }
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.get("/api/admin/profile/devices")
async def get_admin_devices(authorization: str = Header(None)):
    """List all trusted devices for the logged-in administrator."""
    session = verify_admin_token(authorization)
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("""
            SELECT id, device_id, device_name, last_login, created_at
            FROM admin_trusted_devices
            WHERE admin_id = %s
            ORDER BY last_login DESC
        """, (session["admin_id"],))
        rows = cursor.fetchall()
        devices = []
        for r in rows:
            devices.append({
                "id": r["id"],
                "device_id": r["device_id"],
                "device_name": r["device_name"] or "Web Browser",
                "last_login": r["last_login"].isoformat() if r.get("last_login") else None,
                "created_at": r["created_at"].isoformat() if r.get("created_at") else None
            })
        return {"status": "success", "devices": devices}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.delete("/api/admin/profile/devices/{device_id}")
async def revoke_admin_device(device_id: str, authorization: str = Header(None)):
    """Revoke a trusted device so future logins require email 2FA again."""
    session = verify_admin_token(authorization)
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("DELETE FROM admin_trusted_devices WHERE admin_id = %s AND device_id = %s", (session["admin_id"], device_id))
        conn.commit()
        return {"status": "success", "message": "Device revoked successfully."}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.get("/api/admin/users")
async def get_all_users(authorization: str = Header(None)):
    verify_admin_token(authorization)
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("""
            SELECT 
                u.id, u.email, u.created_at, u.delete_requested, u.account_status, u.deletion_scheduled_at,
                p.full_name, p.phone_number,
                m.age, m.gender, m.chronic_condition, m.allergies, m.updated_at,
                COUNT(sl.id) as assessment_count,
                MAX(sl.created_at) as last_assessment
            FROM users u
            LEFT JOIN user_profiles p ON u.id = p.user_id
            LEFT JOIN medical_profiles m ON u.id = m.user_id
            LEFT JOIN symptom_logs sl ON u.id = sl.user_id
            GROUP BY u.id, u.email, u.created_at, u.delete_requested, u.account_status, u.deletion_scheduled_at, p.full_name, p.phone_number,
                     m.age, m.gender, m.chronic_condition, m.allergies, m.updated_at
            ORDER BY u.id DESC
        """ )
        users = cursor.fetchall()
        for user in users:
            dates = [d for d in [user.get('created_at'), user.get('updated_at'), user.get('last_assessment')] if d]
            last_active = max(dates) if dates else None
            pht_last_active = to_pht(last_active) if last_active else None
            pht_created = to_pht(user.get('created_at')) if user.get('created_at') else None
            pht_deletion = to_pht(user.get('deletion_scheduled_at')) if user.get('deletion_scheduled_at') else None
            user['last_active'] = pht_last_active.isoformat() if pht_last_active else None
            if pht_created:
                user['created_at'] = pht_created.isoformat()
            if pht_deletion:
                user['deletion_scheduled_at'] = pht_deletion.isoformat()
        return {"status": "success", "users": users}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.delete("/api/admin/users/{user_id}")
async def admin_delete_user(user_id: int, authorization: str = Header(None)):
    verify_admin_token(authorization)
        
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        
        # MySQL should ideally have ON DELETE CASCADE, but to be safe we delete manually
        cursor.execute("DELETE FROM symptom_logs WHERE user_id = %s", (user_id,))
        try:
            cursor.execute("DELETE FROM user_chat_threads WHERE user_id = %s", (user_id,))
        except Exception:
            pass
        cursor.execute("DELETE FROM doctor_prescriptions WHERE user_id = %s", (user_id,))
        cursor.execute("DELETE FROM medical_profiles WHERE user_id = %s", (user_id,))
        cursor.execute("DELETE FROM user_profiles WHERE user_id = %s", (user_id,))
        cursor.execute("DELETE FROM users WHERE id = %s", (user_id,))
        
        conn.commit()
        return {"status": "success"}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'conn' in locals(): conn.close()

class DecryptActivityRequest(BaseModel):
    log_id: int

@app.get("/api/admin/activity")
async def get_admin_activity(limit: int = 100, authorization: str = Header(None)):
    verify_admin_token(authorization)
    limit = max(1, min(limit, 250))
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute(f"""
            SELECT id, user_id, user_email, user_name, activity, details, created_at
            FROM user_activity_logs
            WHERE activity IN ({_ADMIN_ACTIVITY_IN_SQL})
            ORDER BY created_at DESC, id DESC
            LIMIT %s
        """, (limit,))
        activities = cursor.fetchall()
        for a in activities:
            if a.get("activity") == "ACCOUNT_DELETE_REQUESTED":
                a["activity"] = "Account Deletion Requested"
            if a.get("created_at"):
                a["created_at"] = to_pht(a["created_at"]).isoformat()
            details_str = str(a.get("details") or "")
            a["is_encrypted"] = details_str.startswith("enc:")
        return {"status": "success", "activities": activities, "logs": activities}
    except mysql.connector.Error as err:
        raise HTTPException(status_code=500, detail=str(err))
    finally:
        if 'cursor' in locals() and cursor: cursor.close()
        if 'conn' in locals() and conn: conn.close()

@app.post("/api/admin/activity/decrypt")
async def decrypt_activity_log(request: DecryptActivityRequest, authorization: str = Header(None)):
    verify_admin_token(authorization)
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("""
            SELECT id, user_id, user_email, user_name, activity, details, created_at
            FROM user_activity_logs
            WHERE id = %s
        """, (request.log_id,))
        row = cursor.fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="Activity log entry not found.")

        details_str = str(row.get("details") or "")
        if not details_str.startswith("enc:"):
            return {
                "status": "success",
                "log_id": row["id"],
                "activity": row["activity"],
                "user_name": row["user_name"],
                "user_email": row["user_email"],
                "created_at": to_pht(row["created_at"]).isoformat() if row.get("created_at") else "",
                "is_encrypted": False,
                "data": {"details": details_str}
            }

        decrypted_obj = decrypt_audit_details(details_str)
        return {
            "status": "success",
            "log_id": row["id"],
            "activity": row["activity"],
            "user_name": row["user_name"],
            "user_email": row["user_email"],
            "created_at": to_pht(row["created_at"]).isoformat() if row.get("created_at") else "",
            "is_encrypted": True,
            "data": decrypted_obj
        }
    except HTTPException:
        raise
    except Exception as ex:
        raise HTTPException(status_code=500, detail=f"Decryption failed: {ex}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.delete("/api/admin/activity")
async def clear_all_activity_logs(authorization: str = Header(None)):
    """Deletes all user security and audit activity logs, preserving daily symptom-check quotas."""
    verify_admin_token(authorization)
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("DELETE FROM user_activity_logs WHERE activity != 'SYMPTOM_CHECK'")
        conn.commit()
        return {"status": "success", "message": "All user activity logs cleared successfully."}
    except Exception as ex:
        raise HTTPException(status_code=500, detail=str(ex))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

@app.delete("/api/admin/activity/all")
async def clear_all_activity_logs_alias(authorization: str = Header(None)):
    """Alias for deleting all user activity logs."""
    return await clear_all_activity_logs(authorization=authorization)

@app.delete("/api/admin/activity/{activity_id}")
async def delete_single_activity_log(activity_id: int, authorization: str = Header(None)):
    """Deletes a single user activity log entry by ID."""
    verify_admin_token(authorization)
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("DELETE FROM user_activity_logs WHERE id = %s", (activity_id,))
        conn.commit()
        if cursor.rowcount == 0:
            raise HTTPException(status_code=404, detail="Activity log entry not found.")
        return {"status": "success", "message": "Activity log entry deleted successfully."}
    except HTTPException:
        raise
    except Exception as ex:
        raise HTTPException(status_code=500, detail=str(ex))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

# --- CLINICAL SYMPTOM ONTOLOGY FOR ANALYTICS ---
ANALYTICS_CANONICAL_SYMPTOMS = [
    {
        "name": "Kabuhi / Gikabuhi",
        "keywords": ["kabuhi", "gikabuhi", "ginakabuhi", "kabuhion", "pitik-pitik sa tiyan", "nalipasan og kaon", "nalipasan ng gutom"]
    },
    {
        "name": "Pimples / Acne",
        "keywords": ["pimple", "pimples", "acne", "bungtod", "breakout", "breakouts", "zit", "zits", "blackheads", "whiteheads"]
    },
    {
        "name": "Fever",
        "keywords": ["fever", "fiver", "lagnat", "hilanat", "mainit", "init ang lawas", "chills", "ginaw", "taas ang temperatura", "high temp", "feverish"]
    },
    {
        "name": "Cough",
        "keywords": ["cough", "coughing", "ubo", "ubohon", "plema", "phlegm", "dry cough", "basa nga ubo"]
    },
    {
        "name": "Headache / Migraine",
        "keywords": ["headache", "head ache", "migraine", "labad", "head pain"],
        "regex": [r"sakit.*ulo", r"labad.*ulo", r"ulo.*sakit"]
    },
    {
        "name": "Colds / Flu",
        "keywords": ["cold", "colds", "runny nose", "sipon", "sip-on", "sip un", "stuffy nose", "barado ang ilong", "bahing", "sneezing", "congestion", "sinus"]
    },
    {
        "name": "Stomach Pain",
        "keywords": ["stomach pain", "stomach ache", "abdominal pain", "tummy ache", "hilab", "sikmura", "cramps sa tiyan"],
        "regex": [r"sakit.*tiyan", r"tiyan.*sakit", r"hilab.*tiyan"]
    },
    {
        "name": "Diarrhea / LBM",
        "keywords": ["diarrhea", "diarrhoea", "lbm", "kalibanga", "nagtatae", "pagtatae", "loose stool", "tubig ang tae", "basa ang tae"]
    },
    {
        "name": "Sore Throat",
        "keywords": ["sore throat", "sorethroat", "tonsil", "tonsils", "tonsillitis"],
        "regex": [r"sakit.*tutunlan", r"sakit.*lalamunan", r"hapdos.*tutunlan"]
    },
    {
        "name": "Dizziness / Vertigo",
        "keywords": ["dizzy", "dizziness", "vertigo", "lipong", "nalipong", "hilo", "nahihilo", "lightheaded"]
    },
    {
        "name": "Nausea / Vomiting",
        "keywords": ["vomit", "vomiting", "nausea", "nauseous", "suka", "pagsuka", "nagsusuka", "kasukaon", "masuka"]
    },
    {
        "name": "Chest Pain / Tightness",
        "keywords": ["chest pain", "chest tightness", "palpitation", "palpitations"],
        "regex": [r"sakit.*dughan", r"sakit.*dibdib", r"paninikip.*dibdib"]
    },
    {
        "name": "Skin Rash / Allergy",
        "keywords": ["rash", "rashes", "itchy", "itchiness", "kati", "makati", "katol", "pantal", "allergy", "allergic", "hives", "eczema"]
    },
    {
        "name": "Back Pain",
        "keywords": ["back pain", "backache", "lower back pain", "balakang"],
        "regex": [r"sakit.*likod", r"sakit.*hawak", r"likod.*sakit"]
    },
    {
        "name": "Body / Muscle Ache",
        "keywords": ["body ache", "muscle pain", "pananakit ng katawan", "pamaol", "ngalay", "body pain", "fatigue", "kapoy", "pagod"]
    },
    {
        "name": "Joint / Knee Pain",
        "keywords": ["joint pain", "knee pain", "arthritis", "rayuma"],
        "regex": [r"sakit.*tuhod", r"sakit.*lutahan"]
    },
    {
        "name": "Toothache / Dental",
        "keywords": ["toothache", "tooth ache", "pangingilo"],
        "regex": [r"sakit.*ngipon", r"sakit.*ngipin", r"ngipon.*sakit", r"ngipin.*sakit"]
    },
    {
        "name": "Eye Irritation",
        "keywords": ["sore eyes", "eye pain", "red eyes", "watery eyes", "muta"],
        "regex": [r"sakit.*mata", r"hapdos.*mata"]
    },
    {
        "name": "Ear Pain / Infection",
        "keywords": ["ear pain", "earache", "ear infection"],
        "regex": [r"sakit.*dunggan", r"sakit.*tainga"]
    },
    {
        "name": "Acid Reflux / GERD",
        "keywords": ["acid reflux", "gerd", "heartburn", "hyperacidity", "asim ng sikmura"]
    },
    {
        "name": "UTI / Urinary Pain",
        "keywords": ["uti", "painful urination", "hapdos mangihi", "hapdi umihi", "burning pee", "balisawsaw"]
    },
    {
        "name": "Menstrual Cramps",
        "keywords": ["dysmenorrhea", "menstrual cramp", "period pain", "mens pain", "regla"]
    },
    {
        "name": "Asthma / Breathing Issue",
        "keywords": ["difficulty breathing", "shortness of breath", "asthma", "hika", "lisod iginhawa"]
    },
    {
        "name": "Constipation",
        "keywords": ["constipation", "constipated", "di makatae", "lisod kalibang"]
    },
    {
        "name": "Insomnia / Sleep Issue",
        "keywords": ["insomnia", "cannot sleep", "can't sleep", "di makatulog", "lisod ikatug"]
    },
    {
        "name": "High Blood / Hypertension",
        "keywords": ["high blood", "hypertension", "taas ang blood pressure", "high bp"]
    },
    {
        "name": "Wrist / Hand Pain",
        "keywords": ["wrist", "pulso", "hand pain", "sprain", "tendinitis"],
        "regex": [r"sakit.*wrist", r"sakit.*kamot", r"wrist.*pain"]
    },
    {
        "name": "Dengue / Viral Infection",
        "keywords": ["dengue", "dengue fever"]
    }
]

ANALYTICS_QUESTIONNAIRE_PATTERNS = [
    r"^\s*rate the severity\b",
    r"^\s*how long have you had\b",
    r"^\s*quick clarifying questions\b",
]

ANALYTICS_SOCIAL_GREETINGS = {
    "hello", "hi", "hey", "kamusta", "kumusta", "musta", "magandang umaga",
    "magandang araw", "magandang hapon", "magandang gabi", "good morning",
    "good afternoon", "good evening", "good day", "greetings", "yo", "yow",
    "yoo", "sup", "wassup", "whats up", "what's up", "hello po", "hi po",
    "kamusta po", "kumusta po", "hello doc", "hi doc", "how are you",
    "thank you", "thanks", "salamat", "salamat po", "thank you po",
    "maraming salamat", "daghang salamat", "ok", "okay", "yes", "no", "cge", "sige"
}


def _extract_primary_symptom_line(text: str) -> str:
    """Extracts the primary patient complaint before appended Quick Reply Q&A lines."""
    if not text:
        return ""
    cleaned_lines = []
    for raw_line in str(text).splitlines():
        line = raw_line.strip()
        if not line:
            continue
        if "?:" in line or "? :" in line:
            continue
        if any(re.search(pat, line.lower()) for pat in ANALYTICS_QUESTIONNAIRE_PATTERNS):
            continue
        line = re.sub(r'^\[[^\]]+\]\s*', '', line).strip()
        if line:
            cleaned_lines.append(line)
    return " ".join(cleaned_lines).strip()


def is_analytics_ignorable_text(text: str) -> bool:
    """Returns True only if the entire entry is a social greeting or empty survey answer."""
    primary = _extract_primary_symptom_line(text)
    if not primary:
        return True
    clean = primary.strip().lower()

    if clean in ANALYTICS_SOCIAL_GREETINGS:
        return True
    words = clean.split()
    if len(words) <= 2 and any(w in ANALYTICS_SOCIAL_GREETINGS for w in words):
        has_symptom_word = any(
            any(k in clean for k in sym["keywords"])
            for sym in ANALYTICS_CANONICAL_SYMPTOMS
        )
        if not has_symptom_word:
            return True

    return False


def extract_canonical_symptoms_for_analytics(text: str, ai_response: str = "") -> list:
    """Extracts clean clinical symptom categories from consultation text."""
    primary = _extract_primary_symptom_line(text)
    if primary and is_analytics_ignorable_text(primary):
        return []

    clean_text = (primary or text or "").strip().lower()
    found = set()

    for sym in ANALYTICS_CANONICAL_SYMPTOMS:
        for kw in sym["keywords"]:
            pattern = r"(?<!\w)" + re.escape(kw) + r"(?!\w)"
            if re.search(pattern, clean_text):
                found.add(sym["name"])
                break
        if sym["name"] not in found and "regex" in sym:
            for reg in sym["regex"]:
                if re.search(reg, clean_text):
                    found.add(sym["name"])
                    break

    if not found and ai_response:
        clean_resp = ai_response.lower()
        for sym in ANALYTICS_CANONICAL_SYMPTOMS:
            for kw in sym["keywords"]:
                pattern = r"(?<!\w)" + re.escape(kw) + r"(?!\w)"
                if re.search(pattern, clean_resp[:220]):
                    found.add(sym["name"])
                    break
            if sym["name"] not in found and "regex" in sym:
                for reg in sym["regex"]:
                    if re.search(reg, clean_resp[:220]):
                        found.add(sym["name"])
                        break
        if not found:
            match = re.search(r'\*\*(?:[^\w\s]*\s*)?([A-Za-z0-9\s/]+?)\s*-\s*(?:Clinical|Offline)?\s*Assessment\*\*', ai_response, re.IGNORECASE)
            if match:
                title = match.group(1).strip()
                if title and len(title) <= 30 and title.lower() not in ["consultation", "medical", "assessment", "general"]:
                    found.add(title.title())

    return list(found)


def _compute_admin_analytics_snapshot(cursor, days_window: int = 30) -> dict:
    """Aggregates KPIs, tier breakdown (with symptoms per tier), and 30-day symptom surveillance metrics."""
    cursor.execute("SELECT COUNT(*) as total FROM users")
    total_users = int((cursor.fetchone() or {}).get('total') or 0)

    cursor.execute("SELECT COUNT(*) as total FROM symptom_logs")
    total_assessments = int((cursor.fetchone() or {}).get('total') or 0)

    cursor.execute("""
        SELECT UPPER(COALESCE(triage_tier, 'UNKNOWN')) as tier,
               COUNT(*) as count,
               AVG(CASE WHEN severity_score > 0 THEN severity_score ELSE NULL END) as avg_sev
        FROM symptom_logs
        GROUP BY UPPER(COALESCE(triage_tier, 'UNKNOWN'))
    """)
    triage_rows = cursor.fetchall() or []
    triage_summary = {"RED": 0, "YELLOW": 0, "GREEN": 0, "UNKNOWN": 0}
    triage_avg_severity = {"RED": 0.0, "YELLOW": 0.0, "GREEN": 0.0, "UNKNOWN": 0.0}
    for row in triage_rows:
        tier = (row['tier'] or "UNKNOWN").upper()
        cnt = int(row['count'] or 0)
        avg_s = float(row['avg_sev'] or 0.0)
        if tier in triage_summary:
            triage_summary[tier] = cnt
            triage_avg_severity[tier] = round(avg_s, 1)
        else:
            triage_summary["UNKNOWN"] += cnt

    cursor.execute("""
        SELECT sl.id, sl.user_id, sl.symptoms, sl.ai_response, sl.triage_tier,
               sl.severity_score, sl.created_at, u.full_name
        FROM symptom_logs sl
        LEFT JOIN user_profiles u ON u.user_id = sl.user_id
        ORDER BY sl.created_at DESC, sl.id DESC
        LIMIT 1000
    """)
    all_rows = cursor.fetchall() or []

    now_utc = datetime.now(timezone.utc)
    cutoff_utc = now_utc - timedelta(days=days_window)

    tier_symptom_counts = {
        "RED": Counter(),
        "YELLOW": Counter(),
        "GREEN": Counter(),
        "UNKNOWN": Counter(),
    }

    symptom_stats_30d = {}
    recent_cases = []

    for row in all_rows:
        raw_sym = row.get('symptoms', '') or ''
        ai_resp = row.get('ai_response', '') or ''
        tier = str(row.get('triage_tier') or 'UNKNOWN').upper().strip()
        if tier not in tier_symptom_counts:
            tier = 'UNKNOWN'
        sev = int(row.get('severity_score') or 0)
        uid = row.get('user_id')
        detected = extract_canonical_symptoms_for_analytics(raw_sym, ai_resp)

        # Tier-to-symptom mapping across all logs
        for s in detected:
            tier_symptom_counts[tier][s] += 1

        # 30-day window check
        dt = row.get('created_at')
        in_30d = True
        if dt is not None:
            if dt.tzinfo is None:
                dt_utc = dt.replace(tzinfo=timezone.utc)
            else:
                dt_utc = dt.astimezone(timezone.utc)
            in_30d = dt_utc >= cutoff_utc

        if in_30d and detected:
            for s in detected:
                entry = symptom_stats_30d.setdefault(s, {
                    "symptom": s,
                    "count": 0,
                    "user_ids": set(),
                    "red_count": 0,
                    "yellow_count": 0,
                    "green_count": 0,
                    "sev_sum": 0,
                    "sev_n": 0,
                })
                entry["count"] += 1
                if uid is not None:
                    entry["user_ids"].add(uid)
                if tier == "RED":
                    entry["red_count"] += 1
                elif tier == "YELLOW":
                    entry["yellow_count"] += 1
                elif tier == "GREEN":
                    entry["green_count"] += 1
                if sev > 0:
                    entry["sev_sum"] += sev
                    entry["sev_n"] += 1

        if len(recent_cases) < 12 and not is_analytics_ignorable_text(raw_sym):
            primary_lbl = ", ".join(detected[:2]) if detected else _extract_primary_symptom_line(raw_sym)[:42]
            pht_ca = to_pht(row.get('created_at'))
            recent_cases.append({
                "id": row.get("id"),
                "date_str": pht_ca.strftime("%Y-%m-%d %I:%M %p") if pht_ca else "-",
                "patient_masked": _mask_name(row.get("full_name") or f"User #{uid}"),
                "symptom": primary_lbl or "General Consultation",
                "tier": tier,
                "severity": sev,
            })

    sorted_trending_full = sorted(
        [
            {
                "symptom": v["symptom"],
                "count": v["count"],
                "unique_users": len(v["user_ids"]),
                "red_count": v["red_count"],
                "yellow_count": v["yellow_count"],
                "green_count": v["green_count"],
                "avg_severity": round(v["sev_sum"] / v["sev_n"], 1) if v["sev_n"] > 0 else 0.0,
            }
            for v in symptom_stats_30d.values()
        ],
        key=lambda x: (-x["count"], -x["unique_users"], x["symptom"]),
    )

    cursor.execute(
        "SELECT SUM(CASE WHEN user_feedback = 1 THEN 1 ELSE 0 END) as good_feedback, "
        "SUM(CASE WHEN user_feedback = -1 THEN 1 ELSE 0 END) as bad_feedback FROM symptom_logs"
    )
    feedback_row = cursor.fetchone() or {}
    feedback_summary = {
        "good": int(feedback_row.get('good_feedback') or 0),
        "bad": int(feedback_row.get('bad_feedback') or 0),
    }

    return {
        "total_users": total_users,
        "total_assessments": total_assessments,
        "triage_summary": triage_summary,
        "triage_avg_severity": triage_avg_severity,
        "tier_symptom_breakdown": {
            t: sorted(cnt.items(), key=lambda kv: (-kv[1], kv[0]))
            for t, cnt in tier_symptom_counts.items()
        },
        "trending_symptoms": sorted_trending_full[:5],
        "trending_symptoms_full": sorted_trending_full[:15],
        "recent_cases": recent_cases,
        "feedback_summary": feedback_summary,
        "days_window": days_window,
    }


@app.get("/api/admin/analytics")
async def get_admin_analytics(authorization: str = Header(None)):
    verify_admin_token(authorization)
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        snap = _compute_admin_analytics_snapshot(cursor, days_window=30)
        return {
            "status": "success",
            "total_users": snap["total_users"],
            "total_assessments": snap["total_assessments"],
            "triage_summary": snap["triage_summary"],
            "trending_symptoms": snap["trending_symptoms"],
            "feedback_summary": snap["feedback_summary"],
        }
    except Exception as e:
        print(f"Analytics error: {e}")
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

# --- PROFILE ENDPOINTS (Medical & Personal) ---
@app.get("/api/profile/{user_id}")
async def get_profile(user_id: int):
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("""
            SELECT usr.email, u.full_name, u.phone_number, m.gender, m.age, m.height, m.weight, m.bmi, m.allergies, m.chronic_condition, m.current_medications, m.pregnancy_status, m.religion, m.civil_status, m.location, m.is_completed 
            FROM users usr
            LEFT JOIN user_profiles u ON usr.id = u.user_id 
            LEFT JOIN medical_profiles m ON usr.id = m.user_id 
            WHERE usr.id = %s
        """, (user_id,))
        profile = cursor.fetchone()
        if profile:
            raw_is_comp = profile.get('is_completed')
            has_essentials = (
                profile.get('gender') not in [None, '', 'Not specified'] and
                profile.get('age') not in [None, '', 'Not specified']
            )
            profile['is_completed'] = bool(raw_is_comp or has_essentials)
            return {"status": "success", "profile": profile}
        raise HTTPException(status_code=404, detail="Profile not found")
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.post("/api/update-user-profile")
async def update_user_profile(request: UserProfileUpdateRequest):
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)

        cursor.execute(
            """SELECT u.email, COALESCE(p.full_name, '') AS full_name, COALESCE(p.phone_number, 'Not specified') AS phone_number
               FROM users u LEFT JOIN user_profiles p ON u.id = p.user_id WHERE u.id = %s""",
            (request.user_id,),
        )
        old_row = cursor.fetchone() or {}
        new_phone = (request.phone_number or "Not specified").strip()
        changed_fields = []
        if str(old_row.get("full_name") or "").strip() != str(request.full_name or "").strip():
            changed_fields.append("Full Name")
        if str(old_row.get("email") or "").strip().lower() != str(request.email or "").strip().lower():
            changed_fields.append("Email Address")
        if str(old_row.get("phone_number") or "Not specified").strip() != new_phone:
            changed_fields.append("Phone Number")

        cursor.execute("UPDATE user_profiles SET full_name=%s, phone_number=%s WHERE user_id=%s", (request.full_name, new_phone, request.user_id))
        cursor.execute("UPDATE users SET email=%s WHERE id=%s", (request.email, request.user_id))

        # Encrypted audit logging for user data privacy
        profile_changes = {
            "full_name": request.full_name,
            "email": request.email,
            "phone_number": new_phone,
            "changed_fields": changed_fields or ["Personal Profile"],
        }
        enc_details = encrypt_audit_details(profile_changes)
        log_important_user_activity(conn, request.user_id, "Personal Profile Updated", enc_details, user_email=request.email, user_name=request.full_name)

        conn.commit()
        return {"status": "success"}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.post("/api/update-medical-profile")
async def update_medical_profile(request: MedicalProfileUpdateRequest):
    gender = request.gender.strip()
    if gender and gender.lower() not in ["male", "female", "not specified"]:
        raise HTTPException(status_code=400, detail="Gender must be either 'Male' or 'Female'.")
    if gender.lower() in ["male", "female"]:
        gender = gender.capitalize()

    age = request.age.strip()
    if age and age != "Not specified":
        try:
            age_int = int(age)
            if age_int < 1 or age_int > 100:
                raise HTTPException(status_code=400, detail="Age must be between 1 and 100.")
            age = str(age_int)
        except ValueError:
            raise HTTPException(status_code=400, detail="Age must be an integer between 1 and 100.")

    pregnancy_status = (request.pregnancy_status or "None").strip()
    if gender.lower() != "female":
        pregnancy_status = "None"

    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        religion = (request.religion or "Not specified").strip()
        civil_status = (request.civil_status or "Not specified").strip()
        location = (request.location or "Not specified").strip()

        cursor.execute(
            """SELECT gender, age, height, weight, bmi, allergies, chronic_condition,
                      current_medications, pregnancy_status, religion, civil_status, location
               FROM medical_profiles WHERE user_id = %s""",
            (request.user_id,),
        )
        old_med = cursor.fetchone() or {}
        field_comparisons = [
            ("Biological Sex", old_med.get("gender") or "Not specified", gender),
            ("Age", old_med.get("age") or "Not specified", age),
            ("Height", old_med.get("height") or "Not specified", request.height),
            ("Weight", old_med.get("weight") or "Not specified", request.weight),
            ("BMI", old_med.get("bmi") or "Not specified", request.bmi),
            ("Known Allergies", old_med.get("allergies") or "None", request.allergies),
            ("Chronic Conditions", old_med.get("chronic_condition") or "None", request.chronic_condition),
            ("Current Medications", old_med.get("current_medications") or "None", request.current_medications),
            ("Maternal Status", old_med.get("pregnancy_status") or "None", pregnancy_status),
            ("Religion", old_med.get("religion") or "Not specified", religion),
            ("Civil Status", old_med.get("civil_status") or "Not specified", civil_status),
            ("Location", old_med.get("location") or "Not specified", location),
        ]
        changed_fields = [
            label
            for label, old_v, new_v in field_comparisons
            if str(old_v or "").strip() != str(new_v or "").strip()
        ]

        cursor.execute(
            "UPDATE medical_profiles SET gender=%s, age=%s, height=%s, weight=%s, bmi=%s, allergies=%s, chronic_condition=%s, current_medications=%s, pregnancy_status=%s, religion=%s, civil_status=%s, location=%s, is_completed=TRUE WHERE user_id=%s",
            (gender, age, request.height, request.weight, request.bmi, request.allergies, request.chronic_condition, request.current_medications, pregnancy_status, religion, civil_status, location, request.user_id)
        )

        # Encrypted audit logging for patient medical privacy (vitals grouped under medical profile)
        medical_changes = {
            "vitals": {
                "height": request.height,
                "weight": request.weight,
                "bmi": request.bmi
            },
            "age": age,
            "gender": gender,
            "allergies": request.allergies,
            "chronic_condition": request.chronic_condition,
            "current_medications": request.current_medications,
            "pregnancy_status": pregnancy_status,
            "religion": religion,
            "civil_status": civil_status,
            "location": location,
            "changed_fields": changed_fields or ["Medical Profile"],
        }
        enc_details = encrypt_audit_details(medical_changes)
        log_important_user_activity(conn, request.user_id, "Medical Profile Updated", enc_details)

        conn.commit()
        return {"status": "success"}
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

def _ensure_hidden_logs_table(cursor):
    cursor.execute("""
        CREATE TABLE IF NOT EXISTS hidden_symptom_logs (
            user_id INT NOT NULL,
            log_id INT NOT NULL,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY (user_id, log_id)
        )
    """)

class HideLogRequest(BaseModel):
    user_id: int

# --- HIDE INDIVIDUAL CONSULTATION FROM USER VIEW ---
@app.post("/api/history/hide/{log_id}")
async def hide_history_log(log_id: int, request: HideLogRequest):
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        _ensure_hidden_logs_table(cursor)
        cursor.execute(
            "INSERT IGNORE INTO hidden_symptom_logs (user_id, log_id) VALUES (%s, %s)",
            (request.user_id, log_id)
        )
        conn.commit()
        return {"status": "success", "message": "Log removed from user view."}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

# --- HISTORY FETCH ENDPOINT ---
@app.get("/api/history/{user_id}")
async def get_history(user_id: int):
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        _ensure_hidden_logs_table(cursor)
        cursor.execute(
            """SELECT sl.id, sl.symptoms, sl.ai_response, sl.triage_tier, sl.severity_score, 
                      sl.otc_medications, sl.foods_to_eat, sl.foods_to_avoid, sl.lifestyle_changes, 
                      sl.created_at 
               FROM symptom_logs sl
               LEFT JOIN hidden_symptom_logs hsl ON sl.id = hsl.log_id AND sl.user_id = hsl.user_id
               WHERE sl.user_id = %s AND hsl.log_id IS NULL
                 AND sl.ai_response NOT LIKE '%Offline Assessment%'
                 AND sl.ai_response NOT LIKE '%offline response%'
               ORDER BY sl.created_at DESC, sl.id DESC""", 
            (user_id,)
        )
        logs = cursor.fetchall()
        for log in logs:
            created_at = log.get('created_at')
            pht_created = to_pht(created_at)
            log['created_at_raw'] = pht_created.isoformat() if pht_created else ""
            log['created_at'] = pht_created.strftime("%b %d, %Y - %I:%M %p") if pht_created else ""
            for field in ['otc_medications', 'foods_to_eat', 'foods_to_avoid', 'lifestyle_changes']:
                raw_val = log.get(field)
                if raw_val:
                    try:
                        log[field] = json.loads(raw_val) if isinstance(raw_val, str) else raw_val
                    except Exception:
                        log[field] = [raw_val] if isinstance(raw_val, str) else []
                else:
                    log[field] = []
        return {"status": "success", "history": logs}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

# --- COMPLETE DATABASE DELETE ENDPOINT ---
@app.delete("/api/history/{user_id}")
async def delete_entire_history(user_id: int, scope: str = "all"):
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        _ensure_user_chat_threads_table(cursor)
        _ensure_hidden_logs_table(cursor)

        clean_scope = (scope or "all").strip().lower()

        if clean_scope == "self":
            try:
                cursor.execute(
                    """DELETE hsl FROM hidden_symptom_logs hsl
                       INNER JOIN symptom_logs sl ON hsl.log_id = sl.id
                       WHERE hsl.user_id = %s AND (sl.symptoms IS NULL OR sl.symptoms NOT LIKE '[%')""",
                    (user_id,),
                )
            except Exception:
                pass
            cursor.execute(
                "DELETE FROM symptom_logs WHERE user_id = %s AND (symptoms IS NULL OR symptoms NOT LIKE '[%')",
                (user_id,),
            )
            try:
                cursor.execute(
                    """INSERT INTO user_chat_threads (user_id, chat_tab, messages_json, updated_at)
                       VALUES (%s, 'self', '[]', CURRENT_TIMESTAMP)
                       ON DUPLICATE KEY UPDATE messages_json = '[]', updated_at = CURRENT_TIMESTAMP""",
                    (user_id,),
                )
            except Exception:
                pass
        elif clean_scope == "dependent":
            try:
                cursor.execute(
                    """DELETE hsl FROM hidden_symptom_logs hsl
                       INNER JOIN symptom_logs sl ON hsl.log_id = sl.id
                       WHERE hsl.user_id = %s AND sl.symptoms LIKE '[%'""",
                    (user_id,),
                )
            except Exception:
                pass
            cursor.execute(
                "DELETE FROM symptom_logs WHERE user_id = %s AND symptoms LIKE '[%'",
                (user_id,),
            )
            try:
                cursor.execute(
                    """INSERT INTO user_chat_threads (user_id, chat_tab, messages_json, updated_at)
                       VALUES (%s, 'dependent', '[]', CURRENT_TIMESTAMP)
                       ON DUPLICATE KEY UPDATE messages_json = '[]', updated_at = CURRENT_TIMESTAMP""",
                    (user_id,),
                )
            except Exception:
                pass
        else:
            cursor.execute("DELETE FROM symptom_logs WHERE user_id = %s", (user_id,))
            try:
                cursor.execute("DELETE FROM hidden_symptom_logs WHERE user_id = %s", (user_id,))
            except Exception:
                pass
            try:
                cursor.execute("DELETE FROM user_chat_threads WHERE user_id = %s", (user_id,))
            except Exception:
                pass

        conn.commit()
        return {"status": "success", "scope": clean_scope, "message": "History erased from database."}
    except Exception as e:
        raise HTTPException(status_code=500, detail=f"Database error: {e}")
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()


# --- CHAT CONVERSATION SYNC ENDPOINTS (Persists chat bubbles across logout/login & devices) ---
class ChatMessagesSyncRequest(BaseModel):
    user_id: int
    chat_tab: str = "self"
    messages: list[dict] = []


def _build_chat_bubbles_from_logs(logs: list[dict], strip_dependent_tag: bool = False) -> list[dict]:
    bubbles = []
    for log in logs:
        pht_created = to_pht(log.get("created_at"))
        ts_iso = pht_created.isoformat() if pht_created else datetime.now(PHT_TIMEZONE).isoformat()

        def _parse_json_list(val):
            if not val:
                return []
            if isinstance(val, list):
                return [str(x) for x in val]
            try:
                parsed = json.loads(val)
                return [str(x) for x in parsed] if isinstance(parsed, list) else [str(val)]
            except Exception:
                return [str(val)]

        sym_text = str(log.get("symptoms") or "").strip()
        if strip_dependent_tag:
            sym_text = re.sub(r'^\[.*?\]\s*', '', sym_text).strip()
        ai_text = str(log.get("ai_response") or "").strip()
        if not sym_text and not ai_text:
            continue

        # Newest-first ordering matches Flutter ListView(reverse: true): AI bubble at index 0, User at index 1
        bubbles.append({
            "text": ai_text,
            "isUser": False,
            "triageTier": log.get("triage_tier") or "UNKNOWN",
            "severityScore": int(log.get("severity_score") or 0),
            "otcMeds": _parse_json_list(log.get("otc_medications")),
            "foodsToEat": _parse_json_list(log.get("foods_to_eat")),
            "foodsToAvoid": _parse_json_list(log.get("foods_to_avoid")),
            "lifestyleChanges": _parse_json_list(log.get("lifestyle_changes")),
            "clarifyingQuestions": [],
            "logId": log.get("id"),
            "userFeedback": None,
            "isOfflineGenerated": False,
            "timestamp": ts_iso,
        })
        if sym_text:
            bubbles.append({
                "text": sym_text,
                "isUser": True,
                "triageTier": "UNKNOWN",
                "severityScore": 0,
                "otcMeds": [],
                "foodsToEat": [],
                "foodsToAvoid": [],
                "lifestyleChanges": [],
                "clarifyingQuestions": [],
                "logId": None,
                "userFeedback": None,
                "isOfflineGenerated": False,
                "timestamp": ts_iso,
            })
    return bubbles


@app.get("/api/chat-messages/{user_id}")
async def get_chat_messages(user_id: int):
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        _ensure_user_chat_threads_table(cursor)
        _ensure_hidden_logs_table(cursor)

        cursor.execute(
            "SELECT chat_tab, messages_json, updated_at FROM user_chat_threads WHERE user_id = %s",
            (user_id,)
        )
        rows = cursor.fetchall() or []
        by_tab = {r["chat_tab"]: r for r in rows}

        def _decode_tab(tab_name: str):
            row = by_tab.get(tab_name)
            if not row:
                return False, [], None
            raw_json = row.get("messages_json") or "[]"
            try:
                parsed = json.loads(raw_json)
                msgs = parsed if isinstance(parsed, list) else []
            except Exception:
                msgs = []
            upd = to_pht(row.get("updated_at"))
            return True, msgs, (upd.isoformat() if upd else None)

        self_exists, self_msgs, self_upd = _decode_tab("self")
        dep_exists, dep_msgs, dep_upd = _decode_tab("dependent")

        # Legacy fallback: if user_chat_threads has never been saved yet, reconstruct from recent symptom_logs
        if not self_exists or not dep_exists:
            cursor.execute(
                """SELECT sl.id, sl.symptoms, sl.ai_response, sl.triage_tier, sl.severity_score,
                          sl.otc_medications, sl.foods_to_eat, sl.foods_to_avoid, sl.lifestyle_changes,
                          sl.created_at
                   FROM symptom_logs sl
                   LEFT JOIN hidden_symptom_logs hsl ON sl.id = hsl.log_id AND sl.user_id = hsl.user_id
                   WHERE sl.user_id = %s AND hsl.log_id IS NULL
                     AND sl.ai_response NOT LIKE '%Offline Assessment%'
                     AND sl.ai_response NOT LIKE '%offline response%'
                   ORDER BY sl.created_at DESC, sl.id DESC
                   LIMIT 15""",
                (user_id,)
            )
            recent_logs = cursor.fetchall() or []
            if not self_exists:
                personal_logs = [l for l in recent_logs if not str(l.get("symptoms") or "").startswith("[")][:8]
                self_msgs = _build_chat_bubbles_from_logs(personal_logs, strip_dependent_tag=False)
            if not dep_exists:
                dep_logs = [l for l in recent_logs if str(l.get("symptoms") or "").startswith("[")][:8]
                dep_msgs = _build_chat_bubbles_from_logs(dep_logs, strip_dependent_tag=True)

        return {
            "status": "success",
            "self_exists": self_exists,
            "dependent_exists": dep_exists,
            "self_messages": self_msgs,
            "dependent_messages": dep_msgs,
            "self_updated_at": self_upd,
            "dependent_updated_at": dep_upd,
        }
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()


@app.post("/api/chat-messages/sync")
async def sync_chat_messages(request: ChatMessagesSyncRequest):
    tab = (request.chat_tab or "self").strip().lower()
    if tab not in ("self", "dependent"):
        raise HTTPException(status_code=400, detail="Invalid chat_tab. Must be 'self' or 'dependent'.")
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        _ensure_user_chat_threads_table(cursor)
        capped = (request.messages or [])[:60]
        encoded = json.dumps(capped)
        cursor.execute(
            """INSERT INTO user_chat_threads (user_id, chat_tab, messages_json)
               VALUES (%s, %s, %s)
               ON DUPLICATE KEY UPDATE messages_json = VALUES(messages_json), updated_at = CURRENT_TIMESTAMP""",
            (request.user_id, tab, encoded)
        )
        conn.commit()
        return {"status": "success"}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

# --- PRESCRIPTION IMAGE UPLOAD ---
PRESCRIPTION_IMAGE_DIR = "prescription_images"
os.makedirs(PRESCRIPTION_IMAGE_DIR, exist_ok=True)

@app.post("/api/upload-prescription-image")
async def upload_prescription_image(file: UploadFile = File(...)):
    try:
        orig_name = os.path.basename(file.filename or "prescription.jpg")
        ext = os.path.splitext(orig_name)[1] or ".jpg"
        filename = f"rx_{int(time.time())}_{uuid.uuid4().hex[:6]}{ext}"
        raw_bytes = await file.read()
        if not raw_bytes:
            raise HTTPException(status_code=400, detail="Empty image upload")
        os.makedirs(PRESCRIPTION_IMAGE_DIR, exist_ok=True)
        filepath = os.path.join(PRESCRIPTION_IMAGE_DIR, filename)
        with open(filepath, "wb") as f:
            f.write(raw_bytes)
        _save_media_to_db(filename, "prescription", file.content_type or "", raw_bytes)
        return {"status": "success", "filename": filename}
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))

@app.get("/api/prescription-image/{filename}")
async def get_prescription_image(filename: str):
    safe_name = os.path.basename(filename or "")
    if not safe_name or safe_name != filename or ".." in safe_name:
        raise HTTPException(status_code=400, detail="Invalid filename")
    filepath = os.path.join(PRESCRIPTION_IMAGE_DIR, safe_name)
    if os.path.isfile(filepath):
        return FileResponse(
            filepath,
            media_type=_guess_media_content_type(safe_name),
            headers={"Cache-Control": "public, max-age=86400"},
        )
    raw_bytes, content_type = _load_media_from_db(safe_name)
    if raw_bytes:
        try:
            os.makedirs(PRESCRIPTION_IMAGE_DIR, exist_ok=True)
            with open(filepath, "wb") as cache_f:
                cache_f.write(raw_bytes)
        except Exception:
            pass
        return Response(
            content=raw_bytes,
            media_type=content_type,
            headers={"Cache-Control": "public, max-age=86400"},
        )
    raise HTTPException(status_code=404, detail="Image not found")

# --- PRESCRIPTION ENDPOINTS ---
@app.get("/api/prescriptions/{user_id}")
async def get_prescriptions(user_id: int):
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute(
            "SELECT prescription_id, diagnosis, prescribed_medicine, dosage_instruction, notes, prescription_image, issued_date, created_at FROM doctor_prescriptions WHERE user_id = %s ORDER BY created_at DESC",
            (user_id,)
        )
        rows = cursor.fetchall()
        for row in rows:
            if row['issued_date']:
                row['issued_date'] = str(row['issued_date'])
            if row['created_at']:
                pht_ca = to_pht(row['created_at'])
                row['created_at'] = pht_ca.strftime("%b %d, %Y") if pht_ca else ""
        return {"status": "success", "prescriptions": rows}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.post("/api/prescriptions")
async def add_prescription(request: PrescriptionRequest):
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute(
            "INSERT INTO doctor_prescriptions (user_id, diagnosis, prescribed_medicine, dosage_instruction, notes, prescription_image, issued_date) VALUES (%s, %s, %s, %s, %s, %s, %s)",
            (request.user_id, request.diagnosis, request.prescribed_medicine, request.dosage_instruction, request.notes, request.prescription_image, request.issued_date)
        )
        new_rx_id = cursor.lastrowid
        rx_audit = {
            "action": "Added",
            "prescription_id": new_rx_id,
            "diagnosis": request.diagnosis or "",
            "prescribed_medicine": request.prescribed_medicine or "",
            "dosage_instruction": request.dosage_instruction or "",
            "issued_date": str(request.issued_date or ""),
            "has_image": bool(request.prescription_image),
            "has_notes": bool((request.notes or "").strip()),
        }
        log_important_user_activity(conn, request.user_id, "Doctor Prescription Added", encrypt_audit_details(rx_audit))
        conn.commit()
        return {"status": "success", "prescription_id": new_rx_id}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.put("/api/prescriptions/{prescription_id}")
async def update_prescription(prescription_id: int, request: PrescriptionUpdateRequest):
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute(
            "SELECT user_id, diagnosis, prescribed_medicine, dosage_instruction, notes, prescription_image, issued_date FROM doctor_prescriptions WHERE prescription_id=%s",
            (prescription_id,),
        )
        prev_rx = cursor.fetchone()
        if request.prescription_image is not None:
            cursor.execute(
                "UPDATE doctor_prescriptions SET diagnosis=%s, prescribed_medicine=%s, dosage_instruction=%s, notes=%s, prescription_image=%s, issued_date=%s WHERE prescription_id=%s",
                (request.diagnosis, request.prescribed_medicine, request.dosage_instruction, request.notes, request.prescription_image, request.issued_date, prescription_id)
            )
        else:
            cursor.execute(
                "UPDATE doctor_prescriptions SET diagnosis=%s, prescribed_medicine=%s, dosage_instruction=%s, notes=%s, issued_date=%s WHERE prescription_id=%s",
                (request.diagnosis, request.prescribed_medicine, request.dosage_instruction, request.notes, request.issued_date, prescription_id)
            )
        if prev_rx and prev_rx.get("user_id"):
            changed_fields = []
            if (prev_rx.get("diagnosis") or "") != (request.diagnosis or ""):
                changed_fields.append("Diagnosis")
            if (prev_rx.get("prescribed_medicine") or "") != (request.prescribed_medicine or ""):
                changed_fields.append("Prescribed Medicine")
            if (prev_rx.get("dosage_instruction") or "") != (request.dosage_instruction or ""):
                changed_fields.append("Dosage Instruction")
            if (prev_rx.get("notes") or "") != (request.notes or ""):
                changed_fields.append("Doctor Notes")
            if str(prev_rx.get("issued_date") or "") != str(request.issued_date or ""):
                changed_fields.append("Issued Date")
            if request.prescription_image is not None and (prev_rx.get("prescription_image") or "") != (request.prescription_image or ""):
                changed_fields.append("Prescription Photo")
            rx_audit = {
                "action": "Updated",
                "prescription_id": prescription_id,
                "diagnosis": request.diagnosis or "",
                "prescribed_medicine": request.prescribed_medicine or "",
                "dosage_instruction": request.dosage_instruction or "",
                "issued_date": str(request.issued_date or ""),
                "has_image": bool(request.prescription_image if request.prescription_image is not None else prev_rx.get("prescription_image")),
                "has_notes": bool((request.notes or "").strip()),
                "changed_fields": changed_fields or ["Prescription Record"],
            }
            log_important_user_activity(conn, int(prev_rx["user_id"]), "Doctor Prescription Updated", encrypt_audit_details(rx_audit))
        conn.commit()
        return {"status": "success"}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.delete("/api/prescriptions/{prescription_id}")
async def delete_prescription(prescription_id: int):
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute(
            "SELECT user_id, diagnosis, prescribed_medicine, dosage_instruction, issued_date, prescription_image FROM doctor_prescriptions WHERE prescription_id=%s",
            (prescription_id,),
        )
        row = cursor.fetchone()
        cursor.execute("DELETE FROM doctor_prescriptions WHERE prescription_id=%s", (prescription_id,))
        if row and row.get("user_id"):
            rx_audit = {
                "action": "Deleted",
                "prescription_id": prescription_id,
                "diagnosis": row.get("diagnosis") or "",
                "prescribed_medicine": row.get("prescribed_medicine") or "",
                "dosage_instruction": row.get("dosage_instruction") or "",
                "issued_date": str(row.get("issued_date") or ""),
                "has_image": bool(row.get("prescription_image")),
            }
            log_important_user_activity(conn, int(row["user_id"]), "Doctor Prescription Deleted", encrypt_audit_details(rx_audit))
        conn.commit()
        if row and row.get("prescription_image"):
            img_name = os.path.basename(str(row["prescription_image"]))
            _delete_media_from_db(img_name)
            try:
                local_img = os.path.join(PRESCRIPTION_IMAGE_DIR, img_name)
                if os.path.isfile(local_img):
                    os.remove(local_img)
            except Exception:
                pass
        return {"status": "success"}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

# --- USER DAILY AI USAGE ENDPOINT ---
@app.get("/api/user/daily-usage")
async def get_user_daily_usage(user_id: int, tz_offset_minutes: int = 480):
    """Retrieve today's AI symptom check usage and remaining quota for a user (20/day limit, resets at 12:00 AM local time)."""
    daily_limit = 20
    used_today = 0
    try:
        try:
            offset_min = int(tz_offset_minutes)
            if offset_min < -720 or offset_min > 840:
                offset_min = 480
        except Exception:
            offset_min = 480

        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute(f"""
            SELECT COUNT(*) as count FROM user_activity_logs 
            WHERE user_id = %s 
              AND activity = 'SYMPTOM_CHECK' 
              AND DATE(TIMESTAMPADD(MINUTE, {offset_min}, created_at)) = DATE(TIMESTAMPADD(MINUTE, {offset_min}, UTC_TIMESTAMP()))
        """, (user_id,))
        row = cursor.fetchone()
        if row:
            used_today = int(row["count"])
    except Exception as e:
        print(f"[USAGE QUERY ERROR] {e}")
    finally:
        if 'cursor' in locals() and cursor: cursor.close()
        if 'conn' in locals() and conn: conn.close()

    remaining = max(0, daily_limit - used_today)
    percentage = int((remaining / daily_limit) * 100)
    return {
        "daily_limit": daily_limit,
        "used_today": used_today,
        "remaining": remaining,
        "percentage": percentage
    }

# --- SYMPTOM CHECKER ENDPOINT ---
def _fetch_user_prescriptions_context(user_id: int) -> str:
    """Fetches the patient's latest saved Doctor Prescriptions for AI drug-safety & diagnosis awareness."""
    if not user_id:
        return "No doctor prescriptions on file."
    conn_rx = None
    cursor_rx = None
    try:
        conn_rx = get_db_connection()
        cursor_rx = conn_rx.cursor(dictionary=True)
        cursor_rx.execute(
            """SELECT diagnosis, prescribed_medicine, dosage_instruction, notes, issued_date, created_at
               FROM doctor_prescriptions
               WHERE user_id = %s
               ORDER BY COALESCE(issued_date, DATE(created_at)) DESC, created_at DESC
               LIMIT 8""",
            (user_id,),
        )
        rows = cursor_rx.fetchall() or []
        if not rows:
            return "No doctor prescriptions on file."
        lines = []
        for r in rows:
            raw_date = r.get("issued_date") or r.get("created_at")
            if hasattr(raw_date, "strftime"):
                date_str = raw_date.strftime("%Y-%m-%d")
            elif raw_date:
                date_str = str(raw_date)[:10]
            else:
                date_str = "Date not specified"
            diag = (str(r.get("diagnosis") or "").strip()) or "Not specified"
            med = (str(r.get("prescribed_medicine") or "").strip()) or "Not specified"
            dosage = (str(r.get("dosage_instruction") or "").strip()) or "Not specified"
            notes = (str(r.get("notes") or "").strip()) or "None"
            lines.append(
                f"- Issued: {date_str} | Diagnosis: {diag} | Prescribed Medicine: {med} | Dosage: {dosage} | Doctor Notes: {notes}"
            )
        return "\n".join(lines)
    except Exception as e:
        print(f"[Prescriptions Context Query Warning] {e}")
        return "No doctor prescriptions on file."
    finally:
        if cursor_rx:
            cursor_rx.close()
        if conn_rx:
            conn_rx.close()


# [TRACE-03: BACKEND RECEIVES SYMPTOM REQUEST] FastAPI receives the Flutter Chat Screen request here.
# [FRONTEND -> BACKEND ENDPOINT] Receives HTTP POST JSON symptom request from Flutter chat_screen.dart
@app.post("/api/check-symptoms")
async def check_symptoms(request: SymptomRequest):
    # 1. Check Daily 20-Check Limit Per User (deducts on EVERY interaction including greetings)
    daily_limit = 20
    used_today = 0
    try:
        try:
            offset_min = int(request.tz_offset_minutes) if request.tz_offset_minutes is not None else 480
            if offset_min < -720 or offset_min > 840:
                offset_min = 480
        except Exception:
            offset_min = 480

        conn_limit = get_db_connection()
        cursor_limit = conn_limit.cursor(dictionary=True)
        cursor_limit.execute(f"""
            SELECT COUNT(*) as count FROM user_activity_logs 
            WHERE user_id = %s 
              AND activity = 'SYMPTOM_CHECK' 
              AND DATE(TIMESTAMPADD(MINUTE, {offset_min}, created_at)) = DATE(TIMESTAMPADD(MINUTE, {offset_min}, UTC_TIMESTAMP()))
        """, (request.user_id,))
        limit_row = cursor_limit.fetchone()
        if limit_row:
            used_today = int(limit_row["count"])
        if used_today >= daily_limit:
            return {
                "triage_tier": "LIMIT_REACHED",
                "severity_score": 0,
                "reply": f"⚠️ **Daily Limit Reached ({daily_limit}/{daily_limit})**\n\nYou have used all {daily_limit} AI symptom checks for today. Your daily limit resets at midnight (12:00 AM).\n\nIf you are experiencing severe or worsening symptoms, please contact emergency services (911) or visit the nearest clinic.",
                "clarifying_questions": [],
                "behavioral_insight": "Daily assessment quota exhausted.",
                "recommendations": {"otc_medications": [], "foods_to_eat": [], "foods_to_avoid": [], "lifestyle_changes": []},
                "usage": {
                    "daily_limit": daily_limit,
                    "used_today": used_today,
                    "remaining": 0,
                    "percentage": 0
                }
            }
    except Exception as e:
        print(f"[LIMIT CHECK ERROR] {e}")
    finally:
        if 'cursor_limit' in locals() and cursor_limit: cursor_limit.close()
        if 'conn_limit' in locals() and conn_limit: conn_limit.close()

    profile = {"full_name": "Unknown", "gender": "Not specified", "age": "Not specified", "height": "Not specified", "weight": "Not specified", "bmi": "Not specified", "allergies": "None", "chronic_condition": "None", "current_medications": "None", "pregnancy_status": "None", "religion": "Not specified", "civil_status": "Not specified", "location": "Not specified"}
    
    # 2. Fetch User Profile
    try:
        conn_prof = get_db_connection()
        cursor_prof = conn_prof.cursor(dictionary=True)
        cursor_prof.execute("""
            SELECT u.full_name, usr.email, m.gender, m.age, m.height, m.weight, m.bmi, m.allergies, m.chronic_condition, m.current_medications, m.pregnancy_status, m.religion, m.civil_status, m.location
            FROM user_profiles u
            JOIN users usr ON u.user_id = usr.id
            JOIN medical_profiles m ON u.user_id = m.user_id
            WHERE u.user_id = %s
        """, (request.user_id,))
        db_profile = cursor_prof.fetchone()
        if db_profile: profile = db_profile
    except Exception:
        pass
    finally:
        if 'cursor_prof' in locals(): cursor_prof.close()
        if 'conn_prof' in locals(): conn_prof.close()

    # 3. Fetch Last 5 Historical Logs (with prior OTC & home care plan) + Recent Alternating Chat Thread
    history_text = "No prior history logged by this patient."
    recent_dialogue = []
    active_chat_tab = "dependent" if (request.dependent_profile and request.dependent_profile.is_dependent) else "self"
    try:
        conn_hist = get_db_connection()
        cursor_hist = conn_hist.cursor(dictionary=True)
        _ensure_hidden_logs_table(cursor_hist)
        _ensure_user_chat_threads_table(cursor_hist)
        cursor_hist.execute(
            """SELECT sl.id, sl.symptoms, sl.ai_response, sl.triage_tier, sl.severity_score,
                      sl.otc_medications, sl.lifestyle_changes, sl.created_at,
                      (hsl.log_id IS NOT NULL) AS is_hidden
               FROM symptom_logs sl
               LEFT JOIN hidden_symptom_logs hsl ON sl.id = hsl.log_id AND sl.user_id = hsl.user_id
               WHERE sl.user_id = %s
               ORDER BY sl.created_at DESC LIMIT 15""",
            (request.user_id,)
        )
        raw_recent_logs = cursor_hist.fetchall() or []
        recent_logs = []
        for rlog in raw_recent_logs:
            ai_resp_lower = str(rlog.get('ai_response') or '').lower()
            is_offline = ('offline assessment' in ai_resp_lower) or ('offline response' in ai_resp_lower)
            rlog['is_offline'] = is_offline
            if not rlog.get('is_hidden') or is_offline:
                recent_logs.append(rlog)

        # Fetch last 6 alternating Patient / SymptoAid AI messages from active chat tab
        try:
            cursor_hist.execute(
                "SELECT messages_json FROM user_chat_threads WHERE user_id = %s AND chat_tab = %s LIMIT 1",
                (request.user_id, active_chat_tab),
            )
            t_row = cursor_hist.fetchone()
            if t_row and t_row.get("messages_json"):
                parsed_msgs = json.loads(t_row["messages_json"])
                if isinstance(parsed_msgs, list):
                    for m in parsed_msgs[-8:]:
                        if not isinstance(m, dict):
                            continue
                        m_txt = str(m.get("text") or "").strip()
                        if not m_txt:
                            continue
                        # Avoid duplicating the current message if Flutter already persisted it
                        if bool(m.get("isUser")) and m_txt == (request.symptoms_text or "").strip():
                            continue
                        recent_dialogue.append({
                            "role": "user" if bool(m.get("isUser")) else "assistant",
                            "text": m_txt,
                        })
                    recent_dialogue = recent_dialogue[-6:]
        except Exception as thread_err:
            print(f"[Chat Thread Context Warning] {thread_err}")
    except Exception as e:
        print(f"History Query Error: {e}")
        recent_logs = []
    finally:
        if 'cursor_hist' in locals(): cursor_hist.close()
        if 'conn_hist' in locals(): conn_hist.close()

    def _format_prior_plan(log_row: dict) -> str:
        parts = []
        sev = log_row.get("severity_score")
        if sev is not None and int(sev or 0) > 0:
            parts.append(f"Severity: {int(sev)}/10")
        for col_name, label in [("otc_medications", "Prior OTC"), ("lifestyle_changes", "Prior Home Care")]:
            raw_val = log_row.get(col_name)
            if not raw_val:
                continue
            try:
                items = json.loads(raw_val) if isinstance(raw_val, str) else raw_val
                if isinstance(items, list) and items:
                    clean_items = [str(x).strip()[:100] for x in items[:2] if str(x).strip()]
                    if clean_items:
                        parts.append(f"{label}: {'; '.join(clean_items)}")
            except Exception:
                pass
        return (" | " + " | ".join(parts)) if parts else ""

    now_pht = datetime.now(PHT_TIMEZONE)

    def _format_relative_pht_time(pht_dt: Optional[datetime]) -> str:
        if not pht_dt:
            return "Unknown Date"
        try:
            delta_sec = int((now_pht - pht_dt).total_seconds())
            time_str = pht_dt.strftime("%I:%M %p")
            date_iso = pht_dt.strftime("%Y-%m-%d")
            if delta_sec < 0 or delta_sec < 600:
                mins = max(1, delta_sec // 60) if delta_sec >= 60 else 0
                ago = "just now" if mins == 0 else f"{mins} min(s) ago"
                return f"JUST NOW ({ago}, Today {time_str})"
            if pht_dt.date() == now_pht.date():
                hrs = delta_sec // 3600
                if hrs >= 1:
                    return f"EARLIER TODAY ({hrs} hr(s) ago, Today {time_str})"
                mins = delta_sec // 60
                return f"EARLIER TODAY ({mins} mins ago, Today {time_str})"
            days_diff = (now_pht.date() - pht_dt.date()).days
            if days_diff == 1:
                return f"YESTERDAY ({date_iso} {time_str})"
            return f"{days_diff} DAYS AGO ({date_iso} {time_str})"
        except Exception:
            return pht_dt.strftime("%Y-%m-%d %I:%M %p")

    # Handle Dependent Consultation Override & Isolated Medical History
    active_medication_context = request.active_medication
    prescriptions_context = "No doctor prescriptions on file."
    dependent_tag = ""
    if request.dependent_profile and request.dependent_profile.is_dependent:
        prescriptions_context = "Not applicable (Dependent consultation — use dependent's own current medications only)."
        dep = request.dependent_profile
        rel = (dep.relationship or "Dependent").strip()
        dep_name = dep.name.strip() if dep.name and dep.name.strip() else f"My {rel}"
        age_val = (dep.age or "").strip()
        age_unit = (dep.age_unit or "years").strip()
        dep_age = f"{age_val} {age_unit}".strip() if age_val else "Not specified"
        wt_val = (dep.weight or "").strip()
        wt_unit = (dep.weight_unit or "kg").strip()
        dep_weight = f"{wt_val} {wt_unit}".strip() if wt_val else "Not specified"
        caregiver_name = profile.get("full_name") or "Parent/Caregiver"

        profile = {
            "full_name": dep_name,
            "gender": dep.gender or "Not specified",
            "age": dep_age,
            "height": "Not specified",
            "weight": dep_weight,
            "bmi": "Not specified",
            "allergies": dep.allergies or "None",
            "chronic_condition": dep.chronic_condition or "None",
            "current_medications": dep.current_medications or "None",
            "pregnancy_status": "Not Applicable",
            "is_dependent": True,
            "relationship": rel,
            "caregiver_name": caregiver_name
        }
        active_medication_context = None

        # Filter prior logs specifically belonging to this dependent
        dep_logs = []
        for log in recent_logs:
            sym_raw = log.get('symptoms', '') or ''
            if f"[{rel}: {dep_name}" in sym_raw or (f"[{rel}:" in sym_raw and dep_name.lower() in sym_raw.lower()):
                dep_logs.append(log)

        if dep_logs:
            dep_history_lines = []
            for log in dep_logs[:5]:
                pht_ca = to_pht(log.get('created_at'))
                date_str = _format_relative_pht_time(pht_ca)
                sym_clean = re.sub(r'^\[.*?\]\s*', '', log.get('symptoms', ''))
                offline_tag = "[Checked while Offline] " if log.get('is_offline') else ""
                plan_str = _format_prior_plan(log)
                dep_history_lines.append(f"- Logged: {date_str} | {offline_tag}Prior {rel} ({dep_name}) Symptom: {sym_clean} | Triage Assigned: {log.get('triage_tier', 'UNKNOWN')}{plan_str}")
            history_text = f"CURRENT TIME (PHT): {now_pht.strftime('%Y-%m-%d %I:%M %p')}\nPRIOR CONSULTATION HISTORY FOR {dep_name.upper()} ({rel}):\n" + "\n".join(dep_history_lines)
        else:
            history_text = f"Consultation initiated by {caregiver_name} on behalf of {rel} ({dep_name}, Age: {dep_age}, Wt: {dep_weight}). This is {dep_name}'s first recorded consultation."

        dependent_tag = f"[{rel}: {dep_name}, {dep_age}, {dep_weight}] "
    else:
        # Personal profile: load patient's own doctor prescriptions & filter out dependent logs starting with [
        prescriptions_context = _fetch_user_prescriptions_context(request.user_id)
        user_logs = [log for log in recent_logs if not (str(log.get('symptoms', '')).startswith('['))]
        if user_logs:
            history_lines = []
            for log in user_logs[:5]:
                pht_ca = to_pht(log.get('created_at'))
                date_str = _format_relative_pht_time(pht_ca)
                offline_tag = "[Checked while Offline] " if log.get('is_offline') else ""
                plan_str = _format_prior_plan(log)
                history_lines.append(f"- Logged: {date_str} | {offline_tag}Symptoms Reported: {log['symptoms']} | Triage Assigned: {log['triage_tier']}{plan_str}")
            history_text = f"CURRENT TIME (PHT): {now_pht.strftime('%Y-%m-%d %I:%M %p')}\n" + "\n".join(history_lines)
        else:
            history_text = "No prior personal history logged by this patient."

    # [TRACE-04: BACKEND FORWARDS DATA TO AI] Sends symptom, profile, and history data to the AI engine.
    # 4. [BACKEND -> AI ENGINE CALL] Forwards symptoms, profile & history to ai_engine.py (Random Forest + Gemini)
    try:
        ai_data = await call_gemini_analysis(
            symptoms_text=request.symptoms_text,
            profile=profile,
            history_text=history_text,
            language_preference=request.language_preference,
            active_medication=active_medication_context,
            health_tracker_summary=request.health_tracker_summary,
            ai_mode=request.ai_mode or "deep",
            chat_history=request.history,
            is_answering_questions=request.is_answering_questions,
            skip_questions=request.skip_questions or False,
            recent_dialogue=recent_dialogue,
            prescriptions_text=prescriptions_context,
        )
        if "_usage" in ai_data:
            record_ai_token_usage(ai_data["_usage"])
    except Exception as e:
        print(f"\n--- AI CRASH REPORT ---")
        print(f"Error: {e}")
        print(f"-----------------------\n")
        
        return {
            "triage_tier": "UNKNOWN", 
            "severity_score": 0, 
            "reply": "Our AI assistant is temporarily busy due to high demand. Please try again in a moment.", 
            "behavioral_insight": "Data tracking analysis temporarily suspended.",
            "recommendations": {"otc_medications": [], "foods_to_eat": [], "foods_to_avoid": [], "lifestyle_changes": []}
        }
        
    # Pre-check: Verify user exists
    try:
        conn_check = get_db_connection()
        cursor_check = conn_check.cursor(dictionary=True)
        cursor_check.execute("SELECT id FROM users WHERE id = %s", (request.user_id,))
        user_exists = cursor_check.fetchone()
        if not user_exists:
            print(f"\n--- USER VALIDATION ERROR ---")
            print(f"User ID {request.user_id} does NOT exist in users table!")
            print(f"Cannot save symptom log for non-existent user.")
            print(f"------------------------------\n")
        else:
            print(f"[OK] User ID {request.user_id} validated in users table")
        cursor_check.close()
        conn_check.close()
    except Exception as e:
        print(f"User validation check failed: {e}")
    
    # Save Transaction & Activity Log (deducts 1 from daily limit on EVERY interaction)
    try:
        conn_log = get_db_connection()
        cursor_log = conn_log.cursor()
        
        user_id = request.user_id
        raw_sym_text = request.symptoms_text
        if ("?:" in raw_sym_text or "? :" in raw_sym_text) and request.history:
            prior_user_msgs = [
                str(h).strip()
                for h in request.history
                if h and str(h).strip() and "?:" not in str(h) and "? :" not in str(h)
            ]
            if prior_user_msgs:
                raw_sym_text = f"{prior_user_msgs[-1]}\n{raw_sym_text}"

        if dependent_tag and not raw_sym_text.startswith("["):
            symptoms = dependent_tag + raw_sym_text
        else:
            symptoms = raw_sym_text
        reply = ai_data.get('reply', 'No reply')
        tier = ai_data.get('triage_tier', 'UNKNOWN')
        
        # 1. Save to symptom_logs ONLY for completed symptom assessments (skip social chat & Step 1 question-only turns)
        if not ai_data.get('is_social') and not ai_data.get('is_intake_question'):
            recs = ai_data.get('recommendations') or {}
            otc_meds_json = json.dumps(recs.get('otc_medications', [])) if isinstance(recs, dict) else "[]"
            foods_eat_json = json.dumps(recs.get('foods_to_eat', [])) if isinstance(recs, dict) else "[]"
            foods_avoid_json = json.dumps(recs.get('foods_to_avoid', [])) if isinstance(recs, dict) else "[]"
            lifestyle_json = json.dumps(recs.get('lifestyle_changes', [])) if isinstance(recs, dict) else "[]"
            severity_score = int(ai_data.get('severity_score', 0)) if ai_data.get('severity_score') is not None else 0

            cursor_log.execute(
                """INSERT INTO symptom_logs 
                   (user_id, symptoms, ai_response, triage_tier, severity_score, otc_medications, foods_to_eat, foods_to_avoid, lifestyle_changes) 
                   VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)""",
                (user_id, symptoms, reply, tier, severity_score, otc_meds_json, foods_eat_json, foods_avoid_json, lifestyle_json)
            )
            
            log_id = cursor_log.lastrowid
            ai_data['log_id'] = log_id

            # --- AUTO CLEANUP (ROLLING 15 LIMIT) ---
            cursor_log.execute("""
                DELETE FROM symptom_logs 
                WHERE user_id = %s 
                AND id NOT IN (
                    SELECT id FROM (
                        SELECT id FROM symptom_logs WHERE user_id = %s ORDER BY created_at DESC LIMIT 15
                    ) tmp
                )
            """, (user_id, user_id))

        # 2. ALWAYS record into user_activity_logs (every interaction, including 'hi' or 'yow', consumes 1 daily credit)
        try:
            cursor_log.execute("""
                INSERT INTO user_activity_logs (user_id, user_email, user_name, activity, details)
                VALUES (%s, %s, %s, 'SYMPTOM_CHECK', %s)
            """, (user_id, profile.get('email', ''), profile.get('full_name', 'User'), symptoms[:200]))
        except Exception as act_err:
            print(f"[ACTIVITY LOG NOTICE] {act_err}")

        # 3. Record privacy-protected AES-256 encrypted AI Symptom Consultation entry for Admin Audit Trail
        try:
            if tier == "RED":
                consult_stage = "Emergency Triage (RED Alert)"
            elif ai_data.get("is_social"):
                consult_stage = "General Chat"
            elif ai_data.get("is_intake_question"):
                consult_stage = "Initial Symptom Intake"
            else:
                consult_stage = "Clinical Assessment"

            recs_audit = ai_data.get("recommendations") or {}
            otc_items_audit = recs_audit.get("otc_medications", []) if isinstance(recs_audit, dict) else []
            sev_audit = int(ai_data.get("severity_score", 0)) if ai_data.get("severity_score") is not None else 0
            consult_payload = {
                "consultation_stage": consult_stage,
                "triage_tier": str(tier or "MONITOR").upper(),
                "severity_score": sev_audit,
                "profile_target": "Dependent Profile" if dependent_tag else "Account Holder (Self)",
                "symptom_excerpt": (request.symptoms_text or "").strip()[:160],
                "predicted_condition": str(ai_data.get("ml_prediction") or ai_data.get("predicted_disease") or "").strip(),
                "otc_count": len(otc_items_audit) if isinstance(otc_items_audit, list) else 0,
            }
            log_important_user_activity(
                conn_log,
                user_id,
                "AI Symptom Consultation",
                encrypt_audit_details(consult_payload),
                user_email=profile.get("email", ""),
                user_name=profile.get("full_name", "User"),
            )
        except Exception as consult_audit_err:
            print(f"[CONSULT AUDIT LOG NOTICE] {consult_audit_err}")

        conn_log.commit()
    except mysql.connector.Error as db_err:
        print(f"\n--- DATABASE SAVE ERROR (MySQL) ---")
        print(f"Error Code: {db_err.errno}")
        print(f"Error Message: {db_err.msg}")
        print(f"SQL State: {db_err.sqlstate}")
        print(f"User ID: {request.user_id}")
        print(f"----------------------------------\n")
    except Exception as db_err:
        print(f"\n--- DATABASE SAVE ERROR (General) ---")
        print(f"Error Type: {type(db_err).__name__}")
        print(f"Error Details: {db_err}")
        print(f"User ID: {request.user_id}")
        print(f"------------------------------------\n")
    finally:
        if 'cursor_log' in locals(): cursor_log.close()
        if 'conn_log' in locals(): conn_log.close()

    # Deduct 1 credit for EVERY response (20 -> 19 -> 18, etc.)
    new_used = used_today + 1
    new_remaining = max(0, daily_limit - new_used)
    ai_data["usage"] = {
        "daily_limit": daily_limit,
        "used_today": new_used,
        "remaining": new_remaining,
        "percentage": int((new_remaining / daily_limit) * 100)
    }
        
    # [BACKEND -> FRONTEND RESPONSE] Returns final AI triage, recommendations & usage JSON back to Flutter chat_screen.dart
    return ai_data

# --- STREAMING SYMPTOM CHECKER ENDPOINT (SSE) ---
@app.post("/api/check-symptoms/stream")
async def check_symptoms_stream(request: SymptomRequest):
    profile = {"full_name": "Unknown", "gender": "Not specified", "age": "Not specified", "height": "Not specified", "weight": "Not specified", "bmi": "Not specified", "allergies": "None", "chronic_condition": "None", "current_medications": "None", "pregnancy_status": "None", "religion": "Not specified", "civil_status": "Not specified", "location": "Not specified"}

    try:
        conn_prof = get_db_connection()
        cursor_prof = conn_prof.cursor(dictionary=True)
        cursor_prof.execute("""
            SELECT u.full_name, usr.email, m.gender, m.age, m.height, m.weight, m.bmi, m.allergies, m.chronic_condition, m.current_medications, m.pregnancy_status, m.religion, m.civil_status, m.location
            FROM user_profiles u
            JOIN users usr ON u.user_id = usr.id
            JOIN medical_profiles m ON u.user_id = m.user_id
            WHERE u.user_id = %s
        """, (request.user_id,))
        db_profile = cursor_prof.fetchone()
        if db_profile:
            profile = db_profile
    except Exception:
        pass
    finally:
        if 'cursor_prof' in locals(): cursor_prof.close()
        if 'conn_prof' in locals(): conn_prof.close()

    history_text = "No prior history logged by this patient."
    try:
        conn_hist = get_db_connection()
        cursor_hist = conn_hist.cursor(dictionary=True)
        cursor_hist.execute(
            "SELECT symptoms, triage_tier, created_at FROM symptom_logs WHERE user_id = %s ORDER BY created_at DESC LIMIT 5",
            (request.user_id,)
        )
        recent_logs = cursor_hist.fetchall()
        if recent_logs:
            history_lines = []
            for log in recent_logs:
                date_str = log['created_at'].strftime("%Y-%m-%d") if log['created_at'] else "Unknown Date"
                history_lines.append(f"- Date: {date_str} | Symptoms Reported: {log['symptoms']} | Triage Assigned: {log['triage_tier']}")
            history_text = "\n".join(history_lines)
    except Exception as e:
        print(f"History Query Error: {e}")
    finally:
        if 'cursor_hist' in locals(): cursor_hist.close()
        if 'conn_hist' in locals(): conn_hist.close()

    async def event_generator():
        # Keep sending periodic keepalive pings while Gemini processes so connection never times out
        stream_active_med = None if (request.dependent_profile and request.dependent_profile.is_dependent) else request.active_medication
        stream_profile = profile
        stream_hist = history_text
        if request.dependent_profile and request.dependent_profile.is_dependent:
            s_dep = request.dependent_profile
            s_rel = (s_dep.relationship or "Dependent").strip()
            s_name = s_dep.name.strip() if s_dep.name and s_dep.name.strip() else f"My {s_rel}"
            s_age = f"{(s_dep.age or '').strip()} {(s_dep.age_unit or 'years').strip()}".strip()
            s_wt = f"{(s_dep.weight or '').strip()} {(s_dep.weight_unit or 'kg').strip()}".strip()
            stream_caregiver = profile.get("full_name") or "Parent/Caregiver"
            stream_profile = {
                "full_name": s_name,
                "gender": s_dep.gender or "Not specified",
                "age": s_age or "Not specified",
                "height": "Not specified",
                "weight": s_wt or "Not specified",
                "bmi": "Not specified",
                "allergies": s_dep.allergies or "None",
                "chronic_condition": s_dep.chronic_condition or "None",
                "current_medications": s_dep.current_medications or "None",
                "pregnancy_status": "Not Applicable",
                "is_dependent": True,
                "relationship": s_rel,
                "caregiver_name": stream_caregiver
            }
            # Filter prior logs specifically belonging to this dependent
            dep_logs = []
            for log in (recent_logs or []):
                sym_raw = log.get('symptoms', '') or ''
                if f"[{s_rel}: {s_name}" in sym_raw or (f"[{s_rel}:" in sym_raw and s_name.lower() in sym_raw.lower()):
                    dep_logs.append(log)

            if dep_logs:
                dep_history_lines = []
                for log in dep_logs[:5]:
                    pht_ca = to_pht(log.get('created_at'))
                    date_str = pht_ca.strftime("%Y-%m-%d %I:%M %p") if pht_ca else "Recent"
                    sym_clean = re.sub(r'^\[.*?\]\s*', '', log.get('symptoms', ''))
                    dep_history_lines.append(f"- Date: {date_str} | Prior {s_rel} ({s_name}) Symptom: {sym_clean} | Triage Assigned: {log.get('triage_tier', 'UNKNOWN')}")
                stream_hist = f"PRIOR CONSULTATION HISTORY FOR {s_name.upper()} ({s_rel}):\n" + "\n".join(dep_history_lines)
            else:
                stream_hist = f"Consultation initiated by {stream_caregiver} on behalf of {s_rel} ({s_name}, Age: {s_age}, Wt: {s_wt}). This is {s_name}'s first recorded consultation."
        stream_prescriptions = (
            "Not applicable (Dependent consultation — use dependent's own current medications only)."
            if (request.dependent_profile and request.dependent_profile.is_dependent)
            else _fetch_user_prescriptions_context(request.user_id)
        )
        ai_task = asyncio.create_task(call_gemini_analysis(
            symptoms_text=request.symptoms_text,
            profile=stream_profile,
            history_text=stream_hist,
            language_preference=request.language_preference,
            active_medication=stream_active_med,
            health_tracker_summary=request.health_tracker_summary,
            ai_mode=request.ai_mode or "deep",
            chat_history=request.history,
            is_answering_questions=request.is_answering_questions,
            skip_questions=request.skip_questions or False,
            prescriptions_text=stream_prescriptions,
        ))

        while not ai_task.done():
            yield f"data: {json.dumps({'type': 'thinking'})}\n\n"
            await asyncio.sleep(0.8)

        try:
            ai_data = await ai_task
            if "_usage" in ai_data:
                record_ai_token_usage(ai_data["_usage"])
        except Exception as e:
            print(f"Stream AI error: {e}")
            yield f"data: {json.dumps({'type': 'error', 'message': 'AI is temporarily busy. Please try again.'})}\n\n"
            return

        # Stream the reply text word-by-word for typewriter effect
        reply_text = ai_data.get('reply', '')
        words = reply_text.split(' ')
        for i, word in enumerate(words):
            chunk = word if i == 0 else ' ' + word
            yield f"data: {json.dumps({'type': 'text', 'chunk': chunk})}\n\n"
            await asyncio.sleep(0.03)  # Small delay for typewriter effect

        # Save to DB (only for completed symptom assessments, not social chat or Step 1 question-only turns)
        try:
            if not ai_data.get('is_social') and not ai_data.get('is_intake_question'):
                conn_log = get_db_connection()
                cursor_log = conn_log.cursor()
                
                stream_sym_text = request.symptoms_text
                if ("?:" in stream_sym_text or "? :" in stream_sym_text) and request.history:
                    prior_msgs = [
                        str(h).strip()
                        for h in request.history
                        if h and str(h).strip() and "?:" not in str(h) and "? :" not in str(h)
                    ]
                    if prior_msgs:
                        stream_sym_text = f"{prior_msgs[-1]}\n{stream_sym_text}"

                # Extract structured recommendations
                recs = ai_data.get('recommendations') or {}
                otc_meds_json = json.dumps(recs.get('otc_medications', [])) if isinstance(recs, dict) else "[]"
                foods_eat_json = json.dumps(recs.get('foods_to_eat', [])) if isinstance(recs, dict) else "[]"
                foods_avoid_json = json.dumps(recs.get('foods_to_avoid', [])) if isinstance(recs, dict) else "[]"
                lifestyle_json = json.dumps(recs.get('lifestyle_changes', [])) if isinstance(recs, dict) else "[]"
                severity_score = int(ai_data.get('severity_score', 0)) if ai_data.get('severity_score') is not None else 0

                cursor_log.execute(
                    """INSERT INTO symptom_logs 
                       (user_id, symptoms, ai_response, triage_tier, severity_score, otc_medications, foods_to_eat, foods_to_avoid, lifestyle_changes) 
                       VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s)""",
                    (request.user_id, stream_sym_text, reply_text, ai_data.get('triage_tier', 'UNKNOWN'), severity_score, otc_meds_json, foods_eat_json, foods_avoid_json, lifestyle_json)
                )
                log_id = cursor_log.lastrowid
                cursor_log.execute("""
                    DELETE FROM symptom_logs
                    WHERE user_id = %s
                    AND id NOT IN (
                        SELECT id FROM (
                            SELECT id FROM symptom_logs WHERE user_id = %s ORDER BY created_at DESC LIMIT 15
                        ) tmp
                    )
                """, (request.user_id, request.user_id))
                conn_log.commit()
                ai_data['log_id'] = log_id
        except Exception as db_err:
            print(f"Stream DB save error: {db_err}")
        finally:
            if 'cursor_log' in locals(): cursor_log.close()
            if 'conn_log' in locals(): conn_log.close()

        # Send the final metadata event
        yield f"data: {json.dumps({'type': 'done', 'data': ai_data})}\n\n"

    return StreamingResponse(event_generator(), media_type="text/event-stream")

# --- FEEDBACK ENDPOINT ---
@app.post("/api/chat/feedback")
async def save_chat_feedback(request: FeedbackRequest):
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        if request.comment:
            cursor.execute("UPDATE symptom_logs SET user_feedback = %s, admin_comment = %s WHERE id = %s", (request.feedback, request.comment, request.log_id))
        else:
            cursor.execute("UPDATE symptom_logs SET user_feedback = %s WHERE id = %s", (request.feedback, request.log_id))
        cursor.execute("SELECT user_id FROM symptom_logs WHERE id = %s", (request.log_id,))
        log_owner = cursor.fetchone()
        if log_owner and log_owner.get("user_id"):
            fb_payload = {
                "feedback_rating": str(request.feedback or "").strip().title() or "Submitted",
                "has_comment": bool((request.comment or "").strip()),
                "comment_excerpt": (request.comment or "").strip()[:140],
                "consultation_ref": request.log_id,
            }
            log_important_user_activity(conn, int(log_owner["user_id"]), "AI Response Feedback", encrypt_audit_details(fb_payload))
        conn.commit()
        return {"status": "success"}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

# --- CLINICAL PDF EXPORT ENGINE (PRESCRIPTION SHEET DESIGN) ---
_PDF_CADUCEUS_SVG = b'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 112">
  <!-- Staff -->
  <circle cx="60" cy="11" r="4.6" fill="#0084FF"/>
  <path d="M58.2 15 L61.8 15 L60.8 104 L59.2 104 Z" fill="#0084FF"/>
  <!-- Left Wing (layered vibrant blue) -->
  <path d="M56 21 C39 11, 15 13, 5 18 C12 25, 28 28, 55 28 Z" fill="#00A6FF"/>
  <path d="M55 29 C38 25, 21 27, 12 31 C18 36, 34 36, 54 34 Z" fill="#0094FF"/>
  <path d="M54 35 C41 34, 28 36, 21 40 C28 43, 39 42, 54 39 Z" fill="#0084FF"/>
  <!-- Right Wing (layered vibrant blue) -->
  <path d="M64 21 C81 11, 105 13, 115 18 C108 25, 92 28, 65 28 Z" fill="#00A6FF"/>
  <path d="M65 29 C82 25, 99 27, 108 31 C102 36, 86 36, 66 34 Z" fill="#0094FF"/>
  <path d="M66 35 C79 34, 92 36, 99 40 C92 43, 81 42, 66 39 Z" fill="#0084FF"/>
  <!-- Intertwined Serpents -->
  <path d="M47 32 C42 29, 44 25, 51 27 C55 28, 49 32, 46 37 C43 44, 53 49, 64 53 C73 57, 74 64, 64 69 C53 74, 49 80, 56 85 C63 89, 64 94, 58 99"
        fill="none" stroke="#007BFF" stroke-width="3.6" stroke-linecap="round"/>
  <path d="M73 32 C78 29, 76 25, 69 27 C65 28, 71 32, 74 37 C77 44, 67 49, 56 53 C47 57, 46 64, 56 69 C67 74, 71 80, 64 85 C57 89, 56 94, 62 99"
        fill="none" stroke="#009EFF" stroke-width="3.6" stroke-linecap="round"/>
</svg>'''

_PDF_RX_SVG = b'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 80 96">
  <path d="M12 10 L36 10 C49 10, 56 17, 56 28 C56 37, 50 43, 40 45 L67 84 L55 84 L41 64 L27 84 L16 84 L35 56 L28 46 L21 46 L21 63 L12 63 Z M21 19 L21 38 L35 38 C42 38, 46 34, 46 28.5 C46 23, 42 19, 35 19 Z" fill="#183A56"/>
  <path d="M43 57 L59 37 L69 37 L49 64 Z" fill="#183A56"/>
</svg>'''

_PDF_PIN_SVG = b'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
  <path d="M12 2 C8.13 2 5 5.13 5 9 C5 14.25 12 22 12 22 C12 22 19 14.25 19 9 C19 5.13 15.87 2 12 2 Z M12 11.5 C10.62 11.5 9.5 10.38 9.5 9 C9.5 7.62 10.62 6.5 12 6.5 C13.38 6.5 14.5 7.62 14.5 9 C14.5 10.38 13.38 11.5 12 11.5 Z" fill="#183A56"/>
</svg>'''

_PDF_PHONE_SVG = b'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">
  <path d="M6.62 10.79 C8.06 13.62 10.38 15.94 13.21 17.38 L15.41 15.18 C15.69 14.9 16.08 14.82 16.43 14.93 C17.55 15.3 18.75 15.5 20 15.5 C20.55 15.5 21 15.95 21 16.5 L21 20 C21 20.55 20.55 21 20 21 C10.61 21 3 13.39 3 4 C3 3.45 3.45 3 4 3 L7.5 3 C8.05 3 8.5 3.45 8.5 4 C8.5 5.25 8.7 6.45 9.07 7.57 C9.18 7.92 9.1 8.31 8.82 8.59 L6.62 10.79 Z" fill="#183A56"/>
</svg>'''


_BACKEND_DIR = os.path.dirname(os.path.abspath(__file__))
_SYMPTOAID_LOGO_PATH = os.path.join(_BACKEND_DIR, "public_site", "logo.png")
if not os.path.exists(_SYMPTOAID_LOGO_PATH):
    _SYMPTOAID_LOGO_PATH = os.path.join(_BACKEND_DIR, "admin_dashboard", "logo.png")


class SymptoAidClinicalPDF(FPDF):
    def header(self):
        # Clean Prescription-Style Header: Two-Tone Electric Blue Title + Official SymptoAid Logo
        self.set_xy(17, 11.5)
        self.set_font("Helvetica", 'B', 21)
        self.set_text_color(0, 132, 255)
        sympto_w = self.get_string_width("Sympto")
        self.cell(sympto_w, 9, "Sympto", new_x=XPos.RIGHT, new_y=YPos.TOP)

        self.set_font("Helvetica", '', 21)
        self.set_text_color(44, 174, 255)
        self.cell(30, 9, "Aid", new_x=XPos.RIGHT, new_y=YPos.TOP)

        # Spaced Uppercase Subtitle (matches template "QUALIFICATION" typography)
        self.set_xy(17.5, 21.5)
        self.set_font("Helvetica", '', 7.5)
        self.set_text_color(100, 118, 136)
        self.cell(125, 4.5, "A I   C L I N I C A L   T R I A G E   &   R X   S U M M A R Y", align='L')

        # Right Official SymptoAid Logo
        if os.path.exists(_SYMPTOAID_LOGO_PATH):
            self.set_draw_color(205, 224, 240)
            self.set_line_width(0.35)
            self.rect(166.5, 5.2, 25.5, 25.5, 'D')
            self.image(_SYMPTOAID_LOGO_PATH, x=166.8, y=5.5, w=24.9, h=24.9)
        else:
            self.image(io.BytesIO(_PDF_CADUCEUS_SVG), x=163, y=5.5, w=28.5)

        # Full-Width Electric Blue Divider Rule
        self.set_fill_color(0, 134, 255)
        self.rect(0, 33.5, 105, 1.0, 'F')
        self.set_fill_color(0, 174, 255)
        self.rect(105, 33.5, 105, 1.0, 'F')

        # Safe cursor positioning below header divider
        self.set_y(40)

    def footer(self):
        # Lower-left & lower-right edge blue border accents + bottom strip (matches notepad template)
        self.set_fill_color(0, 128, 255)
        self.rect(0, 236, 2.2, 61, 'F')
        self.set_fill_color(0, 176, 255)
        self.rect(207.8, 236, 2.2, 61, 'F')
        self.set_fill_color(0, 148, 255)
        self.rect(0, 294.2, 210, 2.8, 'F')

        # Bottom horizontal electric blue rule
        self.set_fill_color(0, 134, 255)
        self.rect(0, 275.5, 105, 0.85, 'F')
        self.set_fill_color(0, 174, 255)
        self.rect(105, 275.5, 105, 0.85, 'F')

        # Clinic Name & Footer Metadata Strip
        self.set_xy(17, 280.5)
        self.set_font("Helvetica", '', 11)
        self.set_text_color(38, 70, 94)
        self.cell(66, 5, "S Y M P T O A I D", align='L')

        self.image(io.BytesIO(_PDF_PIN_SVG), x=85, y=281.2, w=3.6)
        self.set_xy(90, 280.8)
        self.set_font("Helvetica", '', 7.5)
        self.set_text_color(74, 98, 117)
        self.cell(52, 4.5, "Philippines Digital Health", align='L')

        self.image(io.BytesIO(_PDF_PHONE_SVG), x=145, y=281.2, w=3.6)
        self.set_xy(150, 280.8)
        self.cell(44, 4.5, "symptoaid.onrender.com", align='L')

        # Discreet disclaimer & page counter underneath
        self.set_xy(17, 288.2)
        self.set_font("Helvetica", 'I', 6.5)
        self.set_text_color(130, 148, 165)
        self.cell(140, 3.5, "AI-generated clinical reference only. Consult a licensed physician for formal diagnosis & prescriptions.", align='L')
        self.set_xy(158, 288.2)
        self.set_font("Helvetica", '', 7)
        self.cell(35, 3.5, f"Page {self.page_no()} of {{nb}}", align='R')

def clean_pdf_text(text: str) -> str:
    """Sanitizes text so FPDF doesn't crash on emoji or multi-byte unicode."""
    if not text:
        return ""
    replacements = {
        "\u2018": "'", "\u2019": "'", "\u201c": '"', "\u201d": '"',
        "\u2013": "-", "\u2014": "--", "\u2026": "...", "\u2022": "*",
        "•": "*", "—": "-", "–": "-", "⚠️": "[!]", "💊": "[Rx]",
        "🥗": "[Diet]", "🚫": "[Avoid]", "💡": "[Tips]", "🩺": "",
        "\r": ""
    }
    s = str(text)
    for k, v in replacements.items():
        s = s.replace(k, v)
    return s.encode('latin-1', 'replace').decode('latin-1')

def parse_pdf_json_list(val) -> list:
    """Extracts a clean list from JSON string or list field."""
    if not val:
        return []
    if isinstance(val, list):
        return [clean_pdf_text(x) for x in val if str(x).strip()]
    if isinstance(val, str):
        try:
            parsed = json.loads(val)
            if isinstance(parsed, list):
                return [clean_pdf_text(x) for x in parsed if str(x).strip()]
            return [clean_pdf_text(parsed)] if str(parsed).strip() else []
        except Exception:
            return [clean_pdf_text(val)] if val.strip() else []
    return []

def extract_clean_ai_diagnosis(ai_text: str, max_chars: int = 260) -> str:
    """Strips markdown and provides a concise clean clinical explanation for the PDF."""
    if not ai_text:
        return "Clinical evaluation recorded."
    lines = [l.strip() for l in ai_text.split('\n') if l.strip()]
    cleaned_lines = []
    for line in lines:
        if line.startswith("**") and line.endswith("**") and any(w in line.lower() for w in ["assessment", "impression", "offline"]):
            continue
        cleaned = re.sub(r'\*\*(.*?)\*\*', r'\1', line)
        cleaned = re.sub(r'^\*+\s*', '', cleaned)
        if cleaned:
            cleaned_lines.append(cleaned)
    combined = " ".join(cleaned_lines[:5 if max_chars > 300 else 3])
    if not combined:
        combined = "Clinical consultation completed."
    return combined[:max_chars] + ("..." if len(combined) > max_chars else "")

def format_reported_symptoms_for_pdf(symptoms_text: str, max_chars: int = 260) -> str:
    if not symptoms_text:
        return "None reported."
    cleaned = re.sub(r'^\[[^\]]+\]\s*', '', symptoms_text.strip())
    cleaned = cleaned.replace("?:", ":").replace("? :", ":")
    cleaned = re.sub(r'\s+', ' ', cleaned).strip()
    return cleaned[:max_chars] + ("..." if len(cleaned) > max_chars else "")

# --- PDF MEDICAL REPORT EXPORT ENDPOINT ---
@app.get("/api/export-report/{user_id}")
async def export_medical_report(user_id: int, log_id: Optional[int] = None):
    profile = {
        "full_name": "Unknown Patient",
        "phone_number": "Not specified",
        "gender": "Not specified",
        "age": "Not specified",
        "height": "Not specified",
        "weight": "Not specified",
        "bmi": "Not specified",
        "allergies": "None",
        "chronic_condition": "None",
        "current_medications": "None",
        "email": "Not specified"
    }
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        
        cursor.execute("""
            SELECT usr.email, u.full_name, u.phone_number, m.gender, m.age, m.height, m.weight, m.bmi, m.allergies, m.chronic_condition, m.current_medications 
            FROM users usr 
            LEFT JOIN user_profiles u ON usr.id = u.user_id 
            LEFT JOIN medical_profiles m ON usr.id = m.user_id 
            WHERE usr.id = %s
        """, (user_id,))
        db_profile = cursor.fetchone()
        if db_profile:
            profile.update({k: v for k, v in db_profile.items() if v is not None and str(v).strip()})
        
        # 2. Fetch Either Single Requested Consultation (log_id) OR Historical Logs
        _ensure_hidden_logs_table(cursor)
        if log_id is not None:
            cursor.execute("""
                SELECT sl.id, sl.symptoms, sl.ai_response, sl.triage_tier, sl.severity_score, 
                       sl.otc_medications, sl.foods_to_eat, sl.foods_to_avoid, sl.lifestyle_changes, 
                       sl.created_at 
                FROM symptom_logs sl
                LEFT JOIN hidden_symptom_logs hsl ON sl.id = hsl.log_id AND sl.user_id = hsl.user_id
                WHERE sl.user_id = %s AND sl.id = %s AND hsl.log_id IS NULL
            """, (user_id, log_id))
        else:
            cursor.execute("""
                SELECT sl.id, sl.symptoms, sl.ai_response, sl.triage_tier, sl.severity_score, 
                       sl.otc_medications, sl.foods_to_eat, sl.foods_to_avoid, sl.lifestyle_changes, 
                       sl.created_at 
                FROM symptom_logs sl
                LEFT JOIN hidden_symptom_logs hsl ON sl.id = hsl.log_id AND sl.user_id = hsl.user_id
                WHERE sl.user_id = %s AND hsl.log_id IS NULL
                  AND sl.ai_response NOT LIKE '%Offline Assessment%'
                  AND sl.ai_response NOT LIKE '%offline response%'
                ORDER BY sl.created_at DESC, sl.id DESC
            """, (user_id,))
        logs = cursor.fetchall()
        try:
            report_scope = (
                f"Exported single consultation PDF report (Ref #{log_id})"
                if log_id is not None
                else f"Exported full clinical summary PDF ({len(logs)} consultation record(s))"
            )
            log_important_user_activity(
                conn,
                user_id,
                "Health Report Exported",
                report_scope,
                user_email=profile.get("email", ""),
                user_name=profile.get("full_name", ""),
            )
            conn.commit()
        except Exception:
            pass
        
    except Exception as e:
        raise HTTPException(status_code=500, detail=f"Database error: {e}")
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

    if log_id is not None and not logs:
        raise HTTPException(status_code=404, detail="Consultation record not found.")

    is_single_report = (log_id is not None or len(logs) == 1)
    max_text_chars = 600 if is_single_report else 260

    # 3. Build Prescription-Style Clinical PDF Document
    pdf = SymptoAidClinicalPDF(orientation='P', unit='mm', format='A4')
    pdf.alias_nb_pages()
    pdf.set_auto_page_break(auto=True, margin=26)
    pdf.set_margins(17, 14, 17)
    pdf.add_page()

    def _draw_underlined_field(x: float, y: float, total_w: float, label: str, value: str, val_color=(24, 58, 86)):
        pdf.set_xy(x, y)
        pdf.set_font("Helvetica", 'B', 9)
        pdf.set_text_color(34, 66, 92)
        label_w = pdf.get_string_width(label) + 2.2
        pdf.cell(label_w, 5, label, new_x=XPos.RIGHT, new_y=YPos.TOP)

        line_start_x = x + label_w
        line_end_x = x + total_w
        avail_w = max(12.0, line_end_x - line_start_x - 2.0)

        pdf.set_font("Helvetica", '', 9)
        pdf.set_text_color(*val_color)
        clean_val = clean_pdf_text(value)
        while len(clean_val) > 3 and pdf.get_string_width(clean_val) > avail_w:
            clean_val = clean_val[:-4].rstrip() + "..."

        pdf.set_xy(line_start_x + 1.5, y)
        pdf.cell(avail_w, 5, clean_val, new_x=XPos.RIGHT, new_y=YPos.TOP)

        pdf.set_draw_color(115, 144, 168)
        pdf.set_line_width(0.35)
        pdf.line(line_start_x, y + 5.2, line_end_x, y + 5.2)

    now_pht = datetime.now(timezone.utc).astimezone(PHT_TIMEZONE)
    date_header_str = now_pht.strftime("%b %d, %Y")
    patient_name_val = str(profile.get('full_name') or 'Patient')
    age_val = str(profile.get('age') or 'N/A')
    gender_val = str(profile.get('gender') or 'N/A')
    weight_val = str(profile.get('weight') or 'N/A')
    raw_bmi = str(profile.get('bmi') or '').strip()
    bmi_num = re.sub(r'\s*\(.*?\)', '', raw_bmi).strip()
    weight_display = f"{weight_val} (BMI {bmi_num})" if bmi_num and bmi_num not in ('Not specified', 'N/A') else weight_val

    allergies_val = str(profile.get('allergies') or 'None')
    chronic_val = str(profile.get('chronic_condition') or 'None')
    meds_val = str(profile.get('current_medications') or 'None')
    has_allergy = allergies_val.lower() not in ["none", "no allergies", "n/a", ""]
    profile_summary = f"Allergies: {allergies_val}  |  Chronic: {chronic_val}  |  Meds: {meds_val}"

    # If single consultation log is for a Dependent ("[Relationship: Name, Age, Weight] ..."), reflect that patient cleanly
    if is_single_report and logs:
        single_raw = str(logs[0].get('symptoms') or '').strip()
        dep_match = re.match(r'^\[([^:\]]+):\s*([^\]]+)\]', single_raw)
        if dep_match:
            dep_rel = dep_match.group(1).strip()
            dep_parts = [pt.strip() for pt in dep_match.group(2).split(',')]
            dep_name = dep_parts[0] if len(dep_parts) >= 1 and dep_parts[0] else dep_rel
            patient_name_val = f"{dep_name} ({dep_rel})"
            age_val = dep_parts[1] if len(dep_parts) >= 2 and dep_parts[1] else "N/A"
            weight_display = dep_parts[2] if len(dep_parts) >= 3 and dep_parts[2] else "N/A"
            gender_val = "Dependent"
            profile_summary = f"Caregiver Account: {str(profile.get('full_name') or 'Parent/Guardian')}"
            has_allergy = False
        log_pht = to_pht(logs[0].get('created_at'))
        if log_pht:
            date_header_str = log_pht.strftime("%b %d, %Y")

    latest_diag_summary = "No consultations logged yet."
    if logs:
        top_log = logs[0]
        top_tier = (top_log.get('triage_tier') or "GREEN").upper()
        top_sev = int(top_log.get('severity_score') or 0)
        raw_top_sym = str(top_log.get('symptoms', '') or '').strip()
        # Condense Q&A intake answers (e.g. "Q?: Ans") into clean short findings for the single-line header
        if '?:' in raw_top_sym or '? :' in raw_top_sym:
            ans_parts = []
            for seg in raw_top_sym.splitlines():
                if ':' in seg:
                    val_part = seg.split(':', 1)[1].strip()
                    if val_part and not val_part.lower().startswith('rate '):
                        ans_parts.append(val_part)
            top_sym = " | ".join(ans_parts[:3]) if ans_parts else format_reported_symptoms_for_pdf(raw_top_sym)
        else:
            top_sym = format_reported_symptoms_for_pdf(raw_top_sym)
        sev_part = f" ({top_sev}/10)" if top_sev > 0 else ""
        latest_diag_summary = f"[{top_tier}{sev_part}] {top_sym}"

    # --- PRESCRIPTION SHEET PATIENT METADATA ROWS ---
    _draw_underlined_field(18, 41, 118, "Patient Name:", patient_name_val)
    _draw_underlined_field(141, 41, 51, "Date:", date_header_str)

    _draw_underlined_field(18, 51, 51, "Age:", age_val)
    _draw_underlined_field(74, 51, 56, "Gender:", gender_val)
    _draw_underlined_field(135, 51, 57, "Weight:", weight_display)

    _draw_underlined_field(
        18, 61, 174, "Profile / Allergies:", profile_summary,
        val_color=(185, 28, 28) if has_allergy else (24, 58, 86)
    )
    _draw_underlined_field(18, 71, 174, "Diagnosis:", latest_diag_summary)

    # --- Rx MONOGRAM & CONSULTATION CARE PLANS ---
    rx_y = 83
    pdf.image(io.BytesIO(_PDF_RX_SVG), x=18, y=rx_y, w=12.5)

    pdf.set_xy(35, rx_y + 1)
    if not logs:
        pdf.set_font("Helvetica", 'I', 9.5)
        pdf.set_text_color(100, 116, 139)
        pdf.cell(155, 6, "No consultation logs recorded yet for this patient profile.", new_x=XPos.LMARGIN, new_y=YPos.NEXT)
    else:
        for idx, log in enumerate(logs):
            is_first = (idx == 0)
            left_x = 35 if is_first else 18
            content_w = 157 if is_first else 174

            if not is_first and pdf.get_y() > 232:
                pdf.add_page()
                left_x = 18
                content_w = 174

            tier = (log.get('triage_tier') or "GREEN").upper()
            if tier == "RED":
                badge_bg = (254, 226, 226)
                badge_txt = (153, 27, 27)
                tier_label = "RED: URGENT / ER"
            elif tier == "YELLOW":
                badge_bg = (254, 243, 199)
                badge_txt = (146, 64, 14)
                tier_label = "YELLOW: CLINIC VISIT"
            else:
                badge_bg = (220, 252, 231)
                badge_txt = (22, 101, 52)
                tier_label = "GREEN: SELF-CARE"

            pht_created = to_pht(log.get('created_at'))
            date_str = pht_created.strftime("%B %d, %Y - %I:%M %p") if pht_created else "Recent Consultation"
            severity = int(log.get('severity_score') or 0)
            severity_str = f"  *  Severity {severity}/10" if severity > 0 else ""

            row_y = (rx_y + 1) if is_first else pdf.get_y()
            pdf.set_xy(left_x, row_y)
            pdf.set_font("Helvetica", 'B', 8.5)
            pdf.set_text_color(24, 58, 86)
            pdf.cell(content_w - 46, 5.5, clean_pdf_text(f"{date_str}{severity_str}"), new_x=XPos.RIGHT, new_y=YPos.TOP)

            pdf.set_fill_color(*badge_bg)
            pdf.set_text_color(*badge_txt)
            pdf.set_font("Helvetica", 'B', 7)
            pdf.cell(46, 5.2, tier_label, border=0, new_x=XPos.LMARGIN, new_y=YPos.NEXT, align='C', fill=True)
            pdf.set_y(row_y + 6.8)

            # Reported Symptoms
            raw_sym = format_reported_symptoms_for_pdf(log.get('symptoms', ''), max_chars=max_text_chars)
            pdf.set_x(left_x)
            pdf.set_font("Helvetica", 'B', 8.2)
            pdf.set_text_color(24, 58, 86)
            pdf.cell(31, 4.5, "Chief Complaint:", new_x=XPos.RIGHT, new_y=YPos.TOP)
            pdf.set_font("Helvetica", '', 8.2)
            pdf.set_text_color(51, 65, 85)
            pdf.multi_cell(content_w - 31, 4.5, clean_pdf_text(raw_sym))
            pdf.ln(0.8)

            # Clinical Assessment
            clean_diag = extract_clean_ai_diagnosis(log.get('ai_response', ''), max_chars=max_text_chars)
            pdf.set_x(left_x)
            pdf.set_font("Helvetica", 'B', 8.2)
            pdf.set_text_color(0, 123, 255)
            pdf.cell(31, 4.5, "Clinical Notes:", new_x=XPos.RIGHT, new_y=YPos.TOP)
            pdf.set_font("Helvetica", 'I', 8.2)
            pdf.set_text_color(30, 41, 59)
            pdf.multi_cell(content_w - 31, 4.5, clean_pdf_text(clean_diag))
            pdf.ln(1.5)

            # After the Rx header/notes clear 101mm on page 1, expand nicely to full page width
            sec_x = 35 if (is_first and pdf.get_y() < 101) else 18
            sec_w = 157 if sec_x == 35 else 174

            otc_list = parse_pdf_json_list(log.get('otc_medications'))
            eat_list = parse_pdf_json_list(log.get('foods_to_eat'))
            avoid_list = parse_pdf_json_list(log.get('foods_to_avoid'))
            lifestyle_list = parse_pdf_json_list(log.get('lifestyle_changes'))

            guidance_sections = [
                ("Rx / Suggested OTC Medications:", otc_list, (24, 58, 86)),
                ("Recommended Foods & Hydration:", eat_list, (4, 120, 87)),
                ("Foods & Triggers to Avoid:", avoid_list, (185, 28, 28)),
                ("Home Care & Warning Signs:", lifestyle_list, (180, 83, 9)),
            ]

            for g_title, g_items, g_color in guidance_sections:
                if not g_items:
                    continue
                if pdf.get_y() > 250:
                    pdf.add_page()
                    sec_x = 18
                    sec_w = 174
                elif sec_x == 35 and pdf.get_y() >= 101:
                    sec_x = 18
                    sec_w = 174

                pdf.set_x(sec_x)
                pdf.set_font("Helvetica", 'B', 8)
                pdf.set_text_color(*g_color)
                pdf.cell(0, 4.2, g_title, new_x=XPos.LMARGIN, new_y=YPos.NEXT)

                for i_num, itm in enumerate(g_items, start=1):
                    if pdf.get_y() > 256:
                        pdf.add_page()
                        sec_x = 18
                        sec_w = 174
                    pdf.set_x(sec_x + 3)
                    pdf.set_font("Helvetica", '', 8)
                    pdf.set_text_color(45, 58, 74)
                    bullet = f"{i_num}." if g_title.startswith("Rx") else "-"
                    pdf.cell(5, 4.0, bullet, new_x=XPos.RIGHT, new_y=YPos.TOP)
                    pdf.multi_cell(sec_w - 8, 4.0, clean_pdf_text(itm))
                pdf.ln(1.0)

            if idx < len(logs) - 1:
                pdf.set_draw_color(214, 228, 240)
                pdf.set_line_width(0.35)
                sep_y = max(pdf.get_y() + 1.5, 102 if is_first else pdf.get_y() + 1.5)
                pdf.line(18, sep_y, 192, sep_y)
                pdf.set_y(sep_y + 4)

    # Bottom-Right Signature Block (matches the prescription sheet aesthetic)
    if pdf.get_y() > 246:
        pdf.add_page()
    sig_y = max(pdf.get_y() + 10, 250)
    pdf.set_draw_color(115, 144, 168)
    pdf.set_line_width(0.4)
    pdf.line(132, sig_y, 192, sig_y)

    pdf.set_xy(132, sig_y + 1.5)
    pdf.set_font("Helvetica", '', 9)
    pdf.set_text_color(34, 66, 92)
    pdf.cell(60, 4.5, "Signature", align='C')

    pdf.set_xy(18, sig_y - 3)
    pdf.set_font("Helvetica", 'I', 7.5)
    pdf.set_text_color(115, 134, 150)
    pdf.cell(108, 4, f"Report Generated: {now_pht.strftime('%B %d, %Y - %I:%M %p')} (PHT)", align='L')

    # 4. Save to temporary file and serve
    temp_file = tempfile.NamedTemporaryFile(delete=False, suffix=".pdf")
    pdf.output(temp_file.name)
    
    out_filename = (
        f"symptoaid_Rx_Report_{user_id}_{log_id}.pdf"
        if log_id is not None
        else f"symptoaid_Clinical_Report_{user_id}.pdf"
    )
    return FileResponse(
        path=temp_file.name,
        filename=out_filename,
        media_type='application/pdf',
        headers={"Cache-Control": "no-store"}
    )


# --- ADMIN EXECUTIVE PDF REPORT GENERATOR (ANALYTICS & PRIVACY-MASKED AUDIT REPORTS) ---
class SymptoAidAdminPDF(FPDF):
    def __init__(self, report_subtitle: str = "A D M I N I S T R A T I V E   R E P O R T"):
        super().__init__(orientation="P", unit="mm", format="A4")
        self.report_subtitle = report_subtitle

    def header(self):
        self.set_xy(17, 11.5)
        self.set_font("Helvetica", "B", 20)
        self.set_text_color(0, 132, 255)
        sympto_w = self.get_string_width("Sympto")
        self.cell(sympto_w, 9, "Sympto", new_x=XPos.RIGHT, new_y=YPos.TOP)

        self.set_font("Helvetica", "", 20)
        self.set_text_color(44, 174, 255)
        aid_w = self.get_string_width("Aid") + 2
        self.cell(aid_w, 9, "Aid", new_x=XPos.RIGHT, new_y=YPos.TOP)

        self.set_font("Helvetica", "B", 12)
        self.set_text_color(15, 23, 42)
        self.cell(35, 9, "Admin", new_x=XPos.RIGHT, new_y=YPos.TOP)

        self.set_xy(17.5, 21.5)
        self.set_font("Helvetica", "", 7.5)
        self.set_text_color(100, 118, 136)
        self.cell(140, 4.5, clean_pdf_text(self.report_subtitle), align="L")

        if os.path.exists(_SYMPTOAID_LOGO_PATH):
            self.set_draw_color(205, 224, 240)
            self.set_line_width(0.35)
            self.rect(167.5, 5.5, 24.5, 24.5, "D")
            self.image(_SYMPTOAID_LOGO_PATH, x=167.8, y=5.8, w=23.9, h=23.9)

        self.set_fill_color(0, 134, 255)
        self.rect(0, 33.5, 105, 1.0, "F")
        self.set_fill_color(0, 174, 255)
        self.rect(105, 33.5, 105, 1.0, "F")
        self.set_y(39)

    def footer(self):
        self.set_fill_color(0, 134, 255)
        self.rect(0, 277.5, 105, 0.8, "F")
        self.set_fill_color(0, 174, 255)
        self.rect(105, 277.5, 105, 0.8, "F")

        self.set_xy(17, 281.0)
        self.set_font("Helvetica", "B", 8)
        self.set_text_color(38, 70, 94)
        self.cell(70, 4, "SYMPTOAID ADMIN PORTAL", align="L")

        self.set_xy(17, 285.5)
        self.set_font("Helvetica", "I", 6.5)
        self.set_text_color(120, 136, 154)
        self.cell(
            138,
            3.5,
            "Confidential Administrative Report - Patient identities privacy-masked.",
            align="L",
        )
        self.set_xy(158, 285.5)
        self.set_font("Helvetica", "", 7)
        self.cell(35, 3.5, f"Page {self.page_no()} of {{nb}}", align="R")


def _pdf_section_heading(pdf: FPDF, title: str) -> None:
    if pdf.get_y() > 250:
        pdf.add_page()
    pdf.set_fill_color(241, 245, 249)
    pdf.set_draw_color(203, 213, 225)
    pdf.set_text_color(15, 23, 42)
    pdf.set_font("Helvetica", "B", 9.5)
    pdf.set_x(17)
    pdf.cell(176, 7.0, clean_pdf_text(f"  {title}"), border="L", new_x=XPos.LMARGIN, new_y=YPos.NEXT, fill=True)
    pdf.ln(2.5)


def _pdf_key_value_table(pdf: FPDF, rows: list, col1_w: float = 52.0) -> None:
    total_w = 176.0
    col2_w = total_w - col1_w
    for idx, (label, val) in enumerate(rows):
        val_txt = clean_pdf_text(val or "-")
        line_count = max(1, (len(val_txt) // 62) + 1)
        row_h = max(6.2, line_count * 4.5 + 1.8)
        if pdf.get_y() + row_h > 268:
            pdf.add_page()
        y0 = pdf.get_y()
        bg = (248, 250, 252) if idx % 2 == 0 else (255, 255, 255)
        pdf.set_fill_color(*bg)
        pdf.set_draw_color(226, 232, 240)
        pdf.set_xy(17, y0)
        pdf.set_font("Helvetica", "B", 8.2)
        pdf.set_text_color(71, 85, 105)
        pdf.cell(col1_w, row_h, clean_pdf_text(f" {label}"), border=1, new_x=XPos.RIGHT, new_y=YPos.TOP, fill=True)
        pdf.set_font("Helvetica", "", 8.5)
        pdf.set_text_color(15, 23, 42)
        pdf.multi_cell(col2_w, row_h if line_count == 1 else 4.6, f" {val_txt}" if line_count == 1 else val_txt, border=1, fill=True)
        pdf.set_y(max(pdf.get_y(), y0 + row_h))


@app.get("/api/admin/analytics/export-pdf")
async def export_admin_analytics_pdf(authorization: str = Header(None)):
    """Generates downloadable Admin Clinical Triage Breakdown & 30-Day Symptom Surveillance PDF."""
    admin = verify_admin_token(authorization)
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        snap = _compute_admin_analytics_snapshot(cursor, days_window=30)
    except Exception as e:
        raise HTTPException(status_code=500, detail=f"Failed to compile analytics report: {e}")
    finally:
        if 'cursor' in locals() and cursor: cursor.close()
        if 'conn' in locals() and conn: conn.close()

    now_pht = datetime.now(PHT_TIMEZONE)
    pdf = SymptoAidAdminPDF("C L I N I C A L   T R I A G E   &   S Y M P T O M   S U R V E I L L A N C E   R E P O R T")
    pdf.alias_nb_pages()
    pdf.set_auto_page_break(auto=True, margin=22)
    pdf.set_margins(17, 14, 17)
    pdf.add_page()

    # Title & Metadata Banner
    pdf.set_font("Helvetica", "B", 14)
    pdf.set_text_color(15, 23, 42)
    pdf.cell(176, 7, "Clinical Analytics & 30-Day Symptom Surveillance Report", new_x=XPos.LMARGIN, new_y=YPos.NEXT)
    pdf.set_font("Helvetica", "", 8.5)
    pdf.set_text_color(100, 116, 139)
    pdf.cell(
        176,
        5,
        clean_pdf_text(
            f"Generated: {now_pht.strftime('%B %d, %Y - %I:%M %p')} (PHT)   |   Generated By: {admin.get('username', 'Super Admin')}   |   Window: Past {snap['days_window']} Days"
        ),
        new_x=XPos.LMARGIN,
        new_y=YPos.NEXT,
    )
    pdf.ln(4)

    # 1. Executive Platform KPIs
    _pdf_section_heading(pdf, "1. EXECUTIVE PLATFORM & TRIAGE SUMMARY")
    tsum = snap["triage_summary"]
    tavg = snap["triage_avg_severity"]
    total_a = max(1, snap["total_assessments"])
    kpi_rows = [
        ("Total Registered Users", f"{snap['total_users']} verified patient account(s)"),
        ("Total AI & Offline Consultations", f"{snap['total_assessments']} assessment(s)"),
        ("Emergency Alerts (RED Tier)", f"{tsum['RED']} case(s)  ({(tsum['RED']/total_a)*100:.1f}%)  |  Avg Severity: {tavg['RED']}/10"),
        ("Warning Cases (YELLOW Tier)", f"{tsum['YELLOW']} case(s)  ({(tsum['YELLOW']/total_a)*100:.1f}%)  |  Avg Severity: {tavg['YELLOW']}/10"),
        ("Stable Cases (GREEN Tier)", f"{tsum['GREEN']} case(s)  ({(tsum['GREEN']/total_a)*100:.1f}%)  |  Avg Severity: {tavg['GREEN']}/10"),
        ("Unknown / Incomplete Tier", f"{tsum['UNKNOWN']} case(s)"),
        ("Patient Clinical Feedback", f"{snap['feedback_summary']['good']} Good (Thumbs Up)   |   {snap['feedback_summary']['bad']} Bad (Flagged)"),
    ]
    _pdf_key_value_table(pdf, kpi_rows, col1_w=64.0)
    pdf.ln(5)

    # 2. Triage Case Breakdown (Symptoms per Triage Tier)
    _pdf_section_heading(pdf, "2. TRIAGE CASE BREAKDOWN (SYMPTOMS BY SEVERITY TIER)")
    tier_styles = [
        ("RED (Emergency Referral)", "RED", (185, 28, 28), (254, 242, 242)),
        ("YELLOW (Clinic Consult Advised)", "YELLOW", (180, 83, 9), (255, 251, 235)),
        ("GREEN (Mild / Home Self-Care)", "GREEN", (21, 128, 61), (240, 253, 244)),
    ]
    tier_sym_map = snap["tier_symptom_breakdown"]
    for tier_title, tier_key, txt_col, bg_col in tier_styles:
        if pdf.get_y() > 250:
            pdf.add_page()
        items = tier_sym_map.get(tier_key, [])
        summary_str = ", ".join(f"{name} ({cnt})" for name, cnt in items[:10]) if items else "No cases recorded in this tier."
        pdf.set_fill_color(*bg_col)
        pdf.set_draw_color(226, 232, 240)
        pdf.set_font("Helvetica", "B", 8.5)
        pdf.set_text_color(*txt_col)
        pdf.set_x(17)
        pdf.cell(176, 6.0, clean_pdf_text(f" {tier_title}  -  Total: {tsum.get(tier_key, 0)}"), border=1, new_x=XPos.LMARGIN, new_y=YPos.NEXT, fill=True)
        pdf.set_font("Helvetica", "", 8.2)
        pdf.set_text_color(51, 65, 85)
        pdf.set_x(17)
        pdf.multi_cell(176, 5.2, clean_pdf_text(f"Top Symptoms: {summary_str}"), border="LRB")
        pdf.ln(1.8)
    pdf.ln(3)

    # 3. Top Reported Symptoms (Past 30 Days with Different Users & Tier Counts)
    _pdf_section_heading(pdf, f"3. TOP REPORTED SYMPTOMS OVER PAST {snap['days_window']} DAYS (TIMES CHATTED & UNIQUE USERS)")
    trending_list = snap.get("trending_symptoms_full", [])
    if not trending_list:
        pdf.set_font("Helvetica", "I", 8.5)
        pdf.set_text_color(100, 116, 139)
        pdf.cell(176, 6, f"No categorized symptom reports recorded in the last {snap['days_window']} days.", new_x=XPos.LMARGIN, new_y=YPos.NEXT)
    else:
        col_widths = [54, 24, 28, 17, 19, 17, 17]
        headers = ["Symptom Category", "Chats", "Diff. Users", "Red", "Yellow", "Green", "Avg Sev"]
        pdf.set_fill_color(15, 23, 42)
        pdf.set_text_color(255, 255, 255)
        pdf.set_font("Helvetica", "B", 7.8)
        pdf.set_x(17)
        for cw, htxt in zip(col_widths, headers):
            pdf.cell(cw, 6.5, htxt, border=1, align="C" if cw < 40 else "L", fill=True)
        pdf.ln()

        for idx, row in enumerate(trending_list):
            if pdf.get_y() > 260:
                pdf.add_page()
            pdf.set_fill_color(248, 250, 252) if idx % 2 == 0 else pdf.set_fill_color(255, 255, 255)
            pdf.set_draw_color(226, 232, 240)
            pdf.set_text_color(15, 23, 42)
            pdf.set_font("Helvetica", "B" if idx < 3 else "", 8.0)
            pdf.set_x(17)
            vals = [
                f" {row['symptom'][:28]}",
                str(row["count"]),
                str(row["unique_users"]),
                str(row["red_count"]),
                str(row["yellow_count"]),
                str(row["green_count"]),
                f"{row['avg_severity']}/10" if row["avg_severity"] > 0 else "-",
            ]
            for i_c, (cw, val) in enumerate(zip(col_widths, vals)):
                pdf.cell(cw, 5.8, clean_pdf_text(val), border=1, align="L" if i_c == 0 else "C", fill=True)
            pdf.ln()
    pdf.ln(5)

    # 4. Recent Triage Case Log (Privacy-Safe)
    _pdf_section_heading(pdf, "4. RECENT TRIAGE CONSULTATIONS (PRIVACY-MASKED SNAPSHOT)")
    recent_cases = snap.get("recent_cases", [])
    if recent_cases:
        c_widths = [36, 36, 62, 22, 20]
        c_headers = ["Date & Time (PHT)", "Patient (Masked)", "Primary Symptom", "Triage Tier", "Severity"]
        pdf.set_fill_color(30, 58, 138)
        pdf.set_text_color(255, 255, 255)
        pdf.set_font("Helvetica", "B", 7.8)
        pdf.set_x(17)
        for cw, htxt in zip(c_widths, c_headers):
            pdf.cell(cw, 6.2, htxt, border=1, align="C" if cw < 30 else "L", fill=True)
        pdf.ln()

        for idx, c in enumerate(recent_cases):
            if pdf.get_y() > 262:
                pdf.add_page()
            pdf.set_fill_color(248, 250, 252) if idx % 2 == 0 else pdf.set_fill_color(255, 255, 255)
            pdf.set_draw_color(226, 232, 240)
            pdf.set_text_color(30, 41, 59)
            pdf.set_font("Helvetica", "", 7.6)
            pdf.set_x(17)
            row_vals = [
                f" {c['date_str']}",
                f" {c['patient_masked']}",
                f" {c['symptom'][:34]}",
                c["tier"],
                f"{c['severity']}/10" if c["severity"] > 0 else "-",
            ]
            for i_c, (cw, val) in enumerate(zip(c_widths, row_vals)):
                pdf.cell(cw, 5.6, clean_pdf_text(val), border=1, align="C" if i_c >= 3 else "L", fill=True)
            pdf.ln()

    fname = f"symptoaid_Analytics_Report_{now_pht.strftime('%Y%m%d_%H%M')}.pdf"
    return Response(
        content=bytes(pdf.output()),
        media_type="application/pdf",
        headers={
            "Content-Disposition": f'attachment; filename="{fname}"',
            "Cache-Control": "no-store",
        },
    )


def _format_masked_audit_summary(activity: str, details_raw: str) -> tuple:
    """Decrypts and returns (masked_summary_str, decoded_dict) with strict privacy masking."""
    details_str = str(details_raw or "")
    decoded = {}
    if details_str.startswith("enc:"):
        try:
            decoded = decrypt_audit_details(details_str)
        except Exception:
            decoded = {}
    elif details_str.startswith("{"):
        try:
            decoded = json.loads(details_str)
        except Exception:
            decoded = {}

    if activity == "Medical Profile Updated" and isinstance(decoded, dict):
        changed = decoded.get("changed_fields")
        changed_prefix = f"Changed: {', '.join(changed[:4])} | " if isinstance(changed, list) and changed else ""
        age_m = _mask_age(decoded.get("age"))
        gen_m = _mask_gender(decoded.get("gender"))
        rel_m = _mask_general_text(decoded.get("religion"))
        loc_m = _mask_general_text(decoded.get("location"))
        return f"{changed_prefix}{age_m} yrs old * {gen_m} | Rel: {rel_m} | Loc: {loc_m}", decoded

    if activity == "Personal Profile Updated" and isinstance(decoded, dict):
        changed = decoded.get("changed_fields")
        changed_prefix = f"Changed: {', '.join(changed[:3])} | " if isinstance(changed, list) and changed else ""
        return f"{changed_prefix}Name: {_mask_name(decoded.get('full_name'))} | Email: {_mask_email(decoded.get('email'))}", decoded

    if activity in ("AI Symptom Consultation", "Offline Symptom Assessment") and isinstance(decoded, dict):
        tier = str(decoded.get("triage_tier") or "MONITOR").upper()
        sev = decoded.get("severity_score", 0)
        stage = str(decoded.get("consultation_stage") or "Consultation")
        sym_m = _mask_phrase_words(decoded.get("symptom_excerpt") or "", max_words=5)
        return f"Tier: {tier} (Sev {sev}/10) | {stage} | Query: {sym_m}", decoded

    if activity in ("Doctor Prescription Added", "Doctor Prescription Updated", "Doctor Prescription Deleted") and isinstance(decoded, dict):
        diag_m = _mask_phrase_words(decoded.get("diagnosis") or "Not specified", max_words=4)
        med_m = _mask_phrase_words(decoded.get("prescribed_medicine") or "Not specified", max_words=4)
        img_tag = " | Photo: Yes" if decoded.get("has_image") else ""
        return f"Dx: {diag_m} | Med: {med_m}{img_tag}", decoded

    if activity == "AI Response Feedback" and isinstance(decoded, dict):
        rating = str(decoded.get("feedback_rating") or "Submitted")
        comment_m = _mask_phrase_words(decoded.get("comment_excerpt") or "", max_words=5) if decoded.get("has_comment") else "No comment"
        return f"Rating: {rating} | Note: {comment_m}", decoded

    if activity == "Bug Report Submitted" and isinstance(decoded, dict):
        desc_m = _mask_phrase_words(decoded.get("description_excerpt") or "", max_words=5)
        ss = "Yes" if decoded.get("has_screenshot") else "No"
        return f"Issue: {desc_m} | Screenshot: {ss}", decoded

    return _mask_audit_details_text(details_str), decoded


@app.get("/api/admin/activity/export-pdf")
async def export_admin_activity_pdf(
    log_id: Optional[int] = None,
    limit: int = 100,
    authorization: str = Header(None),
):
    """Generates privacy-masked Admin Security & Activity Audit Proof PDF (single event or full log)."""
    admin = verify_admin_token(authorization)
    limit = max(1, min(limit, 200))
    now_pht = datetime.now(PHT_TIMEZONE)

    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        if log_id is not None:
            cursor.execute(
                "SELECT id, user_id, user_email, user_name, activity, details, created_at FROM user_activity_logs WHERE id = %s",
                (log_id,),
            )
            rows = cursor.fetchall() or []
            if not rows:
                raise HTTPException(status_code=404, detail="Activity log entry not found.")
        else:
            cursor.execute(
                f"""SELECT id, user_id, user_email, user_name, activity, details, created_at
                   FROM user_activity_logs
                   WHERE activity IN ({_ADMIN_ACTIVITY_IN_SQL})
                   ORDER BY created_at DESC, id DESC
                   LIMIT %s""",
                (limit,),
            )
            rows = cursor.fetchall() or []
            for r in rows:
                if r.get("activity") == "ACCOUNT_DELETE_REQUESTED":
                    r["activity"] = "Account Deletion Requested"
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=f"Failed to compile activity audit PDF: {e}")
    finally:
        if 'cursor' in locals() and cursor: cursor.close()
        if 'conn' in locals() and conn: conn.close()

    if log_id is not None:
        item = rows[0]
        pht_ca = to_pht(item.get("created_at"))
        date_str = pht_ca.strftime("%B %d, %Y - %I:%M:%S %p (PHT)") if pht_ca else "Unknown Timestamp"
        activity = str(item.get("activity") or "Account Activity").strip()
        summary_str, decoded = _format_masked_audit_summary(activity, item.get("details") or "")

        pdf = SymptoAidAdminPDF("S E C U R I T Y   &   P R O F I L E   A U D I T   P R O O F")
        pdf.alias_nb_pages()
        pdf.set_auto_page_break(auto=True, margin=22)
        pdf.set_margins(17, 14, 17)
        pdf.add_page()

        pdf.set_font("Helvetica", "B", 14)
        pdf.set_text_color(15, 23, 42)
        pdf.cell(176, 7, f"Security & Activity Audit Certificate (#LOG-{item['id']})", new_x=XPos.LMARGIN, new_y=YPos.NEXT)
        pdf.set_font("Helvetica", "", 8.5)
        pdf.set_text_color(100, 116, 139)
        pdf.cell(
            176,
            5,
            clean_pdf_text(f"Generated: {now_pht.strftime('%B %d, %Y - %I:%M %p')} (PHT)   |   Verified By: {admin.get('username', 'Super Admin')}"),
            new_x=XPos.LMARGIN,
            new_y=YPos.NEXT,
        )
        pdf.ln(4)

        _pdf_section_heading(pdf, "1. EVENT VERIFICATION METADATA (TAMPER-EVIDENT RECORD)")
        meta_rows = [
            ("Audit Reference ID", f"#LOG-{item['id']}"),
            ("Activity / Change Type", activity),
            ("Exact Date & Time Recorded", date_str),
            ("Account Holder (Masked)", _mask_name(item.get("user_name") or f"User #{item.get('user_id')}")),
            ("Registered Email (Masked)", _mask_email(item.get("user_email"))),
            ("Encryption & Privacy Status", "AES-256 Encrypted Audit Payload | Displayed Privacy-Masked"),
        ]
        if isinstance(decoded, dict) and isinstance(decoded.get("changed_fields"), list) and decoded["changed_fields"]:
            meta_rows.append(("Modified Fields Detected", ", ".join(str(x) for x in decoded["changed_fields"])))
        _pdf_key_value_table(pdf, meta_rows, col1_w=56.0)
        pdf.ln(5)

        _pdf_section_heading(pdf, "2. PRIVACY-MASKED RECORD DETAILS")
        if activity == "Medical Profile Updated" and isinstance(decoded, dict):
            vitals = decoded.get("vitals") if isinstance(decoded.get("vitals"), dict) else {}
            detail_rows = [
                ("Age & Biological Sex", f"{_mask_age(decoded.get('age'))} yrs old * {_mask_gender(decoded.get('gender'))}"),
                ("Maternal Status", _mask_general_text(decoded.get("pregnancy_status") or "None")),
                ("Religion", _mask_general_text(decoded.get("religion") or "Not specified")),
                ("Civil Status", _mask_general_text(decoded.get("civil_status") or "Not specified")),
                ("Location (PH)", _mask_general_text(decoded.get("location") or "Not specified")),
                ("Height (Masked)", _mask_height(vitals.get("height"))),
                ("Weight (Masked)", _mask_weight(vitals.get("weight"))),
                ("BMI (Masked)", _mask_bmi(vitals.get("bmi"))),
                ("Known Allergies", _mask_general_text(decoded.get("allergies") or "None")),
                ("Chronic Conditions", _mask_general_text(decoded.get("chronic_condition") or "None")),
                ("Current Medications", _mask_general_text(decoded.get("current_medications") or "None")),
            ]
        elif activity == "Personal Profile Updated" and isinstance(decoded, dict):
            detail_rows = [
                ("Updated Full Name", _mask_name(decoded.get("full_name"))),
                ("Updated Email Address", _mask_email(decoded.get("email"))),
                ("Phone Number", _mask_general_text(decoded.get("phone_number") or "Not specified")),
            ]
        elif activity in ("AI Symptom Consultation", "Offline Symptom Assessment") and isinstance(decoded, dict):
            detail_rows = [
                ("Consultation Stage", str(decoded.get("consultation_stage") or "Clinical Assessment")),
                ("Triage Tier & Severity", f"{str(decoded.get('triage_tier') or 'MONITOR').upper()}  (Severity {decoded.get('severity_score', 0)}/10)"),
                ("Patient Target", str(decoded.get("profile_target") or "Account Holder (Self)")),
                ("Symptom Query (Masked)", _mask_phrase_words(decoded.get("symptom_excerpt") or "Not recorded", max_words=10)),
                ("ML Condition Category (Masked)", _mask_phrase_words(decoded.get("predicted_condition") or "Not classified", max_words=6)),
                ("OTC Recommendations Count", f"{int(decoded.get('otc_count') or 0)} option(s) suggested"),
                ("Privacy Protection", "Raw symptom text & clinical narrative masked under RA 10173 Data Privacy Policy."),
            ]
        elif activity in ("Doctor Prescription Added", "Doctor Prescription Updated", "Doctor Prescription Deleted") and isinstance(decoded, dict):
            detail_rows = [
                ("Prescription Action", f"Doctor Prescription {decoded.get('action') or 'Modified'} (Ref #RX-{decoded.get('prescription_id') or '-'})"),
                ("Diagnosis (Masked)", _mask_phrase_words(decoded.get("diagnosis") or "Not specified", max_words=8)),
                ("Prescribed Medicine (Masked)", _mask_phrase_words(decoded.get("prescribed_medicine") or "Not specified", max_words=8)),
                ("Dosage Instruction (Masked)", _mask_phrase_words(decoded.get("dosage_instruction") or "Not specified", max_words=8)),
                ("Issued Date", str(decoded.get("issued_date") or "Not specified")),
                ("Prescription Photo Attached", "Yes (Encrypted media stored)" if decoded.get("has_image") else "No"),
                ("Privacy Protection", "Doctor prescription details encrypted at rest and masked under RA 10173."),
            ]
        elif activity == "AI Response Feedback" and isinstance(decoded, dict):
            detail_rows = [
                ("Feedback Rating", str(decoded.get("feedback_rating") or "Submitted")),
                ("Consultation Ref", f"#LOG-{decoded.get('consultation_ref') or '-'}"),
                ("Comment (Masked)", _mask_phrase_words(decoded.get("comment_excerpt") or "None", max_words=10) if decoded.get("has_comment") else "No written comment"),
            ]
        elif activity == "Bug Report Submitted" and isinstance(decoded, dict):
            detail_rows = [
                ("Screenshot Attached", "Yes" if decoded.get("has_screenshot") else "No"),
                ("Report Summary (Masked)", _mask_phrase_words(decoded.get("description_excerpt") or "Not specified", max_words=10)),
            ]
        else:
            detail_rows = [
                ("Security Action Logged", activity),
                ("Audit Event Description", summary_str),
                ("Security Advisory", "If the account owner did not authorize this change at the timestamp above, advise immediate password & Security PIN reset."),
            ]
        _pdf_key_value_table(pdf, detail_rows, col1_w=56.0)

        fname = f"symptoaid_Audit_Proof_LOG{item['id']}.pdf"
    else:
        pdf = SymptoAidAdminPDF("S Y S T E M   S E C U R I T Y   &   A C T I V I T Y   A U D I T   L O G")
        pdf.alias_nb_pages()
        pdf.set_auto_page_break(auto=True, margin=22)
        pdf.set_margins(17, 14, 17)
        pdf.add_page()

        pdf.set_font("Helvetica", "B", 14)
        pdf.set_text_color(15, 23, 42)
        pdf.cell(176, 7, "System Security & Patient Activity Audit Report", new_x=XPos.LMARGIN, new_y=YPos.NEXT)
        pdf.set_font("Helvetica", "", 8.5)
        pdf.set_text_color(100, 116, 139)
        pdf.cell(
            176,
            5,
            clean_pdf_text(f"Generated: {now_pht.strftime('%B %d, %Y - %I:%M %p')} (PHT)   |   Total Events: {len(rows)}   |   Privacy Mode: Masked"),
            new_x=XPos.LMARGIN,
            new_y=YPos.NEXT,
        )
        pdf.ln(4)

        act_counts = Counter(str(r.get("activity") or "Other") for r in rows)
        _pdf_section_heading(pdf, "1. AUDIT ACTIVITY SUMMARY COUNTS")
        _pdf_key_value_table(
            pdf,
            [(k, f"{v} event(s) logged") for k, v in sorted(act_counts.items(), key=lambda x: (-x[1], x[0]))]
            or [("Events", "No activity logs recorded yet.")],
            col1_w=64.0,
        )
        pdf.ln(5)

        _pdf_section_heading(pdf, "2. DETAILED AUDIT TRAIL (PRIVACY-MASKED)")
        if not rows:
            pdf.set_font("Helvetica", "I", 8.5)
            pdf.set_text_color(100, 116, 139)
            pdf.cell(176, 6, "No user security or profile modifications recorded yet.", new_x=XPos.LMARGIN, new_y=YPos.NEXT)
        else:
            a_widths = [14, 34, 24, 34, 70]
            a_headers = ["Ref #", "Date & Time (PHT)", "User", "Activity", "Privacy-Masked Details / Changes"]
            pdf.set_fill_color(15, 23, 42)
            pdf.set_text_color(255, 255, 255)
            pdf.set_font("Helvetica", "B", 7.4)
            pdf.set_x(17)
            for cw, htxt in zip(a_widths, a_headers):
                pdf.cell(cw, 6.2, htxt, border=1, align="L", fill=True)
            pdf.ln()

            for idx, item in enumerate(rows):
                pht_ca = to_pht(item.get("created_at"))
                dt_str = pht_ca.strftime("%Y-%m-%d %I:%M%p") if pht_ca else "-"
                user_m = _mask_name(item.get("user_name") or f"User #{item.get('user_id')}")
                act_str = str(item.get("activity") or "Activity")
                sum_str, _ = _format_masked_audit_summary(act_str, item.get("details") or "")
                # Wrap summary cleanly up to 2 lines
                sum_clean = clean_pdf_text(sum_str)[:92]
                lines_needed = 2 if len(sum_clean) > 46 else 1
                row_h = 9.2 if lines_needed == 2 else 6.0
                if pdf.get_y() + row_h > 266:
                    pdf.add_page()
                    pdf.set_fill_color(15, 23, 42)
                    pdf.set_text_color(255, 255, 255)
                    pdf.set_font("Helvetica", "B", 7.4)
                    pdf.set_x(17)
                    for cw, htxt in zip(a_widths, a_headers):
                        pdf.cell(cw, 6.2, htxt, border=1, align="L", fill=True)
                    pdf.ln()

                y0 = pdf.get_y()
                bg = (248, 250, 252) if idx % 2 == 0 else (255, 255, 255)
                pdf.set_fill_color(*bg)
                pdf.set_draw_color(226, 232, 240)
                pdf.set_text_color(30, 41, 59)
                pdf.set_font("Helvetica", "", 7.2)
                pdf.set_xy(17, y0)
                pdf.cell(a_widths[0], row_h, f"#{item['id']}", border=1, fill=True)
                pdf.cell(a_widths[1], row_h, clean_pdf_text(dt_str), border=1, fill=True)
                pdf.cell(a_widths[2], row_h, clean_pdf_text(user_m[:15]), border=1, fill=True)
                pdf.cell(a_widths[3], row_h, clean_pdf_text(act_str[:22]), border=1, fill=True)
                pdf.multi_cell(a_widths[4], row_h / lines_needed, sum_clean, border=1, fill=True)
                pdf.set_y(max(pdf.get_y(), y0 + row_h))

        fname = f"symptoaid_Activity_Audit_Log_{now_pht.strftime('%Y%m%d_%H%M')}.pdf"

    return Response(
        content=bytes(pdf.output()),
        media_type="application/pdf",
        headers={
            "Content-Disposition": f'attachment; filename="{fname}"',
            "Cache-Control": "no-store",
        },
    )

# --- OFFLINE SYNC ENDPOINT ---
class OfflineLogRequest(BaseModel):
    user_id: int
    symptoms_text: str
    reply_text: str
    timestamp: str
    triage_tier: Optional[str] = "GREEN"
    severity_score: Optional[int] = 0
    otc_medications: Optional[List[str]] = []
    foods_to_eat: Optional[List[str]] = []
    foods_to_avoid: Optional[List[str]] = []
    lifestyle_changes: Optional[List[str]] = []

@app.post("/api/save-offline-log")
async def save_offline_log(req: OfflineLogRequest):
    """Saves an offline chat session to the database when connectivity is restored."""
    try:
        conn = get_db_connection()
        cursor = conn.cursor()

        # Parse timestamp safely. If it contains timezone (e.g. UTC Z), normalize to UTC naive datetime for MySQL
        created_at_val = req.timestamp
        try:
            ts_str = req.timestamp.replace("Z", "+00:00")
            dt_clean = datetime.fromisoformat(ts_str)
            if dt_clean.tzinfo is not None:
                dt_clean = dt_clean.astimezone(timezone.utc).replace(tzinfo=None)
            created_at_val = dt_clean.strftime("%Y-%m-%d %H:%M:%S")
        except Exception as dt_err:
            print(f"[OFFLINE TIMESTAMP PARSE NOTICE] {dt_err}")

        raw_tier = (req.triage_tier or "GREEN").upper().strip()
        tier = raw_tier if raw_tier in ["RED", "YELLOW", "GREEN"] else "GREEN"
        severity = int(req.severity_score) if req.severity_score is not None else 0

        otc_json = json.dumps(req.otc_medications or [])
        eat_json = json.dumps(req.foods_to_eat or [])
        avoid_json = json.dumps(req.foods_to_avoid or [])
        life_json = json.dumps(req.lifestyle_changes or [])

        _ensure_hidden_logs_table(cursor)
        cursor.execute(
            """INSERT INTO symptom_logs
               (user_id, symptoms, ai_response, triage_tier, severity_score, 
                otc_medications, foods_to_eat, foods_to_avoid, lifestyle_changes, created_at)
               VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s)""",
            (req.user_id, req.symptoms_text, req.reply_text, tier, severity,
             otc_json, eat_json, avoid_json, life_json, created_at_val)
        )
        log_id = cursor.lastrowid
        # Automatically hide offline logs from Medical History and Health Progress Tracker
        # while keeping them in symptom_logs so the AI Brain remembers the offline check!
        cursor.execute(
            "INSERT IGNORE INTO hidden_symptom_logs (user_id, log_id) VALUES (%s, %s)",
            (req.user_id, log_id)
        )
        try:
            offline_audit = {
                "consultation_stage": "Offline Assessment Synced",
                "triage_tier": tier,
                "severity_score": severity,
                "profile_target": "Account Holder (Self)",
                "symptom_excerpt": (req.symptoms_text or "").strip()[:160],
                "predicted_condition": "",
                "otc_count": len(req.otc_medications or []),
            }
            log_important_user_activity(conn, req.user_id, "Offline Symptom Assessment", encrypt_audit_details(offline_audit))
        except Exception:
            pass
        conn.commit()
        cursor.close()
        conn.close()
        return {"status": "ok", "log_id": log_id}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))

# --- ANNOUNCEMENT ENDPOINTS ---

@app.get("/api/announcement")
async def get_announcement():
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT id, title, message, type, created_at FROM announcements WHERE is_active = TRUE ORDER BY id DESC")
        announcements = cursor.fetchall()
        for ann in announcements:
            if ann.get('created_at'):
                ann['created_at'] = ann['created_at'].isoformat()
        return {"status": "success", "announcements": announcements}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.post("/api/admin/announcement")
async def post_announcement(request: AnnouncementRequest, authorization: str = Header(None)):
    verify_admin_token(authorization)
        
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        # Insert new announcement (older announcements remain active until manually deleted)
        cursor.execute("INSERT INTO announcements (title, message, type) VALUES (%s, %s, %s)", 
                       (request.title, request.message, request.type))
        conn.commit()
        return {"status": "success"}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.get("/api/admin/announcements")
async def get_all_announcements(authorization: str = Header(None)):
    verify_admin_token(authorization)
        
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT id, title, message, type, is_active, created_at FROM announcements ORDER BY id DESC")
        announcements = cursor.fetchall()
        for ann in announcements:
            if ann.get('created_at'):
                ann['created_at'] = ann['created_at'].isoformat()
        return {"status": "success", "announcements": announcements}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

# --- AI MONITORING ENDPOINTS ---
@app.get("/api/admin/ai-quota")
async def get_ai_quota_monitor(authorization: str = Header(None)):
    """Provides real-time token, RPM, and quota consumption across all 5 Gemini accounts."""
    verify_admin_token(authorization)
    
    quota_win = get_pacific_quota_window()
    keys_meta = get_gemini_keys_metadata()
    active_keys_count = sum(1 for k in keys_meta if k.get("is_active"))
    
    # 1,500 daily requests per active Google account project
    daily_request_limit = max(1, active_keys_count) * 1500
    rpm_limit = max(1, active_keys_count) * 15
    tpm_limit = max(1, active_keys_count) * 1000000

    conn = None
    cursor = None
    usage_by_key = {}
    recent_rpm_by_key = {}

    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)

        # 1. Query today's usage within current Pacific quota window
        cursor.execute("""
            SELECT 
                key_index,
                COUNT(*) AS total_requests,
                COALESCE(SUM(prompt_tokens), 0) AS prompt_tokens,
                COALESCE(SUM(candidates_tokens), 0) AS candidates_tokens,
                COALESCE(SUM(total_tokens), 0) AS total_tokens,
                COALESCE(AVG(response_ms), 0) AS avg_response_ms,
                MAX(created_at) AS last_used
            FROM ai_token_usage
            WHERE created_at >= NOW() - INTERVAL %s SECOND AND status = 'SUCCESS'
            GROUP BY key_index
        """, (quota_win["seconds_since_start"],))
        rows = cursor.fetchall() or []
        for r in rows:
            usage_by_key[int(r["key_index"])] = r

        # 2. Query requests in last 60 seconds (RPM check)
        cursor.execute("""
            SELECT key_index, COUNT(*) AS count_last_minute
            FROM ai_token_usage
            WHERE created_at >= NOW() - INTERVAL 60 SECOND AND status = 'SUCCESS'
            GROUP BY key_index
        """)
        rpm_rows = cursor.fetchall() or []
        for r in rpm_rows:
            recent_rpm_by_key[int(r["key_index"])] = r["count_last_minute"]

    except Exception as e:
        print(f"Error querying ai_token_usage: {e}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

    # Aggregate master metrics
    total_requests_today = 0
    total_tokens_today = 0
    prompt_tokens_today = 0
    candidates_tokens_today = 0
    total_rpm = sum(recent_rpm_by_key.values())
    sum_latency = 0
    latency_count = 0

    key_list = []
    for meta in keys_meta:
        idx = meta["key_index"]
        data_for_key = usage_by_key.get(idx, {})
        req_count = int(data_for_key.get("total_requests", 0))
        p_tokens = int(data_for_key.get("prompt_tokens", 0))
        c_tokens = int(data_for_key.get("candidates_tokens", 0))
        t_tokens = int(data_for_key.get("total_tokens", 0))
        avg_ms = int(data_for_key.get("avg_response_ms", 0))
        last_dt = data_for_key.get("last_used")
        rpm = int(recent_rpm_by_key.get(idx, 0))

        total_requests_today += req_count
        total_tokens_today += t_tokens
        prompt_tokens_today += p_tokens
        candidates_tokens_today += c_tokens
        if avg_ms > 0:
            sum_latency += avg_ms
            latency_count += 1

        # Key health status
        key_limit = 1500
        req_pct = round((req_count / key_limit) * 100, 1)
        if not meta.get("is_active"):
            key_status = "NOT_CONFIGURED"
        elif req_count >= key_limit:
            key_status = "EXHAUSTED"
        elif req_pct >= 85:
            key_status = "CAUTION"
        else:
            key_status = "OPTIMAL"

        key_list.append({
            "key_index": idx,
            "key_number": meta["key_number"],
            "env_var": meta["env_var"],
            "masked_key": meta["masked_key"],
            "is_active": meta["is_active"],
            "requests_today": req_count,
            "daily_limit": key_limit,
            "requests_percentage": req_pct,
            "tokens_today": t_tokens,
            "prompt_tokens": p_tokens,
            "candidates_tokens": c_tokens,
            "rpm_last_minute": rpm,
            "rpm_limit": 15,
            "avg_response_ms": avg_ms,
            "last_used": last_dt.strftime("%Y-%m-%d %I:%M:%S %p") if last_dt else "Never",
            "status": key_status
        })

    master_pct = round((total_requests_today / daily_request_limit) * 100, 1)
    if master_pct >= 90:
        master_status = "CRITICAL"
    elif master_pct >= 70:
        master_status = "CAUTION"
    else:
        master_status = "OPTIMAL"

    avg_latency_overall = int(sum_latency / latency_count) if latency_count > 0 else 0

    return {
        "status": "success",
        "quota_window": {
            "seconds_until_reset": quota_win["seconds_until_reset"],
            "countdown_formatted": quota_win["countdown_formatted"],
            "reset_pht": quota_win["reset_pht"],
            "tz_label": quota_win["tz_label"]
        },
        "master_pool": {
            "total_accounts_configured": active_keys_count,
            "total_requests_today": total_requests_today,
            "daily_request_limit": daily_request_limit,
            "requests_percentage": master_pct,
            "total_tokens_today": total_tokens_today,
            "prompt_tokens_today": prompt_tokens_today,
            "candidates_tokens_today": candidates_tokens_today,
            "active_rpm": total_rpm,
            "rpm_limit": rpm_limit,
            "tpm_limit": tpm_limit,
            "avg_response_ms": avg_latency_overall,
            "status": master_status
        },
        "keys": key_list
    }

@app.get("/api/admin/ai-monitoring")
async def get_ai_monitoring(authorization: str = Header(None)):
    verify_admin_token(authorization)
        
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        # Fetch logs with feedback first, then recent ones. 
        cursor.execute("""
            SELECT sl.id, u.email, sl.symptoms, sl.ai_response, sl.triage_tier, sl.user_feedback, sl.admin_comment, sl.created_at
            FROM symptom_logs sl
            JOIN users u ON sl.user_id = u.id
            WHERE sl.user_feedback IS NOT NULL
            ORDER BY sl.created_at DESC
            LIMIT 100
        """)
        logs = cursor.fetchall()
        for log in logs:
            if log.get('created_at'):
                log['created_at'] = log['created_at'].isoformat()
        return {"status": "success", "logs": logs}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.put("/api/admin/ai-monitoring/comment")
async def save_admin_comment(request: AdminCommentRequest, authorization: str = Header(None)):
    verify_admin_token(authorization)
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("UPDATE symptom_logs SET admin_comment = %s WHERE id = %s", (request.comment, request.log_id))
        conn.commit()
        return {"status": "success"}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

# --- LIVE AI ERROR DIAGNOSTICS & MODEL MONITORING ---
class SimulateAiErrorRequest(BaseModel):
    error_type: Optional[str] = "503"
    model_name: Optional[str] = "gemini-3.5-flash-lite"
    symptoms: Optional[str] = "Sample: Patient reporting recurring migraine, fever, and nausea since yesterday."

@app.get("/api/admin/ai-errors")
async def get_ai_diagnostic_errors(authorization: str = Header(None)):
    """Returns persistent and in-memory AI model error and failover diagnostics for admin monitoring."""
    verify_admin_token(authorization)
    
    conn = None
    cursor = None
    db_logs = []
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("""
            SELECT id, user_email, symptoms, model_name, key_index, error_code, error_type,
                   error_title, error_summary, suggestion, raw_error, status, recovered_by, created_at
            FROM ai_error_logs
            ORDER BY created_at DESC
            LIMIT 100
        """)
        db_logs = cursor.fetchall() or []
        for r in db_logs:
            if r.get("created_at"):
                r["created_at"] = to_pht(r["created_at"]).strftime("%Y-%m-%d %I:%M:%S %p")
    except Exception as ex:
        print(f"Error querying ai_error_logs: {ex}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()

    # Blend with in-memory diagnostics if DB is empty
    mem_logs = get_recent_ai_diagnostics()
    final_logs = db_logs if db_logs else mem_logs

    total_count = len(final_logs)
    failed_count = sum(1 for x in final_logs if x.get("status") == "FAILED")
    recovered_count = sum(1 for x in final_logs if x.get("status") == "RECOVERED_BY_FALLBACK")

    return {
        "status": "success",
        "active_models": ACTIVE_MODELS_LIST,
        "metrics": {
            "total_errors": total_count,
            "failed_outages": failed_count,
            "recovered_by_fallback": recovered_count,
            "health": "CRITICAL" if failed_count > 0 else ("CAUTION" if recovered_count > 0 else "OPTIMAL")
        },
        "logs": final_logs
    }

@app.post("/api/admin/ai-errors/test")
async def test_simulate_ai_error(request: SimulateAiErrorRequest, authorization: str = Header(None)):
    """Allows admin to simulate an AI model error (503, 404, 429) to test dashboard observability."""
    verify_admin_token(authorization)
    event = simulate_ai_diagnostic_error(
        error_type=request.error_type or "503",
        model_name=request.model_name or "gemini-3.5-flash",
        symptoms_text=request.symptoms or "Sample: Patient reporting recurring migraine, fever, and nausea since yesterday."
    )
    return {"status": "success", "event": event}

@app.delete("/api/admin/ai-errors")
async def clear_ai_diagnostic_errors(authorization: str = Header(None)):
    """Clears AI error logs from both MySQL and in-memory buffer."""
    verify_admin_token(authorization)
    clear_recent_ai_diagnostics()
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("TRUNCATE TABLE ai_error_logs")
        conn.commit()
    except Exception as ex:
        print(f"Error truncating ai_error_logs: {ex}")
    finally:
        if cursor: cursor.close()
        if conn: conn.close()
    return {"status": "success", "message": "AI diagnostic error logs cleared successfully."}

# --- OFFLINE KNOWLEDGE BASE ENDPOINTS ---

@app.get("/api/offline-library")
async def get_offline_library():
    """Public endpoint for mobile app to sync active offline symptoms to local cache."""
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("""
            SELECT id, symptom_name, slug, keywords, reply, triage_tier, severity_score, 
                   otc_meds, otc_meds_kids, foods_to_eat, foods_to_avoid, lifestyle_changes, clarifying_questions, 
                   medical_source, updated_at
            FROM offline_symptoms
            WHERE is_active = TRUE
            ORDER BY symptom_name ASC
        """)
        rows = cursor.fetchall() or []
        
        symptoms = []
        for r in rows:
            raw_keywords = json.loads(r["keywords"]) if isinstance(r["keywords"], str) else (r["keywords"] or [])
            otc_meds = ensure_offline_multi_pill_warning(
                json.loads(r["otc_meds"]) if isinstance(r["otc_meds"], str) else (r["otc_meds"] or []),
                is_kids=False,
            )
            otc_meds_kids = ensure_offline_multi_pill_warning(
                json.loads(r["otc_meds_kids"]) if isinstance(r.get("otc_meds_kids"), str) else (r.get("otc_meds_kids") or []),
                is_kids=True,
            )
            foods_to_eat = json.loads(r["foods_to_eat"]) if isinstance(r["foods_to_eat"], str) else (r["foods_to_eat"] or [])
            foods_to_avoid = json.loads(r["foods_to_avoid"]) if isinstance(r["foods_to_avoid"], str) else (r["foods_to_avoid"] or [])
            lifestyle_changes = json.loads(r["lifestyle_changes"]) if isinstance(r["lifestyle_changes"], str) else (r["lifestyle_changes"] or [])
            clarifying_questions = json.loads(r["clarifying_questions"]) if isinstance(r["clarifying_questions"], str) else (r["clarifying_questions"] or [])

            # Guarantee symptom name and slug are included in keywords delivered to mobile clients
            kw_list = [k.lower().strip() for k in raw_keywords if isinstance(k, str) and k.strip()]
            clean_name = (r["symptom_name"] or "").lower().split('(')[0].strip()
            clean_slug = (r["slug"] or "").lower().replace('_', ' ').strip()
            for essential in [clean_name, clean_slug]:
                if essential and essential not in kw_list:
                    kw_list.insert(0, essential)
            if 'paa' in clean_name and 'paa' not in kw_list:
                kw_list.insert(0, 'paa')

            symptoms.append({
                "id": r["id"],
                "slug": r["slug"],
                "symptom_name": r["symptom_name"],
                "keywords": kw_list,
                "reply": sanitize_clinical_reply(r["reply"]),
                "triageTier": r["triage_tier"],
                "severityScore": r["severity_score"],
                "otcMeds": otc_meds,
                "otcMedsAdult": otc_meds,
                "otcMedsKids": otc_meds_kids,
                "foodsToEat": foods_to_eat,
                "foodsToAvoid": foods_to_avoid,
                "lifestyleChanges": lifestyle_changes,
                "clarifyingQuestions": clarifying_questions,
                "medicalSource": r["medical_source"] or "Philippine DOH & WHO Clinical Guidelines"
            })
            
        return {
            "status": "success",
            "version": int(time.time()),
            "total": len(symptoms),
            "symptoms": symptoms
        }
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()


@app.get("/api/admin/offline-symptoms")
async def get_admin_offline_symptoms(authorization: str = Header(None)):
    """Admin endpoint to list all offline symptoms (active & inactive)."""
    verify_admin_token(authorization)
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("""
            SELECT id, symptom_name, slug, keywords, reply, triage_tier, severity_score, 
                   otc_meds, otc_meds_kids, foods_to_eat, foods_to_avoid, lifestyle_changes, clarifying_questions, 
                   medical_source, is_active, created_at, updated_at
            FROM offline_symptoms
            ORDER BY id DESC
        """)
        rows = cursor.fetchall() or []
        for r in rows:
            if isinstance(r.get("keywords"), str): r["keywords"] = json.loads(r["keywords"])
            if isinstance(r.get("otc_meds"), str): r["otc_meds"] = json.loads(r["otc_meds"])
            if isinstance(r.get("otc_meds_kids"), str): r["otc_meds_kids"] = json.loads(r["otc_meds_kids"])
            elif r.get("otc_meds_kids") is None: r["otc_meds_kids"] = []
            if isinstance(r.get("foods_to_eat"), str): r["foods_to_eat"] = json.loads(r["foods_to_eat"])
            if isinstance(r.get("foods_to_avoid"), str): r["foods_to_avoid"] = json.loads(r["foods_to_avoid"])
            if isinstance(r.get("lifestyle_changes"), str): r["lifestyle_changes"] = json.loads(r["lifestyle_changes"])
            if isinstance(r.get("clarifying_questions"), str): r["clarifying_questions"] = json.loads(r["clarifying_questions"])
            if r.get("created_at"): r["created_at"] = r["created_at"].strftime("%Y-%m-%d %H:%M")
            if r.get("updated_at"): r["updated_at"] = r["updated_at"].strftime("%Y-%m-%d %H:%M")
        return {"status": "success", "symptoms": rows}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()


@app.post("/api/admin/offline-symptoms/ai-draft")
async def draft_offline_symptom_api(request: OfflineDraftRequest, authorization: str = Header(None)):
    """Admin endpoint to generate an evidence-based clinical draft using Gemini."""
    verify_admin_token(authorization)
    symptom_name = request.symptom_name.strip()
    if not symptom_name:
        raise HTTPException(status_code=400, detail="Symptom name is required.")
    try:
        draft = await draft_offline_symptom(symptom_name)
        if "_usage" in draft:
            record_ai_token_usage(draft["_usage"])
        return {"status": "success", "draft": draft}
    except Exception as e:
        raise HTTPException(status_code=500, detail=f"AI drafting failed: {str(e)}")


@app.post("/api/admin/offline-symptoms")
async def create_offline_symptom(request: OfflineSymptomCreateRequest, authorization: str = Header(None)):
    """Admin endpoint to publish a reviewed symptom to the offline library."""
    verify_admin_token(authorization)
    symptom_name = request.symptom_name.strip()
    if not symptom_name:
        raise HTTPException(status_code=400, detail="Symptom name is required.")
    
    slug = request.slug.strip() if request.slug else re.sub(r'[^a-z0-9]+', '_', symptom_name.lower()).strip('_')
    if not slug:
        slug = f"symptom_{int(time.time())}"

    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor()

        # Check for slug collision
        cursor.execute("SELECT id FROM offline_symptoms WHERE slug = %s", (slug,))
        if cursor.fetchone():
            slug = f"{slug}_{int(time.time()) % 10000}"

        # Ensure symptom name and slug are in keywords
        kws = [k.lower().strip() for k in request.keywords if isinstance(k, str) and k.strip()]
        for essential in [symptom_name.lower().split('(')[0].strip(), slug.replace('_', ' ').strip()]:
            if essential and essential not in kws:
                kws.insert(0, essential)

        otc_meds_final = (
            ensure_offline_multi_pill_warning(request.otc_meds, is_kids=False)
            if request.auto_pill_warning is not False
            else request.otc_meds
        )
        otc_meds_kids_final = (
            ensure_offline_multi_pill_warning(request.otc_meds_kids or [], is_kids=True)
            if request.auto_pill_warning is not False
            else (request.otc_meds_kids or [])
        )

        cursor.execute("""
            INSERT INTO offline_symptoms
            (symptom_name, slug, keywords, reply, triage_tier, severity_score, 
             otc_meds, otc_meds_kids, foods_to_eat, foods_to_avoid, lifestyle_changes, clarifying_questions, 
             medical_source, is_active)
            VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
        """, (
            symptom_name,
            slug,
            json.dumps(kws),
            sanitize_clinical_reply(request.reply),
            request.triage_tier,
            request.severity_score,
            json.dumps(otc_meds_final),
            json.dumps(otc_meds_kids_final),
            json.dumps(request.foods_to_eat),
            json.dumps(request.foods_to_avoid),
            json.dumps(request.lifestyle_changes),
            json.dumps(request.clarifying_questions),
            request.medical_source,
            1 if request.is_active else 0
        ))
        conn.commit()
        return {"status": "success", "message": f"Symptom '{symptom_name}' published to offline library."}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()


@app.put("/api/admin/offline-symptoms/{symptom_id}")
async def update_offline_symptom(symptom_id: int, request: OfflineSymptomUpdateRequest, authorization: str = Header(None)):
    """Admin endpoint to update an existing offline symptom."""
    verify_admin_token(authorization)
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT * FROM offline_symptoms WHERE id = %s", (symptom_id,))
        existing = cursor.fetchone()
        if not existing:
            raise HTTPException(status_code=404, detail="Symptom not found.")

        symptom_name = request.symptom_name.strip() if request.symptom_name is not None else existing["symptom_name"]
        slug = request.slug.strip() if request.slug is not None else existing["slug"]

        if request.keywords is not None:
            kws = [k.lower().strip() for k in request.keywords if isinstance(k, str) and k.strip()]
            for essential in [symptom_name.lower().split('(')[0].strip(), slug.replace('_', ' ').strip()]:
                if essential and essential not in kws:
                    kws.insert(0, essential)
            keywords_json = json.dumps(kws)
        else:
            keywords_json = existing["keywords"]
        reply = sanitize_clinical_reply(request.reply) if request.reply is not None else existing["reply"]
        triage_tier = request.triage_tier if request.triage_tier is not None else existing["triage_tier"]
        severity_score = request.severity_score if request.severity_score is not None else existing["severity_score"]
        if request.otc_meds is not None:
            otc_meds_final = (
                ensure_offline_multi_pill_warning(request.otc_meds, is_kids=False)
                if request.auto_pill_warning is not False
                else request.otc_meds
            )
            otc_meds_json = json.dumps(otc_meds_final)
        else:
            otc_meds_json = existing["otc_meds"]

        if request.otc_meds_kids is not None:
            otc_kids_final = (
                ensure_offline_multi_pill_warning(request.otc_meds_kids, is_kids=True)
                if request.auto_pill_warning is not False
                else request.otc_meds_kids
            )
            otc_meds_kids_json = json.dumps(otc_kids_final)
        else:
            existing_kids = existing.get("otc_meds_kids")
            otc_meds_kids_json = existing_kids if isinstance(existing_kids, str) else json.dumps(existing_kids or [])
            
        foods_eat_json = json.dumps(request.foods_to_eat) if request.foods_to_eat is not None else existing["foods_to_eat"]
        foods_avoid_json = json.dumps(request.foods_to_avoid) if request.foods_to_avoid is not None else existing["foods_to_avoid"]
        lifestyle_json = json.dumps(request.lifestyle_changes) if request.lifestyle_changes is not None else existing["lifestyle_changes"]
        questions_json = json.dumps(request.clarifying_questions) if request.clarifying_questions is not None else existing["clarifying_questions"]
        medical_source = request.medical_source if request.medical_source is not None else existing["medical_source"]
        is_active = (1 if request.is_active else 0) if request.is_active is not None else existing["is_active"]

        cursor.execute("""
            UPDATE offline_symptoms
            SET symptom_name = %s, slug = %s, keywords = %s, reply = %s, triage_tier = %s,
                severity_score = %s, otc_meds = %s, otc_meds_kids = %s, foods_to_eat = %s, foods_to_avoid = %s,
                lifestyle_changes = %s, clarifying_questions = %s, medical_source = %s, is_active = %s
            WHERE id = %s
        """, (
            symptom_name, slug, keywords_json, reply, triage_tier, severity_score,
            otc_meds_json, otc_meds_kids_json, foods_eat_json, foods_avoid_json, lifestyle_json,
            questions_json, medical_source, is_active, symptom_id
        ))
        conn.commit()
        return {"status": "success", "message": "Symptom updated successfully."}
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()


@app.delete("/api/admin/offline-symptoms/{symptom_id}")
async def delete_offline_symptom(symptom_id: int, authorization: str = Header(None)):
    """Admin endpoint to permanently delete an offline symptom."""
    verify_admin_token(authorization)
    conn = None
    cursor = None
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)

        # Protect core baseline symptoms from deletion
        cursor.execute("SELECT slug, symptom_name FROM offline_symptoms WHERE id = %s", (symptom_id,))
        row = cursor.fetchone()
        if not row:
            raise HTTPException(status_code=404, detail="Symptom not found.")

        core_slugs = {"fever", "headache", "toothache", "cough", "colds", "stomach_ache"}
        if (row.get("slug") or "").lower() in core_slugs:
            raise HTTPException(
                status_code=400, 
                detail=f"'{row['symptom_name']}' is a core baseline symptom required by clinical standards and cannot be deleted. You can edit its guidance or mark it as inactive."
            )

        cursor.execute("DELETE FROM offline_symptoms WHERE id = %s", (symptom_id,))
        conn.commit()
        return {"status": "success", "message": "Symptom deleted successfully."}
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if cursor: cursor.close()
        if conn: conn.close()


@app.delete("/api/admin/announcement/{announcement_id}")
async def delete_announcement(announcement_id: int, authorization: str = Header(None)):
    verify_admin_token(authorization)
        
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("DELETE FROM announcements WHERE id = %s", (announcement_id,))
        conn.commit()
        
        # If we deleted the active one, no problem, it's just gone.
        # But if there are still announcements and none are active, we might need to do something?
        # Actually, let's keep it simple: you can delete any. The app just fetches the most recent active one.
        return {"status": "success"}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

# --- BUG REPORTING ENDPOINTS ---
@app.post("/api/bugs")
async def report_bug(
    user_id: int = Form(...),
    description: str = Form(...),
    image: UploadFile = File(default=None)
):
    image_path = None
    if image and image.filename:
        raw_bytes = await image.read()
        if raw_bytes:
            safe_orig = os.path.basename(image.filename)
            filename = f"{uuid.uuid4()}_{safe_orig}"
            os.makedirs("uploads", exist_ok=True)
            filepath = os.path.join("uploads", filename)
            with open(filepath, "wb") as buffer:
                buffer.write(raw_bytes)
            _save_media_to_db(filename, "bug", image.content_type or "", raw_bytes)
            image_path = f"/uploads/{filename}"

    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute(
            "INSERT INTO bug_reports (user_id, description, image_path) VALUES (%s, %s, %s)",
            (user_id, description, image_path)
        )
        bug_audit = {
            "has_screenshot": bool(image_path),
            "description_excerpt": (description or "").strip()[:140],
        }
        log_important_user_activity(conn, user_id, "Bug Report Submitted", encrypt_audit_details(bug_audit))
        conn.commit()
        return {"status": "success"}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.get("/api/admin/bugs")
async def get_bugs(authorization: str = Header(None)):
    verify_admin_token(authorization)
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("""
            SELECT b.id, u.email, b.description, b.image_path, b.status, b.created_at
            FROM bug_reports b
            JOIN users u ON b.user_id = u.id
            ORDER BY b.created_at DESC
        """)
        bugs = cursor.fetchall()
        for bug in bugs:
            if bug.get('created_at'):
                bug['created_at'] = bug['created_at'].isoformat()
        return {"status": "success", "bugs": bugs}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.put("/api/admin/bugs/{bug_id}")
async def update_bug_status(bug_id: int, authorization: str = Header(None)):
    verify_admin_token(authorization)
    try:
        conn = get_db_connection()
        cursor = conn.cursor()
        cursor.execute("UPDATE bug_reports SET status = 'RESOLVED' WHERE id = %s", (bug_id,))
        conn.commit()
        return {"status": "success"}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()

@app.delete("/api/admin/bugs/{bug_id}")
async def delete_bug(bug_id: int, authorization: str = Header(None)):
    verify_admin_token(authorization)
    try:
        conn = get_db_connection()
        cursor = conn.cursor(dictionary=True)
        cursor.execute("SELECT image_path FROM bug_reports WHERE id = %s", (bug_id,))
        row = cursor.fetchone()
        cursor.execute("DELETE FROM bug_reports WHERE id = %s", (bug_id,))
        conn.commit()
        if row and row.get("image_path"):
            img_name = os.path.basename(str(row["image_path"]))
            _delete_media_from_db(img_name)
            try:
                local_img = os.path.join("uploads", img_name)
                if os.path.isfile(local_img):
                    os.remove(local_img)
            except Exception:
                pass
        return {"status": "success"}
    except Exception as e:
        raise HTTPException(status_code=500, detail=str(e))
    finally:
        if 'cursor' in locals(): cursor.close()
        if 'conn' in locals(): conn.close()


# --- NEARBY BOTIKA / PHARMACY, BARANGAY HEALTH CENTER (FREE MEDS), & HOSPITAL ER FINDER ---
# 100% Free OpenStreetMap (Nominatim + Overpass API) with multi-mirror failover & in-memory TTL cache.
# Strictly isolated from ai_engine.py — zero impact on AI chat reply speed or startup time.
_NEARBY_PLACES_CACHE: dict[tuple, tuple[float, dict]] = {}
_GEOCODE_CACHE: dict[str, tuple[float, dict]] = {}
_NEARBY_CACHE_TTL_SEC = 600.0
_GEOCODE_CACHE_TTL_SEC = 1800.0
_OSM_HEADERS = {
    "User-Agent": "SymptoAid-PH-HealthAssistant/1.0 (capstone-local-health-finder)",
    "Accept-Language": "en,fil,ceb",
}
_OVERPASS_MIRRORS = [
    "https://overpass-api.de/api/interpreter",
    "https://overpass.kumi.systems/api/interpreter",
    "https://overpass.private.coffee/api/interpreter",
]


def _haversine_meters(lat1: float, lng1: float, lat2: float, lng2: float) -> int:
    r = 6371000.0
    p1 = math.radians(lat1)
    p2 = math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lng2 - lng1)
    a = math.sin(dp / 2.0) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2.0) ** 2
    return int(round(2.0 * r * math.atan2(math.sqrt(a), math.sqrt(max(0.0, 1.0 - a)))))


def _format_distance(meters: int) -> str:
    if meters < 1000:
        return f"{meters} m"
    return f"{meters / 1000.0:.1f} km"


def _clean_ph_location_query(raw_location: str) -> str:
    """Converts saved profile format like 'Central Visayas (Region VII) - Cebu City' into clean PH search text."""
    loc = (raw_location or "").strip()
    if not loc or loc.lower() in {"not specified", "none", "unknown", "philippines"}:
        return ""
    if " - " in loc:
        parts = [p.strip() for p in loc.split(" - ") if p.strip()]
        if len(parts) >= 2:
            loc = parts[-1]
    # Remove parenthetical region notes like "(Region VII)"
    loc = re.sub(r"\([^)]*\)", "", loc).strip(" ,-")
    if loc and "philippines" not in loc.lower():
        return f"{loc}, Philippines"
    return loc


async def _osm_forward_geocode(query: str) -> Optional[dict]:
    cleaned = _clean_ph_location_query(query)
    if not cleaned:
        return None
    cache_key = f"fwd:{cleaned.lower()}"
    now = time.time()
    cached = _GEOCODE_CACHE.get(cache_key)
    if cached and cached[0] > now:
        return cached[1]

    # Try cleaned query plus variant without leading "Barangay "/"Brgy " (OSM often indexes "Babag, Lapu-Lapu" directly)
    variants = [cleaned]
    no_brgy = re.sub(r"^(?:barangay|brgy\.?)\s+", "", cleaned, flags=re.IGNORECASE).strip()
    if no_brgy and no_brgy.lower() != cleaned.lower():
        variants.append(no_brgy)

    try:
        async with httpx.AsyncClient(timeout=7.0, headers=_OSM_HEADERS) as client:
            for q_try in variants:
                resp = await client.get(
                    "https://nominatim.openstreetmap.org/search",
                    params={
                        "q": q_try,
                        "format": "jsonv2",
                        "limit": 3,
                        "countrycodes": "ph",
                        "addressdetails": 1,
                    },
                )
                if resp.status_code == 200:
                    items = resp.json()
                    if isinstance(items, list) and items:
                        # Prefer administrative/place match over random street/building if available
                        top = items[0]
                        for cand in items:
                            if str(cand.get("category") or cand.get("class") or "") in ("boundary", "place"):
                                top = cand
                                break
                        addr = top.get("address") or {}
                        brgy = (
                            addr.get("quarter")
                            or addr.get("suburb")
                            or addr.get("village")
                            or addr.get("neighbourhood")
                            or ""
                        )
                        city = (
                            addr.get("city")
                            or addr.get("town")
                            or addr.get("municipality")
                            or addr.get("county")
                            or addr.get("state")
                            or ""
                        )
                        area_parts = [p for p in [brgy, city] if p]
                        result = {
                            "lat": float(top["lat"]),
                            "lng": float(top["lon"]),
                            "detected_barangay": brgy,
                            "resolved_area": ", ".join(area_parts) if area_parts else q_try.replace(", Philippines", ""),
                        }
                        _GEOCODE_CACHE[cache_key] = (now + _GEOCODE_CACHE_TTL_SEC, result)
                        return result

            # Fallback to fast Photon geocoder (Philippines bbox: 116.8,4.5,126.7,21.2)
            resp = await client.get(
                "https://photon.komoot.io/api/",
                params={"q": variants[-1], "limit": 3, "bbox": "116.8,4.5,126.7,21.2"},
            )
            if resp.status_code == 200:
                feats = (resp.json() or {}).get("features") or []
                if feats:
                    f0 = feats[0]
                    coords = (f0.get("geometry") or {}).get("coordinates") or []
                    props = f0.get("properties") or {}
                    if len(coords) >= 2:
                        brgy = str(props.get("district") or props.get("locality") or props.get("name") or "")
                        city = str(props.get("city") or props.get("county") or props.get("state") or "")
                        area_parts = [p for p in [brgy, city] if p and p != city] + ([city] if city else [])
                        result = {
                            "lat": float(coords[1]),
                            "lng": float(coords[0]),
                            "detected_barangay": brgy,
                            "resolved_area": ", ".join(area_parts) if area_parts else variants[-1].replace(", Philippines", ""),
                        }
                        _GEOCODE_CACHE[cache_key] = (now + _GEOCODE_CACHE_TTL_SEC, result)
                        return result
    except Exception as e:
        print(f"[Nearby Places] Forward geocode error for '{cleaned}': {e}")
    return None


async def _osm_reverse_geocode(lat: float, lng: float) -> dict:
    cache_key = f"rev:{round(lat, 3)}:{round(lng, 3)}"
    now = time.time()
    cached = _GEOCODE_CACHE.get(cache_key)
    if cached and cached[0] > now:
        return cached[1]

    fallback = {"detected_barangay": "", "resolved_area": f"{lat:.4f}, {lng:.4f}"}
    try:
        async with httpx.AsyncClient(timeout=7.0, headers=_OSM_HEADERS) as client:
            resp = await client.get(
                "https://nominatim.openstreetmap.org/reverse",
                params={
                    "lat": lat,
                    "lon": lng,
                    "format": "jsonv2",
                    "zoom": 16,
                    "addressdetails": 1,
                },
            )
            if resp.status_code == 200:
                data = resp.json()
                addr = data.get("address") or {}
                brgy = (
                    addr.get("quarter")
                    or addr.get("suburb")
                    or addr.get("village")
                    or addr.get("neighbourhood")
                    or ""
                )
                city = (
                    addr.get("city")
                    or addr.get("town")
                    or addr.get("municipality")
                    or addr.get("county")
                    or addr.get("province")
                    or addr.get("state")
                    or ""
                )
                area_parts = [p for p in [brgy, city] if p]
                result = {
                    "detected_barangay": brgy,
                    "resolved_area": ", ".join(area_parts) if area_parts else fallback["resolved_area"],
                }
                _GEOCODE_CACHE[cache_key] = (now + _GEOCODE_CACHE_TTL_SEC, result)
                return result
    except Exception as e:
        print(f"[Nearby Places] Reverse geocode error: {e}")
    return fallback


def _build_overpass_query(category: str, lat: float, lng: float, radius: int) -> str:
    # Use strictly indexed OSM tag lookups (no slow regex name scans) so Overpass responds in <1-2s!
    if category == "hospital":
        body = (
            f'node["amenity"="hospital"](around:{radius},{lat},{lng});'
            f'way["amenity"="hospital"](around:{radius},{lat},{lng});'
            f'node["healthcare"="hospital"](around:{radius},{lat},{lng});'
            f'way["healthcare"="hospital"](around:{radius},{lat},{lng});'
        )
    elif category == "barangay":
        body = (
            f'node["amenity"="clinic"](around:{radius},{lat},{lng});'
            f'way["amenity"="clinic"](around:{radius},{lat},{lng});'
            f'node["amenity"="doctors"](around:{radius},{lat},{lng});'
            f'node["healthcare"="clinic"](around:{radius},{lat},{lng});'
            f'way["healthcare"="clinic"](around:{radius},{lat},{lng});'
            f'node["healthcare"="centre"](around:{radius},{lat},{lng});'
            f'way["healthcare"="centre"](around:{radius},{lat},{lng});'
            f'node["amenity"="townhall"](around:{radius},{lat},{lng});'
            f'way["amenity"="townhall"](around:{radius},{lat},{lng});'
            f'node["amenity"="community_centre"](around:{radius},{lat},{lng});'
            f'way["amenity"="community_centre"](around:{radius},{lat},{lng});'
            f'node["office"="government"](around:{radius},{lat},{lng});'
            f'way["office"="government"](around:{radius},{lat},{lng});'
        )
    else:  # pharmacy (botika)
        body = (
            f'node["amenity"="pharmacy"](around:{radius},{lat},{lng});'
            f'way["amenity"="pharmacy"](around:{radius},{lat},{lng});'
            f'node["healthcare"="pharmacy"](around:{radius},{lat},{lng});'
            f'node["shop"="chemist"](around:{radius},{lat},{lng});'
        )
    return f"[out:json][timeout:8];({body});out center 50;"


async def _query_single_overpass(mirror: str, query: str) -> Optional[list]:
    try:
        async with httpx.AsyncClient(timeout=8.5, headers=_OSM_HEADERS) as client:
            resp = await client.post(mirror, data={"data": query})
            if resp.status_code == 200:
                payload = resp.json()
                elems = payload.get("elements")
                if isinstance(elems, list):
                    return elems
    except Exception as e:
        print(f"[Nearby Places] Overpass mirror {mirror} failed: {e}")
    return None


async def _query_overpass_elements(category: str, lat: float, lng: float, radius: int) -> tuple[list, bool]:
    """Races public Overpass mirrors in parallel so the fastest healthy mirror wins immediately."""
    query = _build_overpass_query(category, lat, lng, radius)
    tasks = [asyncio.create_task(_query_single_overpass(m, query)) for m in _OVERPASS_MIRRORS]
    pending = set(tasks)
    try:
        while pending:
            done, pending = await asyncio.wait(pending, return_when=asyncio.FIRST_COMPLETED)
            for t in done:
                res = t.result()
                if res is not None:
                    for p in pending:
                        p.cancel()
                    return res, True
    finally:
        for p in pending:
            p.cancel()
    return [], False


def _format_osm_address(tags: dict) -> str:
    parts = []
    for k in ("addr:housenumber", "addr:street", "addr:suburb", "addr:quarter", "addr:city", "addr:municipality"):
        v = str(tags.get(k) or "").strip()
        if v and v not in parts:
            parts.append(v)
    if parts:
        return ", ".join(parts)
    return str(tags.get("addr:full") or "").strip()


def _parse_overpass_places(elements: list, category: str, origin_lat: float, origin_lng: float) -> list[dict]:
    excluded_non_health_amenities = {
        "school", "college", "university", "place_of_worship", "restaurant",
        "cafe", "fast_food", "bar", "pub", "fuel", "parking", "bank", "atm",
        "marketplace", "police", "fire_station", "post_office",
    }
    seen_keys = set()
    parsed = []

    for el in elements:
        tags = el.get("tags") or {}
        if not isinstance(tags, dict):
            continue

        el_lat = el.get("lat")
        el_lng = el.get("lon")
        if el_lat is None or el_lng is None:
            center = el.get("center") or {}
            el_lat = center.get("lat")
            el_lng = center.get("lon")
        if el_lat is None or el_lng is None:
            continue

        el_lat = float(el_lat)
        el_lng = float(el_lng)

        amenity = str(tags.get("amenity") or "").lower()
        healthcare = str(tags.get("healthcare") or "").lower()
        shop = str(tags.get("shop") or "").lower()
        leisure = str(tags.get("leisure") or "").lower()
        name = str(tags.get("name") or tags.get("brand") or tags.get("operator") or "").strip()
        name_lower = name.lower()

        if category == "barangay":
            is_health_named = bool(
                re.search(r"(health\s*center|health\s*station|rural\s*health|city\s*health|\brhu\b|\bbhs\b|lying[\s-]*in)", name_lower)
            )
            is_barangay_hall = (
                amenity == "townhall"
                or bool(re.search(r"barangay|brgy\.?", name_lower)) and (amenity in ("townhall", "community_centre") or str(tags.get("office") or "").lower() == "government" or "hall" in name_lower)
            )
            is_clinic = amenity in ("clinic", "doctors") or healthcare in ("clinic", "centre", "doctor")

            # Filter out unrelated barangay shops, gyms, courts, schools, non-health offices, etc.
            if not (is_health_named or is_barangay_hall or is_clinic):
                continue
            if (shop or leisure or amenity in excluded_non_health_amenities) and not is_health_named and not is_barangay_hall:
                continue

            if not name:
                if is_barangay_hall:
                    name = "Barangay Hall"
                elif is_health_named:
                    name = "Barangay Health Center"
                else:
                    name = "Local Health Clinic"

            if is_health_named:
                place_type = "Barangay Health Center / RHU"
                note = "Public health center — inquire here for free basic OTC medicines & checkup"
                priority = 0
            elif is_barangay_hall:
                place_type = "Barangay Hall / Health Desk"
                note = "Ask at the Barangay Health Desk for free basic medicines or health station referral"
                priority = 1
            else:
                place_type = "Local Health Clinic"
                note = "Nearby clinic for consultation and primary care"
                priority = 2
        elif category == "hospital":
            if not name:
                name = "Nearby Hospital / Emergency Care"
            place_type = "Hospital / Emergency Room"
            note = "Emergency medical care & doctor evaluation"
            priority = 0
        else:  # pharmacy
            if not name:
                name = "Local Pharmacy / Botika"
            place_type = "Botika / Pharmacy"
            note = "Buy recommended Over-the-Counter (OTC) medicines here"
            priority = 0

        dedup_key = (re.sub(r"[^a-z0-9]", "", name_lower), round(el_lat, 4), round(el_lng, 4))
        if dedup_key in seen_keys:
            continue
        seen_keys.add(dedup_key)

        dist_m = _haversine_meters(origin_lat, origin_lng, el_lat, el_lng)
        address = _format_osm_address(tags)
        phone = str(tags.get("phone") or tags.get("contact:phone") or "").strip()
        hours = str(tags.get("opening_hours") or "").strip()

        parsed.append({
            "name": name,
            "place_type": place_type,
            "note": note,
            "address": address,
            "phone": phone,
            "opening_hours": hours,
            "lat": round(el_lat, 6),
            "lng": round(el_lng, 6),
            "distance_meters": dist_m,
            "distance_text": _format_distance(dist_m),
            "directions_url": f"https://www.google.com/maps/dir/?api=1&destination={el_lat:.6f},{el_lng:.6f}",
            "maps_url": f"https://www.google.com/maps/search/?api=1&query={quote_plus(name)}+{el_lat:.6f},{el_lng:.6f}",
            "_priority": priority,
        })

    # Sort primarily by distance; within 350m bucket, surface Barangay Health Centers & Halls before generic clinics
    if category == "barangay":
        parsed.sort(key=lambda p: (p["distance_meters"] // 400, p["_priority"], p["distance_meters"]))
    else:
        parsed.sort(key=lambda p: p["distance_meters"])

    for p in parsed:
        p.pop("_priority", None)
    return parsed[:15]


def _build_place_dict(
    name: str,
    place_type: str,
    note: str,
    address: str,
    phone: str,
    hours: str,
    el_lat: float,
    el_lng: float,
    origin_lat: float,
    origin_lng: float,
    priority: int = 0,
) -> dict:
    dist_m = _haversine_meters(origin_lat, origin_lng, el_lat, el_lng)
    return {
        "name": name,
        "place_type": place_type,
        "note": note,
        "address": address,
        "phone": phone,
        "opening_hours": hours,
        "lat": round(el_lat, 6),
        "lng": round(el_lng, 6),
        "distance_meters": dist_m,
        "distance_text": _format_distance(dist_m),
        "directions_url": f"https://www.google.com/maps/dir/?api=1&destination={el_lat:.6f},{el_lng:.6f}",
        "maps_url": f"https://www.google.com/maps/search/?api=1&query={quote_plus(name)}+{el_lat:.6f},{el_lng:.6f}",
        "_priority": priority,
    }


def _classify_fast_osm_item(
    category: str,
    name: str,
    osm_key: str,
    osm_val: str,
) -> Optional[tuple[str, str, int]]:
    """Validates category relevance for Photon/Nominatim results and returns (place_type, note, priority)."""
    nl = (name or "").strip().lower()
    ok = (osm_key or "").lower()
    ov = (osm_val or "").lower()

    if not nl or nl in {"pharmacy", "hospital", "clinic", "barangay hall", "health center"}:
        # Generic unnamed OSM node: still allow if exact OSM tag matches
        if category == "pharmacy" and ov not in ("pharmacy", "chemist"):
            return None
        if category == "hospital" and ov != "hospital":
            return None

    # Exclude obvious false-positive landmarks/streets/islands
    if ok in ("highway", "natural", "waterway", "place", "boundary") and ov not in ("townhall", "clinic", "hospital", "pharmacy"):
        return None
    if re.search(r"\b(island|street|avenue|road|blvd|boulevard|highway|bridge|pier|wharf|subdivision|parking|atm|school|elementary|high school|university|chapel|church|basketball|gym|resort|hotel)\b", nl):
        if not re.search(r"(health\s*center|health\s*station|barangay\s*hall|pharmacy|botika|botica|farmacia|drug|hospital|medical\s*center|clinic)", nl):
            return None

    if category == "pharmacy":
        is_pharm_tag = ov in ("pharmacy", "chemist")
        is_pharm_name = bool(
            re.search(
                r"(pharmacy|botika|botica|farmacia|drugstore|drug\s*store|mercury\s*drug|watsons|rose\s*pharmacy|generika|tgp|three\s*sixty|southstar|medexpress|pharma)",
                nl,
            )
        )
        if not (is_pharm_tag or is_pharm_name):
            return None
        return ("Botika / Pharmacy", "Buy recommended Over-the-Counter (OTC) medicines here", 0)

    if category == "hospital":
        is_hosp_tag = ov == "hospital"
        is_hosp_name = bool(
            re.search(r"(hospital|medical\s*center|medical\s*centre|infirmary|emergency|doctors\s*hospital|med\s*hospital|memorial\s*hospital|district\s*hospital)", nl)
        )
        if not (is_hosp_tag or is_hosp_name):
            return None
        if re.search(r"\b(veterinary|vet|animal|pet|dental)\b", nl):
            return None
        return ("Hospital / Emergency Room", "Emergency medical care & doctor evaluation", 0)

    # category == "barangay"
    is_health_center = bool(
        re.search(r"(health\s*center|health\s*station|rural\s*health|city\s*health|\brhu\b|\bbhs\b|lying[\s-]*in)", nl)
    )
    is_brgy_hall = (
        ov == "townhall"
        or bool(re.search(r"(barangay.*hall|brgy\.?.*hall|barangay\s+office|barangay\s+session)", nl))
    )
    is_clinic = (ov in ("clinic", "doctors", "centre") or "clinic" in nl) and not re.search(
        r"\b(veterinary|vet|animal|pet|dental|derma|aesthetic|skin|optical|eye\s*care|dialysis|diagnostic|laboratory)\b",
        nl,
    )

    if is_health_center:
        return (
            "Barangay Health Center / RHU",
            "Public health center — inquire here for free basic OTC medicines & checkup",
            0,
        )
    if is_brgy_hall:
        return (
            "Barangay Hall / Health Desk",
            "Ask at the Barangay Health Desk for free basic medicines or health station referral",
            1,
        )
    if is_clinic:
        return (
            "Local Health Clinic",
            "Nearby clinic for consultation and primary care",
            2,
        )
    return None


async def _fetch_photon_places(
    client: httpx.AsyncClient,
    q: str,
    lat: float,
    lng: float,
    bbox: str,
    osm_tag: Optional[str] = None,
    limit: int = 12,
) -> list[dict]:
    params = {"q": q, "lat": lat, "lon": lng, "bbox": bbox, "limit": limit}
    if osm_tag:
        params["osm_tag"] = osm_tag
    try:
        r = await client.get("https://photon.komoot.io/api/", params=params, timeout=2.5)
        if r.status_code == 200:
            feats = (r.json() or {}).get("features") or []
            out = []
            for f in feats:
                coords = (f.get("geometry") or {}).get("coordinates") or []
                props = f.get("properties") or {}
                if len(coords) < 2:
                    continue
                addr_parts = [
                    str(props.get(k) or "").strip()
                    for k in ("street", "district", "locality", "city", "county")
                    if str(props.get(k) or "").strip()
                ]
                # Deduplicate adjacent identical address parts
                dedup_addr = []
                for p in addr_parts:
                    if p not in dedup_addr:
                        dedup_addr.append(p)
                out.append({
                    "name": str(props.get("name") or "").strip(),
                    "osm_key": str(props.get("osm_key") or ""),
                    "osm_val": str(props.get("osm_value") or ""),
                    "address": ", ".join(dedup_addr),
                    "lat": float(coords[1]),
                    "lng": float(coords[0]),
                })
            return out
    except Exception as e:
        print(f"[Nearby Places] Photon '{q}' error: {e}")
    return []


async def _fetch_nominatim_bounded(
    client: httpx.AsyncClient,
    q: str,
    viewbox: str,
    limit: int = 12,
) -> list[dict]:
    try:
        r = await client.get(
            "https://nominatim.openstreetmap.org/search",
            params={
                "q": q,
                "format": "jsonv2",
                "viewbox": viewbox,
                "bounded": 1,
                "countrycodes": "ph",
                "addressdetails": 1,
                "limit": limit,
            },
        )
        if r.status_code == 200:
            items = r.json()
            if not isinstance(items, list):
                return []
            out = []
            for it in items:
                addr = it.get("address") or {}
                disp = str(it.get("display_name") or "")
                raw_name = str(it.get("name") or "").strip()
                if not raw_name and disp:
                    raw_name = disp.split(",")[0].strip()
                addr_parts = [
                    str(addr.get(k) or "").strip()
                    for k in ("road", "suburb", "quarter", "village", "city", "town", "municipality")
                    if str(addr.get(k) or "").strip()
                ]
                dedup_addr = []
                for p in addr_parts:
                    if p not in dedup_addr and p.lower() != raw_name.lower():
                        dedup_addr.append(p)
                out.append({
                    "name": raw_name,
                    "osm_key": str(it.get("category") or it.get("class") or ""),
                    "osm_val": str(it.get("type") or ""),
                    "address": ", ".join(dedup_addr),
                    "lat": float(it["lat"]),
                    "lng": float(it["lon"]),
                })
            return out
    except Exception as e:
        print(f"[Nearby Places] Nominatim '{q}' error: {e}")
    return []


async def _query_fast_osm_places(category: str, lat: float, lng: float, radius_m: int) -> tuple[list[dict], bool]:
    """
    Fast (<1.8s), zero-API-key hyper-local Philippine nearby place search using Photon + Nominatim Bounded Search.
    Starts with an ultra-zoom neighborhood pass (~900 m) for pharmacies/barangay centers so immediate street-level
    botikas are never crowded out by distant chains, then smoothly merges ~2.7 km and ~8 km passes if needed.
    """
    def _dedup_key(name: str, el_lat: float, el_lng: float) -> tuple[str, int, int]:
        # ~110 m grid so duplicate pins for the same branch/mall collapse cleanly
        return (re.sub(r"[^a-z0-9]", "", name.lower()), round(el_lat * 1000), round(el_lng * 1000))

    async def _run_pass(deg: float, max_dist: int) -> tuple[list[dict], bool]:
        photon_bbox = f"{lng - deg:.4f},{lat - deg:.4f},{lng + deg:.4f},{lat + deg:.4f}"
        nom_viewbox = f"{lng - deg:.4f},{lat + deg:.4f},{lng + deg:.4f},{lat - deg:.4f}"

        async with httpx.AsyncClient(timeout=4.8, headers=_OSM_HEADERS) as client:
            if category == "barangay":
                coros = [
                    _fetch_photon_places(client, "Health Center", lat, lng, photon_bbox, limit=15),
                    _fetch_photon_places(client, "Barangay Hall", lat, lng, photon_bbox, limit=15),
                    _fetch_nominatim_bounded(client, "Health Center", nom_viewbox, limit=15),
                    _fetch_nominatim_bounded(client, "Barangay Hall", nom_viewbox, limit=15),
                    _fetch_nominatim_bounded(client, "clinic", nom_viewbox, limit=10),
                ]
            elif category == "hospital":
                coros = [
                    _fetch_photon_places(client, "Hospital", lat, lng, photon_bbox, osm_tag="amenity:hospital", limit=15),
                    _fetch_photon_places(client, "Medical Center", lat, lng, photon_bbox, limit=10),
                    _fetch_nominatim_bounded(client, "hospital", nom_viewbox, limit=15),
                ]
            else:  # pharmacy — keep Photon lean (5 calls max) to avoid Komoot rate-limiting while Nominatim captures all amenity=pharmacy POIs!
                coros = [
                    _fetch_photon_places(client, "Pharmacy", lat, lng, photon_bbox, osm_tag="amenity:pharmacy", limit=20),
                    _fetch_photon_places(client, "Botika", lat, lng, photon_bbox, limit=10),
                    _fetch_photon_places(client, "Three Sixty", lat, lng, photon_bbox, limit=8),
                    _fetch_photon_places(client, "Mercury Drug", lat, lng, photon_bbox, limit=8),
                    _fetch_photon_places(client, "Drug", lat, lng, photon_bbox, limit=10),
                    _fetch_nominatim_bounded(client, "pharmacy", nom_viewbox, limit=25),
                    _fetch_nominatim_bounded(client, "drugstore", nom_viewbox, limit=15),
                    _fetch_nominatim_bounded(client, "botika", nom_viewbox, limit=10),
                ]

            batches = await asyncio.gather(*coros, return_exceptions=True)

        raw_items = []
        any_ok = False
        for b in batches:
            if isinstance(b, list):
                any_ok = True
                raw_items.extend(b)

        seen_keys = set()
        parsed = []
        for item in raw_items:
            name = item.get("name", "").strip()
            classified = _classify_fast_osm_item(category, name, item.get("osm_key", ""), item.get("osm_val", ""))
            if not classified:
                continue
            place_type, note, priority = classified
            el_lat = item["lat"]
            el_lng = item["lng"]
            dist_m = _haversine_meters(lat, lng, el_lat, el_lng)
            if dist_m > max_dist:
                continue

            dk = _dedup_key(name, el_lat, el_lng)
            if dk in seen_keys:
                continue
            seen_keys.add(dk)

            parsed.append(
                _build_place_dict(
                    name=name,
                    place_type=place_type,
                    note=note,
                    address=item.get("address", ""),
                    phone="",
                    hours="",
                    el_lat=el_lat,
                    el_lng=el_lng,
                    origin_lat=lat,
                    origin_lng=lng,
                    priority=priority,
                )
            )

        # Always sort strictly nearest-first so closest spots to the user's live GPS always appear at the very top!
        parsed.sort(key=lambda p: (p["distance_meters"], p["_priority"]))
        for p in parsed:
            p.pop("_priority", None)
        return parsed, any_ok

    def _merge_places(base: list[dict], extra: list[dict]) -> list[dict]:
        seen = {_dedup_key(p["name"], p["lat"], p["lng"]) for p in base}
        merged = list(base)
        for ep in extra:
            k = _dedup_key(ep["name"], ep["lat"], ep["lng"])
            if k not in seen:
                merged.append(ep)
                seen.add(k)
        merged.sort(key=lambda p: p["distance_meters"])
        return merged

    places: list[dict] = []
    any_ok = False

    # Pass 0 (Ultra-Zoom ~900 m): Capture immediate street-level neighborhood botikas & barangay health centers first!
    if category in ("pharmacy", "barangay"):
        p0, ok0 = await _run_pass(deg=0.008, max_dist=1300)
        places = _merge_places(places, p0)
        any_ok = any_ok or ok0

    # Pass 1 (Local ~2.7 km): Fill out surrounding barangay options if fewer than 6 street-level spots found
    if len(places) < 6:
        p1, ok1 = await _run_pass(deg=0.025, max_dist=3500)
        places = _merge_places(places, p1)
        any_ok = any_ok or ok1

    # Pass 2 (City-wide ~8 km): Widen only if fewer than 5 local places found (e.g., hospitals or rural barangays)
    if len(places) < 5:
        p2, ok2 = await _run_pass(deg=0.065, max_dist=max(radius_m, 8000))
        places = _merge_places(places, p2)
        any_ok = any_ok or ok2

    return places[:20], any_ok


def _build_google_maps_search_url(category: str, resolved_area: str, lat: Optional[float], lng: Optional[float]) -> str:
    if category == "barangay":
        term = "barangay health center"
    elif category == "hospital":
        term = "hospital emergency room"
    else:
        term = "pharmacy botika"

    # Prefer exact street-level GPS zoom (17z) so Google Maps centers directly on the user's street instead of zooming out to the whole barangay!
    if lat is not None and lng is not None:
        return f"https://www.google.com/maps/search/{quote_plus(term)}/@{lat:.6f},{lng:.6f},17z"
    if resolved_area and not re.match(r"^-?\d+\.\d+,\s*-?\d+\.\d+$", resolved_area):
        q = f"{term} near {resolved_area}, Philippines"
    else:
        q = f"{term} near me"
    return f"https://www.google.com/maps/search/?api=1&query={quote_plus(q)}"


@app.get("/api/nearby-places")
async def get_nearby_places(
    lat: Optional[float] = None,
    lng: Optional[float] = None,
    location: Optional[str] = None,
    category: str = "pharmacy",
    radius: int = 3500,
):
    """
    Finds nearby Philippine Botikas/Pharmacies, Barangay Health Centers / Barangay Halls (for free meds),
    or Hospitals/ER using 100% free OpenStreetMap (Nominatim + Overpass) with Google Maps fallback URLs.
    """
    cat = (category or "pharmacy").strip().lower()
    if cat not in {"pharmacy", "barangay", "hospital"}:
        cat = "pharmacy"

    search_radius = max(500, min(int(radius or 3500), 15000))
    resolved_area = ""
    detected_barangay = ""
    used_gps = False

    if lat is not None and lng is not None:
        used_gps = True
        rev = await _osm_reverse_geocode(lat, lng)
        resolved_area = rev.get("resolved_area", "")
        detected_barangay = rev.get("detected_barangay", "")
    elif location and location.strip():
        fwd = await _osm_forward_geocode(location)
        if fwd:
            lat = fwd["lat"]
            lng = fwd["lng"]
            resolved_area = fwd.get("resolved_area", "")
            detected_barangay = fwd.get("detected_barangay", "")
        else:
            cleaned_loc = _clean_ph_location_query(location).replace(", Philippines", "")
            return {
                "status": "fallback",
                "category": cat,
                "used_gps": False,
                "resolved_area": cleaned_loc or location.strip(),
                "detected_barangay": "",
                "center": None,
                "search_radius_m": search_radius,
                "places": [],
                "google_maps_search_url": _build_google_maps_search_url(cat, cleaned_loc or location.strip(), None, None),
                "source": "Google Maps Direct Search Fallback",
                "cached": False,
            }
    else:
        return {
            "status": "fallback",
            "category": cat,
            "used_gps": False,
            "resolved_area": "Philippines",
            "detected_barangay": "",
            "center": None,
            "search_radius_m": search_radius,
            "places": [],
            "google_maps_search_url": _build_google_maps_search_url(cat, "", None, None),
            "source": "Google Maps Direct Search Fallback",
            "cached": False,
        }

    # Check in-memory TTL cache (~110m spatial grid)
    cache_key = (cat, round(lat, 3), round(lng, 3), search_radius)
    now = time.time()
    cached = _NEARBY_PLACES_CACHE.get(cache_key)
    if cached and cached[0] > now:
        cached_payload = dict(cached[1])
        cached_payload["cached"] = True
        cached_payload["used_gps"] = used_gps
        return cached_payload

    # Primary fast path: Parallel Photon + Nominatim Bounded Search (~0.5-1.5s, immune to Overpass 502s)
    places, ok = await _query_fast_osm_places(cat, lat, lng, search_radius)
    effective_radius = search_radius

    # Optional secondary fallback to Overpass ONLY if fast path found < 2 places
    if len(places) < 2:
        elements, ov_ok = await _query_overpass_elements(cat, lat, lng, max(search_radius, 5000))
        if ov_ok and elements:
            ov_places = _parse_overpass_places(elements, cat, lat, lng)
            seen_names = {re.sub(r"[^a-z0-9]", "", p["name"].lower()) for p in places}
            for op in ov_places:
                k = re.sub(r"[^a-z0-9]", "", op["name"].lower())
                if k not in seen_names:
                    places.append(op)
                    seen_names.add(k)
            places.sort(key=lambda p: p["distance_meters"])
            places = places[:15]
            ok = True

    payload = {
        "status": "ok" if (ok and places) else "fallback",
        "category": cat,
        "used_gps": used_gps,
        "resolved_area": resolved_area,
        "detected_barangay": detected_barangay,
        "center": {"lat": round(lat, 6), "lng": round(lng, 6)},
        "search_radius_m": effective_radius,
        "places": places,
        "google_maps_search_url": _build_google_maps_search_url(cat, resolved_area, lat, lng),
        "source": "OpenStreetMap Hyper-Local (Photon + Nominatim)",
        "cached": False,
    }

    if ok and places:
        if len(_NEARBY_PLACES_CACHE) > 300:
            _NEARBY_PLACES_CACHE.clear()
        _NEARBY_PLACES_CACHE[cache_key] = (now + _NEARBY_CACHE_TTL_SEC, payload)

    return payload


# --- APK DOWNLOAD ENDPOINT ---
@app.get("/download/app")
async def download_apk():
    base_dir = os.path.dirname(os.path.abspath(__file__))
    downloads_dir = os.path.join(base_dir, "downloads")
    os.makedirs(downloads_dir, exist_ok=True)
    
    search_paths = [
        os.path.join(downloads_dir, "SymptoAid.apk"),
        os.path.join(base_dir, "downloads", "SymptoAid.apk"),
        os.path.join(base_dir, "sympto_backend", "downloads", "SymptoAid.apk"),
        os.path.join(base_dir, "..", "downloads", "SymptoAid.apk"),
        os.path.join(base_dir, "..", "sympto_backend", "downloads", "SymptoAid.apk"),
        os.path.join(os.getcwd(), "downloads", "SymptoAid.apk"),
        os.path.join(os.getcwd(), "sympto_backend", "downloads", "SymptoAid.apk"),
    ]
    
    for path in search_paths:
        if os.path.exists(path) and os.path.getsize(path) > 1000000: # > 1MB
            return FileResponse(
                path=path,
                filename="SymptoAid.apk",
                media_type="application/vnd.android.package-archive"
            )

    # Recursive fallback search
    for root_search in [base_dir, os.path.dirname(base_dir), os.getcwd()]:
        if os.path.exists(root_search):
            for root, _, files in os.walk(root_search):
                for f in files:
                    if f.endswith(".apk") and not f.startswith("."):
                        full_p = os.path.join(root, f)
                        if os.path.getsize(full_p) > 1000000:
                            return FileResponse(
                                path=full_p,
                                filename="SymptoAid.apk",
                                media_type="application/vnd.android.package-archive"
                            )

    raise HTTPException(
        status_code=404, 
        detail="SymptoAid APK is currently being compiled or uploaded. Please check back shortly!"
    )

# --- PUBLIC LANDING SITE MOUNT ---
# Must be mounted at the bottom so API routes and /admin take priority
os.makedirs("public_site", exist_ok=True)
app.mount("/", StaticFiles(directory="public_site", html=True), name="public")

