mod store;

use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        Path, Query, State,
    },
    http::{header::AUTHORIZATION, HeaderMap, StatusCode},
    response::IntoResponse,
    routing::{delete, get, post},
    Json, Router,
};
use clap::Parser;
use futures_util::{SinkExt, StreamExt};
use protocol::{HostMessage, RelaySignal};
use serde::{Deserialize, Serialize};
use std::{collections::HashMap, net::SocketAddr, path::PathBuf, sync::Arc, time::Duration};
use store::{random_hex, unix_now, PersistentStore, TokenClaims, UserRecord};
use tokio::sync::{mpsc, oneshot, RwLock};
use tower_http::cors::CorsLayer;
use tracing::{info, warn};
use uuid::Uuid;

#[derive(Parser, Debug)]
#[command(name = "remote-server", about = "Public relay & account server for RemoteDesk")]
struct Args {
    /// Address and port to bind, e.g. 0.0.0.0:9000
    #[arg(long, default_value = "0.0.0.0:9000")]
    listen: String,

    /// Optional shared access key required for hosts, viewers, and account endpoints
    #[arg(long)]
    server_key: Option<String>,

    /// Directory to store persistent account & device bindings (defaults to ./data next to executable)
    #[arg(long)]
    data_dir: Option<PathBuf>,

    /// Disable new user registration (set to false once your own accounts are created)
    #[arg(long, default_value_t = true)]
    allow_register: bool,
}

struct RegisteredHost {
    signal_tx: mpsc::UnboundedSender<RelaySignal>,
    conn_id: Uuid,
}

struct PendingTicket {
    target_device_id: String,
    owner_user_id: String,
    expires_at: u64,
}

struct AppState {
    server_key: Option<String>,
    allow_register: bool,
    store: RwLock<PersistentStore>,
    hosts: RwLock<HashMap<String, RegisteredHost>>,
    pending_sessions: RwLock<HashMap<String, oneshot::Sender<WebSocket>>>,
    pending_tickets: RwLock<HashMap<String, PendingTicket>>,
}

impl AppState {
    fn check_key(&self, provided: Option<&str>) -> bool {
        match &self.server_key {
            None => true,
            Some(expected) if expected.is_empty() => true,
            Some(expected) => provided == Some(expected.as_str()),
        }
    }

    async fn auth_from_headers(&self, headers: &HeaderMap) -> Option<TokenClaims> {
        let raw = headers.get(AUTHORIZATION)?.to_str().ok()?;
        let token = raw.strip_prefix("Bearer ")?.trim();
        let store = self.store.read().await;
        store.verify_token(token)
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
    ticket: Option<String>,
}

#[derive(Deserialize)]
struct AuthRequest {
    username: String,
    password: String,
    server_key: Option<String>,
}

#[derive(Serialize)]
struct UserDto {
    id: String,
    username: String,
    is_admin: bool,
}

impl From<&UserRecord> for UserDto {
    fn from(u: &UserRecord) -> Self {
        Self {
            id: u.id.clone(),
            username: u.username.clone(),
            is_admin: u.is_admin,
        }
    }
}

#[derive(Serialize)]
struct AuthResponse {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    token: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    user: Option<UserDto>,
    #[serde(skip_serializing_if = "Option::is_none")]
    message: Option<String>,
}

#[derive(Serialize)]
struct DeviceDto {
    device_id: String,
    device_name: String,
    alias: Option<String>,
    os: String,
    online: bool,
    last_seen_at: u64,
}

#[derive(Serialize)]
struct DevicesResponse {
    ok: bool,
    devices: Vec<DeviceDto>,
}

#[derive(Deserialize)]
struct AliasRequest {
    alias: Option<String>,
}

#[derive(Deserialize)]
struct UnbindSelfRequest {
    device_id: String,
    device_secret: String,
    server_key: Option<String>,
}

#[derive(Serialize)]
struct TicketResponse {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    ticket: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    message: Option<String>,
}

#[derive(Serialize)]
struct SimpleResponse {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    message: Option<String>,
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
    let data_dir = args.data_dir.unwrap_or_else(|| {
        std::env::current_exe()
            .ok()
            .and_then(|p| p.parent().map(|d| d.join("data")))
            .unwrap_or_else(|| PathBuf::from("./data"))
    });
    let persistent_store = PersistentStore::load_or_create(&data_dir);
    info!("Persistent store ready at {}", data_dir.display());

