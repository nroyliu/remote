use crate::state::SharedAppState;
use futures_util::{SinkExt, StreamExt};
use host_core::{run_host_session, SessionMessage};
use protocol::RelaySignal;
use std::{sync::Arc, time::Duration};
use tokio::sync::mpsc;
use tokio_tungstenite::{connect_async, tungstenite::Message};
use tracing::{info, warn};

pub fn spawn_relay_client(state: Arc<SharedAppState>) {
    tokio::spawn(async move {
        relay_loop(state).await;
    });
}

pub fn normalize_ws_base(input: &str) -> String {
    let trimmed = input.trim().trim_end_matches('/');
    if let Some(rest) = trimmed.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = trimmed.strip_prefix("http://") {
        format!("ws://{rest}")
    } else if trimmed.starts_with("ws://") || trimmed.starts_with("wss://") {
        trimmed.to_string()
    } else {
        format!("ws://{trimmed}")
    }
}

async fn relay_loop(state: Arc<SharedAppState>) {
    loop {
        let (enabled, url, server_key, device_id, device_secret, account_token) = {
            let cfg = state.config.read().unwrap();
            (
                cfg.relay_enabled,
                cfg.relay_url.clone(),
                cfg.relay_key.clone(),
                cfg.device_id.clone(),
                cfg.device_secret.clone(),
                cfg.account_token.clone(),
            )
        };

        if !enabled || url.trim().is_empty() {
            state.set_relay_status("disabled");
            state.relay_notify.notified().await;
            continue;
        }

        let ws_base = normalize_ws_base(&url);
        let host_ws_url = format!("{ws_base}/ws/host");
        state.set_relay_status("connecting");

        let connect_fut = connect_async(&host_ws_url);
        let stream_res = tokio::select! {
            res = connect_fut => res,
            _ = state.relay_notify.notified() => continue,
        };

        let (mut ws_stream, _) = match stream_res {
            Ok(pair) => pair,
            Err(err) => {
                warn!("Relay connect failed ({host_ws_url}): {err}");
                state.set_relay_status(format!("error: {err}"));
                tokio::select! {
                    _ = tokio::time::sleep(Duration::from_secs(3)) => {},
                    _ = state.relay_notify.notified() => {},
                }
                continue;
            }
        };

        let reg = RelaySignal::RegisterHost {
            device_id: device_id.clone(),
            device_name: state.device_name.clone(),
            os: state.os.clone(),
            server_key: if server_key.trim().is_empty() {
                None
            } else {
                Some(server_key.clone())
            },
            device_secret: if device_secret.trim().is_empty() {
                None
            } else {
                Some(device_secret.clone())
            },
            auth_token: if account_token.trim().is_empty() {
                None
            } else {
                Some(account_token.clone())
            },
        };
        let reg_txt = serde_json::to_string(&reg).unwrap_or_default();
        if ws_stream.send(Message::Text(reg_txt)).await.is_err() {
            state.set_relay_status("error: failed to send registration");
            tokio::time::sleep(Duration::from_secs(3)).await;
            continue;
        }

        let reg_ok = match tokio::time::timeout(Duration::from_secs(8), ws_stream.next()).await {
            Ok(Some(Ok(Message::Text(txt)))) => match serde_json::from_str::<RelaySignal>(&txt) {
                Ok(RelaySignal::RegisterResult {
                    ok,
                    message,
                    assigned_device_id,
                    bound_username,
                }) => {
                    if ok {
                        if let Some(new_id) = assigned_device_id {
                            info!("Server assigned unique device_id: {new_id}");
                            state.update_assigned_device_id(new_id);
                        }
                        if let Some(owner) = bound_username {
                            info!("Device bound to account: {owner}");
                        }
                        true
                    } else {
                        state.set_relay_status(format!("error: {message}"));
                        false
                    }
                }
                _ => {
                    state.set_relay_status("error: invalid server response");
                    false
                }
            },
            _ => {
                state.set_relay_status("error: registration timeout");
                false
            }
        };

        if !reg_ok {
            tokio::select! {
                _ = tokio::time::sleep(Duration::from_secs(3)) => {},
                _ = state.relay_notify.notified() => {},
            }
            continue;
        }

        state.set_relay_status("connected");
        info!("Connected to public relay server: {ws_base}");

        let mut heartbeat = tokio::time::interval(Duration::from_secs(20));
        loop {
            tokio::select! {
                _ = state.relay_notify.notified() => {
                    let _ = ws_stream.close(None).await;
                    break;
                }
                _ = heartbeat.tick() => {
                    let hb = serde_json::to_string(&RelaySignal::Heartbeat).unwrap_or_default();
                    if ws_stream.send(Message::Text(hb)).await.is_err() {
                        break;
                    }
                }
                maybe_msg = ws_stream.next() => {
                    match maybe_msg {
                        Some(Ok(Message::Text(txt))) => {
                            if let Ok(RelaySignal::IncomingSession {
                                session_id,
                                trusted_owner,
                            }) = serde_json::from_str::<RelaySignal>(&txt)
                            {
                                let session_url = format!("{ws_base}/ws/session/{session_id}/host");
                                let sess_state = state.clone();
                                tokio::spawn(async move {
                                    handle_relay_session(session_url, sess_state, trusted_owner).await;
                                });
                            }
                        }
                        Some(Ok(Message::Ping(p))) => {
                            let _ = ws_stream.send(Message::Pong(p)).await;
                        }
                        Some(Ok(Message::Close(_))) | None => {
                            break;
                        }
                        Some(Err(err)) => {
                            warn!("Relay signal stream error: {err}");
                            break;
                        }
                        _ => {}
                    }
                }
            }
        }

        tokio::select! {
            _ = tokio::time::sleep(Duration::from_secs(2)) => {},
            _ = state.relay_notify.notified() => {},
        }
    }
}

