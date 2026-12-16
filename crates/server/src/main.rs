use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        Path, Query, State,
    },
    http::StatusCode,
    response::IntoResponse,
    routing::get,
    Json, Router,
};
use clap::Parser;
use futures_util::{SinkExt, StreamExt};
use protocol::{HostMessage, RelaySignal};
use serde::{Deserialize, Serialize};
use std::{collections::HashMap, net::SocketAddr, sync::Arc, time::Duration};
use tokio::sync::{mpsc, oneshot, RwLock};
use tower_http::cors::CorsLayer;
use tracing::{info, warn};
use uuid::Uuid;

#[derive(Parser, Debug)]
#[command(name = "remote-server", about = "Public relay & signaling server for Remote Desktop")]
struct Args {
    /// Address and port to bind, e.g. 0.0.0.0:9000
    #[arg(long, default_value = "0.0.0.0:9000")]
    listen: String,

    /// Optional shared access key required for hosts and viewers
    #[arg(long)]
    server_key: Option<String>,
}

struct RegisteredHost {
    signal_tx: mpsc::UnboundedSender<RelaySignal>,
    conn_id: Uuid,
}

struct AppState {
    server_key: Option<String>,
    hosts: RwLock<HashMap<String, RegisteredHost>>,
    pending_sessions: RwLock<HashMap<String, oneshot::Sender<WebSocket>>>,
}

impl AppState {
    fn check_key(&self, provided: Option<&str>) -> bool {
        match &self.server_key {
            None => true,
            Some(expected) if expected.is_empty() => true,
            Some(expected) => provided == Some(expected.as_str()),
        }
    }
}

#[derive(Deserialize)]
struct HealthQuery {
    server_key: Option<String>,
    check: Option<u8>,
}

#[derive(Serialize)]
struct HealthResponse {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    online_hosts: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    requires_key: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    message: Option<String>,
}

#[derive(Deserialize)]
struct ViewerQuery {
    target: String,
    server_key: Option<String>,
}

#[tokio::main]
async fn main() {
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| "remote_server=info".into()),
        )
        .init();

    let args = Args::parse();
    let state = Arc::new(AppState {
        server_key: args.server_key.filter(|k| !k.trim().is_empty()),
        hosts: RwLock::new(HashMap::new()),
        pending_sessions: RwLock::new(HashMap::new()),
    });

    let app = Router::new()
        .route("/health", get(health_handler))
        .route("/ws/host", get(host_signal_ws))
        .route("/ws/viewer", get(viewer_connect_ws))
        .route("/ws/session/:session_id/host", get(host_session_ws))
        .layer(CorsLayer::permissive())
        .with_state(state);

    let addr: SocketAddr = args.listen.parse().expect("invalid --listen address");
    info!("Remote relay server listening on http://{addr}");
    let listener = tokio::net::TcpListener::bind(addr)
        .await
        .expect("failed to bind listen address");
    axum::serve(listener, app).await.expect("server error");
}

async fn health_handler(
    State(state): State<Arc<AppState>>,
    Query(query): Query<HealthQuery>,
) -> (StatusCode, Json<HealthResponse>) {
    let wants_check = query.check == Some(1) || query.server_key.is_some();
    if !wants_check {
        // Minimal unauthenticated liveness response for Docker / load-balancer healthchecks.
        return (
            StatusCode::OK,
            Json(HealthResponse {
                ok: true,
                online_hosts: None,
                requires_key: None,
                message: None,
            }),
        );
    }

    if !state.check_key(query.server_key.as_deref()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(HealthResponse {
                ok: false,
                online_hosts: None,
                requires_key: Some(true),
                message: Some("Invalid server key".into()),
            }),
        );
    }

    let online_hosts = state.hosts.read().await.len();
    (
        StatusCode::OK,
        Json(HealthResponse {
            ok: true,
            online_hosts: Some(online_hosts),
            requires_key: Some(state.server_key.is_some()),
            message: None,
        }),
    )
}

async fn host_signal_ws(
    ws: WebSocketUpgrade,
    State(state): State<Arc<AppState>>,
) -> impl IntoResponse {
    ws.on_upgrade(move |socket| handle_host_signal(socket, state))
}

async fn handle_host_signal(mut socket: WebSocket, state: Arc<AppState>) {
    // Expect first message to be RegisterHost.
    let first = match tokio::time::timeout(Duration::from_secs(10), socket.next()).await {
        Ok(Some(Ok(Message::Text(txt)))) => serde_json::from_str::<RelaySignal>(&txt).ok(),
        _ => None,
    };

    let (device_id, device_name, os, server_key) = match first {
        Some(RelaySignal::RegisterHost {
            device_id,
            device_name,
            os,
            server_key,
        }) => (device_id, device_name, os, server_key),
        _ => {
            let _ = send_signal(
                &mut socket,
                &RelaySignal::RegisterResult {
                    ok: false,
                    message: "Expected RegisterHost handshake".into(),
                },
            )
            .await;
            return;
        }
    };

    if !state.check_key(server_key.as_deref()) {
        let _ = send_signal(
            &mut socket,
            &RelaySignal::RegisterResult {
                ok: false,
                message: "Invalid server key".into(),
            },
        )
        .await;
        return;
    }

    if send_signal(
        &mut socket,
        &RelaySignal::RegisterResult {
            ok: true,
            message: "Registered".into(),
        },
    )
    .await
    .is_err()
    {
        return;
    }

    let conn_id = Uuid::new_v4();
    let (signal_tx, mut signal_rx) = mpsc::unbounded_channel::<RelaySignal>();
    {
        let mut hosts = state.hosts.write().await;
        hosts.insert(
            device_id.clone(),
            RegisteredHost {
                signal_tx,
                conn_id,
            },
        );
    }
    info!("Host registered: id={device_id} name={device_name} os={os}");

    let (mut ws_tx, mut ws_rx) = socket.split();
    let send_task = tokio::spawn(async move {
        while let Some(sig) = signal_rx.recv().await {
            if let Ok(txt) = serde_json::to_string(&sig) {
                if ws_tx.send(Message::Text(txt)).await.is_err() {
                    break;
                }
            }
        }
    });

    while let Some(Ok(msg)) = ws_rx.next().await {
        match msg {
            Message::Close(_) => break,
            Message::Text(_) | Message::Ping(_) | Message::Pong(_) => {}
            Message::Binary(_) => {}
        }
    }

    send_task.abort();
    {
        let mut hosts = state.hosts.write().await;
        if let Some(entry) = hosts.get(&device_id) {
            if entry.conn_id == conn_id {
                hosts.remove(&device_id);
            }
        }
    }
    info!("Host disconnected: id={device_id}");
}