    let state = Arc::new(AppState {
        server_key: args.server_key.filter(|k| !k.trim().is_empty()),
        allow_register: args.allow_register,
        store: RwLock::new(persistent_store),
        hosts: RwLock::new(HashMap::new()),
        pending_sessions: RwLock::new(HashMap::new()),
        pending_tickets: RwLock::new(HashMap::new()),
    });

    let app = Router::new()
        .route("/health", get(health_handler))
        .route("/api/auth/register", post(register_handler))
        .route("/api/auth/login", post(login_handler))
        .route("/api/auth/me", get(me_handler))
        .route("/api/devices", get(list_devices_handler))
        .route("/api/devices/unbind-self", post(unbind_self_handler))
        .route("/api/devices/:device_id/alias", post(set_alias_handler))
        .route("/api/devices/:device_id/ticket", post(create_ticket_handler))
        .route("/api/devices/:device_id", delete(unbind_device_handler))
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

async fn register_handler(
    State(state): State<Arc<AppState>>,
    Json(req): Json<AuthRequest>,
) -> (StatusCode, Json<AuthResponse>) {
    if !state.allow_register {
        return (
            StatusCode::FORBIDDEN,
            Json(AuthResponse {
                ok: false,
                token: None,
                user: None,
                message: Some("服务端已关闭新用户注册".into()),
            }),
        );
    }
    if !state.check_key(req.server_key.as_deref()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(AuthResponse {
                ok: false,
                token: None,
                user: None,
                message: Some("服务端密钥错误，无法注册".into()),
            }),
        );
    }

    let mut store = state.store.write().await;
    match store.register_user(&req.username, &req.password) {
        Ok(user) => {
            let token = store.issue_token(&user);
            info!("User registered: {}", user.username);
            (
                StatusCode::OK,
                Json(AuthResponse {
                    ok: true,
                    token: Some(token),
                    user: Some(UserDto::from(&user)),
                    message: None,
                }),
            )
        }
        Err(msg) => (
            StatusCode::BAD_REQUEST,
            Json(AuthResponse {
                ok: false,
                token: None,
                user: None,
                message: Some(msg),
            }),
        ),
    }
}

async fn login_handler(
    State(state): State<Arc<AppState>>,
    Json(req): Json<AuthRequest>,
) -> (StatusCode, Json<AuthResponse>) {
    if !state.check_key(req.server_key.as_deref()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(AuthResponse {
                ok: false,
                token: None,
                user: None,
                message: Some("服务端密钥错误".into()),
            }),
        );
    }

    let store = state.store.read().await;
    match store.authenticate_user(&req.username, &req.password) {
        Ok(user) => {
            let token = store.issue_token(&user);
            info!("User logged in: {}", user.username);
            (
                StatusCode::OK,
                Json(AuthResponse {
                    ok: true,
                    token: Some(token),
                    user: Some(UserDto::from(&user)),
                    message: None,
                }),
            )
        }
        Err(msg) => (
            StatusCode::UNAUTHORIZED,
            Json(AuthResponse {
                ok: false,
                token: None,
                user: None,
                message: Some(msg),
            }),
        ),
    }
}

async fn me_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> (StatusCode, Json<AuthResponse>) {
    let Some(claims) = state.auth_from_headers(&headers).await else {
        return (
            StatusCode::UNAUTHORIZED,
            Json(AuthResponse {
                ok: false,
                token: None,
                user: None,
                message: Some("登录已过期，请重新登录".into()),
            }),
        );
    };
    (
        StatusCode::OK,
        Json(AuthResponse {
            ok: true,
            token: None,
            user: Some(UserDto {
                id: claims.sub,
                username: claims.username,
                is_admin: claims.is_admin,
            }),
            message: None,
        }),
    )
}