async fn handle_relay_session(
    session_url: String,
    state: Arc<SharedAppState>,
    trusted_owner: bool,
) {
    let (ws_stream, _) = match connect_async(&session_url).await {
        Ok(pair) => pair,
        Err(err) => {
            warn!("Failed to join relay session ({session_url}): {err}");
            return;
        }
    };

    let (mut ws_tx, mut ws_rx) = ws_stream.split();
    let (in_tx, in_rx) = mpsc::channel::<SessionMessage>(64);
    let (out_tx, mut out_rx) = mpsc::channel::<SessionMessage>(8);

    let mut send_task = tokio::spawn(async move {
        while let Some(msg) = out_rx.recv().await {
            let res = match msg {
                SessionMessage::Text(t) => ws_tx.send(Message::Text(t)).await,
                SessionMessage::Binary(b) => ws_tx.send(Message::Binary(b)).await,
                SessionMessage::Close => {
                    let _ = ws_tx.send(Message::Close(None)).await;
                    break;
                }
            };
            if res.is_err() {
                break;
            }
        }
    });

    let recv_task = tokio::spawn(async move {
        while let Some(Ok(msg)) = ws_rx.next().await {
            let mapped = match msg {
                Message::Text(t) => Some(SessionMessage::Text(t)),
                Message::Binary(b) => Some(SessionMessage::Binary(b)),
                Message::Close(_) => {
                    let _ = in_tx.send(SessionMessage::Close).await;
                    break;
                }
                _ => None,
            };
            if let Some(m) = mapped {
                if in_tx.send(m).await.is_err() {
                    break;
                }
            }
        }
        let _ = in_tx.send(SessionMessage::Close).await;
    });

    let auth_state = state.clone();
    let auth_provider = Arc::new(move || auth_state.auth_config());
    let approval_handler = state.approval_handler();
    run_host_session(
        in_rx,
        out_tx,
        auth_provider,
        approval_handler,
        if trusted_owner {
            "同账号免密连接".to_string()
        } else {
            "公网远程".to_string()
        },
        state.input_worker.clone(),
        trusted_owner,
    )
    .await;

    if tokio::time::timeout(Duration::from_secs(1), &mut send_task)
        .await
        .is_err()
    {
        send_task.abort();
    }
    recv_task.abort();
}
