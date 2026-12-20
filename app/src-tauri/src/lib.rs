mod autostart;
mod lan;
mod logger;
mod macos_perms;
mod relay_client;
mod state;
mod win_service;

use state::{generate_password, AppStatusDto, LanPeerInfo, PendingApprovalDto, SharedAppState};
use std::sync::Arc;
use tauri::{window::Color, AppHandle, Manager, State, WebviewUrl, WebviewWindowBuilder};

#[tauri::command]
fn get_status(state: State<'_, Arc<SharedAppState>>) -> AppStatusDto {
    state.snapshot()
}

#[tauri::command]
async fn get_lan_peers(
    state: State<'_, Arc<SharedAppState>>,
    discover: Option<bool>,
) -> Result<Vec<LanPeerInfo>, String> {
    if discover.unwrap_or(false) {
        let _ = lan::discover_peers(state.inner()).await;
    }
    Ok(state.active_lan_peers())
}

#[tauri::command]
async fn scan_lan_peers(state: State<'_, Arc<SharedAppState>>) -> Result<Vec<LanPeerInfo>, String> {
    Ok(lan::scan_lan_now(state.inner().clone()).await)
}

#[tauri::command]
fn set_allow_control(allow: bool, state: State<'_, Arc<SharedAppState>>) -> AppStatusDto {
    {
        let mut cfg = state.config.write().unwrap();
        cfg.allow_control = allow;
        cfg.save();
    }
    state.snapshot()
}

#[tauri::command]
fn set_local_mouse_priority(
    enabled: bool,
    state: State<'_, Arc<SharedAppState>>,
) -> AppStatusDto {
    {
        let mut cfg = state.config.write().unwrap();
        cfg.local_mouse_priority = enabled;
        cfg.save();
    }
    state.input_worker.set_local_priority(enabled);
    state.snapshot()
}

#[tauri::command]
fn set_auto_start(enabled: bool, state: State<'_, Arc<SharedAppState>>) -> Result<AppStatusDto, String> {
    autostart::set_auto_start_enabled(enabled).map_err(|e| e.to_string())?;
    Ok(state.snapshot())
}

#[tauri::command]
fn set_password(password: String, state: State<'_, Arc<SharedAppState>>) -> AppStatusDto {
    let trimmed = password.trim().to_string();
    if !trimmed.is_empty() {
        let mut cfg = state.config.write().unwrap();
        cfg.password = trimmed;
        cfg.save();
    }
    state.snapshot()
}

#[tauri::command]
fn regenerate_password(state: State<'_, Arc<SharedAppState>>) -> AppStatusDto {
    {
        let mut cfg = state.config.write().unwrap();
        cfg.password = generate_password();
        cfg.save();
    }
    state.snapshot()
}

#[tauri::command]
fn set_account_session(
    token: String,
    username: String,
    state: State<'_, Arc<SharedAppState>>,
) -> AppStatusDto {
    {
        let mut cfg = state.config.write().unwrap();
        cfg.account_token = token.trim().to_string();
        cfg.account_username = username.trim().to_string();
        cfg.save();
    }
    state.relay_notify.notify_waiters();
    state.snapshot()
}

#[tauri::command]
fn get_pending_approvals(state: State<'_, Arc<SharedAppState>>) -> Vec<PendingApprovalDto> {
    state.list_pending_approvals()
}

#[tauri::command]
fn respond_control_request(
    request_id: String,
    approved: bool,
    state: State<'_, Arc<SharedAppState>>,
) {
    state.resolve_approval(&request_id, approved);
}

#[tauri::command]
fn get_logs() -> Vec<String> {
    logger::get_all_logs()
}

#[tauri::command]
async fn open_wall_window(app: AppHandle) -> Result<(), String> {
    if let Some(window) = app.get_webview_window("session-wall") {
        window.unminimize().map_err(|e| e.to_string())?;
        return window.set_focus().map_err(|e| e.to_string());
    }
    WebviewWindowBuilder::new(&app, "session-wall", WebviewUrl::App("index.html".into()))
        .title("RemoteDesk - 屏幕墙")
        .inner_size(1200.0, 760.0)
        .min_inner_size(360.0, 300.0)
        .center()
        .resizable(true)
        .initialization_script("window.__REMOTEDESK_WINDOW__ = {popup: 'wall'};")
        .build()
        .map_err(|e| format!("无法打开屏幕墙: {e}"))?;
    Ok(())
}

/// Must be `async fn` on Windows to avoid WebView2 main-thread deadlock when creating a window.
#[tauri::command]
async fn open_session_window(
    app: AppHandle,
    mode: String,
    label: String,
    ws_url: String,
    auth_mode: String,
    password: String,
    requester_name: String,
) -> Result<(), String> {
    let win_id = format!("session-{}", generate_password());
    let payload = serde_json::json!({
        "popup": "session",
        "mode": mode,
        "label": label,
        "wsUrl": ws_url,
        "authMode": auth_mode,
        "password": password,
        "requesterName": requester_name,
    });
    let init_script = format!("window.__REMOTEDESK_WINDOW__ = {};", payload);

    WebviewWindowBuilder::new(&app, &win_id, WebviewUrl::App("index.html".into()))
        .title(format!("RemoteDesk - {label}"))
        .inner_size(1160.0, 720.0)
        .min_inner_size(640.0, 400.0)
        .center()
        .resizable(true)
        .decorations(false)
        .background_color(Color(11, 12, 14, 255))
        .disable_drag_drop_handler()
        .initialization_script(&init_script)
        .build()
        .map_err(|e| format!("无法打开远程窗口: {e}"))?;

    Ok(())
}

