use crate::audio;
use crate::capture::{FrameEncoder, ScreenCapturer, SessionFrame, StreamSettings};
use crate::clipboard;
use crate::input::InputWorker;
use protocol::{decode_file_chunk, HostMessage, ViewerMessage};
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{
    atomic::{AtomicBool, AtomicU32, Ordering},
    Arc, Condvar, Mutex, RwLock,
};
use std::time::{Duration, Instant};
use tokio::sync::{mpsc, oneshot};
use tracing::{debug, info, warn};

/// Transport-agnostic message passed between the host session loop and either
/// a LAN WebSocket or a public Relay WebSocket.
#[derive(Debug, Clone)]
pub enum SessionMessage {
    Text(String),
    Binary(Vec<u8>),
    Close,
}

#[derive(Debug, Clone)]
pub struct HostAuthConfig {
    pub device_name: String,
    pub password: String,
    pub allow_control: bool,
}

#[derive(Debug, Clone)]
pub struct ControlRequest {
    pub requester_name: String,
    pub source: String,
}

#[derive(Debug, Clone, Copy)]
pub enum ApprovalDecision {
    Approved,
    Rejected,
    Unavailable,
}

/// Callback invoked when a viewer asks for interactive approval instead of providing a password.
pub type ApprovalHandler =
    Arc<dyn Fn(ControlRequest) -> oneshot::Receiver<ApprovalDecision> + Send + Sync>;

struct LatestFrameSlot {
    frame: Mutex<Option<SessionFrame>>,
    recycle: Mutex<Vec<Vec<u8>>>,
    cond: Condvar,
    #[cfg(target_os = "macos")]
    disable_nv12: AtomicBool,
    #[cfg(target_os = "macos")]
    captured: AtomicU32,
}

impl LatestFrameSlot {
    fn capture(
        &self,
        capturer: &mut ScreenCapturer,
        _settings: StreamSettings,
    ) -> anyhow::Result<Option<SessionFrame>> {
        #[cfg(target_os = "macos")]
        {
            let prefer_h264 = _settings.prefer_h264 && !self.disable_nv12.load(Ordering::Relaxed);
            capturer.configure_stream(StreamSettings { prefer_h264, .._settings });
            if prefer_h264 {
                match capturer.capture_surface(16) {
                    Ok(frame) => return Ok(frame),
                    Err(err) => {
                        warn!("{err}, switching to pixel capture");
                        self.disable_nv12.store(true, Ordering::Relaxed);
                        return Ok(None);
                    }
                }
            }
        }
        let buf = self.recycle.lock().unwrap().pop().unwrap_or_default();
        Ok(capturer.capture_raw(16, buf)?.map(SessionFrame::Pixels))
    }
}

