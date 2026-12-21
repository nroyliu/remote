use host_core::{ApprovalDecision, ApprovalHandler, ControlRequest, HostAuthConfig, InputWorker};
use rand::Rng;
use serde::{Deserialize, Serialize};
use std::{
    collections::HashMap,
    fs,
    path::PathBuf,
    sync::{Arc, RwLock},
    time::{SystemTime, UNIX_EPOCH},
};
use tauri::{window::Color, AppHandle, Emitter, Manager, WebviewUrl, WebviewWindowBuilder};
use tokio::sync::{oneshot, Notify};
use tracing::warn;

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct PersistedConfig {
    pub device_id: String,
    #[serde(default)]
    pub device_secret: String,
    pub password: String,
    pub allow_control: bool,
    #[serde(default = "default_true")]
    pub local_mouse_priority: bool,
    pub relay_enabled: bool,
    pub relay_url: String,
    pub relay_key: String,
    #[serde(default)]
    pub account_token: String,
    #[serde(default)]
    pub account_username: String,
}

impl PersistedConfig {
    pub fn config_path() -> PathBuf {
        #[cfg(target_os = "windows")]
        {
            let program_data = std::env::var("PROGRAMDATA")
                .map(PathBuf::from)
                .unwrap_or_else(|_| PathBuf::from(r"C:\ProgramData"));
            let shared = program_data.join("RemoteDesk").join("config.json");
            // Auto-migrate legacy per-user config on first run so device_id & password are kept.
            if !shared.exists() {
                if let Some(legacy_base) = dirs::config_dir() {
                    let legacy = legacy_base.join("RemoteDesk").join("config.json");
                    if legacy.exists() {
                        if let Some(parent) = shared.parent() {
                            let _ = fs::create_dir_all(parent);
                        }
                        let _ = fs::copy(&legacy, &shared);
                    }
                }
            }
            shared
        }
        #[cfg(not(target_os = "windows"))]
        {
            let base = dirs::config_dir().unwrap_or_else(|| PathBuf::from("."));
            base.join("RemoteDesk").join("config.json")
        }
    }

    pub fn relay_status_path() -> PathBuf {
        Self::config_path().with_file_name("relay_status.txt")
    }

    pub fn load_or_create() -> Self {
        let path = Self::config_path();
        if let Ok(raw) = fs::read_to_string(&path) {
            if let Ok(mut cfg) = serde_json::from_str::<Self>(&raw) {
                if cfg.device_secret.trim().is_empty() {
                    cfg.device_secret = generate_device_secret();
                    cfg.save();
                }
                return cfg;
            }
        }
        let cfg = Self {
            device_id: generate_device_id(),
            device_secret: generate_device_secret(),
            password: generate_password(),
            allow_control: true,
            local_mouse_priority: true,
            relay_enabled: false,
            relay_url: String::new(),
            relay_key: String::new(),
            account_token: String::new(),
            account_username: String::new(),
        };
        cfg.save();
        cfg
    }