#[tauri::command]
fn read_local_clipboard() -> Option<String> {
    host_core::clipboard::get_clipboard_text()
}

#[tauri::command]
fn write_local_clipboard(text: String) -> Result<(), String> {
    host_core::clipboard::set_clipboard_text(&text).map_err(|e| e.to_string())
}

#[tauri::command]
fn check_macos_permissions() -> macos_perms::MacPermissionsDto {
    macos_perms::check_permissions()
}

#[tauri::command]
fn open_macos_permission_settings(kind: String) {
    macos_perms::request_and_open_settings(&kind);
}

#[tauri::command]
fn get_service_status() -> win_service::ServiceStatusDto {
    win_service::query_service_status()
}

#[tauri::command]
fn install_windows_service() -> Result<(), String> {
    win_service::request_install_service()
}

#[tauri::command]
fn start_windows_service() -> Result<(), String> {
    win_service::request_start_service()
}

#[tauri::command]
fn uninstall_windows_service() -> Result<(), String> {
    win_service::request_uninstall_service()
}

#[tauri::command]
fn clear_logs() {
    logger::clear_all_logs();
}

#[tauri::command]
fn update_relay_config(
    enabled: bool,
    url: String,
    server_key: String,
    state: State<'_, Arc<SharedAppState>>,
) -> AppStatusDto {
    {
        let mut cfg = state.config.write().unwrap();
        cfg.relay_enabled = enabled;
        cfg.relay_url = url.trim().to_string();
        cfg.relay_key = server_key.trim().to_string();
        cfg.save();
    }
    state.relay_notify.notify_waiters();
    state.snapshot()
}

pub fn run_host_daemon() {
    tracing_subscriber::fmt()
        .with_ansi(false)
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "remote_client=info,host_core=info".into()),
        )
        .init();

    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("failed to start daemon tokio runtime");

    rt.block_on(async {
        let shared = SharedAppState::new();
        lan::spawn_lan_services(shared.clone(), true);
        relay_client::spawn_relay_client(shared.clone());

        // Hot-reload shared ProgramData config every 2 seconds so GUI edits apply live.
        let mut ticker = tokio::time::interval(std::time::Duration::from_secs(2));
        loop {
            ticker.tick().await;
            shared.reload_config_from_disk();
        }
    });
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let args: Vec<String> = std::env::args().collect();
    if args.iter().any(|a| a == "--service") {
        win_service::run_windows_service_dispatcher();
        return;
    }
    if args.iter().any(|a| a == "--install-service") {
        let _ = win_service::install_service_elevated();
        return;
    }
    if args.iter().any(|a| a == "--start-service") {
        let _ = win_service::start_service_elevated();
        return;
    }
    if args.iter().any(|a| a == "--uninstall-service") {
        let _ = win_service::uninstall_service_elevated();
        return;
    }
    if args.iter().any(|a| a == "--host-daemon") {
        run_host_daemon();
        return;
    }

    tracing_subscriber::fmt()
        .with_ansi(false)
        .with_writer(logger::MemoryLogMakeWriter)
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "remote_client=info,host_core=info".into()),
        )
        .init();

    let shared = SharedAppState::new();
    let bg_state = shared.clone();
    let service_running = win_service::query_service_status().running;

    tauri::Builder::default()
        .manage(shared)
        .setup(move |app| {
            bg_state.set_app_handle(app.handle().clone());
            if args.iter().any(|a| a == "--minimized") {
                if let Some(main_win) = app.get_webview_window("main") {
                    let _ = main_win.minimize();
                }
            }
            tauri::async_runtime::spawn(async move {
                // If the SYSTEM service daemon is already running, GUI skips duplicate hosting
                // and only listens for LAN peer discovery.
                lan::spawn_lan_services(bg_state.clone(), !service_running);
                if !service_running {
                    relay_client::spawn_relay_client(bg_state);
                }
            });
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            get_status,
            get_lan_peers,
            scan_lan_peers,
            set_allow_control,
            set_local_mouse_priority,
            set_auto_start,
            set_password,
            regenerate_password,
            update_relay_config,
            set_account_session,
            get_pending_approvals,
            respond_control_request,
            get_logs,
            clear_logs,
            open_session_window,
            open_wall_window,
            read_local_clipboard,
            write_local_clipboard,
            check_macos_permissions,
            open_macos_permission_settings,
            get_service_status,
            install_windows_service,
            start_windows_service,
            uninstall_windows_service,
        ])
        .build(tauri::generate_context!())
        .expect("error while building RemoteDesk")
        .run(|_app, _event| {
            // macOS sends Reopen when the user clicks an already-running app
            // in the Dock. Explicitly restore the main window so a previous
            // remote hide/minimize cannot leave the client apparently frozen.
            #[cfg(target_os = "macos")]
            if let tauri::RunEvent::Reopen { .. } = _event {
                if let Some(window) = _app.get_webview_window("main") {
                    let _ = window.show();
                    let _ = window.unminimize();
                    let _ = window.set_focus();
                }
            }
        });
}
