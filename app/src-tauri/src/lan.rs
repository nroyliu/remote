use crate::state::{unix_now, LanPeerInfo, SharedAppState};
use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        State,
    },
    response::IntoResponse,
    routing::get,
    Json, Router,
};
use futures_util::{SinkExt, StreamExt};
use host_core::{run_host_session, SessionMessage};
use protocol::{LanBeacon, LanDiscoveryPacket, DEFAULT_LAN_WS_PORT, LAN_DISCOVERY_PORT};
use socket2::{Domain, Protocol, Socket, Type};
use std::{
    net::{Ipv4Addr, SocketAddr},
    sync::Arc,
    time::Duration,
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpStream, UdpSocket},
    sync::{mpsc, Semaphore},
};
use tracing::{info, warn};

pub fn spawn_lan_services(state: Arc<SharedAppState>, run_host_listener: bool) {
    if run_host_listener {
        let ws_state = state.clone();
        tokio::spawn(async move {
            start_lan_ws_server(ws_state).await;
        });
    }

    let disc_state = state.clone();
    tokio::spawn(async move {
        start_lan_discovery(disc_state, run_host_listener).await;
    });
}

fn build_local_beacon(state: &SharedAppState) -> LanBeacon {
    let (device_id, allow_control) = {
        let cfg = state.config.read().unwrap();
        (cfg.device_id.clone(), cfg.allow_control)
    };
    let ws_port = *state.lan_port.read().unwrap();
    LanBeacon {
        device_id,
        device_name: state.device_name.clone(),
        os: state.os.clone(),
        ws_port,
        allow_control,
    }
}

async fn start_lan_ws_server(state: Arc<SharedAppState>) {
    let app = Router::new()
        .route("/info", get(info_handler))
        .route("/ws/direct", get(direct_ws_handler))
        .with_state(state.clone());

    let mut listener = None;
    for port in DEFAULT_LAN_WS_PORT..(DEFAULT_LAN_WS_PORT + 20) {
        let addr = SocketAddr::from(([0, 0, 0, 0], port));
        if let Ok(l) = tokio::net::TcpListener::bind(addr).await {
            *state.lan_port.write().unwrap() = port;
            info!("LAN direct host listening on ws://0.0.0.0:{port}/ws/direct");
            listener = Some(l);
            break;
        }
    }

    let Some(listener) = listener else {
        warn!("Failed to bind any LAN WebSocket port");
        return;
    };

    if let Err(err) = axum::serve(listener, app).await {
        warn!("LAN WebSocket server exited: {err}");
    }
}

async fn info_handler(State(state): State<Arc<SharedAppState>>) -> Json<LanBeacon> {
    Json(build_local_beacon(&state))
}

async fn direct_ws_handler(
    ws: WebSocketUpgrade,
    State(state): State<Arc<SharedAppState>>,
) -> impl IntoResponse {
    ws.on_upgrade(move |socket| handle_direct_ws(socket, state))
}

