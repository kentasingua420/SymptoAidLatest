// =============================================
// SymptoAid Admin Dashboard - Main Logic
// =============================================

const getToken = () => localStorage.getItem('sympto_admin_token');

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
    const date = new Date(value);
    return Number.isNaN(date.getTime()) ? '—' : date.toLocaleString();
}

async function fetchActivityLog() {
    const body = document.getElementById('activityLogBody');
    body.innerHTML = '<tr><td colspan="5" class="loading-row"><i class="fa-solid fa-spinner fa-spin"></i> Loading activity...</td></tr>';
    try {
        const response = await fetch('/api/admin/activity?limit=100', {
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        if (response.status === 401) { logout(); return; }
        if (response.ok) {
            const data = await response.json();
            renderActivityLog(data.logs || []);
        } else {
            body.innerHTML = '<tr><td colspan="5" style="text-align:center;color:#ef4444;padding:20px;">Failed to load activity log.</td></tr>';
        }
    } catch (err) {
        body.innerHTML = '<tr><td colspan="5" style="text-align:center;color:#ef4444;padding:20px;">Connection error loading activity.</td></tr>';
    }
}

function renderActivityLog(logs) {
    const body = document.getElementById('activityLogBody');
    if (!logs || logs.length === 0) {
        body.innerHTML = '<tr><td colspan="5" style="text-align:center;color:#94a3b8;padding:24px;">No user activity recorded yet.</td></tr>';
        return;
    }

    body.innerHTML = logs.map(item => `
        <tr class="activity-row">
            <td style="padding:14px 12px;font-weight:600;color:#0f172a;">${escapeActivityHtml(item.user_name || 'Guest User')}</td>
            <td style="padding:14px 12px;color:#64748b;">${escapeActivityHtml(item.user_email || '—')}</td>
            <td style="padding:14px 12px;">
                <span class="activity-pill">${escapeActivityHtml(item.activity || 'Activity')}</span>
            </td>
            <td style="padding:14px 12px;color:#64748b;font-size:12.5px;">${formatActivityDate(item.created_at)}</td>
            <td style="padding:14px 12px;color:#64748b;font-size:13px">${escapeActivityHtml(item.details || '—')}</td>
        </tr>
    `).join('');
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
                borderWidth: 2,
                borderColor: '#ffffff'
            }]
        },
        options: {
            responsive: true,
            maintainAspectRatio: false,
            cutout: '65%',
            plugins: {
                legend: {
                    position: 'bottom',
                    labels: { color: '#0f172a', padding: 12, font: { size: 12 } }
                }
            }
        }
    });

    // Symptoms Bar
    const ctxSymptoms = document.getElementById('symptomsChart').getContext('2d');
    if (symptomsChartInstance) symptomsChartInstance.destroy();
    const labels = data.trending_symptoms.map(s => s.symptom);
    const counts = data.trending_symptoms.map(s => s.count);
    symptomsChartInstance = new Chart(ctxSymptoms, {
        type: 'bar',
        data: {
            labels: labels.length > 0 ? labels : ['No Data'],
            datasets: [{
                label: 'Reports',
                data: counts.length > 0 ? counts : [0],
                backgroundColor: '#00a8a8', // Teal color matching the screenshot
                borderColor: '#00a8a8',
                borderWidth: 1,
                borderRadius: 4,
                barPercentage: 0.7,
            }]
        },
        options: {
            indexAxis: 'y', // Makes the chart horizontal
            responsive: true,
            maintainAspectRatio: false,
            scales: {
                x: { 
                    beginAtZero: true, 
                    ticks: { precision: 0, color: '#0f172a' },
                    grid: { display: false }
                },
                y: { 
                    ticks: { color: '#0f172a', font: { size: 11 } },
                    grid: { display: false }
                }
            },
            plugins: { legend: { display: false } }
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
            conditionsHtml += chronic.split(',').map(c => `<span class="condition-chip chronic">${c.trim()}</span>`).join('');
        }
        if (allergies && allergies !== 'None') {
            conditionsHtml += `<span class="condition-chip">${allergies}</span>`;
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
            statusHtml = `<span class="badge-status" style="background:#fef3c7;color:#d97706;border-color:#fde68a"><i class="fa-solid fa-pause" style="font-size:8px"></i> Deactivated</span>`;
        } else if (user.account_status === 'SCHEDULED_DELETE' || user.delete_requested) {
            let daysLeft = 15;
            if (user.deletion_scheduled_at) {
                const diff = (new Date(user.deletion_scheduled_at) - new Date()) / 86400000;
                daysLeft = Math.max(0, Math.ceil(diff));
            }
            statusHtml = `<span class="badge-status" style="background:#fef2f2;color:#ef4444;border-color:#fca5a5"><i class="fa-solid fa-clock" style="font-size:8px"></i> Delete Scheduled (${daysLeft}d)</span>`;
        } else if (daysSinceActive > 30) {
            statusHtml = `<span class="badge-status badge-inactive"><i class="fa-solid fa-minus" style="font-size:8px"></i> Inactive</span>`;
        } else {
            statusHtml = `<span class="badge-status badge-active"><i class="fa-solid fa-circle" style="font-size:7px"></i> Active</span>`;
        }

        html += `
        <div class="user-row">
            <div class="user-cell-main">
                <div class="user-avatar-circle" style="background:${color}">${initials}</div>
                <div>
                    <div class="user-name-text">${name}</div>
                    <div class="user-email-text">${user.email}</div>
                </div>
            </div>
            <div>
                <div class="cell-text">${ageSex}</div>
            </div>
            <div>${conditionsHtml}</div>
            <div class="cell-text">${assessments}</div>
            <div class="cell-text">${timeAgo(lastActive)}</div>
            <div>${statusHtml}</div>
            <div>
                <button class="action-btn" onclick="confirmDelete(${user.id}, '${name.replace(/'/g, "\\'")}')" title="Delete">
                    <i class="fa-solid fa-trash"></i>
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
                const isActive = ann.is_active ? '<span style="color:#10b981;font-weight:600;"><i class="fa-solid fa-circle" style="font-size:7px;vertical-align:middle;margin-right:4px"></i>Active</span>' : '<span style="color:#94a3b8;">Inactive</span>';
                const typeLabel = ann.type === 'maintenance'
                    ? '<span style="background:#fff7ed;color:#ea580c;padding:2px 8px;border-radius:4px;font-size:11px;font-weight:600;"><i class="fa-solid fa-wrench" style="margin-right:4px"></i>Maintenance</span>'
                    : '<span style="background:#eff6ff;color:#2563eb;padding:2px 8px;border-radius:4px;font-size:11px;font-weight:600;"><i class="fa-solid fa-rocket" style="margin-right:4px"></i>Feature</span>';
                const date = ann.created_at ? new Date(ann.created_at).toLocaleDateString('en-US', { month: 'short', day: 'numeric', year: 'numeric', hour: '2-digit', minute: '2-digit' }) : 'Unknown';

                html += `
                <div style="display:flex;align-items:center;justify-content:space-between;padding:14px 0;border-bottom:1px solid #f1f5f9;">
                    <div style="flex:1;">
                        <div style="display:flex;align-items:center;gap:10px;margin-bottom:4px;">
                            ${typeLabel}
                            ${isActive}
                        </div>
                        <div style="font-weight:600;color:#0f172a;font-size:15px;">${ann.title}</div>
                        <div style="color:#64748b;font-size:13px;margin-top:2px;">${ann.message}</div>
                        <div style="color:#94a3b8;font-size:12px;margin-top:4px;"><i class="fa-regular fa-clock" style="margin-right:4px"></i>${date}</div>
                    </div>
                    <button onclick="deleteAnnouncement(${ann.id})" style="background:#fee2e2;color:#dc2626;border:none;padding:8px 14px;border-radius:8px;cursor:pointer;font-size:13px;font-weight:600;white-space:nowrap;">
                        <i class="fa-solid fa-trash" style="margin-right:4px"></i>Delete
                    </button>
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
// AI MONITORING
// =============================================
async function fetchAiMonitoring() {
    fetchAiQuota();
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
                    
                    let statusBadge = `<span style="background:#fff7ed;color:#c2410c;padding:4px 10px;border-radius:20px;font-weight:700;font-size:11px;">UNSOLVED</span>`;
                    let actionBtn = `
                        <div style="display:flex;gap:6px;align-items:center;">
                            <button onclick="resolveBug(${bug.id})" class="btn-primary" style="padding: 4px 10px; font-size: 12px; background: #16a34a;"><i class="fa-solid fa-check"></i> Resolve</button>
                            <button onclick="deleteBug(${bug.id})" style="padding: 4px 10px; font-size: 12px; background: #dc2626; color:white; border:none; border-radius:8px; cursor:pointer;"><i class="fa-solid fa-trash"></i></button>
                        </div>`;
                    
                    if (bug.status === 'RESOLVED') {
                        statusBadge = `<span style="background:#dcfce7;color:#16a34a;padding:4px 10px;border-radius:20px;font-weight:700;font-size:11px;">RESOLVED</span>`;
                        actionBtn = `
                            <div style="display:flex;gap:6px;align-items:center;">
                                <span style="color: #94a3b8; font-size: 12px;"><i class="fa-solid fa-check-double"></i> Done</span>
                                <button onclick="deleteBug(${bug.id})" style="padding: 4px 10px; font-size: 12px; background: #dc2626; color:white; border:none; border-radius:8px; cursor:pointer;"><i class="fa-solid fa-trash"></i></button>
                            </div>`;
                    }

                    const descSnippet = bug.description ? (bug.description.length > 50 ? bug.description.substring(0, 50) + '...' : bug.description) : '—';
                    const fullDesc = (bug.description || '').replace(/`/g, "'").replace(/"/g, '&quot;');
                    
                    const imgCell = bug.image_path 
                        ? `<a href="${bug.image_path}" target="_blank" style="color:#3b82f6; font-size:13px; text-decoration:none;"><i class="fa-solid fa-image"></i> View Image</a>` 
                        : `<span style="color:#94a3b8; font-size:13px;">—</span>`;

                    const tr = document.createElement('tr');
                    tr.style.borderBottom = "1px solid #f1f5f9";
                    tr.innerHTML = `
                        <td style="padding: 12px; font-size: 13px; color: #64748b; white-space:nowrap;">${date}</td>
                        <td style="padding: 12px; font-size: 13px; font-weight: 500;">${bug.email || 'Unknown'}</td>
                        <td style="padding: 12px; font-size: 13px; color:#475569;">
                            <span class="bug-expand-btn" style="cursor:pointer;" title="Click to read full description">
                                ${descSnippet} <i class="fa-solid fa-expand" style="font-size:10px;color:#3b82f6;margin-left:4px;"></i>
                            </span>
                        </td>
                        <td style="padding: 12px;">${imgCell}</td>
                        <td style="padding: 12px;">${statusBadge}</td>
                        <td style="padding: 12px;">${actionBtn}</td>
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
    return Boolean(user.delete_requested) ||
        user.account_status === 'SCHEDULED_DELETE' ||
        Boolean(user.deletion_scheduled_at);
}

async function fetchDeleteRequests() {
    const body = document.getElementById('deleteRequestsBody');
    body.innerHTML = `<tr><td colspan="5" class="loading-row"><i class="fa-solid fa-spinner fa-spin"></i> Loading requests...</td></tr>`;

    try {
        const response = await fetch('/api/admin/users', {
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        if (response.status === 401) { logout(); return; }
        const data = await response.json();
        if (data.status === 'success') {
            const requests = data.users.filter(isDeletionScheduled);
            renderDeleteRequests(requests);
            updateDeleteBadge(requests.length);
        }
    } catch (err) {
        body.innerHTML = `<tr><td colspan="5" class="loading-row" style="color:#ef4444"><i class="fa-solid fa-triangle-exclamation"></i> Failed to load.</td></tr>`;
    }
}

async function fetchDeleteRequestsBadgeOnly() {
    try {
        const response = await fetch('/api/admin/users', {
            headers: { 'Authorization': `Bearer ${getToken()}` }
        });
        if (response.status === 401) return;
        const data = await response.json();
        if (data.status === 'success') {
            const count = data.users.filter(isDeletionScheduled).length;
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
