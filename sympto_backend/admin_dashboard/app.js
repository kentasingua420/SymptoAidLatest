// =============================================
// SymptoAid Admin Dashboard - Main Logic
// =============================================

const getToken = () => localStorage.getItem('sympto_admin_token');
let currentAuditLogId = null;

async function _downloadAdminPdfFromEndpoint(url, fallbackFilename) {
    try {
        const response = await fetch(url, {
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        if (response.status === 401) { logout(); return; }
        if (!response.ok) {
            let errMsg = 'Failed to generate PDF report.';
            try {
                const errData = await response.json();
                errMsg = errData.detail || errMsg;
            } catch (_) {}
            Swal.fire('Export Error', errMsg, 'error');
            return;
        }
        const blob = await response.blob();
        const disp = response.headers.get('Content-Disposition') || '';
        const match = disp.match(/filename="?([^"]+)"?/i);
        const filename = match ? match[1] : fallbackFilename;

        const blobUrl = window.URL.createObjectURL(blob);
        const a = document.createElement('a');
        a.style.display = 'none';
        a.href = blobUrl;
        a.download = filename;
        document.body.appendChild(a);
        a.click();
        setTimeout(() => {
            document.body.removeChild(a);
            window.URL.revokeObjectURL(blobUrl);
        }, 1000);

        if (typeof Swal !== 'undefined') {
            Swal.fire({
                toast: true,
                position: 'top-end',
                icon: 'success',
                title: `Downloaded ${filename}`,
                showConfirmButton: false,
                timer: 2200
            });
        }
    } catch (err) {
        console.error('PDF export error:', err);
        Swal.fire('Network Error', 'Could not download PDF report.', 'error');
    }
}

function downloadAnalyticsReportPdf() {
    _downloadAdminPdfFromEndpoint('/api/admin/analytics/export-pdf', 'symptoaid_Analytics_Report.pdf');
}

function downloadActivityAuditPdf(logId = null) {
    const url = logId ? `/api/admin/activity/export-pdf?log_id=${encodeURIComponent(logId)}` : '/api/admin/activity/export-pdf';
    const fallback = logId ? `symptoaid_Audit_Proof_LOG${logId}.pdf` : 'symptoaid_Activity_Audit_Log.pdf';
    _downloadAdminPdfFromEndpoint(url, fallback);
}

function downloadCurrentAuditPdf() {
    if (currentAuditLogId) {
        downloadActivityAuditPdf(currentAuditLogId);
    } else {
        downloadActivityAuditPdf();
    }
}

// ---- Page Navigation ----
function showPage(page) {
    document.querySelectorAll('.page-content').forEach(el => el.style.display = 'none');
    document.querySelectorAll('.nav-links li').forEach(li => li.classList.remove('active'));

    document.getElementById(`page-${page}`).style.display = 'block';
    document.getElementById(`nav-${page}`).classList.add('active');

    if (page === 'dashboard') initDashboard();
    if (page === 'users') fetchUsers();
    if (page === 'activity') fetchActivityLog();
    if (page === 'announcements') fetchAnnouncementHistory();
    if (page === 'ai') fetchAiMonitoring();
    if (page === 'bugs') fetchBugs();
    if (page === 'account-requests') fetchDeleteRequests();
    if (page === 'offline-library') fetchOfflineSymptoms();

    // Update search visibility
    const searchInput = document.getElementById('searchInput');
    searchInput.style.display = page === 'users' ? '' : 'none';
}

// ---- Startup ----
document.addEventListener('DOMContentLoaded', async () => {
    const token = getToken();
    if (!token) {
        window.location.href = '/admin/login.html';
        return;
    }

    // Verify session validity with backend
    try {
        const check = await fetch('/api/admin/me', {
            headers: { 'Authorization': `Bearer ${token}` }
        });
        if (!check.ok) {
            localStorage.removeItem('sympto_admin_token');
            localStorage.removeItem('sympto_admin_user');
            window.location.href = '/admin/login.html';
            return;
        }
        const data = await check.json();
        if (data.admin && data.admin.username) {
            const adminEl = document.querySelector('.user-profile span') || document.querySelector('.topbar-admin span');
            if (adminEl) adminEl.innerText = data.admin.username;
        }
    } catch (e) {
        localStorage.removeItem('sympto_admin_token');
        window.location.href = '/admin/login.html';
        return;
    }

    // Hide search on dashboard, show on users
    const searchInput = document.getElementById('searchInput');
    if (searchInput) searchInput.style.display = 'none';

    // Search filter (for users page)
    if (searchInput) {
        searchInput.addEventListener('input', (e) => {
            const term = e.target.value.toLowerCase();
            document.querySelectorAll('.user-row').forEach(row => {
                const text = row.innerText.toLowerCase();
                row.style.display = text.includes(term) ? '' : 'none';
            });
        });
    }

    initDashboard();
    // Check for pending deletion requests to show badge count
    fetchDeleteRequestsBadgeOnly();
});

// =============================================
// USER ACTIVITY LOG
// =============================================
function escapeActivityHtml(value) {
    return String(value ?? '').replace(/[&<>'"]/g, char => ({
        '&': '&amp;', '<': '&lt;', '>': '&gt;', "'": '&#39;', '"': '&quot;'
    }[char]));
}

function formatActivityDate(value) {
    if (!value) return '—';
    const rawValue = String(value).trim();
    const hasTimezone = /(?:Z|[+-]\d{2}:?\d{2})$/i.test(rawValue);
    const date = new Date(hasTimezone ? rawValue : `${rawValue.replace(' ', 'T')}Z`);
    return Number.isNaN(date.getTime()) ? '—' : date.toLocaleString('en-US', { timeZone: 'Asia/Manila' });
}

function maskEmail(email) {
    if (!email || typeof email !== 'string') return '—';
    const trimmed = email.trim();
    if (!trimmed.includes('@')) return trimmed;
    const parts = trimmed.split('@');
    const local = parts[0];
    const domain = parts[1] || '';
    if (local.length <= 2) {
        return local[0] + '***@' + domain;
    }
    const visibleLen = local.length <= 4 ? 2 : 3;
    const visible = local.substring(0, visibleLen);
    return `${visible}***@${domain}`;
}

function maskGeneralText(val) {
    if (!val || typeof val !== 'string') return '—';
    const trimmed = val.trim();
    const lower = trimmed.toLowerCase();
    if (!trimmed || lower === 'none' || lower === 'not specified' || lower === 'not applicable' || lower === 'n/a') {
        return trimmed || 'None';
    }
    if (trimmed.includes(' - ')) {
        return trimmed.split(' - ').map(item => maskGeneralText(item.trim())).join(' - ');
    }
    if (trimmed.includes(',')) {
        return trimmed.split(',').map(item => maskGeneralText(item.trim())).join(', ');
    }
    if (trimmed.length <= 2) {
        return trimmed[0] + '*';
    }
    if (trimmed.length <= 4) {
        return trimmed.slice(0, 2) + '**';
    }
    return trimmed.slice(0, 3) + '***';
}

function maskHeight(height) {
    if (!height || typeof height !== 'string') return 'Not specified';
    const trimmed = height.trim();
    if (!trimmed || trimmed.toLowerCase() === 'not specified') return 'Not specified';
    if (/^\d+\s*ft/i.test(trimmed)) {
        const ft = trimmed.match(/^\d+/)[0];
        return `${ft} ft ***`;
    }
    if (/^\d+\s*cm/i.test(trimmed)) {
        const num = trimmed.match(/^\d+/)[0];
        const maskedNum = num.length > 2 ? num.slice(0, 2) + '*' : num[0] + '*';
        return `${maskedNum} cm`;
    }
    return maskGeneralText(trimmed);
}

function maskWeight(weight) {
    if (!weight || typeof weight !== 'string') return 'Not specified';
    const trimmed = weight.trim();
    if (!trimmed || trimmed.toLowerCase() === 'not specified') return 'Not specified';
    const match = trimmed.match(/^(\d+)\s*(lbs|kg)?/i);
    if (match) {
        const num = match[1];
        const unit = match[2] ? ` ${match[2]}` : '';
        const maskedNum = num.length > 2 ? num[0] + '**' : num[0] + '*';
        return `${maskedNum}${unit}`;
    }
    return maskGeneralText(trimmed);
}

function maskBmi(bmi) {
    if (!bmi || typeof bmi !== 'string') return 'Not specified';
    const trimmed = bmi.trim();
    if (!trimmed || trimmed.toLowerCase() === 'not specified') return 'Not specified';
    const match = trimmed.match(/^([\d.]+)\s*(\(.*?\))?/);
    if (match) {
        const num = match[1];
        const paren = match[2] ? ` ${match[2]}` : '';
        const parts = num.split('.');
        const maskedNum = parts[0].slice(0, 1) + '*.*';
        return `${maskedNum}${paren}`;
    }
    return maskGeneralText(trimmed);
}

function maskAge(age) {
    if (!age || typeof age !== 'string') return '—';
    const trimmed = age.trim();
    if (!trimmed || trimmed.toLowerCase() === 'not specified') return '—';
    if (/^\d+$/.test(trimmed)) {
        return trimmed.length > 1 ? trimmed[0] + '*' : '*';
    }
    return maskGeneralText(trimmed);
}

function maskGender(gender) {
    if (!gender || typeof gender !== 'string') return '—';
    const trimmed = gender.trim();
    if (!trimmed || trimmed.toLowerCase() === 'not specified') return '—';
    return trimmed[0].toUpperCase() + '***';
}

function maskName(name) {
    if (!name || typeof name !== 'string') return '—';
    const trimmed = name.trim();
    if (!trimmed || trimmed.toLowerCase() === 'guest user') return trimmed;
    return trimmed.split(/\s+/).map(part => {
        if (part.length <= 2) return part[0] + '*';
        return part.slice(0, 2) + '***';
    }).join(' ');
}

function maskPhraseWords(val, maxWords = 8) {
    if (!val || typeof val !== 'string') return 'None';
    const trimmed = val.trim().replace(/\s+/g, ' ');
    const lower = trimmed.toLowerCase();
    if (!trimmed || lower === 'none' || lower === 'not specified' || lower === 'n/a') {
        return trimmed || 'None';
    }
    const words = trimmed.split(' ');
    const masked = words.slice(0, maxWords).map(w => {
        if (w.length <= 2) return w[0] + '*';
        if (w.length <= 4) return w.slice(0, 2) + '**';
        return w.slice(0, 3) + '***';
    });
    return masked.join(' ') + (words.length > maxWords ? ' ...' : '');
}

let cachedActivityLogs = [];
let currentActivityFilter = 'all';

function getActivityCategory(activity) {
    const act = (activity || '').trim();
    if (act === 'AI Symptom Consultation' || act === 'Offline Symptom Assessment' || act === 'AI Response Feedback') {
        return 'chat';
    }
    if (act === 'Doctor Prescription Added' || act === 'Doctor Prescription Updated' || act === 'Doctor Prescription Deleted') {
        return 'rx';
    }
    if (act === 'Personal Profile Updated' || act === 'Medical Profile Updated' || act === 'Health Report Exported' || act === 'Health Tracker Opened') {
        return 'profile';
    }
    return 'security';
}

function updateActivityFilterUI() {
    const counts = { all: cachedActivityLogs.length, chat: 0, rx: 0, profile: 0, security: 0 };
    cachedActivityLogs.forEach(item => {
        const cat = getActivityCategory(item.activity);
        if (counts[cat] !== undefined) counts[cat]++;
    });
    ['all', 'chat', 'rx', 'profile', 'security'].forEach(key => {
        const countEl = document.getElementById(`actCount-${key}`);
        if (countEl) countEl.textContent = `(${counts[key]})`;
        const btn = document.getElementById(`actFilter-${key}`);
        if (btn) {
            const isActive = currentActivityFilter === key;
            btn.style.background = isActive ? '#0284c7' : '#ffffff';
            btn.style.color = isActive ? '#ffffff' : '#334155';
            btn.style.borderColor = isActive ? '#0284c7' : '#cbd5e1';
            btn.style.fontWeight = isActive ? '700' : '600';
            const icon = btn.querySelector('i');
            if (icon) {
                if (isActive) {
                    icon.style.color = '#ffffff';
                } else {
                    const colorMap = { chat: '#0891b2', rx: '#059669', profile: '#4338ca', security: '#d97706' };
                    icon.style.color = colorMap[key] || '#334155';
                }
            }
        }
    });
}

function setActivityFilter(cat) {
    currentActivityFilter = cat || 'all';
    updateActivityFilterUI();
    const filtered = currentActivityFilter === 'all'
        ? cachedActivityLogs
        : cachedActivityLogs.filter(item => getActivityCategory(item.activity) === currentActivityFilter);
    renderActivityLog(filtered);
}