    pub fn save(&self) {
        let path = Self::config_path();
        if let Some(parent) = path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        if let Ok(json) = serde_json::to_string_pretty(self) {
            let _ = fs::write(path, json);
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LanPeerInfo {
    pub device_id: String,
    pub device_name: String,
    pub os: String,
    pub ip: String,
    pub ws_port: u16,
    pub allow_control: bool,
    pub last_seen_unix: u64,
}

#[derive(Debug, Clone, Serialize)]
pub struct AppStatusDto {
    pub device_id: String,
    pub device_name: String,
    pub os: String,
    pub lan_ip: String,
    pub lan_port: u16,
    pub password: String,
    pub allow_control: bool,
    pub local_mouse_priority: bool,
    pub auto_start: bool,
    pub relay_enabled: bool,
    pub relay_url: String,
    pub relay_key: String,
    pub relay_status: String,
    pub account_username: String,
    pub account_token: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct PendingApprovalDto {
    pub request_id: String,
    pub requester_name: String,
    pub source: String,
    pub created_unix: u64,
}

struct PendingApprovalEntry {
    info: PendingApprovalDto,
    tx: oneshot::Sender<ApprovalDecision>,
}

pub struct SharedAppState {
    pub config: RwLock<PersistedConfig>,
    pub device_name: String,
    pub os: String,
    pub lan_ip: RwLock<String>,
    pub lan_port: RwLock<u16>,
    pub relay_status: RwLock<String>,
    pub lan_peers: RwLock<HashMap<String, LanPeerInfo>>,
    pub relay_notify: Notify,
    pub input_worker: InputWorker,
    pub app_handle: RwLock<Option<AppHandle>>,
    pending_approvals: RwLock<HashMap<String, PendingApprovalEntry>>,
}

impl SharedAppState {
    pub fn new() -> Arc<Self> {
        let config = PersistedConfig::load_or_create();
        let device_name = hostname::get()
            .ok()
            .and_then(|s| s.into_string().ok())
            .unwrap_or_else(|| "My-Computer".to_string());
        let lan_ip = local_ip_address::local_ip()
            .map(|ip| ip.to_string())
            .unwrap_or_else(|_| "127.0.0.1".to_string());
        let os = std::env::consts::OS.to_string();
        let relay_status = if config.relay_enabled && !config.relay_url.trim().is_empty() {
            "connecting".to_string()
        } else {
            "disabled".to_string()
        };

        let initial_local_prio = config.local_mouse_priority;

        Arc::new(Self {
            config: RwLock::new(config),
            device_name,
            os,
            lan_ip: RwLock::new(lan_ip),
            lan_port: RwLock::new(protocol::DEFAULT_LAN_WS_PORT),
            relay_status: RwLock::new(relay_status),
            lan_peers: RwLock::new(HashMap::new()),
            relay_notify: Notify::new(),
            input_worker: InputWorker::spawn(initial_local_prio),
            app_handle: RwLock::new(None),
            pending_approvals: RwLock::new(HashMap::new()),
        })
    }

    pub fn set_app_handle(&self, handle: AppHandle) {
        *self.app_handle.write().unwrap() = Some(handle);
    }

    /// Hot-reloads `config.json` when modified by another process (e.g. GUI edited config
    /// while the background `--host-daemon` service is running).
    pub fn reload_config_from_disk(&self) {
        let path = PersistedConfig::config_path();
        let Ok(raw) = fs::read_to_string(&path) else {
            return;
        };
        let Ok(disk_cfg) = serde_json::from_str::<PersistedConfig>(&raw) else {
            return;
        };

        let mut relay_changed = false;
        {
            let mut cur = self.config.write().unwrap();
            if cur.relay_enabled != disk_cfg.relay_enabled
                || cur.relay_url != disk_cfg.relay_url
                || cur.relay_key != disk_cfg.relay_key
                || cur.device_id != disk_cfg.device_id
                || cur.device_secret != disk_cfg.device_secret
                || cur.account_token != disk_cfg.account_token
            {
                relay_changed = true;
            }
            if cur.local_mouse_priority != disk_cfg.local_mouse_priority {
                self.input_worker
                    .set_local_priority(disk_cfg.local_mouse_priority);
            }
            *cur = disk_cfg;
        }
        if relay_changed {
            self.relay_notify.notify_waiters();
        }
    }

    pub fn update_assigned_device_id(&self, new_id: String) {
        let mut cur = self.config.write().unwrap();
        if cur.device_id != new_id {
            cur.device_id = new_id;
            cur.save();
        }
    }

    pub fn approval_handler(self: &Arc<Self>) -> ApprovalHandler {
        let st = self.clone();
        Arc::new(move |req: ControlRequest| st.enqueue_approval(req))
    }

    fn enqueue_approval(&self, req: ControlRequest) -> oneshot::Receiver<ApprovalDecision> {
        let (tx, rx) = oneshot::channel::<ApprovalDecision>();
        let request_id = format!("req-{}", generate_password());
        let info = PendingApprovalDto {
            request_id: request_id.clone(),
            requester_name: req.requester_name.clone(),
            source: req.source.clone(),
            created_unix: unix_now(),
        };

        self.pending_approvals.write().unwrap().insert(
            request_id.clone(),
            PendingApprovalEntry {
                info: info.clone(),
                tx,
            },
        );

        let popup_result = self
            .app_handle
            .read()
            .unwrap()
            .as_ref()
            .map(|handle| {
                let _ = handle.emit("approvals-updated", ());
                spawn_approval_popup(handle, &info)
            });
        if popup_result != Some(true) {
            if let Some(entry) = self.pending_approvals.write().unwrap().remove(&request_id) {
                let _ = entry.tx.send(ApprovalDecision::Unavailable);
            }
        }

        rx
    }

    pub fn list_pending_approvals(&self) -> Vec<PendingApprovalDto> {
        let now = unix_now();
        let mut map = self.pending_approvals.write().unwrap();
        map.retain(|_, e| now.saturating_sub(e.info.created_unix) <= 35);
        map.values().map(|e| e.info.clone()).collect()
    }

    pub fn resolve_approval(&self, request_id: &str, approved: bool) {
        let entry = self.pending_approvals.write().unwrap().remove(request_id);
        if let Some(e) = entry {
            let _ = e.tx.send(if approved {
                ApprovalDecision::Approved
            } else {
                ApprovalDecision::Rejected
            });
        }
        if let Some(handle) = self.app_handle.read().unwrap().clone() {
            let label = format!("approval-{request_id}");
            if let Some(win) = handle.get_webview_window(&label) {
                let _ = win.close();
            }
            let _ = handle.emit("approvals-updated", ());
        }
    }

    pub fn auth_config(&self) -> HostAuthConfig {
        let cfg = self.config.read().unwrap();
        HostAuthConfig {
            device_name: self.device_name.clone(),
            password: cfg.password.clone(),
            allow_control: cfg.allow_control,
        }
    }

    pub fn set_relay_status(&self, status: impl Into<String>) {
        let s = status.into();
        *self.relay_status.write().unwrap() = s.clone();
        let path = PersistedConfig::relay_status_path();
        if let Some(parent) = path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        let _ = fs::write(path, s);
    }

    pub fn snapshot(&self) -> AppStatusDto {
        let cfg = self.config.read().unwrap();
        let mut relay_status = self.relay_status.read().unwrap().clone();
        // When the GUI defers relay hosting to the Windows SYSTEM service, read the
        // service's live status file so the UI doesn't stay stuck on "connecting".
        if self.app_handle.read().unwrap().is_some()
            && crate::win_service::query_service_status().running
        {
            if !cfg.relay_enabled || cfg.relay_url.trim().is_empty() {
                relay_status = "disabled".to_string();
            } else if let Ok(raw) = fs::read_to_string(PersistedConfig::relay_status_path()) {
                let trimmed = raw.trim();
                if !trimmed.is_empty() {
                    relay_status = trimmed.to_string();
                }
            }
        }
        AppStatusDto {
            device_id: cfg.device_id.clone(),
            device_name: self.device_name.clone(),
            os: self.os.clone(),
            lan_ip: self.lan_ip.read().unwrap().clone(),
            lan_port: *self.lan_port.read().unwrap(),
            password: cfg.password.clone(),
            allow_control: cfg.allow_control,
            local_mouse_priority: cfg.local_mouse_priority,
            auto_start: crate::autostart::is_auto_start_enabled(),
            relay_enabled: cfg.relay_enabled,
            relay_url: cfg.relay_url.clone(),
            relay_key: cfg.relay_key.clone(),
            relay_status,
            account_username: cfg.account_username.clone(),
            account_token: cfg.account_token.clone(),
        }
    }

    pub fn active_lan_peers(&self) -> Vec<LanPeerInfo> {
        let now = unix_now();
        let mut peers = self.lan_peers.write().unwrap();
        peers.retain(|_, p| now.saturating_sub(p.last_seen_unix) <= 10);
        let mut list: Vec<_> = peers.values().cloned().collect();
        list.sort_by(|a, b| a.device_name.cmp(&b.device_name));
        list
    }
}

pub fn generate_device_id() -> String {
    let mut rng = rand::thread_rng();
    let num: u32 = rng.gen_range(100_000_000..999_999_999);
    num.to_string()
}

pub fn generate_device_secret() -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut rng = rand::thread_rng();
    let mut buf = [0u8; 32];
    rng.fill(&mut buf);
    let mut out = String::with_capacity(64);
    for b in buf {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0f) as usize] as char);
    }
    out
}