async fn list_devices_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> (StatusCode, Json<DevicesResponse>) {
    let Some(claims) = state.auth_from_headers(&headers).await else {
        return (
            StatusCode::UNAUTHORIZED,
            Json(DevicesResponse {
                ok: false,
                devices: Vec::new(),
            }),
        );
    };

    let records = {
        let store = state.store.read().await;
        store.devices_for_user(&claims.sub)
    };
    let hosts = state.hosts.read().await;
    let mut devices: Vec<DeviceDto> = records
        .into_iter()
        .map(|d| DeviceDto {
            online: hosts.contains_key(&d.device_id),
            device_id: d.device_id,
            device_name: d.device_name,
            alias: d.alias,
            os: d.os,
            last_seen_at: d.last_seen_at,
        })
        .collect();
    // Online devices first, then by last_seen_at desc
    devices.sort_by(|a, b| b.online.cmp(&a.online).then(b.last_seen_at.cmp(&a.last_seen_at)));

    (
        StatusCode::OK,
        Json(DevicesResponse { ok: true, devices }),
    )
}

async fn set_alias_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Path(device_id): Path<String>,
    Json(req): Json<AliasRequest>,
) -> (StatusCode, Json<SimpleResponse>) {
    let Some(claims) = state.auth_from_headers(&headers).await else {
        return (
            StatusCode::UNAUTHORIZED,
            Json(SimpleResponse {
                ok: false,
                message: Some("未登录".into()),
            }),
        );
    };
    let ok = state
        .store
        .write()
        .await
        .set_device_alias(&device_id, &claims.sub, req.alias);
    if ok {
        (
            StatusCode::OK,
            Json(SimpleResponse {
                ok: true,
                message: None,
            }),
        )
    } else {
        (
            StatusCode::NOT_FOUND,
            Json(SimpleResponse {
                ok: false,
                message: Some("设备不存在或无权操作".into()),
            }),
        )
    }
}

async fn unbind_device_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Path(device_id): Path<String>,
) -> (StatusCode, Json<SimpleResponse>) {
    let Some(claims) = state.auth_from_headers(&headers).await else {
        return (
            StatusCode::UNAUTHORIZED,
            Json(SimpleResponse {
                ok: false,
                message: Some("未登录".into()),
            }),
        );
    };
    let ok = state
        .store
        .write()
        .await
        .unbind_device(&device_id, &claims.sub);
    if ok {
        info!("Device unbound by owner {}: id={}", claims.username, device_id);
        (
            StatusCode::OK,
            Json(SimpleResponse {
                ok: true,
                message: None,
            }),
        )
    } else {
        (
            StatusCode::NOT_FOUND,
            Json(SimpleResponse {
                ok: false,
                message: Some("设备不存在或无权操作".into()),
            }),
        )
    }
}

async fn unbind_self_handler(
    State(state): State<Arc<AppState>>,
    Json(req): Json<UnbindSelfRequest>,
) -> (StatusCode, Json<SimpleResponse>) {
    if !state.check_key(req.server_key.as_deref()) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(SimpleResponse {
                ok: false,
                message: Some("Invalid server key".into()),
            }),
        );
    }
    let ok = state
        .store
        .write()
        .await
        .unbind_self_by_secret(&req.device_id, &req.device_secret);
    if ok {
        info!("Device unbound self on sign-out: id={}", req.device_id);
    }
    (
        StatusCode::OK,
        Json(SimpleResponse {
            ok,
            message: None,
        }),
    )
}