/// Runs a single remote desktop host session over an abstract bidirectional message channel.
/// Both LAN direct connections and Public Relay sessions reuse this exact function.
pub async fn run_host_session(
    mut incoming: mpsc::Receiver<SessionMessage>,
    outgoing: mpsc::Sender<SessionMessage>,
    auth_provider: Arc<dyn Fn() -> HostAuthConfig + Send + Sync>,
    approval_handler: ApprovalHandler,
    source_label: String,
    input_worker: InputWorker,
    pre_authorized: bool,
) {
    // 1. Wait for ViewerMessage::Auth or ViewerMessage::RequestControl within 8 seconds.
    let auth_msg = match tokio::time::timeout(Duration::from_secs(8), incoming.recv()).await {
        Ok(Some(SessionMessage::Text(txt))) => serde_json::from_str::<ViewerMessage>(&txt).ok(),
        _ => None,
    };

    let cfg = auth_provider();
    if !cfg.allow_control {
        let _ = send_host_msg(
            &outgoing,
            &HostMessage::AuthResult {
                ok: false,
                message: "对方已暂停允许远程控制".into(),
                width: 0,
                height: 0,
                device_name: cfg.device_name,
            },
        )
        .await;
        let _ = outgoing.send(SessionMessage::Close).await;
        return;
    }

    match auth_msg {
        Some(ViewerMessage::TrustedConnect) => {
            if !pre_authorized {
                let _ = send_host_msg(
                    &outgoing,
                    &HostMessage::AuthResult {
                        ok: false,
                        message: "未获得同账号免密授权".into(),
                        width: 0,
                        height: 0,
                        device_name: cfg.device_name,
                    },
                )
                .await;
                let _ = outgoing.send(SessionMessage::Close).await;
                return;
            }
            info!("Trusted owner session pre-authorized ({source_label})");
        }
        Some(ViewerMessage::Auth { password }) => {
            if !pre_authorized && cfg.password != password {
                let _ = send_host_msg(
                    &outgoing,
                    &HostMessage::AuthResult {
                        ok: false,
                        message: "访问密码错误".into(),
                        width: 0,
                        height: 0,
                        device_name: cfg.device_name,
                    },
                )
                .await;
                let _ = outgoing.send(SessionMessage::Close).await;
                return;
            }
        }
        Some(ViewerMessage::RequestControl { requester_name }) => {
            let clean_name = if requester_name.trim().is_empty() {
                "未知设备".to_string()
            } else {
                requester_name.trim().to_string()
            };

            if send_host_msg(
                &outgoing,
                &HostMessage::WaitingApproval {
                    message: "已发送控制申请，等待对方在右下角弹窗确认...".into(),
                },
            )
            .await
            .is_err()
            {
                return;
            }

            let mut rx = approval_handler(ControlRequest {
                requester_name: clean_name,
                source: source_label,
            });

            let deadline = tokio::time::Instant::now() + Duration::from_secs(33);
            let approved: Result<(), &str> = loop {
                tokio::select! {
                    res = &mut rx => {
                        break match res {
                            Ok(ApprovalDecision::Approved) => Ok(()),
                            Ok(ApprovalDecision::Rejected) => Err("对方拒绝了您的远程控制申请"),
                            Ok(ApprovalDecision::Unavailable) => Err("远端主机无法显示控制授权窗口"),
                            Err(_) => Err("申请已取消"),
                        };
                    }
                    _ = tokio::time::sleep_until(deadline) => {
                        break Err("等待对方确认超时（33秒）");
                    }
                    msg = incoming.recv() => {
                        match msg {
                            None | Some(SessionMessage::Close) => return,
                            Some(SessionMessage::Text(txt)) => {
                                if let Ok(ViewerMessage::Ping { ts }) = serde_json::from_str::<ViewerMessage>(&txt) {
                                    let _ = send_host_msg(&outgoing, &HostMessage::Pong { ts }).await;
                                }
                            }
                            _ => {}
                        }
                    }
                }
            };

            if let Err(reason) = approved {
                let _ = send_host_msg(
                    &outgoing,
                    &HostMessage::AuthResult {
                        ok: false,
                        message: reason.into(),
                        width: 0,
                        height: 0,
                        device_name: cfg.device_name,
                    },
                )
                .await;
                let _ = outgoing.send(SessionMessage::Close).await;
                return;
            }
        }
        _ => {
            let _ = send_host_msg(
                &outgoing,
                &HostMessage::AuthResult {
                    ok: false,
                    message: "缺少连接认证握手消息".into(),
                    width: 0,
                    height: 0,
                    device_name: String::new(),
                },
            )
            .await;
            let _ = outgoing.send(SessionMessage::Close).await;
            return;
        }
    }

    let (init_w, init_h) = ScreenCapturer::primary_dimensions().unwrap_or((1920, 1080));
    if send_host_msg(
        &outgoing,
        &HostMessage::AuthResult {
            ok: true,
            message: "Connected".into(),
            width: init_w,
            height: init_h,
            device_name: cfg.device_name,
        },
    )
    .await
    .is_err()
    {
        return;
    }

    info!("Remote session authenticated ({init_w}x{init_h})");

    // Windows Media Foundation can negotiate high-refresh hardware H.264 on
    // supported GPUs. The encoder still reports actual output dimensions and
    // falls back automatically when a device rejects the requested profile.
    let _ = send_host_msg(
        &outgoing,
        &HostMessage::StreamCapabilities {
            // The current Windows path is H.264/NV12. Keep it at 4K until a
            // dedicated HEVC/AV1 path is available for safe 8K buffering.
            max_width: 3840,
            max_fps: 30,
            hardware_h264: cfg!(target_os = "windows"),
        },
    )
    .await;

    let screen_w = Arc::new(AtomicU32::new(init_w));
    let screen_h = Arc::new(AtomicU32::new(init_h));
    let stream_settings = Arc::new(RwLock::new(StreamSettings::default()));
    #[cfg(target_os = "macos")]
    let (config_ready, first_config) = std::sync::mpsc::sync_channel(1);
    let stop_flag = Arc::new(AtomicBool::new(false));
    let audio_enabled = Arc::new(AtomicBool::new(true));
    let last_clipboard = Arc::new(Mutex::new(
        clipboard::get_clipboard_text().unwrap_or_default(),
    ));
    let latest_slot = Arc::new(LatestFrameSlot {
        frame: Mutex::new(None),
        recycle: Mutex::new(Vec::new()),
        cond: Condvar::new(),
        #[cfg(target_os = "macos")]
        disable_nv12: AtomicBool::new(false),
        #[cfg(target_os = "macos")]
        captured: AtomicU32::new(0),
    });

    // Stage A: Dedicated Capture OS thread (DXGI on Windows / xcap on macOS)
    {
        let slot = latest_slot.clone();
        let cap_settings = stream_settings.clone();
        let cap_stop = stop_flag.clone();
        let cap_auth = auth_provider.clone();
        let cap_out = outgoing.clone();

        std::thread::spawn(move || {
            let mut capturer = ScreenCapturer::new();
            #[cfg(target_os = "macos")]
            let _ = first_config.recv_timeout(Duration::from_millis(250));
            while !cap_stop.load(Ordering::Relaxed) {
                if !cap_auth().allow_control {
                    let txt = serde_json::to_string(&HostMessage::Error {
                        message: "Host disabled remote control".into(),
                    })
                    .unwrap_or_default();
                    let _ = cap_out.blocking_send(SessionMessage::Text(txt));
                    let _ = cap_out.blocking_send(SessionMessage::Close);
                    cap_stop.store(true, Ordering::Relaxed);
                    slot.cond.notify_all();
                    break;
                }

                let settings = *cap_settings.read().unwrap();
                let interval = Duration::from_micros(
                    (1_000_000 / settings.fps.clamp(1, 60) as u64).max(1_000),
                );
                let started = Instant::now();

                match slot.capture(&mut capturer, settings) {
                    Ok(Some(raw)) => {
                        #[cfg(target_os = "macos")]
                        slot.captured.fetch_add(1, Ordering::Relaxed);
                        let mut guard = slot.frame.lock().unwrap();
                        if let Some(old) = guard.replace(raw) {
                            old.recycle(&mut slot.recycle.lock().unwrap());
                        }
                        slot.cond.notify_one();
                    }
                    Ok(None) => {
                        // No screen update during DXGI timeout
                    }
                    Err(err) => {
                        warn!("Screen capture error: {err}");
                        std::thread::sleep(Duration::from_millis(200));
                    }
                }

                // In DXGI mode, AcquireNextFrame naturally paces with display VSync;
                // avoid Windows 15.6ms sleep quantization cutting FPS in half.
                if !capturer.is_using_dxgi() || (cfg!(target_os = "windows") && settings.bitrate_kbps.is_some()) {
                    let elapsed = started.elapsed();
                    if elapsed < interval {
                        std::thread::sleep(interval - elapsed);
                    }
                }
            }
        });
    }

    // Stage B: Dedicated Encoder OS thread running in parallel with Capture
    {
        let slot = latest_slot.clone();
        let enc_settings = stream_settings.clone();
        let enc_stop = stop_flag.clone();
        let enc_out = outgoing.clone();
        let enc_w = screen_w.clone();
        let enc_h = screen_h.clone();

        std::thread::spawn(move || {
            let mut encoder = FrameEncoder::new();
            let mut last_stats_sent = Instant::now() - Duration::from_secs(2);
            let mut previous: Option<SessionFrame> = None;
            let mut applied = StreamSettings::default();
            let mut retry = false;
            while !enc_stop.load(Ordering::Relaxed) {
                #[cfg(target_os = "macos")]
                if enc_out.max_capacity() - enc_out.capacity() >= 2 {
                    if enc_out.is_closed() {
                        enc_stop.store(true, Ordering::Relaxed);
                        break;
                    }
                    let wait = Instant::now();
                    std::thread::sleep(Duration::from_millis(2));
                    encoder.record_queue_wait(wait.elapsed());
                    continue;
                }
                let fresh = {
                    let mut guard = slot.frame.lock().unwrap();
                    while guard.is_none() && !enc_stop.load(Ordering::Relaxed) {
                        // Re-encode the last desktop on a preset change even if DXGI is idle.
                        if previous.is_some() && applied != *enc_settings.read().unwrap() {
                            break;
                        }
                        let (g, _) = slot
                            .cond
                            .wait_timeout(guard, Duration::from_millis(100))
                            .unwrap();
                        guard = g;
                        if retry {
                            break;
                        }
                    }
                    guard.take()
                };

                if enc_stop.load(Ordering::Relaxed) {
                    break;
                }
                let settings = *enc_settings.read().unwrap();
                let changed = applied != settings;
                if changed {
                    encoder.request_keyframe();
                    applied = settings;
                }
                if let Some(raw) = fresh {
                    let duplicate = settings.bitrate_kbps.is_some() && !changed && !retry
                        && match (previous.as_ref(), &raw) {
                            (Some(SessionFrame::Pixels(old)), SessionFrame::Pixels(new)) => {
                                old.width == new.width && old.height == new.height
                                    && old.format == new.format && old.data == new.data
                            }
                            _ => false,
                        };
                    if let Some(old) = previous.replace(raw) {
                        old.recycle(&mut slot.recycle.lock().unwrap());
                    }
                    if duplicate {
                        continue;
                    }
                }
                let Some(raw) = previous.as_ref() else { continue };
                retry = false;
                #[cfg(target_os = "macos")]
                {
                    encoder.captures_since_log += slot.captured.swap(0, Ordering::Relaxed);
                }
                let encode_res = match raw {
                    SessionFrame::Pixels(pixels) => encoder.encode_frame(pixels, settings),
                    #[cfg(target_os = "macos")]
                    SessionFrame::Surface(surface) => {
                        let result = encoder.encode_surface(surface, settings);
                        if result.is_err() {
                            slot.disable_nv12.store(true, Ordering::Relaxed);
                            encoder.request_keyframe();
                        }
                        result
                    }
                };
                match encode_res {
                    Ok(Some(frame)) => {
                        enc_w.store(frame.screen_width, Ordering::Relaxed);
                        enc_h.store(frame.screen_height, Ordering::Relaxed);

                        if last_stats_sent.elapsed() >= Duration::from_secs(1) {
                            last_stats_sent = Instant::now();
                            let stats_txt = serde_json::to_string(&HostMessage::EncoderStats {
                                encoder: frame.encoder_name,
                                capture_ms: frame.capture_ms,
                                encode_ms: frame.encode_ms,
                                width: frame.encoded_width,
                                height: frame.encoded_height,
                                fps: settings.fps as u16,
                            })
                            .unwrap_or_default();
                            let _ = enc_out.try_send(SessionMessage::Text(stats_txt));
                        }

                        match enc_out.try_send(SessionMessage::Binary(frame.wire_bytes)) {
                            Ok(()) => {}
                            Err(mpsc::error::TrySendError::Full(_)) => {
                                debug!("Dropping encoded frame due to network backpressure");
                                retry = true;
                                encoder.request_keyframe();
                            }
                            Err(mpsc::error::TrySendError::Closed(_)) => {
                                enc_stop.store(true, Ordering::Relaxed);
                                break;
                            }
                        }
                    }
                    Ok(None) => retry = matches!(raw, SessionFrame::Pixels(_)),
                    Err(err) => {
                        warn!("Frame encode failed: {err}");
                    }
                }
            }
        });
    }

    // Stage C: Host clipboard watcher -> pushes changes to viewer (loop-protected)
    {
        let clip_stop = stop_flag.clone();
        let clip_last = last_clipboard.clone();
        let clip_out = outgoing.clone();
        std::thread::spawn(move || {
            while !clip_stop.load(Ordering::Relaxed) {
                std::thread::sleep(Duration::from_millis(500));
                if clip_stop.load(Ordering::Relaxed) {
                    break;
                }
                if let Some(text) = clipboard::get_clipboard_text() {
                    let mut last = clip_last.lock().unwrap();
                    if *last != text {
                        *last = text.clone();
                        drop(last);
                        let msg = serde_json::to_string(&HostMessage::ClipboardText { text })
                            .unwrap_or_default();
                        if clip_out.try_send(SessionMessage::Text(msg)).is_err() {
                            // Channel full or closed; ignore transient backpressure
                        }
                    }
                }
            }
        });
    }

    // Stage D: Host system audio loopback capture (Windows WASAPI)
    audio::spawn_audio_capture(stop_flag.clone(), audio_enabled.clone(), outgoing.clone());

    // Stage E: Notify viewer whenever host local-mouse priority state toggles
    {
        let st_stop = stop_flag.clone();
        let st_worker = input_worker.clone();
        let st_out = outgoing.clone();
        tokio::spawn(async move {
            let mut last_override = false;
            while !st_stop.load(Ordering::Relaxed) {
                tokio::time::sleep(Duration::from_millis(200)).await;
                let cur = st_worker.is_local_override();
                if cur != last_override {
                    last_override = cur;
                    let txt = serde_json::to_string(&HostMessage::InputState {
                        local_override: cur,
                    })
                    .unwrap_or_default();
                    if st_out.try_send(SessionMessage::Text(txt)).is_err() {
                        break;
                    }
                }
            }
        });
    }

    // 3. Process incoming viewer control messages & file transfers.
    let mut active_files: HashMap<String, (File, PathBuf)> = HashMap::new();
    #[cfg(any(target_os = "windows", target_os = "macos"))]
    let taskbar = {
        let worker = start_taskbar(outgoing.clone(), auth_provider.clone(), input_worker.clone());
        // Send the first snapshot immediately after authentication. Older
        // clients only requested this once, so a delayed or dropped request
        // otherwise left the mobile dock permanently empty.
        let _ = worker.try_send(None);
        Some(worker)
    };
    let session_input = input_worker.session();
    loop {
        let msg = tokio::select! {
            _ = outgoing.closed() => break,
            next = incoming.recv() => match next {
                Some(msg) => msg,
                None => break,
            },
        };
        match msg {
            SessionMessage::Text(txt) => match serde_json::from_str::<ViewerMessage>(&txt) {
                Ok(ViewerMessage::ListWindows) => {
                    #[cfg(any(target_os = "windows", target_os = "macos"))]
                    {
                        if let Some(worker) = &taskbar {
                            let _ = worker.try_send(None);
                        }
                    }
                }
                Ok(ViewerMessage::ActivateWindow { id }) => {
                    #[cfg(any(target_os = "windows", target_os = "macos"))]
                    if let Some(worker) = &taskbar {
                        let _ = worker.try_send(Some(id));
                    }
                    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
                    let _ = id;
                }
                Ok(ViewerMessage::Input { event }) => {
                    let w = screen_w.load(Ordering::Relaxed);
                    let h = screen_h.load(Ordering::Relaxed);
                    session_input.send(event, w, h);
                }
                Ok(ViewerMessage::ReleaseInputs) => session_input.release_all(),
                Ok(ViewerMessage::StreamConfig {
                    fps,
                    quality,
                    max_width,
                    prefer_h264,
                    bitrate_kbps,
                    local_cursor,
                }) => {
                    let mut s = stream_settings.write().unwrap();
                    s.local_cursor = local_cursor;
                    s.bitrate_kbps = bitrate_kbps;
                    s.fps = fps.clamp(1, 30);
                    s.quality = quality.clamp(20, 95);
                    s.max_width = max_width.clamp(640, 3840);
                    if let Some(h264) = prefer_h264 {
                        s.prefer_h264 = h264;
                    }
                    #[cfg(all(target_os = "macos", debug_assertions))]
                    eprintln!("[Viewer] {:?}", *s);
                    #[cfg(target_os = "macos")]
                    let _ = config_ready.try_send(());
                }
                Ok(ViewerMessage::ClipboardText { text }) => {
                    let should_apply = {
                        let mut last = last_clipboard.lock().unwrap();
                        if *last != text {
                            *last = text.clone();
                            true
                        } else {
                            false
                        }
                    };
                    if should_apply {
                        tokio::task::spawn_blocking(move || {
                            if let Err(err) = clipboard::set_clipboard_text(&text) {
                                debug!("Failed to write host clipboard: {err}");
                            }
                        });
                    }
                }
                Ok(ViewerMessage::AudioControl { enabled }) => {
                    audio_enabled.store(enabled, Ordering::Relaxed);
                }
                Ok(ViewerMessage::FileStart {
                    transfer_id,
                    name,
                    size,
                }) => match create_receive_file(&name) {
                    Ok((file, path)) => {
                        info!("Receiving file '{}' ({size} bytes) -> {}", name, path.display());
                        active_files.insert(transfer_id, (file, path));
                    }
                    Err(err) => {
                        let _ = send_host_msg(
                            &outgoing,
                            &HostMessage::FileAck {
                                transfer_id,
                                ok: false,
                                message: format!("创建文件失败: {err}"),
                                saved_path: None,
                            },
                        )
                        .await;
                    }
                },
                Ok(ViewerMessage::FileEnd { transfer_id }) => {
                    if let Some((mut file, path)) = active_files.remove(&transfer_id) {
                        let res = file.flush();
                        let saved = path.display().to_string();
                        info!("File transfer completed: {saved}");
                        let _ = send_host_msg(
                            &outgoing,
                            &HostMessage::FileAck {
                                transfer_id,
                                ok: res.is_ok(),
                                message: if res.is_ok() {
                                    "文件已保存到被控端".into()
                                } else {
                                    "文件写入失败".into()
                                },
                                saved_path: Some(saved),
                            },
                        )
                        .await;
                    }
                }
                Ok(ViewerMessage::Ping { ts }) => {
                    let _ = send_host_msg(&outgoing, &HostMessage::Pong { ts }).await;
                }
                Ok(ViewerMessage::Auth { .. })
                | Ok(ViewerMessage::TrustedConnect)
                | Ok(ViewerMessage::RequestControl { .. }) => {}
                Err(err) => {
                    debug!("Ignored malformed viewer message: {err}");
                }
            },
            SessionMessage::Binary(bin) => {
                if let Some((transfer_id, chunk)) = decode_file_chunk(&bin) {
                    if let Some((file, _)) = active_files.get_mut(transfer_id) {
                        if let Err(err) = file.write_all(chunk) {
                            warn!("File chunk write error ({transfer_id}): {err}");
                        }
                    }
                }
            }
            SessionMessage::Close => break,
        }
    }

    stop_flag.store(true, Ordering::Relaxed);
    latest_slot.cond.notify_all();
    info!("Remote host session ended");
}