async fn handle_direct_ws(socket: WebSocket, state: Arc<SharedAppState>) {
    let (mut ws_tx, mut ws_rx) = socket.split();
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
        "局域网直连".to_string(),
        state.input_worker.clone(),
        false,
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

async fn start_lan_discovery(state: Arc<SharedAppState>, broadcast_self: bool) {
    let socket = loop {
        match create_reusable_udp_socket(LAN_DISCOVERY_PORT) {
            Ok(socket) => break Arc::new(socket),
            Err(err) => {
                warn!("LAN discovery listener unavailable: {err}");
                tokio::time::sleep(Duration::from_secs(5)).await;
            }
        }
    };

    // Periodic beacon broadcaster (skipped in GUI when background service daemon already owns hosting)
    if broadcast_self {
        let tx_socket = socket.clone();
        let tx_state = state.clone();
        tokio::spawn(async move {
            let broadcast_addr: SocketAddr = format!("255.255.255.255:{LAN_DISCOVERY_PORT}")
                .parse()
                .unwrap();
            loop {
                let pkt = LanDiscoveryPacket::Beacon(build_local_beacon(&tx_state));
                if let Ok(payload) = serde_json::to_vec(&pkt) {
                    let _ = tx_socket.send_to(&payload, broadcast_addr).await;
                }
                tokio::time::sleep(Duration::from_secs(2)).await;
            }
        });
    }

    // Receiver loop (handles both Discover probes and Beacons)
    let mut buf = [0u8; 2048];
    loop {
        match socket.recv_from(&mut buf).await {
            Ok((len, src_addr)) => {
                if let Ok(pkt) = serde_json::from_slice::<LanDiscoveryPacket>(&buf[..len]) {
                    match pkt {
                        LanDiscoveryPacket::Discover => {
                            if broadcast_self {
                                let reply = LanDiscoveryPacket::Beacon(build_local_beacon(&state));
                                if let Ok(payload) = serde_json::to_vec(&reply) {
                                    let _ = socket.send_to(&payload, src_addr).await;
                                }
                            }
                        }
                        LanDiscoveryPacket::Beacon(beacon) => {
                            record_peer(&state, beacon, src_addr.ip().to_string());
                        }
                    }
                }
            }
            Err(_) => {
                tokio::time::sleep(Duration::from_millis(200)).await;
            }
        }
    }
}

fn record_peer(state: &SharedAppState, beacon: LanBeacon, ip: String) {
    let my_id = state.config.read().unwrap().device_id.clone();
    if beacon.device_id == my_id {
        return;
    }
    let peer = LanPeerInfo {
        device_id: beacon.device_id.clone(),
        device_name: beacon.device_name,
        os: beacon.os,
        ip,
        ws_port: beacon.ws_port,
        allow_control: beacon.allow_control,
        last_seen_unix: unix_now(),
    };
    state.lan_peers.write().unwrap().insert(beacon.device_id, peer);
}

// Hosts unicast their beacons to the sender's ephemeral port.
pub async fn discover_peers(state: &SharedAppState) -> std::io::Result<()> {
    let socket = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, 0)).await?;
    socket.set_broadcast(true)?;
    let payload = serde_json::to_vec(&LanDiscoveryPacket::Discover)?;
    let mut buf = [0u8; 2048];
    for _ in 0..2 {
        socket.send_to(&payload, (Ipv4Addr::BROADCAST, LAN_DISCOVERY_PORT)).await?;
        let until = tokio::time::Instant::now() + Duration::from_millis(350);
        while tokio::time::Instant::now() < until {
            let Ok(packet) = tokio::time::timeout_at(until, socket.recv_from(&mut buf)).await else {
                break;
            };
            let (len, src) = packet?;
            if let Ok(LanDiscoveryPacket::Beacon(beacon)) = serde_json::from_slice(&buf[..len]) {
                record_peer(state, beacon, src.ip().to_string());
            }
        }
    }
    Ok(())
}

pub async fn scan_lan_now(state: Arc<SharedAppState>) -> Vec<LanPeerInfo> {
    let (_, _) = tokio::join!(discover_peers(&state), manual_scan(&state));
    state.active_lan_peers()
}

async fn manual_scan(state: &Arc<SharedAppState>) {
    let local_ip_str = state.lan_ip.read().unwrap().clone();
    if let Ok(local_v4) = local_ip_str.parse::<Ipv4Addr>() {
        let octets = local_v4.octets();
        let sem = Arc::new(Semaphore::new(64));
        let mut handles = Vec::with_capacity(254);

        for last in 1u8..=254u8 {
            let ip = Ipv4Addr::new(octets[0], octets[1], octets[2], last);
            if ip == local_v4 {
                continue;
            }
            let permit = sem.clone();
            let st = state.clone();
            handles.push(tokio::spawn(async move {
                let _guard = permit.acquire_owned().await.ok()?;
                let beacon = probe_host_info(ip, DEFAULT_LAN_WS_PORT).await?;
                record_peer(&st, beacon, ip.to_string());
                Some(())
            }));
        }

        for h in handles {
            let _ = h.await;
        }
    }
}

async fn probe_host_info(ip: Ipv4Addr, port: u16) -> Option<LanBeacon> {
    let addr = SocketAddr::from((ip, port));
    let mut stream = tokio::time::timeout(Duration::from_millis(320), TcpStream::connect(addr))
        .await
        .ok()?
        .ok()?;

    let req = format!(
        "GET /info HTTP/1.1\r\nHost: {ip}:{port}\r\nConnection: close\r\n\r\n"
    );
    tokio::time::timeout(Duration::from_millis(320), stream.write_all(req.as_bytes()))
        .await
        .ok()?
        .ok()?;

    let mut resp = Vec::with_capacity(512);
    let _ = tokio::time::timeout(Duration::from_millis(350), stream.read_to_end(&mut resp)).await;
    let text = std::str::from_utf8(&resp).ok()?;
    let (_, body) = text.split_once("\r\n\r\n")?;
    serde_json::from_str::<LanBeacon>(body.trim()).ok()
}

fn create_reusable_udp_socket(port: u16) -> std::io::Result<UdpSocket> {
    let sock = Socket::new(Domain::IPV4, Type::DGRAM, Some(Protocol::UDP))?;
    sock.set_reuse_address(true)?;
    sock.set_broadcast(true)?;
    sock.set_nonblocking(true)?;
    let addr = SocketAddr::from(([0, 0, 0, 0], port));
    sock.bind(&addr.into())?;
    let std_sock: std::net::UdpSocket = sock.into();
    UdpSocket::from_std(std_sock)
}