async fn viewer_connect_ws(
    ws: WebSocketUpgrade,
    Query(query): Query<ViewerQuery>,
    State(state): State<Arc<AppState>>,
) -> impl IntoResponse {
    ws.on_upgrade(move |socket| handle_viewer_connect(socket, query, state))
}

async fn handle_viewer_connect(mut viewer_ws: WebSocket, query: ViewerQuery, state: Arc<AppState>) {
    if !state.check_key(query.server_key.as_deref()) {
        let _ = send_viewer_error(&mut viewer_ws, "Invalid server key").await;
        return;
    }

    let target_id = query.target.replace(' ', "");
    let host_tx = {
        let hosts = state.hosts.read().await;
        hosts.get(&target_id).map(|h| h.signal_tx.clone())
    };

    let Some(host_tx) = host_tx else {
        let _ = send_viewer_error(&mut viewer_ws, "Target device is offline or not registered").await;
        return;
    };

    let session_id = Uuid::new_v4().to_string();
    let (tx, rx) = oneshot::channel::<WebSocket>();
    {
        let mut pending = state.pending_sessions.write().await;
        pending.insert(session_id.clone(), tx);
    }

    if host_tx
        .send(RelaySignal::IncomingSession {
            session_id: session_id.clone(),
        })
        .is_err()
    {
        state.pending_sessions.write().await.remove(&session_id);
        let _ = send_viewer_error(&mut viewer_ws, "Failed to notify target host").await;
        return;
    }

    let host_ws = match tokio::time::timeout(Duration::from_secs(10), rx).await {
        Ok(Ok(ws)) => ws,
        _ => {
            state.pending_sessions.write().await.remove(&session_id);
            let _ = send_viewer_error(&mut viewer_ws, "Timed out waiting for target host").await;
            return;
        }
    };

    info!("Relay session bridged: session={session_id} target={target_id}");
    bridge_websockets(viewer_ws, host_ws).await;
    info!("Relay session closed: session={session_id}");
}

async fn host_session_ws(
    ws: WebSocketUpgrade,
    Path(session_id): Path<String>,
    State(state): State<Arc<AppState>>,
) -> impl IntoResponse {
    ws.on_upgrade(move |socket| async move {
        let sender = state.pending_sessions.write().await.remove(&session_id);
        if let Some(tx) = sender {
            let _ = tx.send(socket);
        } else {
            warn!("Host connected to unknown or expired session: {session_id}");
        }
    })
}

async fn bridge_websockets(a: WebSocket, b: WebSocket) {
    let (mut a_tx, mut a_rx) = a.split();
    let (mut b_tx, mut b_rx) = b.split();

    let a_to_b = tokio::spawn(async move {
        while let Some(Ok(msg)) = a_rx.next().await {
            match msg {
                Message::Text(t) => {
                    if b_tx.send(Message::Text(t)).await.is_err() {
                        break;
                    }
                }
                Message::Binary(bin) => {
                    if b_tx.send(Message::Binary(bin)).await.is_err() {
                        break;
                    }
                }
                Message::Close(_) => {
                    let _ = b_tx.send(Message::Close(None)).await;
                    break;
                }
                _ => {}
            }
        }
    });

    let b_to_a = tokio::spawn(async move {
        while let Some(Ok(msg)) = b_rx.next().await {
            match msg {
                Message::Text(t) => {
                    if a_tx.send(Message::Text(t)).await.is_err() {
                        break;
                    }
                }
                Message::Binary(bin) => {
                    if a_tx.send(Message::Binary(bin)).await.is_err() {
                        break;
                    }
                }
                Message::Close(_) => {
                    let _ = a_tx.send(Message::Close(None)).await;
                    break;
                }
                _ => {}
            }
        }
    });

    tokio::select! {
        _ = a_to_b => {},
        _ = b_to_a => {},
    }
}

async fn send_signal(socket: &mut WebSocket, sig: &RelaySignal) -> Result<(), axum::Error> {
    let txt = serde_json::to_string(sig).unwrap_or_default();
    socket.send(Message::Text(txt)).await
}

async fn send_viewer_error(socket: &mut WebSocket, msg: &str) -> Result<(), axum::Error> {
    let err = HostMessage::AuthResult {
        ok: false,
        message: msg.to_string(),
        width: 0,
        height: 0,
        device_name: String::new(),
    };
    let txt = serde_json::to_string(&err).unwrap_or_default();
    socket.send(Message::Text(txt)).await?;
    let _ = socket.send(Message::Close(None)).await;
    Ok(())
}