async fn send_host_msg(
    outgoing: &mpsc::Sender<SessionMessage>,
    msg: &HostMessage,
) -> Result<(), mpsc::error::SendError<SessionMessage>> {
    let txt = serde_json::to_string(msg).unwrap_or_default();
    outgoing.send(SessionMessage::Text(txt)).await
}

#[cfg(any(target_os = "windows", target_os = "macos"))]
fn start_taskbar(
    outgoing: mpsc::Sender<SessionMessage>,
    auth: Arc<dyn Fn() -> HostAuthConfig + Send + Sync>,
    input: InputWorker,
) -> mpsc::Sender<Option<u32>> {
    let (tx, mut rx) = mpsc::channel::<Option<u32>>(4);
    std::thread::spawn(move || {
        let mut bar = crate::taskbar::Taskbar::default();
        while let Some(request) = rx.blocking_recv() {
            if rx.is_closed() || outgoing.is_closed() || !auth().allow_control {
                break;
            }
            #[cfg(target_os = "macos")]
            let notice = bar.check_access();
            let error = request.and_then(|id| {
                if input.is_local_override() {
                    Some("电脑端正在操作，请稍后再试")
                } else {
                    bar.toggle(id).err()
                }
            });
            #[cfg(target_os = "macos")]
            let error = error.or(notice);
            if let Some(message) = error {
                let msg = HostMessage::WindowSwitchFailed {
                    message: message.into(),
                };
                let _ = outgoing
                    .blocking_send(SessionMessage::Text(serde_json::to_string(&msg).unwrap()));
            }
            let windows = bar.refresh();
            if rx.is_closed() || !auth().allow_control {
                break;
            }
            let msg = HostMessage::WindowList {
                windows,
                hide_on_repeat: cfg!(target_os = "macos"),
            };
            if outgoing
                .blocking_send(SessionMessage::Text(serde_json::to_string(&msg).unwrap()))
                .is_err()
            {
                break;
            }
        }
    });
    tx
}

fn create_receive_file(raw_name: &str) -> std::io::Result<(File, PathBuf)> {
    let safe_name = Path::new(raw_name)
        .file_name()
        .and_then(|s| s.to_str())
        .filter(|s| !s.trim().is_empty())
        .unwrap_or("received_file");

    let base_dir = dirs::desktop_dir()
        .or_else(dirs::download_dir)
        .unwrap_or_else(|| PathBuf::from("."))
        .join("RemoteDesk-Files");
    fs::create_dir_all(&base_dir)?;

    let mut candidate = base_dir.join(safe_name);
    if candidate.exists() {
        let stem = Path::new(safe_name)
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("file");
        let ext = Path::new(safe_name)
            .extension()
            .and_then(|s| s.to_str())
            .unwrap_or("");
        for i in 1..1000u32 {
            let renamed = if ext.is_empty() {
                format!("{stem} ({i})")
            } else {
                format!("{stem} ({i}).{ext}")
            };
            let next = base_dir.join(renamed);
            if !next.exists() {
                candidate = next;
                break;
            }
        }
    }

    let file = File::create(&candidate)?;
    Ok((file, candidate))
}