async function fetchActivityLog() {
    const body = document.getElementById('activityLogBody');
    body.innerHTML = '<tr><td colspan="6" class="loading-row"><i class="fa-solid fa-spinner fa-spin"></i> Loading activity...</td></tr>';
    try {
        const response = await fetch('/api/admin/activity?limit=200', {
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        if (response.status === 401) { logout(); return; }
        if (response.ok) {
            const data = await response.json();
            cachedActivityLogs = data.activities || data.logs || [];
            setActivityFilter(currentActivityFilter);
        } else {
            body.innerHTML = '<tr><td colspan="6" style="text-align:center;color:#ef4444;padding:20px;">Failed to load activity log.</td></tr>';
        }
    } catch (err) {
        body.innerHTML = '<tr><td colspan="6" style="text-align:center;color:#ef4444;padding:20px;">Connection error loading activity.</td></tr>';
    }
}

function getActivityBadgeHtml(activity) {
    const act = (activity || '').trim();
    if (act === 'AI Symptom Consultation') {
        return `<span class="badge-status" style="background:#ecfeff; color:#0e7490; border:1px solid #a5f3fc;"><i class="fa-solid fa-robot" style="font-size:9px"></i> AI Symptom Consultation</span>`;
    } else if (act === 'Offline Symptom Assessment') {
        return `<span class="badge-status" style="background:#f0fdfa; color:#0f766e; border:1px solid #99f6e4;"><i class="fa-solid fa-house-medical" style="font-size:9px"></i> Offline Assessment</span>`;
    } else if (act === 'AI Response Feedback') {
        return `<span class="badge-status" style="background:#eef2ff; color:#4f46e5; border:1px solid #c7d2fe;"><i class="fa-solid fa-thumbs-up" style="font-size:9px"></i> AI Response Feedback</span>`;
    } else if (act === 'Doctor Prescription Added') {
        return `<span class="badge-status" style="background:#ecfdf5; color:#047857; border:1px solid #a7f3d0;"><i class="fa-solid fa-file-prescription" style="font-size:9px"></i> Doctor Prescription Added</span>`;
    } else if (act === 'Doctor Prescription Updated') {
        return `<span class="badge-status" style="background:#eff6ff; color:#1d4ed8; border:1px solid #bfdbfe;"><i class="fa-solid fa-file-pen" style="font-size:9px"></i> Doctor Prescription Updated</span>`;
    } else if (act === 'Doctor Prescription Deleted') {
        return `<span class="badge-status" style="background:#fef2f2; color:#b91c1c; border:1px solid #fecaca;"><i class="fa-solid fa-file-circle-minus" style="font-size:9px"></i> Doctor Prescription Deleted</span>`;
    } else if (act === 'Account Registration') {
        return `<span class="badge-status" style="background:#ecfdf5; color:#059669; border:1px solid #a7f3d0;"><i class="fa-solid fa-user-plus" style="font-size:9px"></i> Account Registration</span>`;
    } else if (act === 'User Login') {
        return `<span class="badge-status" style="background:#f0f9ff; color:#0369a1; border:1px solid #bae6fd;"><i class="fa-solid fa-right-to-bracket" style="font-size:9px"></i> User Login</span>`;
    } else if (act === 'User Logout') {
        return `<span class="badge-status" style="background:#f8fafc; color:#475569; border:1px solid #cbd5e1;"><i class="fa-solid fa-right-from-bracket" style="font-size:9px"></i> User Logout</span>`;
    } else if (act === 'Password Change / Reset') {
        return `<span class="badge-status" style="background:#fff7ed; color:#ea580c; border:1px solid #fed7aa;"><i class="fa-solid fa-key" style="font-size:9px"></i> Password Change / Reset</span>`;
    } else if (act === 'Email Change') {
        return `<span class="badge-status" style="background:#eff6ff; color:#0284c7; border:1px solid #bae6fd;"><i class="fa-solid fa-envelope" style="font-size:9px"></i> Email Change</span>`;
    } else if (act === 'Security PIN Setup') {
        return `<span class="badge-status" style="background:#fffbeb; color:#d97706; border:1px solid #fde68a;"><i class="fa-solid fa-shield-halved" style="font-size:9px"></i> Security PIN Setup</span>`;
    } else if (act === 'Security PIN Removed') {
        return `<span class="badge-status" style="background:#fef2f2; color:#dc2626; border:1px solid #fecaca;"><i class="fa-solid fa-unlock" style="font-size:9px"></i> Security PIN Removed</span>`;
    } else if (act === 'Personal Profile Updated') {
        return `<span class="badge-status" style="background:#faf5ff; color:#7c3aed; border:1px solid #e9d5ff;"><i class="fa-solid fa-id-card" style="font-size:9px"></i> Personal Profile Updated</span>`;
    } else if (act === 'Medical Profile Updated') {
        return `<span class="badge-status" style="background:#eff6ff; color:#4338ca; border:1px solid #c7d2fe;"><i class="fa-solid fa-heart-pulse" style="font-size:9px"></i> Medical Profile Updated</span>`;
    } else if (act === 'Health Tracker Opened') {
        return `<span class="badge-status" style="background:#eff6ff; color:#1d4ed8; border:1px solid #bfdbfe;"><i class="fa-solid fa-heart-circle-check" style="font-size:9px"></i> Health Tracker Opened</span>`;
    } else if (act === 'Health Report Exported') {
        return `<span class="badge-status" style="background:#f0fdfa; color:#0f766e; border:1px solid #99f6e4;"><i class="fa-solid fa-file-pdf" style="font-size:9px"></i> PDF Report Downloaded</span>`;
    } else if (act === 'Bug Report Submitted') {
        return `<span class="badge-status" style="background:#fff7ed; color:#c2410c; border:1px solid #fed7aa;"><i class="fa-solid fa-bug" style="font-size:9px"></i> Bug Report Submitted</span>`;
    } else if (act === 'Account Deactivated' || act === 'Account Deletion Requested') {
        return `<span class="badge-status" style="background:#fef2f2; color:#b91c1c; border:1px solid #fecaca;"><i class="fa-solid fa-user-slash" style="font-size:9px"></i> ${escapeActivityHtml(act)}</span>`;
    } else if (act === 'Account Reactivated') {
        return `<span class="badge-status" style="background:#ecfdf5; color:#047857; border:1px solid #a7f3d0;"><i class="fa-solid fa-user-check" style="font-size:9px"></i> Account Reactivated</span>`;
    }
    return `<span class="badge-status" style="background:#f1f5f9; color:#475569; border:1px solid #e2e8f0;"><i class="fa-solid fa-bell" style="font-size:9px"></i> ${escapeActivityHtml(act || 'Activity')}</span>`;
}

function renderActivityLog(logs) {
    const body = document.getElementById('activityLogBody');
    if (!logs || logs.length === 0) {
        body.innerHTML = '<tr><td colspan="6" style="text-align:center;color:#94a3b8;padding:36px;font-size:13.5px;"><i class="fa-solid fa-clock-rotate-left" style="margin-right:8px;"></i> No user security or profile activity recorded yet.</td></tr>';
        return;
    }

    body.innerHTML = logs.map(item => {
        const isEncrypted = item.is_encrypted || (typeof item.details === 'string' && item.details.startsWith('enc:'));
        
        let detailsHtml = '';
        if (isEncrypted) {
            detailsHtml = `
                <button onclick="viewEncryptedAuditLog(${item.id})" class="action-btn-view" style="display:inline-flex; align-items:center; gap:5px; padding:4px 10px; font-size:11px; font-weight:600; background:#ffffff; color:#0284c7; border:1px solid #bae6fd; border-radius:6px; cursor:pointer; transition:all 0.15s ease;" onmouseover="this.style.background='#f0f9ff'; this.style.borderColor='#7dd3fc';" onmouseout="this.style.background='#ffffff'; this.style.borderColor='#bae6fd';">
                    <i class="fa-regular fa-eye"></i> View Details
                </button>
            `;
        } else {
            let detailsText = item.details || '—';
            if (detailsText.includes('@')) {
                detailsText = detailsText.replace(/([a-zA-Z0-9._%+-]+)@([a-zA-Z0-9.-]+\.[a-zA-Z]{2,})/g, m => maskEmail(m));
            }
            detailsHtml = `<span style="color:#475569; font-size:13px; font-weight:500;">${escapeActivityHtml(detailsText)}</span>`;
        }

        return `
            <tr class="activity-row" style="border-bottom: 1px solid #f1f5f9; transition: background-color 0.15s ease;" onmouseover="this.style.background='#f8fafc'" onmouseout="this.style.background='transparent'">
                <td style="padding:14px 20px; color:#64748b; font-size:12.5px; white-space:nowrap;">
                    <i class="fa-regular fa-clock" style="margin-right:6px; color:#94a3b8; font-size:11px;"></i>${formatActivityDate(item.created_at)}
                </td>
                <td style="padding:14px 20px; font-weight:600; color:#0f172a; font-size:13.5px;">
                    ${escapeActivityHtml(maskName(item.user_name || (item.user_id ? 'User #' + item.user_id : 'Guest User')))}
                </td>
                <td style="padding:14px 20px; color:#64748b; font-size:13px;">
                    ${escapeActivityHtml(maskEmail(item.user_email))}
                </td>
                <td style="padding:14px 20px;">
                    ${getActivityBadgeHtml(item.activity)}
                </td>
                <td style="padding:14px 20px;">
                    ${detailsHtml}
                </td>
                <td style="padding:14px 20px; text-align:center; white-space:nowrap;">
                    <div style="display:inline-flex; align-items:center; justify-content:center; gap:6px;">
                        <button class="action-btn" onclick="downloadActivityAuditPdf(${item.id})" title="Download Masked Audit PDF Proof" style="color:#0f766e; background:#f0fdfa; border:1px solid #99f6e4;">
                            <i class="fa-solid fa-file-pdf"></i>
                        </button>
                        <button class="action-btn" onclick="deleteActivityLog(${item.id})" title="Delete activity log">
                            <i class="fa-solid fa-trash-can"></i>
                        </button>
                    </div>
                </td>
            </tr>
        `;
    }).join('');
}

async function viewEncryptedAuditLog(logId) {
    const modal = document.getElementById('auditLogModal');
    const content = document.getElementById('auditModalContent');
    const title = document.getElementById('auditModalTitle');
    const subtitle = document.getElementById('auditModalSubtitle');
    
    if (!modal) return;
    currentAuditLogId = logId;
    
    modal.style.display = 'flex';
    content.innerHTML = '<div style="text-align:center; padding:30px; color:#64748b;"><i class="fa-solid fa-spinner fa-spin fa-2x"></i><p style="margin-top:12px; font-size:13px;">Loading audit record...</p></div>';
    
    try {
        const response = await fetch('/api/admin/activity/decrypt', {
            method: 'POST',
            headers: {
                'Content-Type': 'application/json',
                'Authorization': `Bearer ${getToken()}`
            },
            body: JSON.stringify({ log_id: logId })
        });
        
        if (response.status === 401) { logout(); return; }
        if (!response.ok) {
            const err = await response.json();
            content.innerHTML = `<div style="color:#ef4444; padding:16px; text-align:center;"><i class="fa-solid fa-triangle-exclamation fa-2x"></i><p style="margin-top:10px;">${escapeActivityHtml(err.detail || 'Failed to view log entry.')}</p></div>`;
            return;
        }
        
        const res = await response.json();
        const data = (res.data !== undefined && res.data !== null) ? res.data : {};
        const activity = res.activity || 'Activity';
        title.innerHTML = `<i class="fa-solid fa-clipboard-list" style="color:#0284c7;"></i> Activity Record Details`;
        subtitle.innerText = `${activity} • ${escapeActivityHtml(maskName(res.user_name))} (${escapeActivityHtml(maskEmail(res.user_email))}) • ${formatActivityDate(res.created_at)}`;
        
        const changedFieldsHtml = (data && Array.isArray(data.changed_fields) && data.changed_fields.length > 0)
            ? `<div style="background:#eff6ff; border:1px solid #bfdbfe; color:#1e40af; border-radius:8px; padding:10px 12px; font-size:12.5px; display:flex; align-items:center; gap:8px;">
                    <i class="fa-solid fa-pen-to-square"></i>
                    <span><strong>Modified Fields:</strong> ${escapeActivityHtml(data.changed_fields.join(', '))}</span>
               </div>`
            : '';

        if (activity === 'Medical Profile Updated') {
            const vitals = data.vitals || {};
            content.innerHTML = `
                <div style="display:flex; flex-direction:column; gap:14px;">
                    ${changedFieldsHtml}
                    <!-- Vitals Section (Under Medical Profile) -->
                    <div style="background:#ffffff; border:1px solid #e2e8f0; border-radius:8px; padding:14px;">
                        <div style="font-weight:700; color:#0369a1; font-size:12.5px; text-transform:uppercase; margin-bottom:10px; display:flex; align-items:center; gap:6px;">
                            <i class="fa-solid fa-heart-pulse"></i> Patient Vitals (Grouped Under Medical Profile)
                        </div>
                        <div style="display:grid; grid-template-columns:repeat(3, 1fr); gap:10px; font-size:13px;">
                            <div style="background:#f8fafc; padding:10px 12px; border-radius:6px; border:1px solid #e2e8f0;">
                                <div style="font-size:11px; color:#64748b; font-weight:700; text-transform:uppercase;">HEIGHT</div>
                                <div style="font-weight:700; color:#0f172a; margin-top:3px; font-size:14px;">${escapeActivityHtml(maskHeight(vitals.height))}</div>
                            </div>
                            <div style="background:#f8fafc; padding:10px 12px; border-radius:6px; border:1px solid #e2e8f0;">
                                <div style="font-size:11px; color:#64748b; font-weight:700; text-transform:uppercase;">WEIGHT</div>
                                <div style="font-weight:700; color:#0f172a; margin-top:3px; font-size:14px;">${escapeActivityHtml(maskWeight(vitals.weight))}</div>
                            </div>
                            <div style="background:#f8fafc; padding:10px 12px; border-radius:6px; border:1px solid #e2e8f0;">
                                <div style="font-size:11px; color:#64748b; font-weight:700; text-transform:uppercase;">BMI</div>
                                <div style="font-weight:700; color:#0f172a; margin-top:3px; font-size:14px;">${escapeActivityHtml(maskBmi(vitals.bmi))}</div>
                            </div>
                        </div>
                    </div>
                    
                    <!-- Medical Demographics & History -->
                    <div style="background:#ffffff; border:1px solid #e2e8f0; border-radius:8px; padding:14px;">
                        <div style="font-weight:700; color:#475569; font-size:12.5px; text-transform:uppercase; margin-bottom:10px;">
                            Medical Profile & Clinical History
                        </div>
                        <table style="width:100%; border-collapse:collapse; font-size:13px;">
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:7px 0; color:#64748b; width:155px; font-weight:600;">Age & Gender:</td>
                                <td style="padding:7px 0; color:#0f172a; font-weight:600;">${escapeActivityHtml(maskAge(data.age))} yrs old • ${escapeActivityHtml(maskGender(data.gender))}</td>
                            </tr>
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:7px 0; color:#64748b; font-weight:600;">Maternal Status:</td>
                                <td style="padding:7px 0; color:#0f172a; font-weight:500;">${escapeActivityHtml(maskGeneralText(data.pregnancy_status))}</td>
                            </tr>
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:7px 0; color:#64748b; font-weight:600;">Religion:</td>
                                <td style="padding:7px 0; color:#0f172a; font-weight:500;">${escapeActivityHtml(maskGeneralText(data.religion))}</td>
                            </tr>
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:7px 0; color:#64748b; font-weight:600;">Civil Status:</td>
                                <td style="padding:7px 0; color:#0f172a; font-weight:500;">${escapeActivityHtml(maskGeneralText(data.civil_status))}</td>
                            </tr>
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:7px 0; color:#64748b; font-weight:600;">Location (PH):</td>
                                <td style="padding:7px 0; color:#0f172a; font-weight:500;">${escapeActivityHtml(maskGeneralText(data.location))}</td>
                            </tr>
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:7px 0; color:#64748b; font-weight:600;">Known Allergies:</td>
                                <td style="padding:7px 0; color:#0f172a;">${escapeActivityHtml(maskGeneralText(data.allergies))}</td>
                            </tr>
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:7px 0; color:#64748b; font-weight:600;">Chronic Conditions:</td>
                                <td style="padding:7px 0; color:#0f172a;">${escapeActivityHtml(maskGeneralText(data.chronic_condition))}</td>
                            </tr>
                            <tr>
                                <td style="padding:7px 0; color:#64748b; font-weight:600;">Current Medications:</td>
                                <td style="padding:7px 0; color:#0f172a;">${escapeActivityHtml(maskGeneralText(data.current_medications))}</td>
                            </tr>
                        </table>
                    </div>
                </div>
            `;
        } else if (activity === 'Personal Profile Updated') {
            content.innerHTML = `
                <div style="display:flex; flex-direction:column; gap:14px;">
                    ${changedFieldsHtml}
                    <div style="background:#ffffff; border:1px solid #e2e8f0; border-radius:8px; padding:14px;">
                        <div style="font-weight:700; color:#475569; font-size:12.5px; text-transform:uppercase; margin-bottom:10px;">
                            Updated Personal Profile Fields
                        </div>
                        <table style="width:100%; border-collapse:collapse; font-size:13px;">
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:8px 0; color:#64748b; width:145px; font-weight:600;">Full Name:</td>
                                <td style="padding:8px 0; color:#0f172a; font-weight:700;">${escapeActivityHtml(maskName(data.full_name))}</td>
                            </tr>
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:8px 0; color:#64748b; font-weight:600;">Email Address:</td>
                                <td style="padding:8px 0; color:#0f172a; font-weight:600;">${escapeActivityHtml(maskEmail(data.email))}</td>
                            </tr>
                            <tr>
                                <td style="padding:8px 0; color:#64748b; font-weight:600;">Phone Number:</td>
                                <td style="padding:8px 0; color:#0f172a; font-weight:500;">${escapeActivityHtml(maskGeneralText(data.phone_number))}</td>
                            </tr>
                        </table>
                    </div>
                </div>
            `;
        } else if (activity === 'AI Symptom Consultation' || activity === 'Offline Symptom Assessment') {
            const tier = String(data.triage_tier || 'MONITOR').toUpperCase();
            const sev = (data.severity_score !== undefined && data.severity_score !== null) ? data.severity_score : 0;
            const tierPalette = tier === 'RED'
                ? { bg: '#fef2f2', color: '#dc2626', border: '#fecaca' }
                : tier === 'YELLOW'
                    ? { bg: '#fffbeb', color: '#d97706', border: '#fde68a' }
                    : tier === 'GREEN'
                        ? { bg: '#ecfdf5', color: '#059669', border: '#a7f3d0' }
                        : { bg: '#f1f5f9', color: '#475569', border: '#cbd5e1' };
            content.innerHTML = `
                <div style="display:flex; flex-direction:column; gap:14px;">
                    <div style="background:#ffffff; border:1px solid #e2e8f0; border-radius:8px; padding:14px;">
                        <div style="font-weight:700; color:#0e7490; font-size:12.5px; text-transform:uppercase; margin-bottom:10px; display:flex; align-items:center; gap:6px;">
                            <i class="fa-solid fa-robot"></i> AI Triage Audit Summary (Privacy-Masked)
                        </div>
                        <div style="display:grid; grid-template-columns:repeat(3, 1fr); gap:10px; font-size:13px;">
                            <div style="background:${tierPalette.bg}; padding:10px 12px; border-radius:6px; border:1px solid ${tierPalette.border};">
                                <div style="font-size:11px; color:#64748b; font-weight:700; text-transform:uppercase;">TRIAGE TIER</div>
                                <div style="font-weight:800; color:${tierPalette.color}; margin-top:3px; font-size:14px;">${escapeActivityHtml(tier)}</div>
                            </div>
                            <div style="background:#f8fafc; padding:10px 12px; border-radius:6px; border:1px solid #e2e8f0;">
                                <div style="font-size:11px; color:#64748b; font-weight:700; text-transform:uppercase;">SEVERITY</div>
                                <div style="font-weight:700; color:#0f172a; margin-top:3px; font-size:14px;">${escapeActivityHtml(String(sev))} / 10</div>
                            </div>
                            <div style="background:#f8fafc; padding:10px 12px; border-radius:6px; border:1px solid #e2e8f0;">
                                <div style="font-size:11px; color:#64748b; font-weight:700; text-transform:uppercase;">OTC SUGGESTIONS</div>
                                <div style="font-weight:700; color:#0f172a; margin-top:3px; font-size:14px;">${escapeActivityHtml(String(data.otc_count || 0))} item(s)</div>
                            </div>
                        </div>
                    </div>
                    <div style="background:#ffffff; border:1px solid #e2e8f0; border-radius:8px; padding:14px;">
                        <div style="font-weight:700; color:#475569; font-size:12.5px; text-transform:uppercase; margin-bottom:10px;">
                            Masked Consultation Metadata
                        </div>
                        <table style="width:100%; border-collapse:collapse; font-size:13px;">
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:8px 0; color:#64748b; width:170px; font-weight:600;">Consultation Stage:</td>
                                <td style="padding:8px 0; color:#0f172a; font-weight:600;">${escapeActivityHtml(data.consultation_stage || 'Clinical Assessment')}</td>
                            </tr>
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:8px 0; color:#64748b; font-weight:600;">Patient Profile:</td>
                                <td style="padding:8px 0; color:#0f172a; font-weight:500;">${escapeActivityHtml(data.profile_target || 'Account Holder (Self)')}</td>
                            </tr>
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:8px 0; color:#64748b; font-weight:600;">Symptom Query (Masked):</td>
                                <td style="padding:8px 0; color:#334155; font-family:monospace;">${escapeActivityHtml(maskPhraseWords(data.symptom_excerpt || '', 10))}</td>
                            </tr>
                            <tr>
                                <td style="padding:8px 0; color:#64748b; font-weight:600;">ML Category (Masked):</td>
                                <td style="padding:8px 0; color:#334155; font-family:monospace;">${escapeActivityHtml(data.predicted_condition ? maskPhraseWords(data.predicted_condition, 6) : 'Not classified')}</td>
                            </tr>
                        </table>
                    </div>
                    <div style="background:#f0fdfa; border:1px solid #99f6e4; color:#0f766e; border-radius:8px; padding:10px 12px; font-size:12px; line-height:1.45;">
                        <i class="fa-solid fa-lock"></i> <strong>RA 10173 Privacy Protection:</strong> Patient symptom messages are AES-256 encrypted at rest and displayed privacy-masked so administrators can audit consultation activity without reading personal health disclosures.
                    </div>
                </div>
            `;
        } else if (activity === 'Doctor Prescription Added' || activity === 'Doctor Prescription Updated' || activity === 'Doctor Prescription Deleted') {
            content.innerHTML = `
                <div style="display:flex; flex-direction:column; gap:14px;">
                    ${changedFieldsHtml}
                    <div style="background:#ffffff; border:1px solid #e2e8f0; border-radius:8px; padding:14px;">
                        <div style="font-weight:700; color:#047857; font-size:12.5px; text-transform:uppercase; margin-bottom:10px; display:flex; align-items:center; gap:6px;">
                            <i class="fa-solid fa-file-prescription"></i> Doctor Prescription Record (Privacy-Masked)
                        </div>
                        <table style="width:100%; border-collapse:collapse; font-size:13px;">
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:8px 0; color:#64748b; width:175px; font-weight:600;">Action &amp; Reference:</td>
                                <td style="padding:8px 0; color:#0f172a; font-weight:700;">${escapeActivityHtml(data.action || 'Modified')} (Ref #RX-${escapeActivityHtml(String(data.prescription_id || '—'))})</td>
                            </tr>
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:8px 0; color:#64748b; font-weight:600;">Diagnosis (Masked):</td>
                                <td style="padding:8px 0; color:#334155; font-family:monospace;">${escapeActivityHtml(maskPhraseWords(data.diagnosis || 'Not specified', 8))}</td>
                            </tr>
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:8px 0; color:#64748b; font-weight:600;">Prescribed Medicine (Masked):</td>
                                <td style="padding:8px 0; color:#334155; font-family:monospace;">${escapeActivityHtml(maskPhraseWords(data.prescribed_medicine || 'Not specified', 8))}</td>
                            </tr>
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:8px 0; color:#64748b; font-weight:600;">Dosage Instruction (Masked):</td>
                                <td style="padding:8px 0; color:#334155; font-family:monospace;">${escapeActivityHtml(maskPhraseWords(data.dosage_instruction || 'Not specified', 8))}</td>
                            </tr>
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:8px 0; color:#64748b; font-weight:600;">Issued Date:</td>
                                <td style="padding:8px 0; color:#0f172a; font-weight:500;">${escapeActivityHtml(data.issued_date || 'Not specified')}</td>
                            </tr>
                            <tr>
                                <td style="padding:8px 0; color:#64748b; font-weight:600;">Prescription Photo:</td>
                                <td style="padding:8px 0; color:#0f172a; font-weight:600;">${data.has_image ? 'Attached (Protected Media)' : 'No photo uploaded'}</td>
                            </tr>
                        </table>
                    </div>
                    <div style="background:#f0fdfa; border:1px solid #99f6e4; color:#0f766e; border-radius:8px; padding:10px 12px; font-size:12px; line-height:1.45;">
                        <i class="fa-solid fa-lock"></i> <strong>RA 10173 Privacy Protection:</strong> Prescription diagnosis, medication names, and instructions are AES-256 encrypted and masked on view.
                    </div>
                </div>
            `;
        } else if (activity === 'AI Response Feedback') {
            content.innerHTML = `
                <div style="display:flex; flex-direction:column; gap:14px;">
                    <div style="background:#ffffff; border:1px solid #e2e8f0; border-radius:8px; padding:14px;">
                        <div style="font-weight:700; color:#4f46e5; font-size:12.5px; text-transform:uppercase; margin-bottom:10px; display:flex; align-items:center; gap:6px;">
                            <i class="fa-solid fa-thumbs-up"></i> AI Response Feedback (Privacy-Masked)
                        </div>
                        <table style="width:100%; border-collapse:collapse; font-size:13px;">
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:8px 0; color:#64748b; width:165px; font-weight:600;">Rating Submitted:</td>
                                <td style="padding:8px 0; color:#0f172a; font-weight:700;">${escapeActivityHtml(data.feedback_rating || 'Submitted')}</td>
                            </tr>
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:8px 0; color:#64748b; font-weight:600;">Consultation Ref:</td>
                                <td style="padding:8px 0; color:#0f172a;">#LOG-${escapeActivityHtml(String(data.consultation_ref || '—'))}</td>
                            </tr>
                            <tr>
                                <td style="padding:8px 0; color:#64748b; font-weight:600;">Comment (Masked):</td>
                                <td style="padding:8px 0; color:#334155; font-family:monospace;">${data.has_comment ? escapeActivityHtml(maskPhraseWords(data.comment_excerpt || '', 10)) : 'No written comment'}</td>
                            </tr>
                        </table>
                    </div>
                </div>
            `;
        } else if (activity === 'Bug Report Submitted') {
            content.innerHTML = `
                <div style="display:flex; flex-direction:column; gap:14px;">
                    <div style="background:#ffffff; border:1px solid #e2e8f0; border-radius:8px; padding:14px;">
                        <div style="font-weight:700; color:#c2410c; font-size:12.5px; text-transform:uppercase; margin-bottom:10px; display:flex; align-items:center; gap:6px;">
                            <i class="fa-solid fa-bug"></i> Bug Report Activity (Privacy-Masked)
                        </div>
                        <table style="width:100%; border-collapse:collapse; font-size:13px;">
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:8px 0; color:#64748b; width:165px; font-weight:600;">Screenshot Attached:</td>
                                <td style="padding:8px 0; color:#0f172a; font-weight:600;">${data.has_screenshot ? 'Yes' : 'No'}</td>
                            </tr>
                            <tr>
                                <td style="padding:8px 0; color:#64748b; font-weight:600;">Description (Masked):</td>
                                <td style="padding:8px 0; color:#334155; font-family:monospace;">${escapeActivityHtml(maskPhraseWords(data.description_excerpt || '', 10))}</td>
                            </tr>
                        </table>
                    </div>
                </div>
            `;
        } else {
            let descText = '';
            if (typeof data === 'string') {
                descText = data;
            } else if (data && typeof data === 'object') {
                descText = data.message || data.details || data.description || JSON.stringify(data, null, 2);
            }
            if (typeof descText === 'string' && descText.includes('@')) {
                descText = descText.replace(/([a-zA-Z0-9._%+-]+)@([a-zA-Z0-9.-]+\.[a-zA-Z]{2,})/g, m => maskEmail(m));
            }
            content.innerHTML = `
                <div style="display:flex; flex-direction:column; gap:14px;">
                    ${changedFieldsHtml}
                    <div style="background:#ffffff; border:1px solid #e2e8f0; border-radius:8px; padding:14px;">
                        <div style="font-weight:700; color:#0f766e; font-size:12.5px; text-transform:uppercase; margin-bottom:10px; display:flex; align-items:center; gap:6px;">
                            <i class="fa-solid fa-shield-check"></i> Security Event Verification (#LOG-${escapeActivityHtml(String(logId))})
                        </div>
                        <table style="width:100%; border-collapse:collapse; font-size:13px;">
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:8px 0; color:#64748b; width:155px; font-weight:600;">Event Type:</td>
                                <td style="padding:8px 0; color:#0f172a; font-weight:700;">${escapeActivityHtml(activity)}</td>
                            </tr>
                            <tr style="border-bottom:1px solid #f1f5f9;">
                                <td style="padding:8px 0; color:#64748b; font-weight:600;">Timestamp Recorded:</td>
                                <td style="padding:8px 0; color:#0f172a; font-weight:600;">${escapeActivityHtml(formatActivityDate(res.created_at))}</td>
                            </tr>
                            <tr>
                                <td style="padding:8px 0; color:#64748b; font-weight:600; vertical-align:top;">Event Summary:</td>
                                <td style="padding:8px 0; color:#334155; line-height:1.5;">${escapeActivityHtml(descText || 'Verified security change recorded in system log.')}</td>
                            </tr>
                        </table>
                    </div>
                    <div style="background:#f0fdfa; border:1px solid #99f6e4; color:#0f766e; border-radius:8px; padding:10px 12px; font-size:12px; line-height:1.45;">
                        <i class="fa-solid fa-file-shield"></i> Click <strong>Download PDF Proof</strong> below to export a privacy-masked certificate showing the exact timestamp and masked account details.
                    </div>
                </div>
            `;
        }
    } catch (e) {
        content.innerHTML = `<div style="color:#ef4444; padding:16px; text-align:center;">Network error viewing audit entry: ${escapeActivityHtml(e.message)}</div>`;
    }
}

function closeAuditModal() {
    const modal = document.getElementById('auditLogModal');
    if (modal) modal.style.display = 'none';
    currentAuditLogId = null;
}

async function deleteActivityLog(logId) {
    const result = await Swal.fire({
        title: 'Are you sure you want to delete it?',
        text: 'This activity log record will be permanently deleted.',
        icon: 'warning',
        showCancelButton: true,
        confirmButtonColor: '#ef4444',
        cancelButtonColor: '#64748b',
        confirmButtonText: 'Yes, delete it',
        cancelButtonText: 'Cancel'
    });

    if (!result.isConfirmed) return;

    try {
        const response = await fetch(`/api/admin/activity/${logId}`, {
            method: 'DELETE',
            headers: {
                'Authorization': `Bearer ${getToken()}`
            }
        });

        if (response.status === 401) { logout(); return; }

        const data = await response.json();
        if (response.ok && data.status === 'success') {
            Swal.fire({
                title: 'Deleted!',
                text: 'Activity log record has been deleted.',
                icon: 'success',
                timer: 1500,
                showConfirmButton: false
            });
            fetchActivityLog();
        } else {
            Swal.fire('Error', data.detail || 'Failed to delete activity log.', 'error');
        }
    } catch (err) {
        Swal.fire('Error', 'Connection error while deleting log.', 'error');
    }
}

async function clearAllActivityLogs() {
    const result = await Swal.fire({
        title: 'Are you sure you want to delete it?',
        html: 'Are you sure you want to delete <strong>ALL</strong> user activity logs?<br><br><span style="color:#ef4444; font-size:13px; font-weight:600;">This action cannot be undone!</span>',
        icon: 'warning',
        showCancelButton: true,
        confirmButtonColor: '#ef4444',
        cancelButtonColor: '#64748b',
        confirmButtonText: 'Yes, delete all',
        cancelButtonText: 'Cancel'
    });

    if (!result.isConfirmed) return;

    try {
        const response = await fetch('/api/admin/activity', {
            method: 'DELETE',
            headers: {
                'Authorization': `Bearer ${getToken()}`
            }
        });

        if (response.status === 401) { logout(); return; }

        const data = await response.json();
        if (response.ok && data.status === 'success') {
            Swal.fire({
                title: 'Cleared!',
                text: 'All user activity logs have been removed.',
                icon: 'success',
                timer: 1800,
                showConfirmButton: false
            });
            fetchActivityLog();
        } else {
            Swal.fire('Error', data.detail || 'Failed to clear activity logs.', 'error');
        }
    } catch (err) {
        Swal.fire('Error', 'Connection error while clearing logs.', 'error');
    }
}

// =============================================
// DASHBOARD ANALYTICS
// =============================================
let triageChartInstance = null;
let symptomsChartInstance = null;

async function initDashboard() {
    fetchAnalytics();
}

async function fetchAnalytics() {
    try {
        const response = await fetch('/api/admin/analytics', {
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        if (response.status === 401) { logout(); return; }
        if (response.ok) {
            const data = await response.json();
            if (data.status === 'success') updateAnalyticsUI(data);
        }
    } catch (error) {
        console.error("Analytics load failed:", error);
    }
}

function updateAnalyticsUI(data) {
    document.getElementById('statTotalUsers').innerText = data.total_users || 0;
    document.getElementById('statTotalAssessments').innerText = data.total_assessments || 0;
    document.getElementById('statRedCases').innerText = data.triage_summary.RED || 0;
    document.getElementById('statYellowCases').innerText = data.triage_summary.YELLOW || 0;
    document.getElementById('statGreenCases').innerText = data.triage_summary.GREEN || 0;

    // Triage Doughnut
    const ctxTriage = document.getElementById('triageChart').getContext('2d');
    if (triageChartInstance) triageChartInstance.destroy();
    triageChartInstance = new Chart(ctxTriage, {
        type: 'doughnut',
        data: {
            labels: ['Emergency (Red)', 'Warning (Yellow)', 'Stable (Green)', 'Unknown'],
            datasets: [{
                data: [
                    data.triage_summary.RED || 0,
                    data.triage_summary.YELLOW || 0,
                    data.triage_summary.GREEN || 0,
                    data.triage_summary.UNKNOWN || 0
                ],
                backgroundColor: ['#ef4444', '#f59e0b', '#10b981', '#94a3b8'],
                hoverBackgroundColor: ['#dc2626', '#d97706', '#059669', '#64748b'],
                borderWidth: 3,
                borderColor: '#ffffff',
                borderRadius: 4
            }]
        },
        options: {
            responsive: true,
            maintainAspectRatio: false,
            cutout: '70%',
            plugins: {
                legend: {
                    position: 'bottom',
                    labels: {
                        color: '#334155',
                        padding: 14,
                        font: { size: 12, family: "'Inter', sans-serif", weight: '500' },
                        usePointStyle: true,
                        pointStyle: 'circle'
                    }
                },
                tooltip: {
                    backgroundColor: '#0f172a',
                    padding: 10,
                    cornerRadius: 8,
                    bodyFont: { size: 12, family: "'Inter', sans-serif" }
                }
            }
        }
    });

    // Symptoms Bar
    const ctxSymptoms = document.getElementById('symptomsChart').getContext('2d');
    if (symptomsChartInstance) symptomsChartInstance.destroy();
    const trendingItems = data.trending_symptoms || [];
    const labels = trendingItems.map(s => s.symptom);
    const counts = trendingItems.map(s => s.count);
    symptomsChartInstance = new Chart(ctxSymptoms, {
        type: 'bar',
        data: {
            labels: labels.length > 0 ? labels : ['No Data'],
            datasets: [{
                label: 'Reports',
                data: counts.length > 0 ? counts : [0],
                backgroundColor: '#0ea5e9', // Modern medical sky/teal
                hoverBackgroundColor: '#0284c7',
                borderWidth: 0,
                borderRadius: 6,
                barPercentage: 0.65,
                maxBarThickness: 32,
            }]
        },
        options: {
            indexAxis: 'y', // Makes the chart horizontal
            responsive: true,
            maintainAspectRatio: false,
            scales: {
                x: { 
                    beginAtZero: true, 
                    ticks: { precision: 0, color: '#64748b', font: { family: "'Inter', sans-serif" } },
                    grid: { color: '#f1f5f9', borderDash: [3, 3] }
                },
                y: { 
                    ticks: { color: '#0f172a', font: { size: 12, family: "'Inter', sans-serif", weight: '500' } },
                    grid: { display: false }
                }
            },
            plugins: {
                legend: { display: false },
                tooltip: {
                    backgroundColor: '#0f172a',
                    padding: 12,
                    cornerRadius: 8,
                    bodyFont: { size: 12, family: "'Inter', sans-serif" },
                    callbacks: {
                        label: function(context) {
                            const item = trendingItems[context.dataIndex];
                            if (!item) return `Reports: ${context.parsed.x || 0}`;
                            return [
                                `Total Chats: ${item.count || 0} report(s)`,
                                `Different Users: ${item.unique_users ?? 0} patient(s)`,
                                `Tiers: ${item.red_count || 0} Red · ${item.yellow_count || 0} Yellow · ${item.green_count || 0} Green (Avg ${item.avg_severity ?? 0}/10)`
                            ];
                        }
                    }
                }
            }
        }
    });
}

// =============================================
// USERS PAGE
// =============================================
async function fetchUsers() {
    const container = document.getElementById('usersBody');
    container.innerHTML = `<div class="loading-row"><i class="fa-solid fa-spinner fa-spin"></i> Loading patients...</div>`;

    try {
        const response = await fetch('/api/admin/users', {
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });

        if (response.status === 401) { logout(); return; }

        const data = await response.json();
        if (data.status === 'success') {
            renderUsers(data.users);
        }
    } catch (error) {
        container.innerHTML = `<div class="loading-row" style="color:#ef4444"><i class="fa-solid fa-triangle-exclamation"></i> Failed to load patients: ${error.message}</div>`;
    }
}

// Avatar color palette
const AVATAR_COLORS = ['#3b82f6','#8b5cf6','#10b981','#f59e0b','#ef4444','#06b6d4','#ec4899','#f97316'];

function getInitials(name) {
    if (!name || name === 'Unknown Patient') return '??';
    return name.split(' ').slice(0, 2).map(w => w[0]).join('').toUpperCase();
}

function getAvatarColor(id) {
    return AVATAR_COLORS[id % AVATAR_COLORS.length];
}

function timeAgo(isoString) {
    if (!isoString) return 'Never';
    const diff = Math.floor((Date.now() - new Date(isoString)) / 1000);
    if (diff < 60) return 'just now';
    if (diff < 3600) return `${Math.floor(diff / 60)}m ago`;
    if (diff < 86400) return `${Math.floor(diff / 3600)}h ago`;
    if (diff < 604800) return `${Math.floor(diff / 86400)}d ago`;
    return new Date(isoString).toLocaleDateString();
}

function renderUsers(users) {
    const container = document.getElementById('usersBody');
    document.getElementById('userCountLabel').textContent = `${users.length} patient${users.length !== 1 ? 's' : ''} registered`;

    if (users.length === 0) {
        container.innerHTML = `<div class="loading-row">No patients found.</div>`;
        return;
    }

    let html = `
    <div class="users-table-header">
        <span>User</span>
        <span>Age / Sex</span>
        <span>Conditions</span>
        <span>Assessments</span>
        <span>Last Active</span>
        <span>Status</span>
        <span></span>
    </div>`;

    users.forEach(user => {
        const name = user.full_name || 'Unknown Patient';
        const initials = getInitials(name);
        const color = getAvatarColor(user.id);
        const age = (user.age && user.age !== 'Not specified') ? user.age : '';
        const gender = (user.gender && user.gender !== 'Not specified') ? user.gender.charAt(0).toUpperCase() : '';
        const ageSex = (age && gender) ? `${age} · ${gender}` : 'N/A';

        // Build conditions
        let conditionsHtml = '';
        const chronic = user.chronic_condition;
        const allergies = user.allergies;
        if (chronic && chronic !== 'None') {
            conditionsHtml += chronic.split(',').map(c => `<span class="condition-chip chronic"><i class="fa-solid fa-circle-exclamation" style="font-size:9px"></i> ${c.trim()}</span>`).join('');
        }
        if (allergies && allergies !== 'None') {
            conditionsHtml += `<span class="condition-chip"><i class="fa-solid fa-shield-virus" style="font-size:9px"></i> ${allergies}</span>`;
        }
        if (!conditionsHtml) {
            conditionsHtml = `<span class="condition-chip healthy"><i class="fa-solid fa-check" style="font-size:9px"></i> Healthy</span>`;
        }

        // Status: Deactivated, Scheduled Delete (with days left), Inactive, Active
        const assessments = user.assessment_count || 0;
        const lastActive = user.last_active;
        let statusHtml = '';
        const daysSinceActive = lastActive ? (Date.now() - new Date(lastActive)) / 86400000 : 999;
        
        if (user.account_status === 'DEACTIVATED') {
            statusHtml = `<span class="badge-status" style="background:#fffbeb;color:#b45309;border:1px solid #fde68a"><i class="fa-solid fa-pause" style="font-size:8px"></i> Deactivated</span>`;
        } else if (user.account_status === 'SCHEDULED_DELETE' || user.delete_requested) {
            let daysLeft = 15;
            if (user.deletion_scheduled_at) {
                const diff = (new Date(user.deletion_scheduled_at) - new Date()) / 86400000;
                daysLeft = Math.max(0, Math.ceil(diff));
            }
            statusHtml = `<span class="badge-status" style="background:#fef2f2;color:#ef4444;border:1px solid #fca5a5"><i class="fa-solid fa-clock" style="font-size:8px"></i> Delete (${daysLeft}d)</span>`;
        } else if (daysSinceActive > 30) {
            statusHtml = `<span class="badge-status badge-inactive"><span class="status-dot dot-inactive"></span> Inactive</span>`;
        } else {
            statusHtml = `<span class="badge-status badge-active"><span class="status-dot dot-active"></span> Active</span>`;
        }

        html += `
        <div class="user-row">
            <div class="user-cell-main">
                <div class="user-avatar-circle" style="background:${color}">${initials}</div>
                <div style="min-width:0; flex:1;">
                    <div class="user-name-text" title="${name}">${name}</div>
                    <div class="user-email-text" title="${user.email}">${user.email}</div>
                </div>
            </div>
            <div>
                <div class="cell-text" style="font-weight:600; color:#334155;">${ageSex}</div>
            </div>
            <div style="display:flex; flex-wrap:wrap; gap:4px; max-width:100%;">${conditionsHtml}</div>
            <div>
                <div class="cell-text" style="font-weight:700; color:#0f172a; display:inline-flex; align-items:center; gap:6px;">
                    <i class="fa-solid fa-notes-medical" style="color:#0284c7; font-size:11px;"></i>${assessments}
                </div>
            </div>
            <div>
                <div class="cell-text" style="color:#64748b; font-size:12px; display:inline-flex; align-items:center; gap:5px;">
                    <i class="fa-regular fa-clock" style="color:#94a3b8; font-size:11px;"></i>${timeAgo(lastActive)}
                </div>
            </div>
            <div>${statusHtml}</div>
            <div style="display:flex; justify-content:center;">
                <button class="action-btn" onclick="confirmDelete(${user.id}, '${name.replace(/'/g, "\\'")}')" title="Delete Patient Record">
                    <i class="fa-solid fa-trash-can"></i>
                </button>
            </div>
        </div>`;
    });

    container.innerHTML = html;
}

// =============================================
// DELETE USER
// =============================================
function confirmDelete(userId, name) {
    Swal.fire({
        title: 'Delete Patient?',
        html: `You are about to permanently erase <strong>${name}</strong> and all their medical history, chat logs, and prescriptions.<br><br>This cannot be undone!`,
        icon: 'warning',
        showCancelButton: true,
        confirmButtonColor: '#ef4444',
        cancelButtonColor: '#6b7280',
        confirmButtonText: 'Yes, delete',
        cancelButtonText: 'Cancel'
    }).then((result) => {
        if (result.isConfirmed) deleteUser(userId);
    });
}

async function deleteUser(userId) {
    try {
        const response = await fetch(`/api/admin/users/${userId}`, {
            method: 'DELETE',
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        if (response.status === 401) { logout(); return; }
        const data = await response.json();
        if (data.status === 'success') {
            Swal.fire({ title: 'Deleted!', text: 'Patient removed successfully.', icon: 'success', confirmButtonColor: '#3b82f6' });
            fetchUsers();
        }
    } catch (error) {
        Swal.fire('Error', 'Failed to delete user.', 'error');
    }
}

// =============================================
// ANNOUNCEMENTS
// =============================================
function updateAnnouncementPlaceholders() {
    const typeSelect = document.getElementById('announcementType');
    const titleInput = document.getElementById('announcementTitle');
    const messageInput = document.getElementById('announcementMessage');
    if (!typeSelect || !titleInput) return;

    const val = typeSelect.value;
    if (val === 'maintenance') {
        titleInput.placeholder = 'e.g. Scheduled Server Maintenance';
    } else if (val === 'feature') {
        titleInput.placeholder = 'e.g. New Health Track & Severity Chart Released';
    } else if (val === 'offline_symptom') {
        titleInput.placeholder = 'e.g. New Offline Symptoms Added: Migraine & Vertigo';
    } else if (val === 'other') {
        titleInput.placeholder = 'e.g. General Health Advisory / Notice';
    }
}

async function postAnnouncement() {
    const title = document.getElementById('announcementTitle').value.trim();
    const message = document.getElementById('announcementMessage').value.trim();
    const type = document.getElementById('announcementType').value;

    if (!title || !message) {
        Swal.fire('Required Fields', 'Please enter both a title and a message.', 'warning');
        return;
    }

    try {
        const res = await fetch('/api/admin/announcement', {
            method: 'POST',
            headers: {
                'Content-Type': 'application/json',
                'Authorization': `Bearer ${getToken()}`
            },
            body: JSON.stringify({ title, message, type })
        });
        const data = await res.json();
        
        if (data.status === 'success') {
            Swal.fire('Published', 'The announcement is now live for all users!', 'success');
            document.getElementById('announcementTitle').value = '';
            document.getElementById('announcementMessage').value = '';
            updateAnnouncementPlaceholders();
            fetchAnnouncementHistory();
        } else {
            throw new Error(data.detail || 'Failed to post');
        }
    } catch (err) {
        Swal.fire('Error', err.message, 'error');
    }
}

async function fetchAnnouncementHistory() {
    const container = document.getElementById('announcementHistoryBody');
    container.innerHTML = `<div class="loading-row"><i class="fa-solid fa-spinner fa-spin"></i> Loading history...</div>`;

    try {
        const res = await fetch('/api/admin/announcements', {
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        const data = await res.json();

        if (data.status === 'success') {
            if (data.announcements.length === 0) {
                container.innerHTML = `<div class="loading-row" style="color:#64748b">No announcements yet.</div>`;
                return;
            }

            let html = '';
            data.announcements.forEach(ann => {
                const isActive = ann.is_active 
                    ? '<span class="badge-status badge-active" style="padding:2px 8px;font-size:10.5px;"><span class="status-dot dot-active"></span> Active</span>' 
                    : '<span class="badge-status badge-inactive" style="padding:2px 8px;font-size:10.5px;"><span class="status-dot dot-inactive"></span> Inactive</span>';
                
                let typeLabel = '<span class="badge-status" style="background:#eff6ff;color:#2563eb;border:1px solid #bae6fd;padding:2px 8px;font-size:10.5px;"><i class="fa-solid fa-rocket" style="font-size:9px;"></i> Feature</span>';
                const t = (ann.type || 'feature').toLowerCase();
                if (t === 'maintenance') {
                    typeLabel = '<span class="badge-status" style="background:#fff7ed;color:#ea580c;border:1px solid #fed7aa;padding:2px 8px;font-size:10.5px;"><i class="fa-solid fa-wrench" style="font-size:9px;"></i> Maintenance</span>';
                } else if (t === 'offline_symptom' || t === 'symptom' || t === 'offline') {
                    typeLabel = '<span class="badge-status" style="background:#ecfdf5;color:#059669;border:1px solid #a7f3d0;padding:2px 8px;font-size:10.5px;"><i class="fa-solid fa-book-medical" style="font-size:9px;"></i> Offline Symptom</span>';
                } else if (t === 'other' || t === 'others' || t === 'notice') {
                    typeLabel = '<span class="badge-status" style="background:#f5f3ff;color:#7c3aed;border:1px solid #e9d5ff;padding:2px 8px;font-size:10.5px;"><i class="fa-solid fa-bullhorn" style="font-size:9px;"></i> Others</span>';
                }

                const date = ann.created_at ? new Date(ann.created_at).toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric', hour: '2-digit', minute: '2-digit' }) : 'Unknown';

                html += `
                <div class="announcement-item" style="padding:16px; border-radius:12px; border:1px solid #f1f5f9; background:#ffffff; margin-bottom:12px; transition:all 0.2s ease; box-shadow:0 1px 3px rgba(15,23,42,0.03);" onmouseover="this.style.borderColor='#cbd5e1'; this.style.boxShadow='0 4px 12px rgba(15,23,42,0.06)';" onmouseout="this.style.borderColor='#f1f5f9'; this.style.boxShadow='0 1px 3px rgba(15,23,42,0.03)';">
                    <div style="display:flex; align-items:flex-start; justify-content:space-between; gap:12px;">
                        <div style="flex:1; min-width:0;">
                            <div style="display:flex; align-items:center; gap:8px; margin-bottom:6px; flex-wrap:wrap;">
                                ${typeLabel}
                                ${isActive}
                            </div>
                            <div style="font-weight:700; color:#0f172a; font-size:14.5px; margin-bottom:4px; line-height:1.3;">${escapeActivityHtml(ann.title)}</div>
                            <div style="color:#475569; font-size:13px; line-height:1.5; margin-bottom:8px;">${escapeActivityHtml(ann.message)}</div>
                            <div style="color:#94a3b8; font-size:11.5px; display:inline-flex; align-items:center; gap:5px;">
                                <i class="fa-regular fa-clock" style="font-size:11px;"></i> ${date}
                            </div>
                        </div>
                        <button class="action-btn" onclick="deleteAnnouncement(${ann.id})" title="Delete Announcement" style="flex-shrink:0;">
                            <i class="fa-solid fa-trash-can"></i>
                        </button>
                    </div>
                </div>`;
            });
            container.innerHTML = html;
        }
    } catch (err) {
        container.innerHTML = `<div class="loading-row" style="color:#ef4444"><i class="fa-solid fa-triangle-exclamation"></i> Failed to load history.</div>`;
    }
}

async function deleteAnnouncement(id) {
    const result = await Swal.fire({
        title: 'Delete Announcement?',
        text: 'This will permanently remove it.',
        icon: 'warning',
        showCancelButton: true,
        confirmButtonColor: '#dc2626',
        confirmButtonText: 'Yes, delete it'
    });

    if (!result.isConfirmed) return;

    try {
        const res = await fetch(`/api/admin/announcement/${id}`, {
            method: 'DELETE',
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        const data = await res.json();
        if (data.status === 'success') {
            Swal.fire('Deleted!', 'Announcement removed.', 'success');
            fetchAnnouncementHistory();
        }
    } catch (err) {
        Swal.fire('Error', err.message, 'error');
    }
}

// =============================================
// AI QUOTA & TOKEN ENGINE MONITORING
// =============================================
let aiResetCountdownInterval = null;

function startAiResetCountdown(secondsUntilReset, resetPht) {
    if (aiResetCountdownInterval) clearInterval(aiResetCountdownInterval);
    const targetTime = Date.now() + (secondsUntilReset * 1000);

    function tick() {
        const leftSec = Math.max(0, Math.ceil((targetTime - Date.now()) / 1000));
        const hours = Math.floor(leftSec / 3600);
        const mins = Math.floor((leftSec % 3600) / 60);
        const secs = leftSec % 60;
        const formatted = `${String(hours).padStart(2, '0')}h ${String(mins).padStart(2, '0')}m ${String(secs).padStart(2, '0')}s`;
        
        const badge = document.getElementById('aiCountdownText');
        if (badge) {
            badge.innerText = `Resets in ${formatted} (${resetPht})`;
        }

        if (leftSec <= 0) {
            clearInterval(aiResetCountdownInterval);
            fetchAiQuota();
        }
    }

    tick();
    aiResetCountdownInterval = setInterval(tick, 1000);
}

async function fetchAiQuota() {
    try {
        const res = await fetch('/api/admin/ai-quota', {
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        if (!res.ok) return;
        const data = await res.json();
        if (data.status !== 'success') return;

        // 1. Quota Window & Reset Countdown
        if (data.quota_window) {
            startAiResetCountdown(data.quota_window.seconds_until_reset, data.quota_window.reset_pht);
            const tzEl = document.getElementById('statAiResetTz');
            if (tzEl) tzEl.innerText = `Resets Midnight PT (${data.quota_window.reset_pht})`;
        }

        // 2. Master Pool Metrics
        const master = data.master_pool;
        if (master) {
            const reqEl = document.getElementById('statAiTotalRequests');
            if (reqEl) reqEl.innerText = `${master.total_requests_today.toLocaleString()} / ${master.daily_request_limit.toLocaleString()}`;

            const pctEl = document.getElementById('statAiRequestsPercent');
            if (pctEl) pctEl.innerText = `${master.requests_percentage}%`;

            const barEl = document.getElementById('aiRequestsProgressBar');
            if (barEl) {
                barEl.style.width = `${Math.min(100, master.requests_percentage)}%`;
                if (master.requests_percentage >= 90) barEl.style.background = '#ef4444';
                else if (master.requests_percentage >= 70) barEl.style.background = '#f59e0b';
                else barEl.style.background = '#0284c7';
            }

            const tokEl = document.getElementById('statAiTotalTokens');
            if (tokEl) tokEl.innerText = master.total_tokens_today.toLocaleString();

            const pTokEl = document.getElementById('statAiPromptTokens');
            if (pTokEl) pTokEl.innerText = master.prompt_tokens_today.toLocaleString();

            const cTokEl = document.getElementById('statAiReplyTokens');
            if (cTokEl) cTokEl.innerText = master.candidates_tokens_today.toLocaleString();

            const statusBadge = document.getElementById('statAiStatusBadge');
            if (statusBadge) {
                if (master.status === 'CRITICAL') {
                    statusBadge.innerHTML = '🔴 QUOTA CRITICAL';
                    statusBadge.style.background = '#fee2e2';
                    statusBadge.style.color = '#dc2626';
                } else if (master.status === 'CAUTION') {
                    statusBadge.innerHTML = '🟡 HIGH TRAFFIC';
                    statusBadge.style.background = '#fef3c7';
                    statusBadge.style.color = '#d97706';
                } else {
                    statusBadge.innerHTML = '🟢 OPTIMAL';
                    statusBadge.style.background = '#dcfce7';
                    statusBadge.style.color = '#16a34a';
                }
            }

            const rpmEl = document.getElementById('statAiRpm');
            if (rpmEl) rpmEl.innerText = master.active_rpm;

            const latEl = document.getElementById('statAiAvgLatency');
            if (latEl) latEl.innerText = master.avg_response_ms ? `${master.avg_response_ms} ms` : '—';

            const accEl = document.getElementById('statAiActiveAccounts');
            if (accEl) accEl.innerText = `${master.total_accounts_configured} / 5 Active`;
        }

        // 3. Per-Account Grid
        const grid = document.getElementById('aiKeysGrid');
        if (grid && data.keys) {
            grid.innerHTML = data.keys.map(k => {
                const pct = k.requests_percentage || 0;
                let barColor = '#0284c7';
                let badgeBg = '#dcfce7';
                let badgeColor = '#16a34a';
                let statusText = '🟢 Active';

                if (!k.is_active) {
                    statusText = '⚪ Inactive';
                    badgeBg = '#f1f5f9';
                    badgeColor = '#94a3b8';
                    barColor = '#cbd5e1';
                } else if (k.status === 'EXHAUSTED' || pct >= 100) {
                    barColor = '#ef4444';
                    badgeBg = '#fee2e2';
                    badgeColor = '#dc2626';
                    statusText = '🔴 Exhausted';
                } else if (pct >= 75) {
                    barColor = '#f59e0b';
                    badgeBg = '#fef3c7';
                    badgeColor = '#d97706';
                    statusText = '🟡 High Traffic';
                }

                return `
                    <div class="stat-card" style="flex-direction: column; align-items: flex-start; padding: 16px; gap: 8px; border-left: 4px solid ${barColor};">
                        <div style="display:flex; justify-content:space-between; width:100%; align-items:center;">
                            <span style="font-weight:700; font-size:13px; color:#0f172a;">
                                <i class="fa-brands fa-google" style="color:#0284c7; margin-right:4px;"></i> Account ${k.key_number}
                            </span>
                            <span style="background:${badgeBg}; color:${badgeColor}; font-size:10px; font-weight:700; padding:2px 8px; border-radius:10px;">
                                ${statusText}
                            </span>
                        </div>
                        
                        <div style="font-family:monospace; font-size:11px; color:#64748b; background:#f8fafc; padding:3px 6px; border-radius:4px; width:100%; overflow:hidden; text-overflow:ellipsis; white-space:nowrap; border:1px solid #e2e8f0;">
                            ${k.masked_key}
                        </div>

                        <div style="width:100%; margin-top:2px;">
                            <div style="display:flex; justify-content:space-between; font-size:11px; margin-bottom:4px;">
                                <span style="color:#64748b;">Daily Requests</span>
                                <strong style="color:#0f172a;">${k.requests_today.toLocaleString()} / 1,500 <span style="color:#64748b; font-weight:400;">(${pct}%)</span></strong>
                            </div>
                            <div style="width:100%; height:5px; background:#e2e8f0; border-radius:3px; overflow:hidden;">
                                <div style="width:${Math.min(100, pct)}%; height:100%; background:${barColor}; transition:width 0.3s ease;"></div>
                            </div>
                        </div>

                        <div style="display:grid; grid-template-columns: 1fr 1fr; gap:6px; width:100%; font-size:11px; color:#64748b; border-top:1px solid #f1f5f9; padding-top:6px; margin-top:2px;">
                            <div>Tokens: <strong style="color:#0f172a;">${k.tokens_today.toLocaleString()}</strong></div>
                            <div>RPM: <strong style="color:#0f172a;">${k.rpm_last_minute}</strong> / 15</div>
                            <div style="grid-column: span 2; font-size:10px; color:#94a3b8; overflow:hidden; text-overflow:ellipsis; white-space:nowrap;">
                                Last: ${k.last_used}
                            </div>
                        </div>
                    </div>
                `;
            }).join('');
        }
    } catch (e) {
        console.error("AI Quota Fetch Error:", e);
    }
}

// =============================================
// LIVE AI ERROR & MODEL DIAGNOSTICS
// =============================================
let currentAiErrorLogs = [];
let aiErrorFilter = 'ALL';

function escapeHtml(str) {
    if (!str) return '';
    return String(str)
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;')
        .replace(/'/g, '&#39;');
}

async function fetchAiErrors() {
    const tbody = document.getElementById('aiErrorsBody');
    if (!tbody) return;

    try {
        const res = await fetch('/api/admin/ai-errors', {
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        if (!res.ok) return;
        const data = await res.json();
        if (data.status !== 'success') return;

        currentAiErrorLogs = data.logs || [];

        // Update stats
        const m = data.metrics || {};
        const totalEl = document.getElementById('statAiErrorTotal');
        if (totalEl) totalEl.innerText = m.total_errors ?? currentAiErrorLogs.length;

        const failedEl = document.getElementById('statAiErrorFailed');
        if (failedEl) failedEl.innerText = m.failed_outages ?? 0;

        const recoveredEl = document.getElementById('statAiErrorRecovered');
        if (recoveredEl) recoveredEl.innerText = m.recovered_by_fallback ?? 0;

        const modelsEl = document.getElementById('statAiActiveModels');
        if (modelsEl && data.active_models) {
            modelsEl.innerText = data.active_models.join(' → ');
        }

        const healthBadge = document.getElementById('aiErrorHealthBadge');
        if (healthBadge) {
            if (m.health === 'CRITICAL' || m.failed_outages > 0) {
                healthBadge.innerHTML = '🔴 Outage Logged';
                healthBadge.style.background = '#fee2e2';
                healthBadge.style.color = '#dc2626';
            } else if (m.health === 'CAUTION' || m.recovered_by_fallback > 0) {
                healthBadge.innerHTML = '🟡 Failover Active (Zero Downtime)';
                healthBadge.style.background = '#fef3c7';
                healthBadge.style.color = '#d97706';
            } else {
                healthBadge.innerHTML = '🟢 All Models Operational';
                healthBadge.style.background = '#dcfce7';
                healthBadge.style.color = '#16a34a';
            }
        }

        renderAiErrorsTable();
    } catch (e) {
        console.error("fetchAiErrors error:", e);
    }
}

function filterAiErrors(filterType) {
    aiErrorFilter = filterType;
    document.querySelectorAll('.ai-error-filter-btn').forEach(b => {
        if (b.dataset.filter === filterType) {
            b.style.background = '#0284c7';
            b.style.color = '#fff';
        } else {
            b.style.background = '#f1f5f9';
            b.style.color = '#475569';
        }
    });
    renderAiErrorsTable();
}

function renderAiErrorsTable() {
    const tbody = document.getElementById('aiErrorsBody');
    if (!tbody) return;

    let filtered = currentAiErrorLogs;
    if (aiErrorFilter === 'FAILED') {
        filtered = currentAiErrorLogs.filter(x => x.status === 'FAILED');
    } else if (aiErrorFilter === 'RECOVERED') {
        filtered = currentAiErrorLogs.filter(x => x.status === 'RECOVERED_BY_FALLBACK');
    }

    if (filtered.length === 0) {
        tbody.innerHTML = `
            <tr>
                <td colspan="7" style="padding: 32px 16px; text-align: center; color: #64748b;">
                    <i class="fa-solid fa-circle-check" style="color: #10b981; font-size: 28px; margin-bottom: 8px; display: block;"></i>
                    <strong style="color: #0f172a; font-size: 14px;">No AI model errors recorded!</strong><br>
                    <span style="font-size: 12px;">Gemini models and 5-account rotation pool are processing requests normally.</span>
                </td>
            </tr>
        `;
        return;
    }

    tbody.innerHTML = filtered.map((item, idx) => {
        // Status Badge
        let statusBadge = '';
        if (item.status === 'RECOVERED_BY_FALLBACK') {
            statusBadge = `
                <span style="background:#fef3c7; color:#b45309; padding:4px 10px; border-radius:12px; font-weight:700; font-size:11px; display:inline-flex; align-items:center; gap:4px; white-space:nowrap;">
                    <i class="fa-solid fa-arrows-rotate"></i> Fallback Recovered
                </span>
                ${item.recovered_by ? `<div style="font-size:10px; color:#64748b; margin-top:3px;">via ${escapeHtml(item.recovered_by)}</div>` : ''}
            `;
        } else {
            statusBadge = `
                <span style="background:#fee2e2; color:#dc2626; padding:4px 10px; border-radius:12px; font-weight:700; font-size:11px; display:inline-flex; align-items:center; gap:4px; white-space:nowrap;">
                    <i class="fa-solid fa-circle-xmark"></i> Request Failed
                </span>
            `;
        }

        // Error Type Badge
        let errBadgeColor = '#ef4444';
        let errBadgeBg = '#fee2e2';
        let errCode = item.error_code || '500';
        if (errCode === '503') { errBadgeColor = '#d97706'; errBadgeBg = '#fef3c7'; }
        else if (errCode === '429') { errBadgeColor = '#b45309'; errBadgeBg = '#fef3c7'; }
        else if (errCode === '404') { errBadgeColor = '#dc2626'; errBadgeBg = '#fee2e2'; }
        else if (errCode === '403') { errBadgeColor = '#991b1b'; errBadgeBg = '#fee2e2'; }

        const errBadge = `
            <span style="background:${errBadgeBg}; color:${errBadgeColor}; padding:3px 8px; border-radius:6px; font-weight:800; font-size:11px; font-family:monospace;">
                ${errCode} ${escapeHtml(item.error_title || item.error_type || 'Error')}
            </span>
        `;

        // User Chat Prompt Snippet
        const fullPrompt = item.symptoms || item.user_prompt || '—';
        const promptSnippet = fullPrompt.length > 55 ? fullPrompt.substring(0, 52) + '...' : fullPrompt;

        // Model Badge
        const modelBadge = `
            <span style="background:#f1f5f9; color:#0f172a; padding:3px 8px; border-radius:6px; font-weight:700; font-size:11px; font-family:monospace; border:1px solid #e2e8f0;">
                ${escapeHtml(item.model_name || 'gemini')}
            </span>
        `;

        // Diagnostic summary snippet
        const summaryText = item.error_summary || item.suggestion || '—';
        const summarySnippet = summaryText.length > 60 ? summaryText.substring(0, 57) + '...' : summaryText;

        return `
            <tr style="border-bottom: 1px solid #f1f5f9;">
                <td style="padding: 12px; font-size: 12px; color: #64748b; white-space:nowrap;">
                    ${item.created_at || 'Just now'}
                </td>
                <td style="padding: 12px; font-size: 13px; max-width: 220px;">
                    <div style="font-weight:600; color:#0f172a; cursor:pointer;" onclick="viewAiErrorDetail(${idx})" title="Click to view full chat">
                        "${escapeHtml(promptSnippet)}"
                    </div>
                    <div style="font-size:11px; color:#94a3b8; margin-top:2px;">
                        <i class="fa-regular fa-user"></i> ${escapeHtml(item.user_email || 'Mobile User')}
                    </div>
                </td>
                <td style="padding: 12px; white-space:nowrap;">
                    ${modelBadge}
                    <div style="font-size:10px; color:#64748b; margin-top:3px;">Account #${(item.key_index ?? 0) + 1}</div>
                </td>
                <td style="padding: 12px;">${errBadge}</td>
                <td style="padding: 12px;">${statusBadge}</td>
                <td style="padding: 12px; font-size: 12px; color:#475569; max-width: 200px;">
                    <div>${escapeHtml(summarySnippet)}</div>
                </td>
                <td style="padding: 12px; text-align:center; white-space:nowrap;">
                    <button class="btn-secondary" onclick="viewAiErrorDetail(${idx})" style="padding:5px 10px; font-size:12px; border-radius:8px;">
                        <i class="fa-solid fa-magnifying-glass"></i> View Details
                    </button>
                </td>
            </tr>
        `;
    }).join('');
}

function viewAiErrorDetail(idx) {
    const item = currentAiErrorLogs[idx];
    if (!item) return;

    const isRecovered = item.status === 'RECOVERED_BY_FALLBACK';
    const statusHtml = isRecovered
        ? `<span style="background:#fef3c7; color:#b45309; padding:4px 10px; border-radius:12px; font-weight:700; font-size:12px;"><i class="fa-solid fa-arrows-rotate"></i> Recovered via ${escapeHtml(item.recovered_by || 'Fallback Model')} (Zero User Impact)</span>`
        : `<span style="background:#fee2e2; color:#dc2626; padding:4px 10px; border-radius:12px; font-weight:700; font-size:12px;"><i class="fa-solid fa-circle-xmark"></i> Request Failed (All Models Exhausted)</span>`;

    Swal.fire({
        title: `<strong>${escapeHtml(item.error_title || 'AI Model Error Diagnostic')}</strong>`,
        width: '680px',
        html: `
            <div style="text-align:left; font-size:13px; line-height:1.5;">
                <div style="display:flex; justify-content:space-between; align-items:center; margin-bottom:14px; padding-bottom:10px; border-bottom:1px solid #e2e8f0;">
                    <div>${statusHtml}</div>
                    <div style="font-size:11px; color:#64748b;">${escapeHtml(item.created_at || '')}</div>
                </div>

                <div style="margin-bottom:14px; background:#f8fafc; border:1px solid #e2e8f0; border-radius:8px; padding:12px;">
                    <div style="font-size:11px; font-weight:700; color:#64748b; text-transform:uppercase; margin-bottom:4px;">
                        <i class="fa-solid fa-comment-dots" style="color:#0284c7;"></i> Actual User Chat / Symptom Input
                    </div>
                    <div style="font-size:14px; font-weight:600; color:#0f172a; white-space:pre-wrap; word-break:break-word;">
                        ${escapeHtml(item.symptoms || item.user_prompt || 'No prompt recorded')}
                    </div>
                    <div style="font-size:11px; color:#64748b; margin-top:6px;">
                        User: <strong>${escapeHtml(item.user_email || 'Anonymous')}</strong>
                    </div>
                </div>

                <div style="display:grid; grid-template-columns: 1fr 1fr; gap:10px; margin-bottom:14px;">
                    <div style="background:#f8fafc; border:1px solid #e2e8f0; border-radius:8px; padding:10px;">
                        <div style="font-size:10px; font-weight:700; color:#64748b;">MODEL ATTEMPTED</div>
                        <div style="font-size:13px; font-weight:700; color:#0f172a; font-family:monospace; margin-top:2px;">
                            ${escapeHtml(item.model_name || 'unknown')}
                        </div>
                    </div>
                    <div style="background:#f8fafc; border:1px solid #e2e8f0; border-radius:8px; padding:10px;">
                        <div style="font-size:10px; font-weight:700; color:#64748b;">GOOGLE ACCOUNT KEY</div>
                        <div style="font-size:13px; font-weight:700; color:#0f172a; margin-top:2px;">
                            Account #${(item.key_index ?? 0) + 1}
                        </div>
                    </div>
                </div>

                <div style="margin-bottom:14px; background:#eff6ff; border-left:4px solid #0284c7; padding:12px; border-radius:4px;">
                    <div style="font-size:11px; font-weight:800; color:#0369a1; text-transform:uppercase; margin-bottom:4px;">
                        <i class="fa-solid fa-lightbulb"></i> Diagnostic Explanation & Actionable Fix
                    </div>
                    <div style="color:#1e293b; font-size:13px; font-weight:600; margin-bottom:4px;">
                        ${escapeHtml(item.error_summary || 'Error occurred during generation')}
                    </div>
                    <div style="color:#475569; font-size:12px;">
                        ${escapeHtml(item.suggestion || 'Review model configurations in ai_engine.py.')}
                    </div>
                </div>

                <div>
                    <div style="display:flex; justify-content:space-between; align-items:center; margin-bottom:6px;">
                        <span style="font-size:11px; font-weight:700; color:#64748b; text-transform:uppercase;">
                            <i class="fa-solid fa-terminal"></i> Raw Gemini API Traceback (No Render logs needed)
                        </span>
                        <button type="button" id="copyRawErrBtn" style="background:none; border:none; color:#0284c7; font-size:11px; font-weight:600; cursor:pointer;">
                            <i class="fa-regular fa-copy"></i> Copy Traceback
                        </button>
                    </div>
                    <pre id="rawErrorPre" style="background:#0f172a; color:#f87171; padding:12px; border-radius:8px; font-size:11px; max-height:160px; overflow-y:auto; white-space:pre-wrap; word-break:break-all; font-family:monospace; margin:0;">${escapeHtml(item.raw_error || 'No raw traceback available')}</pre>
                </div>
            </div>
        `,
        didOpen: () => {
            const btn = document.getElementById('copyRawErrBtn');
            if (btn) {
                btn.addEventListener('click', () => {
                    const text = document.getElementById('rawErrorPre')?.innerText || '';
                    navigator.clipboard.writeText(text);
                    btn.innerHTML = '<i class="fa-solid fa-check"></i> Copied!';
                    setTimeout(() => { btn.innerHTML = '<i class="fa-regular fa-copy"></i> Copy Traceback'; }, 2000);
                });
            }
        },
        confirmButtonText: 'Close',
        confirmButtonColor: '#0284c7'
    });
}

async function simulateTestAiError() {
    const { value: formValues } = await Swal.fire({
        title: 'Simulate AI Model Error',
        html: `
            <div style="text-align:left; font-size:13px;">
                <p style="color:#64748b; margin-bottom:12px;">Simulate an AI error to verify how model overloads (503), deprecated models (404), and rate limits (429) appear in this dashboard without waiting for a real Google outage.</p>
                <div style="margin-bottom:12px;">
                    <label style="font-weight:600; display:block; margin-bottom:4px;">Error Scenario:</label>
                    <select id="simErrorType" class="swal2-input" style="width:100%; margin:0; padding:8px; height:auto; font-size:13px;">
                        <option value="503">503 - Model Overloaded (Auto Fallback)</option>
                        <option value="404">404 - Model Not Found / Retired (gemini-3.5-flash)</option>
                        <option value="429">429 - Rate Limit Exceeded (15 RPM)</option>
                        <option value="403">403 - Permission Denied / Invalid API Key</option>
                    </select>
                </div>
                <div>
                    <label style="font-weight:600; display:block; margin-bottom:4px;">Sample User Symptom Chat:</label>
                    <input id="simPrompt" class="swal2-input" style="width:100%; margin:0; padding:8px; height:auto; font-size:13px;" value="I have been vomiting and had high fever for 2 days. What should I take?">
                </div>
            </div>
        `,
        focusConfirm: false,
        showCancelButton: true,
        confirmButtonText: 'Trigger Simulation',
        confirmButtonColor: '#0284c7',
        preConfirm: () => {
            return {
                error_type: document.getElementById('simErrorType').value,
                symptoms: document.getElementById('simPrompt').value
            };
        }
    });

    if (!formValues) return;

    try {
        const res = await fetch('/api/admin/ai-errors/test', {
            method: 'POST',
            headers: {
                'Authorization': `Bearer ${getToken()}`,
                'Content-Type': 'application/json'
            },
            body: JSON.stringify(formValues)
        });
        const data = await res.json();
        if (data.status === 'success') {
            await fetchAiErrors();
            Swal.fire({
                icon: 'success',
                title: 'Simulation Created!',
                text: 'The test AI error event has been recorded and is now visible in the table.',
                timer: 1800,
                showConfirmButton: false
            });
        }
    } catch (e) {
        Swal.fire('Error', 'Failed to simulate error: ' + e, 'error');
    }
}

async function clearAiErrorLogs() {
    const confirm = await Swal.fire({
        title: 'Clear AI Error Logs?',
        text: 'This will remove all error history from the database and memory.',
        icon: 'warning',
        showCancelButton: true,
        confirmButtonColor: '#ef4444',
        confirmButtonText: 'Yes, Clear All'
    });
    if (!confirm.isConfirmed) return;

    try {
        const res = await fetch('/api/admin/ai-errors', {
            method: 'DELETE',
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        const data = await res.json();
        if (data.status === 'success') {
            await fetchAiErrors();
            Swal.fire('Cleared!', 'AI error logs have been wiped.', 'success');
        }
    } catch (e) {
        Swal.fire('Error', 'Failed to clear error logs: ' + e, 'error');
    }
}

// =============================================
// AI MONITORING
// =============================================
async function fetchAiMonitoring() {
    fetchAiQuota();
    fetchAiErrors();
    const tbody = document.getElementById('aiMonitoringBody');
    tbody.innerHTML = `<tr><td colspan="7" class="loading-row"><i class="fa-solid fa-spinner fa-spin"></i> Loading data...</td></tr>`;

    try {
        const response = await fetch('/api/admin/ai-monitoring', {
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        
        if (response.ok) {
            const data = await response.json();
            if (data.status === 'success') {
                tbody.innerHTML = '';
                if (!data.logs || data.logs.length === 0) {
                    tbody.innerHTML = `<tr><td colspan="7" style="padding: 16px; text-align: center; color: #64748b;">No feedback logs found.</td></tr>`;
                    return;
                }

                data.logs.forEach(log => {
                    const date = new Date(log.created_at).toLocaleDateString();
                    
                    // Feedback badge
                    let feedbackBadge = `<span style="color:#94a3b8; font-size:12px;">—</span>`;
                    if (log.user_feedback === 1) {
                        feedbackBadge = `<span style="display:inline-flex;align-items:center;gap:5px;background:#dcfce7;color:#16a34a;padding:5px 10px;border-radius:20px;font-weight:700;font-size:12px;"><i class="fa-solid fa-thumbs-up"></i> Good</span>`;
                    } else if (log.user_feedback === -1) {
                        feedbackBadge = `<span style="display:inline-flex;align-items:center;gap:5px;background:#fee2e2;color:#dc2626;padding:5px 10px;border-radius:20px;font-weight:700;font-size:12px;"><i class="fa-solid fa-thumbs-down"></i> Bad</span>`;
                    }

                    // Triage badge
                    let triageColor = '#94a3b8';
                    let triageBg = '#f1f5f9';
                    if (log.triage_tier === 'RED') { triageColor = '#dc2626'; triageBg = '#fee2e2'; }
                    if (log.triage_tier === 'YELLOW') { triageColor = '#b45309'; triageBg = '#fef3c7'; }
                    if (log.triage_tier === 'GREEN') { triageColor = '#15803d'; triageBg = '#dcfce7'; }
                    const triageBadge = `<span style="background:${triageBg};color:${triageColor};padding:4px 8px;border-radius:20px;font-weight:700;font-size:11px;">${log.triage_tier}</span>`;

                    // Full AI response stored as escaped data attribute — click to expand
                    const fullResponse = (log.ai_response || '').replace(/`/g, "'").replace(/"/g, '&quot;');
                    const snippet = log.ai_response ? log.ai_response.substring(0, 60) + '...' : '—';

                    // Symptoms snippet — click to expand
                    const fullSymptoms = (log.symptoms || '').replace(/`/g, "'").replace(/"/g, '&quot;');
                    const symptomsSnippetText = log.symptoms ? (log.symptoms.length > 40 ? log.symptoms.substring(0, 40) + '...' : log.symptoms) : '—';
                    const symptomsSnippet = `<span class="symptoms-expand-btn" style="cursor:pointer;" title="Click to see full symptoms">${symptomsSnippetText} ${log.symptoms && log.symptoms.length > 40 ? '<i class="fa-solid fa-expand" style="font-size:10px;color:#3b82f6;margin-left:4px;"></i>' : ''}</span>`;

                    // User comment: read-only, only shown for bad responses
                    let commentCell = `<span style="color:#94a3b8;font-size:12px;">—</span>`;
                    if (log.user_feedback === -1 && log.admin_comment) {
                        commentCell = `<span style="color:#374151;font-size:13px;line-height:1.5;">${log.admin_comment}</span>`;
                    }

                    const tr = document.createElement('tr');
                    tr.style.borderBottom = "1px solid #f1f5f9";
                    tr.innerHTML = `
                        <td style="padding: 12px; font-size: 13px; color: #64748b; white-space:nowrap;">${date}</td>
                        <td style="padding: 12px; font-size: 13px; font-weight: 500;">${log.email || 'Unknown'}</td>
                        <td style="padding: 12px; font-size: 13px; color:#475569; max-width:140px;">${symptomsSnippet}</td>
                        <td style="padding: 12px; font-size: 13px; color: #64748b; max-width:200px;">
                            <span class="ai-expand-btn" style="cursor:pointer;" title="Click to see full response">
                                ${snippet} <i class="fa-solid fa-expand" style="font-size:10px;color:#3b82f6;margin-left:4px;"></i>
                            </span>
                        </td>
                        <td style="padding: 12px;">${triageBadge}</td>
                        <td style="padding: 12px;">${feedbackBadge}</td>
                        <td style="padding: 12px; min-width:160px;">${commentCell}</td>
                    `;

                    // Attach click listener safely using data, not inline onclick
                    const fullText = log.ai_response || '';
                    tr.querySelector('.ai-expand-btn').addEventListener('click', () => {
                        showFullText('Full AI Response', fullText);
                    });
                    
                    if (log.symptoms && log.symptoms.length > 40) {
                        tr.querySelector('.symptoms-expand-btn').addEventListener('click', () => {
                            showFullText('Full Symptoms', log.symptoms);
                        });
                    }

                    tbody.appendChild(tr);
                });
            }
        } else if (response.status === 401) {
            logout();
        }
    } catch (error) {
        console.error("AI monitoring load failed:", error);
        tbody.innerHTML = `<tr><td colspan="7" style="padding: 16px; text-align: center; color: red;">Failed to load data.</td></tr>`;
    }
}

function showFullText(title, text) {
    Swal.fire({
        title: title,
        html: `<div style="text-align: left; font-size: 14px; line-height: 1.6; color: #374151;">${text.replace(/\n/g, '<br>')}</div>`,
        confirmButtonText: 'Close',
        confirmButtonColor: '#3b82f6',
        width: '600px'
    });
}

// =============================================
// BUG REPORTS
// =============================================
async function fetchBugs() {
    const tbody = document.getElementById('bugsBody');
    tbody.innerHTML = `<tr><td colspan="5" class="loading-row"><i class="fa-solid fa-spinner fa-spin"></i> Loading data...</td></tr>`;

    try {
        const response = await fetch('/api/admin/bugs', {
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        
        if (response.ok) {
            const data = await response.json();
            if (data.status === 'success') {
                tbody.innerHTML = '';
                if (!data.bugs || data.bugs.length === 0) {
                    tbody.innerHTML = `<tr><td colspan="6" style="padding: 16px; text-align: center; color: #64748b;">No bug reports found.</td></tr>`;
                    return;
                }

                data.bugs.forEach(bug => {
                    const date = new Date(bug.created_at).toLocaleDateString();
                    
                    let statusBadge = `<span class="badge-status" style="background:#fff7ed;color:#c2410c;border:1px solid #fed7aa;"><span class="status-dot" style="background:#ea580c;"></span> Pending</span>`;
                    let actionBtn = `
                        <div style="display:flex;gap:8px;align-items:center;">
                            <button onclick="resolveBug(${bug.id})" style="display:inline-flex;align-items:center;gap:5px;padding:5px 12px;font-size:12px;font-weight:600;background:#ecfdf5;color:#059669;border:1px solid #a7f3d0;border-radius:8px;cursor:pointer;transition:all 0.15s ease;" onmouseover="this.style.background='#059669';this.style.color='#ffffff';" onmouseout="this.style.background='#ecfdf5';this.style.color='#059669';"><i class="fa-solid fa-check"></i> Resolve</button>
                            <button class="action-btn" onclick="deleteBug(${bug.id})" title="Delete Bug Report"><i class="fa-solid fa-trash-can"></i></button>
                        </div>`;
                    
                    if (bug.status === 'RESOLVED') {
                        statusBadge = `<span class="badge-status badge-active"><span class="status-dot dot-active"></span> Resolved</span>`;
                        actionBtn = `
                            <div style="display:flex;gap:8px;align-items:center;">
                                <span style="display:inline-flex;align-items:center;gap:4px;color:#10b981;font-size:12px;font-weight:600;padding:4px 6px;"><i class="fa-solid fa-circle-check"></i> Done</span>
                                <button class="action-btn" onclick="deleteBug(${bug.id})" title="Delete Bug Report"><i class="fa-solid fa-trash-can"></i></button>
                            </div>`;
                    }

                    const descSnippet = bug.description ? (bug.description.length > 50 ? bug.description.substring(0, 50) + '...' : bug.description) : '—';
                    const fullDesc = (bug.description || '').replace(/`/g, "'").replace(/"/g, '&quot;');
                    
                    const imgCell = bug.image_path 
                        ? `<a href="${bug.image_path}" target="_blank" style="display:inline-flex;align-items:center;gap:6px;padding:4px 10px;border-radius:6px;background:#eff6ff;color:#0284c7;border:1px solid #bae6fd;font-size:12px;font-weight:600;text-decoration:none;transition:all 0.15s ease;" onmouseover="this.style.background='#dbeafe'" onmouseout="this.style.background='#eff6ff'"><i class="fa-regular fa-image"></i> View Attachment</a>` 
                        : `<span style="color:#94a3b8; font-size:12px; font-style:italic;">No image</span>`;

                    const tr = document.createElement('tr');
                    tr.style.borderBottom = "1px solid #f1f5f9";
                    tr.style.transition = "background-color 0.15s ease";
                    tr.onmouseover = () => tr.style.background = '#f8fafc';
                    tr.onmouseout = () => tr.style.background = 'transparent';
                    tr.innerHTML = `
                        <td style="padding: 14px 20px; font-size: 12.5px; color: #64748b; white-space:nowrap;"><i class="fa-regular fa-calendar" style="margin-right:6px; color:#94a3b8; font-size:11px;"></i>${date}</td>
                        <td style="padding: 14px 20px; font-size: 13.5px; font-weight: 600; color:#0f172a;">${bug.email || 'Unknown'}</td>
                        <td style="padding: 14px 20px; font-size: 13px; color:#475569;">
                            <span class="bug-expand-btn" style="cursor:pointer; display:inline-flex; align-items:center; gap:6px; font-weight:500; color:#334155;" title="Click to read full description">
                                ${descSnippet} <i class="fa-solid fa-up-right-and-down-left-from-center" style="font-size:10px;color:#0284c7;"></i>
                            </span>
                        </td>
                        <td style="padding: 14px 20px;">${imgCell}</td>
                        <td style="padding: 14px 20px;">${statusBadge}</td>
                        <td style="padding: 14px 20px;">${actionBtn}</td>
                    `;
                    
                    tr.querySelector('.bug-expand-btn').addEventListener('click', () => {
                        showFullText('Bug Description', fullDesc);
                    });

                    tbody.appendChild(tr);
                });
            }
        }
    } catch (error) {
        console.error("Bug load failed:", error);
        tbody.innerHTML = `<tr><td colspan="6" style="padding: 16px; text-align: center; color: red;">Failed to load data.</td></tr>`;
    }
}

async function resolveBug(bugId) {
    try {
        const res = await fetch(`/api/admin/bugs/${bugId}`, {
            method: 'PUT',
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        const data = await res.json();
        if (data.status === 'success') {
            Swal.fire({ toast: true, position: 'top-end', icon: 'success', title: 'Bug Resolved', showConfirmButton: false, timer: 1500 });
            fetchBugs();
        }
    } catch (err) {
        Swal.fire('Error', 'Failed to resolve bug', 'error');
    }
}

async function deleteBug(bugId) {
    const confirmed = await Swal.fire({
        title: 'Delete this report?',
        text: 'This cannot be undone.',
        icon: 'warning',
        showCancelButton: true,
        confirmButtonColor: '#dc2626',
        cancelButtonColor: '#6b7280',
        confirmButtonText: 'Yes, delete it'
    });
    if (!confirmed.isConfirmed) return;
    
    try {
        const res = await fetch(`/api/admin/bugs/${bugId}`, {
            method: 'DELETE',
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        const data = await res.json();
        if (data.status === 'success') {
            Swal.fire({ toast: true, position: 'top-end', icon: 'success', title: 'Report Deleted', showConfirmButton: false, timer: 1500 });
            fetchBugs();
        }
    } catch (err) {
        Swal.fire('Error', 'Failed to delete report', 'error');
    }
}

// =============================================
// ACCOUNT DELETION REQUESTS
// =============================================
function isDeletionScheduled(user) {
    const status = String(user.account_status || '').toUpperCase();
    return user.delete_requested === 1 ||
        user.delete_requested === true ||
        status === 'SCHEDULED_DELETE' ||
        Boolean(user.deletion_scheduled_at);
}

async function fetchDeleteRequests() {
    const body = document.getElementById('deleteRequestsBody');
    body.innerHTML = `<tr><td colspan="5" class="loading-row"><i class="fa-solid fa-spinner fa-spin"></i> Loading requests...</td></tr>`;

    try {
        const response = await fetch(`/api/admin/users?t=${Date.now()}`, {
            headers: { 'Authorization': `Bearer ${getToken()}` },
            cache: 'no-store'
        });
        if (response.status === 401) { logout(); return; }
        const data = await response.json();
        if (data.status === 'success') {
            const requests = (data.users || []).filter(isDeletionScheduled);
            renderDeleteRequests(requests);
            updateDeleteBadge(requests.length);
        }
    } catch (err) {
        body.innerHTML = `<tr><td colspan="5" class="loading-row" style="color:#ef4444"><i class="fa-solid fa-triangle-exclamation"></i> Failed to load.</td></tr>`;
    }
}

async function fetchDeleteRequestsBadgeOnly() {
    try {
        const response = await fetch(`/api/admin/users?t=${Date.now()}`, {
            headers: { 'Authorization': `Bearer ${getToken()}` },
            cache: 'no-store'
        });
        if (response.status === 401) return;
        const data = await response.json();
        if (data.status === 'success') {
            const count = (data.users || []).filter(isDeletionScheduled).length;
            updateDeleteBadge(count);
        }
    } catch (err) { /* silent */ }
}

function updateDeleteBadge(count) {
    const badge = document.getElementById('deleteRequestBadge');
    if (count > 0) {
        badge.textContent = count;
        badge.style.display = 'inline';
    } else {
        badge.style.display = 'none';
    }
}

function renderDeleteRequests(requests) {
    const body = document.getElementById('deleteRequestsBody');
    const countLabel = document.getElementById('deleteRequestCount');
    countLabel.textContent = requests.length > 0
        ? `${requests.length} pending request${requests.length !== 1 ? 's' : ''}`
        : 'No pending deletion requests.';

    if (requests.length === 0) {
        body.innerHTML = `<tr><td colspan="5" class="loading-row" style="color:#16a34a"><i class="fa-solid fa-check-circle"></i> All clear — no pending requests.</td></tr>`;
        return;
    }

    body.innerHTML = requests.map(user => {
        const name = user.full_name || 'Unknown';
        const email = user.email || '—';
        const joined = user.created_at ? new Date(user.created_at).toLocaleDateString() : '—';
        const assessments = user.assessment_count || 0;
        
        let daysLeftText = 'Scheduled (15d)';
        if (user.deletion_scheduled_at) {
            const diff = (new Date(user.deletion_scheduled_at) - new Date()) / 86400000;
            const days = Math.max(0, Math.ceil(diff));
            daysLeftText = `<span style="color:#ef4444;font-weight:700;"><i class="fa-solid fa-hourglass-half"></i> ${days} day${days !== 1 ? 's' : ''} left</span>`;
        }

        return `
        <tr style="border-bottom: 1px solid #f1f5f9;">
            <td style="padding: 14px 12px; font-weight: 600; color: #0f172a;">${name}</td>
            <td style="padding: 14px 12px; color: #64748b; font-size: 13px;">${email}</td>
            <td style="padding: 14px 12px; color: #64748b; font-size: 13px;">${joined}</td>
            <td style="padding: 14px 12px; color: #64748b; font-size: 13px;">${daysLeftText}</td>
            <td style="padding: 14px 12px;">
                <button onclick="approveDeleteRequest(${user.id}, '${name.replace(/'/g, "\\'")}')"
                    style="background:#ef4444;color:#fff;border:none;padding:6px 14px;border-radius:6px;cursor:pointer;font-weight:600;font-size:12px;margin-right:6px;">
                    <i class="fa-solid fa-trash-can" style="margin-right:4px"></i> Purge Now
                </button>
                <button onclick="denyDeleteRequest(${user.id}, '${name.replace(/'/g, "\\'")}')"
                    style="background:#e2e8f0;color:#334155;border:none;padding:6px 14px;border-radius:6px;cursor:pointer;font-weight:600;font-size:12px;">
                    <i class="fa-solid fa-arrow-rotate-left" style="margin-right:4px"></i> Dismiss / Restore
                </button>
            </td>
        </tr>`;
    }).join('');
}

async function approveDeleteRequest(userId, name) {
    const result = await Swal.fire({
        title: `Delete ${name}'s Account?`,
        html: `<p style="color:#64748b">This will <b>permanently delete</b> all of this user's data including their profile, medical records, chat history, and prescriptions. This cannot be undone.</p>`,
        icon: 'warning',
        showCancelButton: true,
        confirmButtonColor: '#ef4444',
        confirmButtonText: 'Yes, Delete Permanently',
        cancelButtonText: 'Cancel',
    });
    if (!result.isConfirmed) return;

    try {
        const response = await fetch(`/api/admin/users/${userId}`, {
            method: 'DELETE',
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        if (response.ok) {
            Swal.fire('Deleted', `${name}'s account has been permanently deleted.`, 'success');
            fetchDeleteRequests();
        } else {
            Swal.fire('Error', 'Failed to delete user.', 'error');
        }
    } catch (err) {
        Swal.fire('Error', 'Could not connect to server.', 'error');
    }
}

async function denyDeleteRequest(userId, name) {
    const result = await Swal.fire({
        title: `Deny ${name}'s Request?`,
        text: 'Their account will remain active and the deletion request will be dismissed.',
        icon: 'question',
        showCancelButton: true,
        confirmButtonColor: '#3b82f6',
        confirmButtonText: 'Yes, Deny Request',
        cancelButtonText: 'Cancel',
    });
    if (!result.isConfirmed) return;

    try {
        const response = await fetch(`/api/admin/users/${userId}/deny-delete`, {
            method: 'POST',
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        if (response.ok) {
            Swal.fire('Denied', `${name}'s deletion request has been dismissed.`, 'success');
            fetchDeleteRequests();
        } else {
            Swal.fire('Error', 'Failed to deny request.', 'error');
        }
    } catch (err) {
        Swal.fire('Error', 'Could not connect to server.', 'error');
    }
}

// =============================================
// OFFLINE SYMPTOM KNOWLEDGE BASE
// =============================================
let cachedOfflineSymptoms = [];

async function fetchOfflineSymptoms() {
    const tbody = document.getElementById('offlineSymptomsBody');
    if (!tbody) return;
    tbody.innerHTML = '<tr><td colspan="6" class="loading-row"><i class="fa-solid fa-spinner fa-spin"></i> Loading offline symptoms...</td></tr>';

    try {
        const response = await fetch('/api/admin/offline-symptoms', {
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        if (response.status === 401) { logout(); return; }
        if (!response.ok) throw new Error('Failed to load symptoms');

        const data = await response.json();
        cachedOfflineSymptoms = data.symptoms || [];

        const countEl = document.getElementById('statOfflineCount');
        if (countEl) countEl.innerText = cachedOfflineSymptoms.length;

        if (cachedOfflineSymptoms.length === 0) {
            tbody.innerHTML = `<tr><td colspan="6" style="text-align:center; padding:32px; color:#64748b;">
                <i class="fa-solid fa-book-medical" style="font-size:32px; margin-bottom:8px; opacity:0.5; display:block;"></i>
                No offline symptoms added yet. Click <b>"Add New Symptom"</b> to create or draft one with AI!
            </td></tr>`;
            return;
        }

        tbody.innerHTML = cachedOfflineSymptoms.map(sym => {
            const keywordsList = Array.isArray(sym.keywords) ? sym.keywords : [];
            const otcList = Array.isArray(sym.otc_meds) ? sym.otc_meds : [];
            
            // Triage tier badge styling (Strictly GREEN, YELLOW, RED)
            const rawTier = (sym.triage_tier || '').toUpperCase().trim();
            const tier = (rawTier === 'RED' || rawTier === 'YELLOW') ? rawTier : 'GREEN';
            let tierColor = '#16a34a';
            let tierBg = '#f0fdf4';
            if (tier === 'RED') { tierColor = '#ef4444'; tierBg = '#fef2f2'; }
            else if (tier === 'YELLOW') { tierColor = '#d97706'; tierBg = '#fffbeb'; }

            const activeBadge = sym.is_active 
                ? '<span style="background:#f0fdf4; color:#16a34a; border:1px solid #bbf7d0; padding:2px 8px; border-radius:12px; font-size:11px; font-weight:600;"><i class="fa-solid fa-circle-check"></i> Active</span>'
                : '<span style="background:#f1f5f9; color:#64748b; border:1px solid #cbd5e1; padding:2px 8px; border-radius:12px; font-size:11px; font-weight:600;"><i class="fa-solid fa-circle-pause"></i> Inactive</span>';

            const keywordsHtml = keywordsList.slice(0, 4).map(k => 
                `<span style="display:inline-block; background:#f1f5f9; color:#475569; font-size:11px; padding:2px 6px; border-radius:4px; margin:2px;">${escapeActivityHtml(k)}</span>`
            ).join('') + (keywordsList.length > 4 ? ` <span style="font-size:10px; color:#94a3b8;">+${keywordsList.length - 4} more</span>` : '');

            const otcHtml = otcList.slice(0, 1).map(o => 
                `<div style="font-size:11px; color:#1e3a8a; line-height:1.3; margin-bottom:2px;"><span style="background:#dbeafe; color:#1d4ed8; font-weight:700; padding:1px 4px; border-radius:4px; font-size:10px;">12+ Adult</span> ${escapeActivityHtml(o)}</div>`
            ).join('') + (otcList.length > 1 ? `<div style="font-size:10px; color:#94a3b8; margin-bottom:4px;">+${otcList.length - 1} more adult</div>` : '');

            const kidsOtcList = Array.isArray(sym.otc_meds_kids) ? sym.otc_meds_kids : [];
            const kidsHtml = kidsOtcList.slice(0, 1).map(k => 
                `<div style="font-size:11px; color:#065f46; line-height:1.3; margin-top:3px;"><span style="background:#d1fae5; color:#047857; font-weight:700; padding:1px 4px; border-radius:4px; font-size:10px;">&lt;12 Kids</span> ${escapeActivityHtml(k)}</div>`
            ).join('') + (kidsOtcList.length > 1 ? `<div style="font-size:10px; color:#94a3b8;">+${kidsOtcList.length - 1} more pediatric</div>` : '');

            const kidsBadge = kidsOtcList.length > 0 
                ? `<div style="margin-top:4px;"><span style="background:#ecfdf5; color:#047857; border:1px solid #a7f3d0; padding:1px 6px; border-radius:10px; font-size:10px; font-weight:700;"><i class="fa-solid fa-child"></i> Kids OTC (${kidsOtcList.length})</span></div>` 
                : `<div style="margin-top:4px;"><span style="background:#fef2f2; color:#b91c1c; border:1px solid #fecaca; padding:1px 6px; border-radius:10px; font-size:10px; font-weight:600;"><i class="fa-solid fa-triangle-exclamation"></i> No Kids OTC</span></div>`;

            const isCore = ['fever', 'headache', 'toothache', 'cough', 'colds', 'stomach_ache'].includes((sym.slug || '').toLowerCase());

            return `
                <tr style="border-bottom:1px solid #f1f5f9;">
                    <td style="padding:14px 12px;">
                        <div style="font-weight:700; color:#0f172a; font-size:13px;">
                            ${escapeActivityHtml(sym.symptom_name)}
                            ${isCore ? '<span style="font-size:9px; font-weight:800; background:#e0f2fe; color:#0284c7; padding:2px 6px; border-radius:4px; margin-left:4px; vertical-align:middle; text-transform:uppercase;">Core</span>' : ''}
                        </div>
                        <div style="font-size:11px; color:#94a3b8; font-family:monospace;">${escapeActivityHtml(sym.slug)}</div>
                    </td>
                    <td style="padding:14px 12px; max-width:240px;">
                        ${keywordsHtml || '—'}
                    </td>
                    <td style="padding:14px 12px;">
                        <span style="background:${tierBg}; color:${tierColor}; border:1px solid ${tierColor}40; padding:3px 10px; border-radius:12px; font-size:11px; font-weight:700;">
                            ${escapeActivityHtml(tier)}
                        </span>
                        <div style="font-size:10px; color:#94a3b8; margin-top:2px;">Severity: ${sym.severity_score}/10</div>
                    </td>
                    <td style="padding:14px 12px; max-width:220px;">
                        ${otcHtml || '<span style="color:#94a3b8; font-size:11px;">None</span>'}
                        ${kidsHtml}
                        ${kidsBadge}
                    </td>
                    <td style="padding:14px 12px;">
                        ${activeBadge}
                    </td>
                    <td style="padding:14px 12px;">
                        <div style="display:flex; gap:6px;">
                            <button onclick="editOfflineSymptom(${sym.id})" class="btn-primary" style="padding:5px 10px; font-size:11px; background:#0284c7;" title="Edit symptom">
                                <i class="fa-solid fa-pen-to-square"></i> Edit
                            </button>
                            ${isCore ? `
                                <button onclick="Swal.fire('Core Symptom Protected', '<b>${escapeActivityHtml(sym.symptom_name)}</b> is a core baseline medical symptom and cannot be deleted.<br><br>You can click <b>Edit</b> to customize its guidance or mark it as inactive.', 'info')" 
                                        class="btn-primary" 
                                        style="padding:5px 10px; font-size:11px; background:#94a3b8; cursor:not-allowed;" 
                                        title="Core baseline symptom (Protected from deletion)">
                                    <i class="fa-solid fa-lock"></i>
                                </button>
                            ` : `
                                <button onclick="deleteOfflineSymptom(${sym.id}, '${escapeActivityHtml(sym.symptom_name).replace(/'/g, "\\'")}', '${sym.slug || ''}')" 
                                        class="btn-primary" 
                                        style="padding:5px 10px; font-size:11px; background:#ef4444;" 
                                        title="Delete symptom">
                                    <i class="fa-solid fa-trash"></i>
                                </button>
                            `}
                        </div>
                    </td>
                </tr>
            `;
        }).join('');
    } catch (err) {
        tbody.innerHTML = `<tr><td colspan="6" style="text-align:center; padding:20px; color:#ef4444;">
            <i class="fa-solid fa-circle-exclamation"></i> Error loading offline symptoms: ${escapeActivityHtml(err.message)}
        </td></tr>`;
    }
}

function openOfflineModal(symptomData = null) {
    const modal = document.getElementById('offlineSymptomModal');
    if (!modal) return;
    modal.style.display = 'flex';

    if (symptomData) {
        document.getElementById('modalSymptomId').value = symptomData.id || '';
        document.getElementById('offlineModalTitle').innerText = `Edit: ${symptomData.symptom_name}`;
        document.getElementById('btnSaveOfflineSymptom').innerHTML = '<i class="fa-solid fa-floppy-disk"></i> Update Symptom';
        document.getElementById('modalSymptomName').value = symptomData.symptom_name || '';
        document.getElementById('modalSymptomSlug').value = symptomData.slug || '';
        document.getElementById('modalSymptomKeywords').value = Array.isArray(symptomData.keywords) ? symptomData.keywords.join(', ') : (symptomData.keywords || '');
        document.getElementById('modalTriageTier').value = (symptomData.triage_tier === 'RED' || symptomData.triage_tier === 'YELLOW') ? symptomData.triage_tier : 'GREEN';
        document.getElementById('modalSeverityScore').value = symptomData.severity_score ?? 4;
        document.getElementById('modalIsActive').checked = Boolean(symptomData.is_active);
        document.getElementById('modalReply').value = symptomData.reply || '';
        document.getElementById('modalOtcMeds').value = Array.isArray(symptomData.otc_meds) ? symptomData.otc_meds.join('\n') : (symptomData.otc_meds || '');
        const kidsInput = document.getElementById('modalOtcMedsKids');
        if (kidsInput) {
            kidsInput.value = Array.isArray(symptomData.otc_meds_kids) ? symptomData.otc_meds_kids.join('\n') : (symptomData.otc_meds_kids || '');
        }
        document.getElementById('modalLifestyleChanges').value = Array.isArray(symptomData.lifestyle_changes) ? symptomData.lifestyle_changes.join('\n') : '';
        document.getElementById('modalFoodsToEat').value = Array.isArray(symptomData.foods_to_eat) ? symptomData.foods_to_eat.join('\n') : '';
        document.getElementById('modalFoodsToAvoid').value = Array.isArray(symptomData.foods_to_avoid) ? symptomData.foods_to_avoid.join('\n') : '';
        document.getElementById('modalClarifyingQuestions').value = symptomData.clarifying_questions ? JSON.stringify(symptomData.clarifying_questions, null, 2) : '[]';
        document.getElementById('modalMedicalSource').value = symptomData.medical_source || 'Philippine DOH & WHO Clinical Guidelines';
    } else {
        document.getElementById('offlineSymptomForm').reset();
        document.getElementById('modalSymptomId').value = '';
        if (document.getElementById('modalOtcMedsKids')) {
            document.getElementById('modalOtcMedsKids').value = '';
        }
        document.getElementById('offlineModalTitle').innerText = 'Add New Offline Symptom';
        document.getElementById('btnSaveOfflineSymptom').innerHTML = '<i class="fa-solid fa-cloud-arrow-up"></i> Publish to Offline Library';
        document.getElementById('modalSeverityScore').value = 4;
        document.getElementById('modalTriageTier').value = 'GREEN';
        document.getElementById('modalIsActive').checked = true;
        document.getElementById('modalClarifyingQuestions').value = '[]';
        document.getElementById('modalMedicalSource').value = 'Philippine DOH & WHO Clinical Guidelines';
    }
    const autoPillEl = document.getElementById('modalAutoMultiPillWarning');
    if (autoPillEl) autoPillEl.checked = true;
    updateMultiPillWarningIndicator();
}

function _isOtcWarningLine(line) {
    const low = line.toLowerCase();
    return line.startsWith('⚠️') || line.startsWith('🚨') || low.startsWith('note:') || low.startsWith('important:') || low.startsWith('urgent:');
}

function _hasMultiPillWarningLine(lines) {
    return lines.filter(_isOtcWarningLine).some(w => {
        const wl = w.toLowerCase();
        return ['choose only one', 'multiple', 'combine', 'together', 'overdose', 'double-dose', 'double up', 'do not take both'].some(p => wl.includes(p));
    });
}

function _getOralOtcMeds(lines) {
    const nonOral = [
        'band-aid', 'bandage', 'gauze', 'antiseptic', 'povidone', 'betadine', 'ointment',
        'cream', 'lotion', 'compress', 'saline', 'nasal spray', 'mouth rinse', 'salt water',
        'gargle', 'lozenge', 'strepsils', 'difflam', 'vaporub', 'vicks', 'balm', 'hydrite',
        'pedialyte', 'oral rehydration', 'ors', 'calamansi', 'honey', 'ginger', 'salabat',
        'rest in ', 'sterile ', 'humidifier', 'steam inhalation', 'probiotic', 'bulb syringe'
    ];
    return lines.filter(line => {
        if (!line || _isOtcWarningLine(line)) return false;
        const low = line.toLowerCase();
        return !nonOral.some(k => low.includes(k));
    });
}

function _buildSuggestedPillWarning(oralMeds) {
    const paraTerms = ['paracetamol', 'acetaminophen', 'biogesic', 'bioflu', 'neozep', 'decolgen', 'alaxan', 'tuseran', 'tempra', 'calpol', 'panadol', 'rexidol'];
    const nsaidTerms = ['ibuprofen', 'advil', 'medicol', 'alaxan', 'mefenamic', 'ponstan', 'dolfenal', 'gardan', 'naproxen', 'flanax', 'aspirin', 'celecoxib'];
    const paraCount = oralMeds.filter(m => paraTerms.some(t => m.toLowerCase().includes(t))).length;
    const nsaidCount = oralMeds.filter(m => nsaidTerms.some(t => m.toLowerCase().includes(t))).length;

    if (paraCount >= 2) {
        return '⚠️ Multi-Pill Overdose Warning: Multiple medicines above contain Paracetamol. Choose only ONE option and NEVER combine them together to avoid liver damage or overdose.';
    }
    if (nsaidCount >= 2) {
        return '⚠️ Multi-NSAID Warning: Choose only ONE NSAID pain reliever above; NEVER take multiple NSAIDs together to prevent stomach bleeding or ulcers.';
    }
    return '⚠️ Medication Safety Note: Choose only ONE appropriate oral medicine above at a time. NEVER combine or take multiple pills together without doctor\'s advice to avoid accidental overdose.';
}

function updateMultiPillWarningIndicator() {
    const textarea = document.getElementById('modalOtcMeds');
    const badge = document.getElementById('multiPillWarningBadge');
    const btn = document.getElementById('btnInsertPillWarning');
    const autoCheck = document.getElementById('modalAutoMultiPillWarning');
    if (!textarea || !badge) return;

    const lines = textarea.value.split('\n').map(s => s.trim()).filter(Boolean);
    const oralMeds = _getOralOtcMeds(lines);
    const hasWarning = _hasMultiPillWarningLine(lines);
    const autoEnabled = autoCheck ? autoCheck.checked : true;

    if (hasWarning) {
        badge.textContent = '✓ Multi-Pill Warning Included';
        badge.style.background = '#dcfce7';
        badge.style.color = '#166534';
        if (btn) btn.style.display = 'none';
    } else if (oralMeds.length >= 2) {
        if (autoEnabled) {
            badge.textContent = `⚠ ${oralMeds.length} Oral Meds — Auto-Warning on Save`;
            badge.style.background = '#fef3c7';
            badge.style.color = '#92400e';
        } else {
            badge.textContent = `⚠ Missing Warning (${oralMeds.length} Oral Meds)`;
            badge.style.background = '#fee2e2';
            badge.style.color = '#991b1b';
        }
        if (btn) btn.style.display = 'inline-flex';
    } else {
        badge.textContent = 'Optional (< 2 Oral Meds)';
        badge.style.background = '#e2e8f0';
        badge.style.color = '#475569';
        if (btn) btn.style.display = 'inline-flex';
    }
}

function insertMultiPillWarningNote() {
    const textarea = document.getElementById('modalOtcMeds');
    if (!textarea) return;
    const lines = textarea.value.split('\n').map(s => s.trim()).filter(Boolean);
    if (_hasMultiPillWarningLine(lines)) {
        updateMultiPillWarningIndicator();
        return;
    }
    const oralMeds = _getOralOtcMeds(lines);
    const warningLine = _buildSuggestedPillWarning(oralMeds);
    textarea.value = lines.length > 0 ? `${lines.join('\n')}\n${warningLine}` : warningLine;
    updateMultiPillWarningIndicator();
}

let activeFullViewFieldId = null;

function openOfflineFieldFullView(fieldId, title, hint = '') {
    const sourceEl = document.getElementById(fieldId);
    const modal = document.getElementById('offlineFieldFullViewModal');
    const titleEl = document.getElementById('fullViewFieldTitle');
    const hintEl = document.getElementById('fullViewFieldHint');
    const editor = document.getElementById('fullViewFieldTextarea');
    if (!sourceEl || !modal || !editor) return;

    activeFullViewFieldId = fieldId;
    if (titleEl) titleEl.textContent = title;
    if (hintEl) hintEl.textContent = hint || 'Review and edit clearly in full view, then click Apply Changes.';

    editor.value = sourceEl.value || '';
    editor.placeholder = sourceEl.placeholder || '';
    editor.style.fontFamily = (fieldId === 'modalReply')
        ? "ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace"
        : "'Inter', sans-serif";

    updateOfflineFieldFullViewMeta();
    modal.style.display = 'flex';
    setTimeout(() => {
        editor.focus();
        editor.setSelectionRange(editor.value.length, editor.value.length);
    }, 30);
}

function updateOfflineFieldFullViewMeta() {
    const editor = document.getElementById('fullViewFieldTextarea');
    const metaEl = document.getElementById('fullViewFieldMeta');
    if (!editor || !metaEl) return;

    const val = editor.value || '';
    const charCount = val.length;
    if (activeFullViewFieldId === 'modalSymptomKeywords') {
        const kwCount = val.split(/[,\n]/).map(s => s.trim()).filter(Boolean).length;
        metaEl.textContent = `${kwCount} keyword${kwCount !== 1 ? 's' : ''} • ${charCount} characters`;
    } else {
        const lines = val.split('\n').map(s => s.trim()).filter(Boolean).length;
        metaEl.textContent = `${lines} non-empty line${lines !== 1 ? 's' : ''} • ${charCount} characters`;
    }
}

function applyOfflineFieldFullView() {
    if (!activeFullViewFieldId) {
        closeOfflineFieldFullView();
        return;
    }
    const sourceEl = document.getElementById(activeFullViewFieldId);
    const editor = document.getElementById('fullViewFieldTextarea');
    if (sourceEl && editor) {
        let updatedVal = editor.value;
        if (activeFullViewFieldId === 'modalSymptomKeywords') {
            updatedVal = updatedVal
                .split(/[,\n]/)
                .map(s => s.trim())
                .filter(Boolean)
                .join(', ');
        }
        sourceEl.value = updatedVal;
        sourceEl.dispatchEvent(new Event('input', { bubbles: true }));
    }
    closeOfflineFieldFullView();
}

function closeOfflineFieldFullView() {
    const modal = document.getElementById('offlineFieldFullViewModal');
    if (modal) modal.style.display = 'none';
    activeFullViewFieldId = null;
}

document.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
        const fullViewModal = document.getElementById('offlineFieldFullViewModal');
        if (fullViewModal && fullViewModal.style.display === 'flex') {
            closeOfflineFieldFullView();
        }
    }
});

function closeOfflineModal() {
    closeOfflineFieldFullView();
    const modal = document.getElementById('offlineSymptomModal');
    if (modal) modal.style.display = 'none';
}

async function draftSymptomWithAi() {
    const nameInput = document.getElementById('modalSymptomName');
    const symptomName = nameInput ? nameInput.value.trim() : '';
    if (!symptomName) {
        Swal.fire('Input Required', 'Please enter a Symptom Name (e.g. Stiff Neck or Sakit ng Paa) first so Gemini can research it.', 'warning');
        if (nameInput) nameInput.focus();
        return;
    }

    const btn = document.getElementById('btnAiDraft');
    const originalText = btn ? btn.innerHTML : '';
    const statusBox = document.getElementById('aiDraftStatusBox');
    const statusTitle = document.getElementById('aiDraftStatusTitle');
    const statusSub = document.getElementById('aiDraftStatusSub');
    const spinner = document.getElementById('aiDraftSpinner');

    if (btn) {
        btn.disabled = true;
        btn.innerHTML = '<i class="fa-solid fa-spinner fa-spin"></i> Researching...';
    }

    // Show modern loading status card with rotating steps
    if (statusBox) {
        statusBox.style.display = 'flex';
        statusBox.style.background = 'linear-gradient(135deg, #f0f9ff, #e0f2fe)';
        statusBox.style.borderColor = '#bae6fd';
        if (spinner) spinner.style.display = 'block';
    }

    const steps = [
        { title: `Analyzing "${symptomName}" with Gemini AI...`, sub: 'Detecting input language & matching clinical terminology' },
        { title: 'Consulting WHO & Philippine DOH protocols...', sub: 'Selecting safe Philippine FDA-approved OTC medications' },
        { title: 'Formulating clean clinical guidance...', sub: 'Drafting clarifying questions & mobile-friendly formatting' }
    ];

    let stepIndex = 0;
    if (statusTitle && statusSub) {
        statusTitle.textContent = steps[0].title;
        statusSub.textContent = steps[0].sub;
    }

    const stepInterval = setInterval(() => {
        stepIndex = (stepIndex + 1) % steps.length;
        if (statusTitle && statusSub) {
            statusTitle.textContent = steps[stepIndex].title;
            statusSub.textContent = steps[stepIndex].sub;
        }
    }, 1500);

    try {
        const response = await fetch('/api/admin/offline-symptoms/ai-draft', {
            method: 'POST',
            headers: {
                'Content-Type': 'application/json',
                'Authorization': `Bearer ${getToken()}`
            },
            body: JSON.stringify({ symptom_name: symptomName })
        });

        clearInterval(stepInterval);

        if (response.status === 401) { logout(); return; }
        const data = await response.json();

        if (!response.ok || data.status !== 'success' || !data.draft) {
            throw new Error(data.detail || 'Could not generate clinical draft.');
        }

        const draft = data.draft;

        // Auto-fill fields for admin review
        if (draft.slug) document.getElementById('modalSymptomSlug').value = draft.slug;
        if (draft.keywords) {
            let kws = Array.isArray(draft.keywords) ? [...draft.keywords] : [draft.keywords];
            if (!kws.map(k => k.toLowerCase().trim()).includes(symptomName.toLowerCase().trim())) {
                kws.unshift(symptomName.toLowerCase().trim());
            }
            document.getElementById('modalSymptomKeywords').value = kws.join(', ');
        }
        if (draft.triage_tier) {
            const dTier = draft.triage_tier.toUpperCase().trim();
            document.getElementById('modalTriageTier').value = (dTier === 'RED' || dTier === 'YELLOW') ? dTier : 'GREEN';
        }
        if (draft.severity_score !== undefined) document.getElementById('modalSeverityScore').value = draft.severity_score;
        if (draft.reply) document.getElementById('modalReply').value = draft.reply;
        if (draft.otc_meds) document.getElementById('modalOtcMeds').value = Array.isArray(draft.otc_meds) ? draft.otc_meds.join('\n') : '';
        if (draft.otc_meds_kids && document.getElementById('modalOtcMedsKids')) {
            document.getElementById('modalOtcMedsKids').value = Array.isArray(draft.otc_meds_kids) ? draft.otc_meds_kids.join('\n') : '';
        }
        updateMultiPillWarningIndicator();
        if (draft.lifestyle_changes) document.getElementById('modalLifestyleChanges').value = Array.isArray(draft.lifestyle_changes) ? draft.lifestyle_changes.join('\n') : '';
        if (draft.foods_to_eat) document.getElementById('modalFoodsToEat').value = Array.isArray(draft.foods_to_eat) ? draft.foods_to_eat.join('\n') : '';
        if (draft.foods_to_avoid) document.getElementById('modalFoodsToAvoid').value = Array.isArray(draft.foods_to_avoid) ? draft.foods_to_avoid.join('\n') : '';
        document.getElementById('modalClarifyingQuestions').value = '[]';
        if (draft.medical_source) document.getElementById('modalMedicalSource').value = draft.medical_source;

        // Show completed status banner
        if (statusBox) {
            statusBox.style.background = 'linear-gradient(135deg, #f0fdf4, #dcfce7)';
            statusBox.style.borderColor = '#86efac';
            if (spinner) spinner.style.display = 'none';
            if (statusTitle) statusTitle.innerHTML = '✨ Clinical Draft Ready!';
            if (statusSub) statusSub.innerHTML = 'Language matched and clean clinical guidance loaded below for your review.';
            setTimeout(() => {
                statusBox.style.display = 'none';
            }, 3500);
        }

        Swal.fire({
            icon: 'success',
            title: 'Draft Generated ✨',
            text: 'Clinical guidance drafted according to WHO & Philippine DOH guidelines! Please review and customize before publishing.',
            timer: 3500,
            showConfirmButton: false
        });
    } catch (err) {
        clearInterval(stepInterval);
        if (statusBox) statusBox.style.display = 'none';
        Swal.fire('Drafting Error', err.message || 'Unable to connect to AI drafting engine.', 'error');
    } finally {
        clearInterval(stepInterval);
        if (btn) {
            btn.disabled = false;
            btn.innerHTML = originalText;
        }
    }
}

async function handleOfflineFormSubmit(event) {
    event.preventDefault();

    const symptomId = document.getElementById('modalSymptomId').value;
    const symptomName = document.getElementById('modalSymptomName').value.trim();
    const slug = document.getElementById('modalSymptomSlug').value.trim();
    const keywordsRaw = document.getElementById('modalSymptomKeywords').value;
    const triageTier = document.getElementById('modalTriageTier').value;
    const severityScore = parseInt(document.getElementById('modalSeverityScore').value, 10) || 4;
    const isActive = document.getElementById('modalIsActive').checked;
    const reply = document.getElementById('modalReply').value.trim();
    const otcMedsRaw = document.getElementById('modalOtcMeds').value;
    const otcKidsRaw = document.getElementById('modalOtcMedsKids') ? document.getElementById('modalOtcMedsKids').value : '';
    const lifestyleRaw = document.getElementById('modalLifestyleChanges').value;
    const foodsEatRaw = document.getElementById('modalFoodsToEat').value;
    const foodsAvoidRaw = document.getElementById('modalFoodsToAvoid').value;
    const cqRaw = document.getElementById('modalClarifyingQuestions').value.trim();
    const medicalSource = document.getElementById('modalMedicalSource').value.trim() || 'Philippine DOH & WHO Clinical Guidelines';

    if (!symptomName || !reply) {
        Swal.fire('Missing Information', 'Please provide a Symptom Name and Clinical Assessment reply.', 'warning');
        return;
    }

    const keywords = keywordsRaw.split(',').map(s => s.trim().toLowerCase()).filter(Boolean);
    const otcMeds = otcMedsRaw.split('\n').map(s => s.trim()).filter(Boolean);
    const otcMedsKids = otcKidsRaw.split('\n').map(s => s.trim()).filter(Boolean);
    const lifestyleChanges = lifestyleRaw.split('\n').map(s => s.trim()).filter(Boolean);
    const foodsToEat = foodsEatRaw.split('\n').map(s => s.trim()).filter(Boolean);
    const foodsToAvoid = foodsAvoidRaw.split('\n').map(s => s.trim()).filter(Boolean);

    let clarifyingQuestions = [];
    if (cqRaw) {
        try {
            clarifyingQuestions = JSON.parse(cqRaw);
            if (!Array.isArray(clarifyingQuestions)) throw new Error('Clarifying Questions must be a JSON array');
        } catch (e) {
            Swal.fire('Invalid JSON', 'Clarifying Questions must be a valid JSON array format e.g. [{"id": 910, "type": "yes_no", "question_text": "...", "options": ["Yes", "No"]}]', 'error');
            return;
        }
    }

    const autoPillWarningEl = document.getElementById('modalAutoMultiPillWarning');
    const autoPillWarning = autoPillWarningEl ? autoPillWarningEl.checked : true;

    const payload = {
        symptom_name: symptomName,
        slug: slug,
        keywords: keywords,
        triage_tier: triageTier,
        severity_score: severityScore,
        is_active: isActive,
        reply: reply,
        otc_meds: otcMeds,
        otc_meds_kids: otcMedsKids,
        lifestyle_changes: lifestyleChanges,
        foods_to_eat: foodsToEat,
        foods_to_avoid: foodsToAvoid,
        clarifying_questions: clarifyingQuestions,
        medical_source: medicalSource,
        auto_pill_warning: autoPillWarning
    };

    const saveBtn = document.getElementById('btnSaveOfflineSymptom');
    const originalSaveText = saveBtn ? saveBtn.innerHTML : '';
    if (saveBtn) {
        saveBtn.disabled = true;
        saveBtn.innerHTML = '<i class="fa-solid fa-spinner fa-spin"></i> Saving...';
    }

    try {
        let url = '/api/admin/offline-symptoms';
        let method = 'POST';
        if (symptomId) {
            url = `/api/admin/offline-symptoms/${symptomId}`;
            method = 'PUT';
        }

        const response = await fetch(url, {
            method: method,
            headers: {
                'Content-Type': 'application/json',
                'Authorization': `Bearer ${getToken()}`
            },
            body: JSON.stringify(payload)
        });

        if (response.status === 401) { logout(); return; }
        const resData = await response.json();

        if (!response.ok) {
            throw new Error(resData.detail || 'Failed to save offline symptom.');
        }

        Swal.fire({
            icon: 'success',
            title: symptomId ? 'Symptom Updated' : 'Symptom Published!',
            text: 'Saved successfully. Mobile devices will automatically sync this clinical assessment over the air.',
            timer: 2500,
            showConfirmButton: false
        });

        closeOfflineModal();
        fetchOfflineSymptoms();
    } catch (err) {
        Swal.fire('Save Error', err.message || 'Could not save offline symptom.', 'error');
    } finally {
        if (saveBtn) {
            saveBtn.disabled = false;
            saveBtn.innerHTML = originalSaveText;
        }
    }
}

function editOfflineSymptom(id) {
    const sym = cachedOfflineSymptoms.find(s => s.id === id);
    if (!sym) {
        Swal.fire('Error', 'Symptom record not found.', 'error');
        return;
    }
    openOfflineModal(sym);
}

async function deleteOfflineSymptom(id, name, slug = '') {
    const coreSlugs = ['fever', 'headache', 'toothache', 'cough', 'colds', 'stomach_ache'];
    if (coreSlugs.includes((slug || '').toLowerCase())) {
        Swal.fire('Core Symptom Protected', `<b>${name}</b> is a core baseline medical symptom and cannot be deleted.<br><br>You can click <b>Edit</b> to customize its guidance or mark it as inactive.`, 'info');
        return;
    }

    const result = await Swal.fire({
        title: `Delete ${name}?`,
        html: `<p style="color:#64748b">Are you sure you want to remove <b>${name}</b> from the offline knowledge base?<br><br>Mobile devices will remove it on their next OTA sync.</p>`,
        icon: 'warning',
        showCancelButton: true,
        confirmButtonColor: '#ef4444',
        confirmButtonText: 'Yes, Delete',
        cancelButtonText: 'Cancel'
    });

    if (!result.isConfirmed) return;

    try {
        const response = await fetch(`/api/admin/offline-symptoms/${id}`, {
            method: 'DELETE',
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });

        if (response.status === 401) { logout(); return; }
        const resData = await response.json();

        if (response.ok) {
            Swal.fire('Deleted', `"${name}" removed from the offline knowledge base.`, 'success');
            fetchOfflineSymptoms();
        } else {
            throw new Error(resData.detail || 'Failed to delete symptom.');
        }
    } catch (err) {
        Swal.fire('Delete Error', err.message || 'Could not connect to server.', 'error');
    }
}

// =============================================
// LOGOUT
// =============================================
async function logout() {
    const token = getToken();
    if (token) {
        try {
            await fetch('/api/admin/logout', {
                method: 'POST',
                headers: { 'Authorization': 'Bearer ' + token }
            });
        } catch (e) {
            // Ignore network errors on logout
        }
    }
    localStorage.removeItem('sympto_admin_token');
    localStorage.removeItem('sympto_admin_user');
    window.location.href = '/admin/login.html';
}

// =============================================
// ADMIN SECURITY & PROFILE SETTINGS MODAL
// =============================================

function openAdminSettingsModal() {
    const modal = document.getElementById('adminSettingsModal');
    if (!modal) return;
    modal.style.display = 'flex';
    switchAdminSettingsTab('credentials');
    loadAdminProfile();
    loadAdminTrustedDevices();
}

function closeAdminSettingsModal() {
    const modal = document.getElementById('adminSettingsModal');
    if (modal) modal.style.display = 'none';
    cancelEmailChangeStep();
    const pwForm = document.getElementById('adminChangePasswordForm');
    if (pwForm) {
        pwForm.reset();
        resetAdminPasswordToggles();
    }
}

function resetAdminPasswordToggles() {
    ['adminCurrentPassword', 'adminNewPassword', 'adminConfirmNewPassword'].forEach(id => {
        const el = document.getElementById(id);
        if (el) el.type = 'password';
    });
    document.querySelectorAll('#adminChangePasswordForm .toggle-pwd-btn i').forEach(icon => {
        icon.classList.remove('fa-eye-slash');
        icon.classList.add('fa-eye');
    });
    document.querySelectorAll('#adminChangePasswordForm .toggle-pwd-btn').forEach(btn => {
        btn.style.color = '#64748b';
    });
}

function toggleAdminPassVisibility(inputId, btn) {
    const input = document.getElementById(inputId);
    if (!input) return;
    const isPassword = input.type === 'password';
    input.type = isPassword ? 'text' : 'password';
    const icon = btn.querySelector('i');
    if (icon) {
        if (isPassword) {
            icon.classList.remove('fa-eye');
            icon.classList.add('fa-eye-slash');
            btn.style.color = '#0284c7';
        } else {
            icon.classList.remove('fa-eye-slash');
            icon.classList.add('fa-eye');
            btn.style.color = '#64748b';
        }
    }
}

function switchAdminSettingsTab(tab) {
    const btnCreds = document.getElementById('tabBtnCredentials');
    const btnDevs = document.getElementById('tabBtnDevices');
    const contentCreds = document.getElementById('tabContentCredentials');
    const contentDevs = document.getElementById('tabContentDevices');

    if (tab === 'credentials') {
        if (btnCreds) {
            btnCreds.classList.add('active');
            btnCreds.style.background = '#ffffff';
            btnCreds.style.color = '#0f172a';
            btnCreds.style.boxShadow = '0 1px 3px rgba(0,0,0,0.08)';
            btnCreds.style.fontWeight = '700';
        }
        if (btnDevs) {
            btnDevs.classList.remove('active');
            btnDevs.style.background = 'transparent';
            btnDevs.style.color = '#64748b';
            btnDevs.style.boxShadow = 'none';
            btnDevs.style.fontWeight = '600';
        }
        if (contentCreds) contentCreds.style.display = 'block';
        if (contentDevs) contentDevs.style.display = 'none';
    } else {
        if (btnDevs) {
            btnDevs.classList.add('active');
            btnDevs.style.background = '#ffffff';
            btnDevs.style.color = '#0f172a';
            btnDevs.style.boxShadow = '0 1px 3px rgba(0,0,0,0.08)';
            btnDevs.style.fontWeight = '700';
        }
        if (btnCreds) {
            btnCreds.classList.remove('active');
            btnCreds.style.background = 'transparent';
            btnCreds.style.color = '#64748b';
            btnCreds.style.boxShadow = 'none';
            btnCreds.style.fontWeight = '600';
        }
        if (contentCreds) contentCreds.style.display = 'none';
        if (contentDevs) contentDevs.style.display = 'block';
        loadAdminTrustedDevices();
    }
}

async function loadAdminProfile() {
    try {
        const res = await fetch('/api/admin/profile', {
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        if (res.status === 401) { logout(); return; }
        const data = await res.json();
        if (res.ok && data.admin) {
            const usernameEl = document.getElementById('adminSettingsUsername');
            const emailEl = document.getElementById('adminSettingsEmailDisplay');
            const topbarName = document.getElementById('topbarAdminName');
            const topbarAvatar = document.getElementById('topbarAdminAvatar');

            if (usernameEl) usernameEl.innerText = data.admin.username || 'Admin';
            if (emailEl) emailEl.innerText = data.admin.email || '—';
            if (topbarName) topbarName.innerText = data.admin.username || 'Super Admin';
            if (topbarAvatar && data.admin.username) {
                topbarAvatar.innerText = data.admin.username.substring(0, 2).toUpperCase();
            }
        }
    } catch (e) {
        console.warn('Failed to load admin profile:', e);
    }
}

// 1. Password Change Form Submission
document.addEventListener('DOMContentLoaded', () => {
    const pwForm = document.getElementById('adminChangePasswordForm');
    if (pwForm) {
        pwForm.addEventListener('submit', async (e) => {
            e.preventDefault();
            const currentPassword = document.getElementById('adminCurrentPassword').value;
            const newPassword = document.getElementById('adminNewPassword').value;
            const confirmPassword = document.getElementById('adminConfirmNewPassword').value;

            if (newPassword.length < 6) {
                Swal.fire('Weak Password', 'New password must be at least 6 characters.', 'warning');
                return;
            }

            if (newPassword !== confirmPassword) {
                Swal.fire('Password Mismatch', 'New password and confirmation do not match.', 'warning');
                return;
            }

            const btn = document.getElementById('btnAdminChangePassword');
            btn.disabled = true;
            btn.innerHTML = '<i class="fa-solid fa-spinner fa-spin"></i> Updating Password...';

            try {
                const res = await fetch('/api/admin/profile/change-password', {
                    method: 'POST',
                    headers: {
                        'Content-Type': 'application/json',
                        'Authorization': `Bearer ${getToken()}`
                    },
                    body: JSON.stringify({
                        current_password: currentPassword,
                        new_password: newPassword
                    })
                });

                if (res.status === 401) { logout(); return; }
                const data = await res.json();

                if (res.ok) {
                    Swal.fire({
                        icon: 'success',
                        title: 'Password Updated!',
                        text: 'Your administrator password has been updated securely.',
                        confirmButtonColor: '#0052CC'
                    });
                    pwForm.reset();
                    resetAdminPasswordToggles();
                } else {
                    Swal.fire('Error', data.detail || 'Failed to update password.', 'error');
                }
            } catch (err) {
                Swal.fire('Error', 'Unable to reach backend.', 'error');
            } finally {
                btn.disabled = false;
                btn.innerHTML = '<i class="fa-solid fa-check"></i> Update Password';
            }
        });
    }
});

// 2. Email Change Handlers
let pendingAdminNewEmail = '';

async function requestAdminEmailChange() {
    const input = document.getElementById('adminNewEmailInput');
    const newEmail = input ? input.value.trim().toLowerCase() : '';

    if (!newEmail || !newEmail.includes('@') || !newEmail.includes('.')) {
        Swal.fire('Invalid Email', 'Please enter a valid email address.', 'warning');
        return;
    }

    const btn = document.getElementById('btnRequestEmailChange');
    btn.disabled = true;
    btn.innerHTML = '<i class="fa-solid fa-spinner fa-spin"></i> Sending Code...';

    try {
        const res = await fetch('/api/admin/profile/request-email-change', {
            method: 'POST',
            headers: {
                'Content-Type': 'application/json',
                'Authorization': `Bearer ${getToken()}`
            },
            body: JSON.stringify({ new_email: newEmail })
        });

        if (res.status === 401) { logout(); return; }
        const data = await res.json();

        if (res.ok) {
            pendingAdminNewEmail = newEmail;
            const displayEl = document.getElementById('pendingNewEmailDisplay');
            if (displayEl) displayEl.innerText = newEmail;

            document.getElementById('emailChangeStep1').style.display = 'none';
            document.getElementById('emailChangeStep2').style.display = 'block';
            const otpInput = document.getElementById('adminEmailChangeOtp');
            if (otpInput) {
                otpInput.value = '';
                otpInput.focus();
            }

            Swal.fire({
                icon: 'info',
                title: 'Verification Code Sent',
                text: `A 6-digit verification code has been dispatched to ${newEmail}.`,
                confirmButtonColor: '#0052CC'
            });
        } else {
            Swal.fire('Request Failed', data.detail || 'Could not send verification code.', 'error');
        }
    } catch (e) {
        Swal.fire('Error', 'Unable to reach backend.', 'error');
    } finally {
        btn.disabled = false;
        btn.innerHTML = '<span>Send Verification Code</span> <i class="fa-solid fa-arrow-right"></i>';
    }
}

async function verifyAdminEmailChange() {
    const otpInput = document.getElementById('adminEmailChangeOtp');
    const code = otpInput ? otpInput.value.trim() : '';

    if (code.length !== 6) {
        Swal.fire('Incomplete Code', 'Please enter the complete 6-digit verification code.', 'warning');
        return;
    }

    const btn = document.getElementById('btnVerifyEmailChange');
    btn.disabled = true;
    btn.innerHTML = '<i class="fa-solid fa-spinner fa-spin"></i> Verifying...';

    try {
        const res = await fetch('/api/admin/profile/verify-email-change', {
            method: 'POST',
            headers: {
                'Content-Type': 'application/json',
                'Authorization': `Bearer ${getToken()}`
            },
            body: JSON.stringify({
                new_email: pendingAdminNewEmail,
                code: code
            })
        });

        if (res.status === 401) { logout(); return; }
        const data = await res.json();

        if (res.ok) {
            Swal.fire({
                icon: 'success',
                title: 'Email Updated!',
                text: `Administrator email has been changed to ${data.email}.`,
                confirmButtonColor: '#0052CC'
            });

            // Update UI with new email
            const emailEl = document.getElementById('adminSettingsEmailDisplay');
            if (emailEl) emailEl.innerText = data.email;

            cancelEmailChangeStep();
        } else {
            Swal.fire('Verification Failed', data.detail || 'Invalid verification code.', 'error');
        }
    } catch (e) {
        Swal.fire('Error', 'Unable to reach backend.', 'error');
    } finally {
        btn.disabled = false;
        btn.innerHTML = 'Confirm Email Update';
    }
}

function cancelEmailChangeStep() {
    pendingAdminNewEmail = '';
    const step1 = document.getElementById('emailChangeStep1');
    const step2 = document.getElementById('emailChangeStep2');
    const input = document.getElementById('adminNewEmailInput');
    const otpInput = document.getElementById('adminEmailChangeOtp');

    if (step1) step1.style.display = 'block';
    if (step2) step2.style.display = 'none';
    if (input) input.value = '';
    if (otpInput) otpInput.value = '';
}

// 3. Trusted Devices Handlers
async function loadAdminTrustedDevices() {
    const listEl = document.getElementById('adminTrustedDevicesList');
    const badgeEl = document.getElementById('trustedDeviceCountBadge');
    if (!listEl) return;

    try {
        const res = await fetch('/api/admin/profile/devices', {
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });

        if (res.status === 401) { logout(); return; }
        const data = await res.json();

        if (res.ok && data.devices) {
            const devices = data.devices;
            if (badgeEl) badgeEl.innerText = `${devices.length}/3`;

            if (devices.length === 0) {
                listEl.innerHTML = `
                    <div style="text-align:center; padding:32px 16px; color:#94a3b8; font-size:13px; background:#f8fafc; border-radius:12px; border:1px dashed #cbd5e1;">
                        <i class="fa-solid fa-laptop" style="font-size:28px; margin-bottom:8px; display:block; opacity:0.4;"></i>
                        No trusted devices registered yet. Devices are remembered automatically when you log in with a verification code.
                    </div>
                `;
                return;
            }

            const currentDevId = localStorage.getItem('sympto_admin_device_id') || '';

            listEl.innerHTML = devices.map(d => {
                const isCurrent = (d.device_id === currentDevId);
                const lastLoginStr = d.last_login ? new Date(d.last_login).toLocaleString() : 'Just now';
                const createdStr = d.created_at ? new Date(d.created_at).toLocaleDateString() : '—';
                const isMobile = (d.device_name || '').toLowerCase().includes('android') || (d.device_name || '').toLowerCase().includes('ios');
                const iconClass = isMobile ? 'fa-mobile-screen' : 'fa-laptop';

                return `
                    <div style="background:#ffffff; border:1px solid ${isCurrent ? '#93c5fd' : '#e2e8f0'}; border-radius:12px; padding:14px 16px; display:flex; justify-content:space-between; align-items:center; box-shadow:0 1px 3px rgba(0,0,0,0.04);">
                        <div style="display:flex; align-items:center; gap:14px;">
                            <div style="width:40px; height:40px; border-radius:10px; background:${isCurrent ? '#eff6ff' : '#f1f5f9'}; color:${isCurrent ? '#0284c7' : '#64748b'}; display:flex; align-items:center; justify-content:center; font-size:18px;">
                                <i class="fa-solid ${iconClass}"></i>
                            </div>
                            <div>
                                <div style="display:flex; align-items:center; gap:8px;">
                                    <strong style="color:#0f172a; font-size:13.5px;">${escapeActivityHtml(d.device_name || 'Web Browser')}</strong>
                                    ${isCurrent ? '<span style="background:#dbeafe; color:#1d4ed8; font-size:10.5px; font-weight:700; padding:2px 7px; border-radius:10px;">THIS DEVICE</span>' : ''}
                                </div>
                                <div style="font-size:11.5px; color:#64748b; margin-top:2px;">
                                    <span>Last Active: ${lastLoginStr}</span> &bull; <span>Authorized: ${createdStr}</span>
                                </div>
                            </div>
                        </div>
                        <div>
                            <button type="button" onclick="revokeAdminDevice('${d.device_id}', '${escapeActivityHtml(d.device_name || 'Device')}')" style="padding:6px 12px; border:1px solid #fecaca; background:#fff5f5; color:#dc2626; border-radius:8px; font-size:12px; font-weight:700; cursor:pointer; display:flex; align-items:center; gap:6px; transition:all 0.15s;" onmouseover="this.style.background='#fee2e2'" onmouseout="this.style.background='#fff5f5'">
                                <i class="fa-solid fa-trash-can"></i> Revoke
                            </button>
                        </div>
                    </div>
                `;
            }).join('');
        }
    } catch (e) {
        listEl.innerHTML = `<div style="text-align:center; padding:16px; color:#dc2626; font-size:12px;">Failed to load devices: ${e.message}</div>`;
    }
}

async function revokeAdminDevice(deviceId, deviceName) {
    const result = await Swal.fire({
        title: `Revoke ${deviceName}?`,
        html: `This device will no longer be trusted.<br><br>The next time someone logs in from this browser, a <b>6-digit verification code</b> will be sent to your admin email.`,
        icon: 'warning',
        showCancelButton: true,
        confirmButtonColor: '#dc2626',
        confirmButtonText: 'Yes, Revoke Device',
        cancelButtonText: 'Cancel'
    });

    if (!result.isConfirmed) return;

    try {
        const res = await fetch(`/api/admin/profile/devices/${encodeURIComponent(deviceId)}`, {
            method: 'DELETE',
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });

        if (res.status === 401) { logout(); return; }
        const data = await res.json();

        if (res.ok) {
            Swal.fire({
                icon: 'success',
                title: 'Device Revoked',
                text: `${deviceName} was removed from your trusted devices.`,
                timer: 1800,
                showConfirmButton: false
            });
            loadAdminTrustedDevices();
        } else {
            Swal.fire('Error', data.detail || 'Could not revoke device.', 'error');
        }
    } catch (e) {
        Swal.fire('Error', 'Unable to reach backend.', 'error');
    }
}
