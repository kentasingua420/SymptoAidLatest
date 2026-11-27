-- ============================================================
-- SymptoAid Database Schema Reference (READ-ONLY DOCUMENTATION)
-- This file is NOT executable. It exists purely as a reference
-- for the full database schema. Use ALTER TABLE for changes.
-- ============================================================

-- TABLE: users
CREATE TABLE users (
    id INT AUTO_INCREMENT PRIMARY KEY,
    email VARCHAR(255) UNIQUE NOT NULL,
    password_hash VARCHAR(255) NOT NULL,
    pin_hash VARCHAR(255) NULL DEFAULT NULL,
    delete_requested BOOLEAN DEFAULT FALSE,
    account_status VARCHAR(50) DEFAULT 'ACTIVE',
    deletion_scheduled_at DATETIME NULL DEFAULT NULL,
    last_active DATETIME DEFAULT CURRENT_TIMESTAMP,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP
);

-- TABLE: user_profiles
CREATE TABLE user_profiles (
    profile_id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    full_name VARCHAR(255) NOT NULL,
    phone_number VARCHAR(50) DEFAULT 'Not specified',
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

-- TABLE: medical_profiles
CREATE TABLE medical_profiles (
    medical_profile_id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    gender VARCHAR(50) DEFAULT 'Not specified',
    age VARCHAR(50) DEFAULT 'Not specified',
    height VARCHAR(50) DEFAULT 'Not specified',
    weight VARCHAR(50) DEFAULT 'Not specified',
    bmi VARCHAR(50) DEFAULT 'Not specified',
    allergies TEXT,
    chronic_condition TEXT,
    current_medications TEXT,
    pregnancy_status VARCHAR(50) DEFAULT 'None',
    religion VARCHAR(100) DEFAULT 'Not specified',
    civil_status VARCHAR(50) DEFAULT 'Not specified',
    location VARCHAR(255) DEFAULT 'Not specified',
    is_completed BOOLEAN DEFAULT FALSE,
    updated_at DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

-- TABLE: symptom_logs
CREATE TABLE symptom_logs (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    symptoms TEXT NOT NULL,
    ai_response TEXT NOT NULL,
    triage_tier VARCHAR(10) NOT NULL DEFAULT 'GREEN',
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    severity_score INT DEFAULT 0,
    user_feedback INT DEFAULT NULL,
    admin_comment TEXT DEFAULT NULL,
    otc_medications TEXT DEFAULT NULL,
    foods_to_eat TEXT DEFAULT NULL,
    foods_to_avoid TEXT DEFAULT NULL,
    lifestyle_changes TEXT DEFAULT NULL,
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

-- TABLE: hidden_symptom_logs (User-Hidden Consultation Records — preserves AI memory)
CREATE TABLE hidden_symptom_logs (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    log_id INT NOT NULL,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY unique_hidden_log (user_id, log_id),
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
    FOREIGN KEY (log_id) REFERENCES symptom_logs(id) ON DELETE CASCADE
);

-- TABLE: doctor_prescriptions
CREATE TABLE doctor_prescriptions (
    prescription_id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    diagnosis VARCHAR(255),
    prescribed_medicine TEXT,
    dosage_instruction TEXT,
    notes TEXT,
    prescription_image VARCHAR(255),
    issued_date DATE,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

-- TABLE: announcements
CREATE TABLE announcements (
    id INT AUTO_INCREMENT PRIMARY KEY,
    admin_id INT NULL,
    title VARCHAR(255) NOT NULL,
    message TEXT NOT NULL,
    type VARCHAR(50) DEFAULT 'info',
    is_active BOOLEAN DEFAULT TRUE,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    FOREIGN KEY (admin_id) REFERENCES admins(id) ON DELETE SET NULL
);

-- TABLE: bug_reports
CREATE TABLE bug_reports (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    admin_id INT NULL,
    description TEXT NOT NULL,
    image_path VARCHAR(255) NULL,
    status VARCHAR(50) DEFAULT 'UNSOLVED',
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE,
    FOREIGN KEY (admin_id) REFERENCES admins(id) ON DELETE SET NULL
);

-- TABLE: user_trusted_devices (Device-Based 2FA)
CREATE TABLE user_trusted_devices (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    device_id VARCHAR(255) NOT NULL,
    device_name VARCHAR(255) NULL DEFAULT 'Mobile Device',
    last_login DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY unique_user_device (user_id, device_id),
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

-- TABLE: admins (Admin Authentication & Roles)
CREATE TABLE admins (
    id INT AUTO_INCREMENT PRIMARY KEY,
    username VARCHAR(100) UNIQUE NOT NULL,
    email VARCHAR(255) UNIQUE NOT NULL,
    password_hash VARCHAR(255) NOT NULL,
    pin_hash VARCHAR(255) NULL,
    role VARCHAR(50) DEFAULT 'SUPERADMIN',
    is_active BOOLEAN DEFAULT TRUE,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP
);

-- TABLE: admin_trusted_devices (Admin Device-Based 2FA)
CREATE TABLE admin_trusted_devices (
    id INT AUTO_INCREMENT PRIMARY KEY,
    admin_id INT NOT NULL,
    device_id VARCHAR(255) NOT NULL,
    device_name VARCHAR(255) NULL DEFAULT 'Web Browser',
    last_login DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY unique_admin_device (admin_id, device_id),
    FOREIGN KEY (admin_id) REFERENCES admins(id) ON DELETE CASCADE
);

-- TABLE: ai_token_usage (AI Token & Request Quota Tracking)
CREATE TABLE ai_token_usage (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NULL,
    key_index INT NOT NULL DEFAULT 0,
    model_name VARCHAR(100) NOT NULL,
    prompt_tokens INT NOT NULL DEFAULT 0,
    candidates_tokens INT NOT NULL DEFAULT 0,
    total_tokens INT NOT NULL DEFAULT 0,
    response_ms INT NOT NULL DEFAULT 0,
    status VARCHAR(50) DEFAULT 'SUCCESS',
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    INDEX idx_ai_usage_created (created_at),
    INDEX idx_ai_usage_key (key_index),
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE SET NULL
);

-- TABLE: offline_symptoms (Admin-managed OTA Offline Clinical Knowledge Base)
CREATE TABLE offline_symptoms (
    id INT AUTO_INCREMENT PRIMARY KEY,
    admin_id INT NULL,
    symptom_name VARCHAR(150) NOT NULL,
    slug VARCHAR(100) UNIQUE NOT NULL,
    keywords JSON NOT NULL,
    reply TEXT NOT NULL,
    triage_tier VARCHAR(20) NOT NULL DEFAULT 'MONITOR',
    severity_score INT NOT NULL DEFAULT 4,
    otc_meds JSON NOT NULL,
    otc_meds_kids JSON NULL,
    foods_to_eat JSON NOT NULL,
    foods_to_avoid JSON NOT NULL,
    lifestyle_changes JSON NOT NULL,
    clarifying_questions JSON NOT NULL,
    medical_source VARCHAR(255) DEFAULT 'Philippine DOH & WHO Clinical Guidelines',
    is_active BOOLEAN DEFAULT TRUE,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    updated_at DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    INDEX idx_offline_slug (slug),
    INDEX idx_offline_active (is_active),
    FOREIGN KEY (admin_id) REFERENCES admins(id) ON DELETE SET NULL
);

-- TABLE: user_active_sessions (Single Active Session & Concurrent Login Enforcement)
CREATE TABLE user_active_sessions (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT UNIQUE NOT NULL,
    device_id VARCHAR(255) NOT NULL,
    device_name VARCHAR(255) NULL DEFAULT 'Mobile Device',
    session_token VARCHAR(255) NOT NULL,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    last_seen DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

-- TABLE: ai_error_logs (Live AI Model Errors, Rate Limits & Diagnostic Log)
CREATE TABLE ai_error_logs (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NULL,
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
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE SET NULL
);

-- TABLE: user_activity_logs (User Account & Profile Security Audit Log)
CREATE TABLE user_activity_logs (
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
);

-- TABLE: user_chat_threads (Cloud-Synced Chat Screen Conversation per Tab)
CREATE TABLE user_chat_threads (
    id INT AUTO_INCREMENT PRIMARY KEY,
    user_id INT NOT NULL,
    chat_tab VARCHAR(20) NOT NULL DEFAULT 'self',
    messages_json LONGTEXT NOT NULL,
    updated_at DATETIME DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    UNIQUE KEY unique_user_chat_tab (user_id, chat_tab),
    FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
);

-- TABLE: stored_media (Persistent Chunked Binary Storage for Bug Attachments & Prescription Photos)
CREATE TABLE stored_media (
    filename VARCHAR(255) NOT NULL,
    chunk_index INT NOT NULL DEFAULT 0,
    category VARCHAR(50) NOT NULL DEFAULT 'bug',
    content_type VARCHAR(100) NOT NULL DEFAULT 'image/jpeg',
    file_data LONGBLOB NOT NULL,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (filename, chunk_index),
    INDEX idx_stored_media_category (category)
);

