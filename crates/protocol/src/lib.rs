use serde::{Deserialize, Serialize};

/// Default UDP port for LAN peer discovery.
pub const LAN_DISCOVERY_PORT: u16 = 19801;
/// Default WebSocket port for direct LAN host connections.
pub const DEFAULT_LAN_WS_PORT: u16 = 19800;

/// Binary magic byte for interleaved PCM16 audio frames.
pub const AUDIO_PCM16_MAGIC: u8 = 10;
/// Binary magic byte for streamed file transfer chunks.
/// Format: [20][id_len:u8][transfer_id bytes][raw file chunk bytes]
pub const FILE_CHUNK_MAGIC: u8 = 20;

pub fn decode_file_chunk(data: &[u8]) -> Option<(&str, &[u8])> {
    if data.len() < 2 || data[0] != FILE_CHUNK_MAGIC {
        return None;
    }
    let id_len = data[1] as usize;
    if data.len() < 2 + id_len {
        return None;
    }
    let id = std::str::from_utf8(&data[2..2 + id_len]).ok()?;
    Some((id, &data[2 + id_len..]))
}

/// Binary audio frame wire format:
/// [0]: AUDIO_PCM16_MAGIC (10)
/// [1..5]: sample_rate (u32 big-endian)
/// [5]: channels (u8)
/// [6..]: interleaved i16 little-endian PCM bytes
pub fn encode_audio_frame(sample_rate: u32, channels: u8, pcm16_le: &[u8]) -> Vec<u8> {
    let mut buf = Vec::with_capacity(6 + pcm16_le.len());
    buf.push(AUDIO_PCM16_MAGIC);
    buf.extend_from_slice(&sample_rate.to_be_bytes());
    buf.push(channels);
    buf.extend_from_slice(pcm16_le);
    buf
}

/// Codec identifier placed in the first byte of binary video frames.
#[repr(u8)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VideoCodec {
    Jpeg = 1,
    H264Key = 2,
    H264Delta = 3,
}

impl VideoCodec {
    pub fn from_u8(v: u8) -> Option<Self> {
        match v {
            1 => Some(Self::Jpeg),
            2 => Some(Self::H264Key),
            3 => Some(Self::H264Delta),
            _ => None,
        }
    }
}

/// Binary video frame wire format:
/// [0]: codec (u8)
/// [1..5]: width (u32 big-endian)
/// [5..9]: height (u32 big-endian)
/// [9..]: encoded payload bytes
pub fn encode_video_frame(codec: VideoCodec, width: u32, height: u32, payload: &[u8]) -> Vec<u8> {
    let mut buf = Vec::with_capacity(9 + payload.len());
    buf.push(codec as u8);
    buf.extend_from_slice(&width.to_be_bytes());
    buf.extend_from_slice(&height.to_be_bytes());
    buf.extend_from_slice(payload);
    buf
}

pub fn decode_video_frame(data: &[u8]) -> Option<(VideoCodec, u32, u32, &[u8])> {
    if data.len() < 9 {
        return None;
    }
    let codec = VideoCodec::from_u8(data[0])?;
    let width = u32::from_be_bytes([data[1], data[2], data[3], data[4]]);
    let height = u32::from_be_bytes([data[5], data[6], data[7], data[8]]);
    Some((codec, width, height, &data[9..]))
}

/// UDP broadcast packet for discovering devices on the same LAN.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct LanBeacon {
    pub device_id: String,
    pub device_name: String,
    pub os: String,
    pub ws_port: u16,
    pub allow_control: bool,
}

/// UDP packet envelope supporting both periodic beacons and active discovery probes.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum LanDiscoveryPacket {
    Discover,
    Beacon(LanBeacon),
}

/// Mouse button kinds.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum MouseButtonKind {
    Left,
    Right,
    Middle,
}

/// Remote input events sent from viewer to host.
/// Coordinates `x` and `y` are normalized to `0.0..=1.0`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum InputEvent {
    MouseMove { x: f64, y: f64 },
    MouseDown { button: MouseButtonKind, x: f64, y: f64 },
    MouseUp { button: MouseButtonKind, x: f64, y: f64 },
    MouseWheel { delta_x: i32, delta_y: i32 },
    KeyDown { key: String, code: String },
    KeyUp { key: String, code: String },
    Text { text: String },
}

/// Control messages sent from Viewer -> Host inside an active session.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum ViewerMessage {
    ListWindows,
    ActivateWindow { id: u32 },
    Auth {
        password: String,
    },
    TrustedConnect,
    RequestControl {
        requester_name: String,
    },
    Input {
        event: InputEvent,
    },
    ReleaseInputs,
    StreamConfig {
        fps: u8,
        quality: u8,
        max_width: u32,
        #[serde(default)]
        prefer_h264: Option<bool>,
        #[serde(default)]
        bitrate_kbps: Option<u32>,
        #[serde(default)]
        local_cursor: bool,
    },
    ClipboardText {
        text: String,
    },
    AudioControl {
        enabled: bool,
    },
    FileStart {
        transfer_id: String,
        name: String,
        size: u64,
    },
    FileEnd {
        transfer_id: String,
    },
    Ping {
        ts: u64,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct WindowInfo {
    pub id: u32,
    pub title: String,
    pub active: bool,
    pub minimized: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub icon: Option<String>,
}

/// Control messages sent from Host -> Viewer inside an active session.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum HostMessage {
    WindowList {
        windows: Vec<WindowInfo>,
        #[serde(default)]
        hide_on_repeat: bool,
    },
    WindowSwitchFailed { message: String },
    WaitingApproval {
        message: String,
    },
    AuthResult {
        ok: bool,
        message: String,
        width: u32,
        height: u32,
        device_name: String,
    },
    ScreenInfo {
        width: u32,
        height: u32,
    },
    StreamCapabilities {
        max_width: u32,
        max_fps: u16,
        #[serde(default)]
        hardware_h264: bool,
    },
    EncoderStats {
        encoder: String,
        capture_ms: f32,
        encode_ms: f32,
        width: u32,
        height: u32,
        #[serde(default)]
        fps: u16,
    },
    ClipboardText {
        text: String,
    },
    FileAck {
        transfer_id: String,
        ok: bool,
        message: String,
        saved_path: Option<String>,
    },
    InputState {
        local_override: bool,
    },
    Pong {
        ts: u64,
    },
    Error {
        message: String,
    },
}

/// Signaling messages between Host/Viewer and the public Relay Server.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum RelaySignal {
    RegisterHost {
        device_id: String,
        device_name: String,
        os: String,
        server_key: Option<String>,
        #[serde(default)]
        device_secret: Option<String>,
        #[serde(default)]
        auth_token: Option<String>,
    },
    RegisterResult {
        ok: bool,
        message: String,
        #[serde(default)]
        assigned_device_id: Option<String>,
        #[serde(default)]
        bound_username: Option<String>,
    },
    IncomingSession {
        session_id: String,
        #[serde(default)]
        trusted_owner: bool,
    },
    Heartbeat,
}