async fn create_ticket_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Path(device_id): Path<String>,
) -> (StatusCode, Json<TicketResponse>) {
    let Some(claims) = state.auth_from_headers(&headers).await else {
        return (
            StatusCode::UNAUTHORIZED,
            Json(TicketResponse {
                ok: false,
                ticket: None,
                message: Some("登录已过期，请重新登录".into()),
            }),
        );
    };

    let clean_id = device_id.replace(' ', "");
    let is_owner = {
        let store = state.store.read().await;
        store.is_device_owned_by(&clean_id, &claims.sub)
    };
    if !is_owner {
        return (
            StatusCode::FORBIDDEN,
            Json(TicketResponse {
                ok: false,
                ticket: None,
                message: Some("该设备未绑定到当前账号".into()),
            }),
        );
    }

    let is_online = state.hosts.read().await.contains_key(&clean_id);
    if !is_online {
        return (
            StatusCode::BAD_REQUEST,
            Json(TicketResponse {
                ok: false,
                ticket: None,
                message: Some("目标设备当前离线".into()),
            }),
        );
    }

    let ticket = random_hex(24);
    let now = unix_now();
    {
        let mut tickets = state.pending_tickets.write().await;
        tickets.retain(|_, t| t.expires_at >= now);
        tickets.insert(
            ticket.clone(),
            PendingTicket {
                target_device_id: clean_id,
                owner_user_id: claims.sub,
                expires_at: now + 30,
            },
        );
    }

    (
        StatusCode::OK,
        Json(TicketResponse {
            ok: true,
            ticket: Some(ticket),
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
    let first = match tokio::time::timeout(Duration::from_secs(10), socket.next()).await {
        Ok(Some(Ok(Message::Text(txt)))) => serde_json::from_str::<RelaySignal>(&txt).ok(),
        _ => None,
    };

    let (requested_id, device_name, os, server_key, device_secret, auth_token) = match first {
        Some(RelaySignal::RegisterHost {
            device_id,
            device_name,
            os,
            server_key,
            device_secret,
            auth_token,
        }) => (device_id, device_name, os, server_key, device_secret, auth_token),
        _ => {
            let _ = send_signal(
                &mut socket,
                &RelaySignal::RegisterResult {
                    ok: false,
                    message: "Expected RegisterHost handshake".into(),
                    assigned_device_id: None,
                    bound_username: None,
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
                assigned_device_id: None,
                bound_username: None,
            },
        )
        .await;
        return;
    }

    // Verify optional account token and authenticate/register device_secret (anti-spoofing).
    let (device_id, assigned_device_id, bound_username) = {
        let mut store = state.store.write().await;
        let owner_user_id = auth_token
            .as_deref()
            .map(str::trim)
            .filter(|t| !t.is_empty())
            .and_then(|t| store.verify_token(t))
            .map(|c| c.sub);

        match store.register_or_verify_device(
            &requested_id,
            device_secret.as_deref(),
            &device_name,
            &os,
            owner_user_id,
        ) {
            Ok(res) => res,
            Err(err) => {
                let _ = send_signal(
                    &mut socket,
                    &RelaySignal::RegisterResult {
                        ok: false,
                        message: err,
                        assigned_device_id: None,
                        bound_username: None,
                    },
                )
                .await;
                return;
            }
        }
    };

    if send_signal(
        &mut socket,
        &RelaySignal::RegisterResult {
            ok: true,
            message: "Registered".into(),
            assigned_device_id,
            bound_username: bound_username.clone(),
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
    info!(
        "Host registered: id={device_id} name={device_name} os={os} owner={}",
        bound_username.as_deref().unwrap_or("none")
    );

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

    // Verify optional single-use owner ticket for passwordless trusted connection.
    let mut trusted_owner = false;
    if let Some(ticket_str) = query.ticket.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        let consumed = state.pending_tickets.write().await.remove(ticket_str);
        let now = unix_now();
        let valid = match consumed {
            Some(t) if t.target_device_id == target_id && t.expires_at >= now => {
                let store = state.store.read().await;
                store.is_device_owned_by(&target_id, &t.owner_user_id)
            }
            _ => false,
        };
        if !valid {
            let _ = send_viewer_error(&mut viewer_ws, "免密授权票据无效或已过期，请重试").await;
            return;
        }
        trusted_owner = true;
    }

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
            trusted_owner,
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

    info!(
        "Relay session bridged: session={session_id} target={target_id} trusted_owner={trusted_owner}"
    );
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

async fn send_signal(socket: &mut WebSocket, sig: &RelaySignal) -> Result<(), ()> {
    let txt = serde_json::to_string(sig).map_err(|_| ())?;
    socket.send(Message::Text(txt)).await.map_err(|_| ())
}

async fn send_viewer_error(socket: &mut WebSocket, msg: &str) -> Result<(), ()> {
    let err = HostMessage::Error {
        message: msg.to_string(),
    };
    let txt = serde_json::to_string(&err).map_err(|_| ())?;
    socket.send(Message::Text(txt)).await.map_err(|_| ())
}