pub fn generate_password() -> String {
    const CHARSET: &[u8] = b"23456789abcdefghjkmnpqrstuvwxyz";
    let mut rng = rand::thread_rng();
    (0..6)
        .map(|_| {
            let idx = rng.gen_range(0..CHARSET.len());
            CHARSET[idx] as char
        })
        .collect()
}

pub fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn spawn_approval_popup(handle: &AppHandle, info: &PendingApprovalDto) -> bool {
    let label = format!("approval-{}", info.request_id);
    let popup_w = 380.0_f64;
    let popup_h = 194.0_f64;

    let (x, y) = handle
        .primary_monitor()
        .ok()
        .flatten()
        .map(|m| {
            let scale = m.scale_factor();
            let sw = m.size().width as f64 / scale;
            let sh = m.size().height as f64 / scale;
            ((sw - popup_w - 18.0).max(16.0), (sh - popup_h - 62.0).max(16.0))
        })
        .unwrap_or((900.0, 560.0));

    let payload = serde_json::json!({
        "popup": "approval",
        "id": info.request_id,
        "name": info.requester_name,
        "source": info.source,
    });
    let init_script = format!("window.__REMOTEDESK_WINDOW__ = {};", payload);

    match WebviewWindowBuilder::new(handle, &label, WebviewUrl::App("index.html".into()))
        .title("远程控制申请")
        .inner_size(popup_w, popup_h)
        .position(x, y)
        .resizable(false)
        .decorations(false)
        .background_color(Color(255, 255, 255, 255))
        .always_on_top(true)
        .skip_taskbar(true)
        .focused(true)
        .initialization_script(&init_script)
        .build()
    {
        Ok(_) => true,
        Err(err) => {
            warn!("Failed to spawn approval popup window: {err}");
            false
        }
    }
}
