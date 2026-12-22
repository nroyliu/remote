use anyhow::{anyhow, Result};
use image::{codecs::jpeg::JpegEncoder as ImgJpegEncoder, ExtendedColorType};
use openh264::{
    encoder::{Encoder as H264Encoder, EncoderConfig, FrameType, RateControlMode, UsageType},
    formats::YUVSource,
    OpenH264API,
};
use protocol::{encode_video_frame, VideoCodec};
#[cfg(target_os = "macos")]
use std::sync::mpsc::{Receiver, RecvTimeoutError};
use std::time::{Duration, Instant};
use tracing::{info, warn};
#[cfg(target_os = "macos")]
use xcap::{Frame as XcapFrame, OutputSize, VideoRecorder, VideoRecorderOptions};
use xcap::Monitor;

#[cfg(target_os = "windows")]
use crate::desktop;
#[cfg(target_os = "windows")]
use crate::dxgi::{DxgiCaptureStatus, DxgiCapturer};
#[cfg(target_os = "windows")]
use crate::mf_h264::MfH264Encoder;
#[cfg(target_os = "macos")]
use crate::{mac_capture, vt_h264};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StreamSettings {
    pub fps: u8,
    pub quality: u8,
    pub max_width: u32,
    pub prefer_h264: bool,
    pub bitrate_kbps: Option<u32>,
    pub local_cursor: bool,
}

impl StreamSettings {
    fn keyframe_interval(self) -> u64 {
        let seconds = if self.bitrate_kbps.is_some() { 10 } else { 3 };
        u64::from(self.fps.max(1)) * seconds
    }
}

impl Default for StreamSettings {
    fn default() -> Self {
        Self {
            fps: 60,
            quality: 68,
            max_width: 1920,
            prefer_h264: true,
            bitrate_kbps: None,
            local_cursor: false,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PixelFormat {
    Rgba,
    Bgra,
}

/// Raw captured desktop frame passed from Capture thread -> Encoder thread.
pub struct RawFrame {
    pub width: u32,
    pub height: u32,
    pub format: PixelFormat,
    pub data: Vec<u8>,
    pub capture_ms: f32,
}

pub(crate) enum SessionFrame {
    Pixels(RawFrame),
    #[cfg(target_os = "macos")]
    Surface(mac_capture::Surface),
}

impl SessionFrame {
    pub fn recycle(self, pool: &mut Vec<Vec<u8>>) {
        match self {
            Self::Pixels(raw) if pool.len() < 3 => pool.push(raw.data),
            _ => {}
        }
    }
}

pub struct CaptureFrame {
    pub screen_width: u32,
    pub screen_height: u32,
    pub encoded_width: u32,
    pub encoded_height: u32,
    pub encoder_name: String,
    pub capture_ms: f32,
    pub encode_ms: f32,
    pub wire_bytes: Vec<u8>,
}

/// Reusable I420 planar YUV buffer implementing `openh264::formats::YUVSource`.
struct PlanarYuv {
    width: usize,
    height: usize,
    y: Vec<u8>,
    u: Vec<u8>,
    v: Vec<u8>,
}

impl PlanarYuv {
    fn new() -> Self {
        Self {
            width: 0,
            height: 0,
            y: Vec::new(),
            u: Vec::new(),
            v: Vec::new(),
        }
    }

    fn fill_from_raw(
        &mut self,
        raw: &[u8],
        src_w: u32,
        src_h: u32,
        format: PixelFormat,
        max_width: u32,
    ) -> (u32, u32) {
        // OpenH264 supports up to 3840x2160 (Level 5.2). Clamp both width and height
        // while preserving aspect ratio so high-DPI Retina displays (e.g. 3456x2234)
        // stay sharp without exceeding encoder limits.
        self.fill_from_raw_with_limit(raw, src_w, src_h, format, max_width, 3840)
    }

    fn fill_from_raw_with_limit(
        &mut self,
        raw: &[u8],
        src_w: u32,
        src_h: u32,
        format: PixelFormat,
        max_width: u32,
        encoder_limit: u32,
    ) -> (u32, u32) {
        let (dst_w, dst_h) = bounded_dimensions(src_w, src_h, max_width, encoder_limit);

        let w = dst_w as usize;
        let h = dst_h as usize;
        let uv_w = w / 2;
        let uv_h = h / 2;

        self.width = w;
        self.height = h;
        self.y.resize(w * h, 0);
        self.u.resize(uv_w * uv_h, 128);
        self.v.resize(uv_w * uv_h, 128);

        let is_bgra = format == PixelFormat::Bgra;
        let row_stride = (src_w as usize) * 4;

        // Fast 1:1 path with true 2x2 chroma averaging (sharpest possible text).
        if dst_w == src_w && dst_h == src_h {
            for by in 0..uv_h {
                let y0 = by * 2;
                let y1 = y0 + 1;
                let row0 = &raw[y0 * row_stride..(y0 + 1) * row_stride];
                let row1 = &raw[y1 * row_stride..(y1 + 1) * row_stride];
                let (y_row0, y_row1) = self.y[y0 * w..(y1 + 1) * w].split_at_mut(w);
                let u_row = &mut self.u[by * uv_w..(by + 1) * uv_w];
                let v_row = &mut self.v[by * uv_w..(by + 1) * uv_w];

                for bx in 0..uv_w {
                    let x0 = bx * 2;
                    let off0 = x0 * 4;
                    let off1 = off0 + 4;

                    let (r00, g00, b00, r01, g01, b01, r10, g10, b10, r11, g11, b11) = if is_bgra {
                        (
                            row0[off0 + 2] as i32, row0[off0 + 1] as i32, row0[off0] as i32,
                            row0[off1 + 2] as i32, row0[off1 + 1] as i32, row0[off1] as i32,
                            row1[off0 + 2] as i32, row1[off0 + 1] as i32, row1[off0] as i32,
                            row1[off1 + 2] as i32, row1[off1 + 1] as i32, row1[off1] as i32,
                        )
                    } else {
                        (
                            row0[off0] as i32, row0[off0 + 1] as i32, row0[off0 + 2] as i32,
                            row0[off1] as i32, row0[off1 + 1] as i32, row0[off1 + 2] as i32,
                            row1[off0] as i32, row1[off0 + 1] as i32, row1[off0 + 2] as i32,
                            row1[off1] as i32, row1[off1 + 1] as i32, row1[off1 + 2] as i32,
                        )
                    };

                    y_row0[x0] = (((66 * r00 + 129 * g00 + 25 * b00 + 128) >> 8) + 16) as u8;
                    y_row0[x0 + 1] = (((66 * r01 + 129 * g01 + 25 * b01 + 128) >> 8) + 16) as u8;
                    y_row1[x0] = (((66 * r10 + 129 * g10 + 25 * b10 + 128) >> 8) + 16) as u8;
                    y_row1[x0 + 1] = (((66 * r11 + 129 * g11 + 25 * b11 + 128) >> 8) + 16) as u8;

                    let r = (r00 + r01 + r10 + r11 + 2) >> 2;
                    let g = (g00 + g01 + g10 + g11 + 2) >> 2;
                    let b = (b00 + b01 + b10 + b11 + 2) >> 2;
                    u_row[bx] = (((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128) as u8;
                    v_row[bx] = (((112 * r - 94 * g - 18 * b + 128) >> 8) + 128) as u8;
                }
            }
            return (dst_w, dst_h);
        }

        sample_scaled_rgb(raw, src_w, src_h, format, dst_w, dst_h, |x, y, [r, g, b]| {
            self.y[y * w + x] = (((66 * r + 129 * g + 25 * b + 128) >> 8) + 16) as u8;
            if x % 2 == 0 && y % 2 == 0 {
                let index = (y / 2) * uv_w + x / 2;
                self.u[index] = (((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128) as u8;
                self.v[index] = (((112 * r - 94 * g - 18 * b + 128) >> 8) + 128) as u8;
            }
        });
        (dst_w, dst_h)
    }
}

impl YUVSource for PlanarYuv {
    fn dimensions(&self) -> (usize, usize) {
        (self.width, self.height)
    }

    fn strides(&self) -> (usize, usize, usize) {
        (self.width, self.width / 2, self.width / 2)
    }

    fn y(&self) -> &[u8] {
        &self.y
    }

    fn u(&self) -> &[u8] {
        &self.u
    }

    fn v(&self) -> &[u8] {
        &self.v
    }
}

#[cfg(target_os = "macos")]
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
struct MacCaptureProfile {
    size: OutputSize,
    fps: u32,
    nv12_limit: Option<u32>,
    capture_cursor: bool,
}

#[cfg(target_os = "macos")]
impl From<StreamSettings> for MacCaptureProfile {
    fn from(settings: StreamSettings) -> Self {
        let size = if !settings.prefer_h264 || (1..=1920).contains(&settings.max_width) {
            OutputSize::Logical
        } else {
            OutputSize::Native
        };
        Self {
            size,
            fps: u32::from(settings.fps.clamp(1, 60)),
            capture_cursor: !settings.local_cursor,
            nv12_limit: settings.prefer_h264.then_some(settings.max_width),
        }
    }
}

#[cfg(target_os = "macos")]
impl MacCaptureProfile {
    fn dimensions(self, width: u32, height: u32, scale: f32) -> (u32, u32) {
        let factor = if self.size == OutputSize::Native { scale.max(1.0) } else { 1.0 };
        h264_dimensions(
            (width as f32 * factor).round() as u32,
            (height as f32 * factor).round() as u32,
            mac_h264_limit(self.nv12_limit.unwrap_or(0), self.fps),
        )
    }
}

#[cfg(target_os = "macos")]
struct MacScreenRecorder {
    recorder: VideoRecorder,
    rx: Option<Receiver<XcapFrame>>,
}

#[cfg(target_os = "macos")]
impl MacScreenRecorder {
    fn start_for(monitor: &Monitor, profile: MacCaptureProfile) -> Result<Self> {
        let opts = VideoRecorderOptions::default()
            .fps(profile.fps)
            .captures_cursor(profile.capture_cursor)
            .excludes_own_windows(false)
            .output_size(profile.size);
        let (recorder, rx) = monitor
            .video_recorder_with_options(opts)
            .map_err(|e| anyhow!("ScreenCaptureKit init failed: {e}"))?;
        recorder
            .start()
            .map_err(|e| anyhow!("ScreenCaptureKit start failed: {e}"))?;
        Ok(Self {
            recorder,
            rx: Some(rx),
        })
    }
}

#[cfg(target_os = "macos")]
impl Drop for MacScreenRecorder {
    fn drop(&mut self) {
        // Drop receiver first so any blocked sync_channel(0) send unblocks before stop().
        self.rx.take();
        let _ = self.recorder.stop();
    }
}

/// Runs on the dedicated Capture OS thread (holds OS handles that may be `!Send`).
pub struct ScreenCapturer {
    #[cfg(target_os = "windows")]
    dxgi: Option<DxgiCapturer>,
    #[cfg(target_os = "windows")]
    dxgi_retry_after: Instant,
    #[cfg(target_os = "macos")]
    sck: Option<MacScreenRecorder>,
    #[cfg(target_os = "macos")]
    native_stream: Option<mac_capture::Stream>,
    #[cfg(target_os = "macos")]
    sck_profile: MacCaptureProfile,
    #[cfg(target_os = "macos")]
    sck_retry_after: Instant,
    #[cfg(target_os = "macos")]
    sck_started_at: Instant,
    #[cfg(target_os = "macos")]
    last_sck_frame: Option<(u32, u32, Vec<u8>)>,
    #[cfg(target_os = "macos")]
    last_sck_emit: Instant,
    cached_monitor: Option<Monitor>,
    has_sent_initial: bool,
}

impl ScreenCapturer {
    pub fn new() -> Self {
        #[cfg(target_os = "windows")]
        desktop::sync_thread_to_active_desktop();

        #[cfg(target_os = "windows")]
        let dxgi = match DxgiCapturer::new() {
            Ok(d) => {
                info!(
                    "Using Windows DXGI Desktop Duplication ({}x{})",
                    d.width, d.height
                );
                Some(d)
            }
            Err(err) => {
                warn!("DXGI Desktop Duplication unavailable, falling back to xcap: {err}");
                None
            }
        };

        let cached_monitor = primary_monitor().ok();

        Self {
            #[cfg(target_os = "windows")]
            dxgi,
            #[cfg(target_os = "windows")]
            dxgi_retry_after: Instant::now(),
            #[cfg(target_os = "macos")]
            sck: None,
            #[cfg(target_os = "macos")]
            native_stream: None,
            #[cfg(target_os = "macos")]
            sck_profile: StreamSettings::default().into(),
            #[cfg(target_os = "macos")]
            sck_retry_after: Instant::now(),
            #[cfg(target_os = "macos")]
            sck_started_at: Instant::now(),
            #[cfg(target_os = "macos")]
            last_sck_frame: None,
            #[cfg(target_os = "macos")]
            last_sck_emit: Instant::now(),
            cached_monitor,
            has_sent_initial: false,
        }
    }

    pub fn primary_dimensions() -> Result<(u32, u32)> {
        let monitor = primary_monitor()?;
        Ok((monitor.width()?, monitor.height()?))
    }

    #[cfg(target_os = "macos")]
    pub(crate) fn configure_stream(&mut self, settings: StreamSettings) {
        let profile = MacCaptureProfile::from(settings);
        if profile == self.sck_profile {
            return;
        }
        if (self.native_stream.is_some() || self.sck.is_some())
            && self.sck_started_at.elapsed() < Duration::from_millis(500)
            && self.sck_profile.nv12_limit.is_some() == profile.nv12_limit.is_some()
        {
            return;
        }
        self.native_stream = None;
        self.sck = None;
        self.sck_retry_after = Instant::now();
        self.sck_profile = profile;
        self.last_sck_frame = None;
    }

    #[cfg(target_os = "macos")]
    pub(crate) fn capture_surface(&mut self, timeout: u32) -> Result<Option<SessionFrame>> {
        if self.native_stream.is_none() {
            let monitor = primary_monitor()?;
            let (width, height) = self.sck_profile.dimensions(
                monitor.width()?, monitor.height()?, monitor.scale_factor()?,
            );
            self.native_stream = Some(mac_capture::Stream::new(
                monitor.id()?, width, height, self.sck_profile.fps, self.sck_profile.capture_cursor,
            )?);
            self.sck_started_at = Instant::now();
            info!("Using ScreenCaptureKit NV12: {width}x{height} @ {} fps", self.sck_profile.fps);
            #[cfg(debug_assertions)]
            eprintln!("[ScreenCaptureKit] {width}x{height} {:?}", self.sck_profile);
        }
        Ok(self.native_stream.as_mut().unwrap().next(timeout)?.map(SessionFrame::Surface))
    }

    pub fn is_using_dxgi(&self) -> bool {
        #[cfg(target_os = "windows")]
        {
            self.dxgi.is_some()
        }
        #[cfg(target_os = "macos")]
        {
            self.sck.is_some() || self.native_stream.is_some()
        }
        #[cfg(not(any(target_os = "windows", target_os = "macos")))]
        {
            false
        }
    }

    /// Captures a new raw frame into a recycled buffer. Returns `Ok(None)` if DXGI/SCK reports no screen change.
    pub fn capture_raw(&mut self, timeout_ms: u32, mut buf: Vec<u8>) -> Result<Option<RawFrame>> {
        let t0 = Instant::now();

        #[cfg(target_os = "windows")]
        {
            if desktop::sync_thread_to_active_desktop() {
                // Desktop switched (e.g. Default <-> Winlogon lock screen / UAC);
                // drop stale DXGI & monitor handles and force an immediate new frame.
                self.dxgi = None;
                self.cached_monitor = None;
                self.has_sent_initial = false;
                self.dxgi_retry_after = Instant::now();
            }

            if self.dxgi.is_none() && Instant::now() >= self.dxgi_retry_after {
                match DxgiCapturer::new() {
                    Ok(d) => self.dxgi = Some(d),
                    Err(_) => {
                        self.dxgi_retry_after = Instant::now() + Duration::from_secs(2);
                    }
                }
            }

            if let Some(dxgi) = self.dxgi.as_mut() {
                match dxgi.capture_next_into(timeout_ms, &mut buf) {
                    Ok(DxgiCaptureStatus::NewFrame) => {
                        self.has_sent_initial = true;
                        return Ok(Some(RawFrame {
                            width: dxgi.width,
                            height: dxgi.height,
                            format: PixelFormat::Bgra,
                            data: buf,
                            capture_ms: t0.elapsed().as_secs_f32() * 1000.0,
                        }));
                    }
                    Ok(DxgiCaptureStatus::NoChange) => {
                        if self.has_sent_initial {
                            return Ok(None);
                        }
                    }
                    Ok(DxgiCaptureStatus::AccessLost) | Err(_) => {
                        self.dxgi = None;
                        self.cached_monitor = None;
                        self.has_sent_initial = false;
                        self.dxgi_retry_after = Instant::now() + Duration::from_millis(250);
                        desktop::sync_thread_to_active_desktop();
                    }
                }
            }
        }

        #[cfg(target_os = "macos")]
        {
            if self.sck.is_none() && Instant::now() >= self.sck_retry_after {
                let started = primary_monitor().and_then(|monitor| {
                    let recorder = MacScreenRecorder::start_for(&monitor, self.sck_profile)?;
                    self.cached_monitor = Some(monitor);
                    Ok(recorder)
                });
                match started {
                    Ok(recorder) => {
                        info!("Using macOS ScreenCaptureKit: {:?}", self.sck_profile);
                        self.sck = Some(recorder);
                        self.sck_started_at = Instant::now();
                        self.has_sent_initial = false;
                    }
                    Err(err) => {
                        warn!("macOS ScreenCaptureKit unavailable, falling back to CG capture: {err}");
                        self.sck_retry_after = Instant::now() + Duration::from_secs(5);
                    }
                }
            }

            if let Some(sck) = self.sck.as_ref() {
                if let Some(rx) = sck.rx.as_ref() {
                    match rx.recv_timeout(Duration::from_millis(timeout_ms.max(16) as u64)) {
                        Ok(frame) => {
                            self.has_sent_initial = true;
                            self.last_sck_emit = Instant::now();
                            let cached = self.last_sck_frame.get_or_insert_with(|| (0, 0, Vec::new()));
                            cached.0 = frame.width;
                            cached.1 = frame.height;
                            cached.2.clone_from(&frame.raw);
                            return Ok(Some(RawFrame {
                                width: frame.width,
                                height: frame.height,
                                format: PixelFormat::Rgba,
                                data: frame.raw,
                                capture_ms: t0.elapsed().as_secs_f32() * 1000.0,
                            }));
                        }
                        Err(RecvTimeoutError::Timeout) => {
                            if self.has_sent_initial {
                                // Emit a low-rate keepalive frame on a completely static screen so
                                // codec/preset switches still refresh within 1s.
                                if self.last_sck_emit.elapsed() >= Duration::from_secs(1) {
                                    if let Some((w, h, ref data)) = self.last_sck_frame {
                                        self.last_sck_emit = Instant::now();
                                        buf.clear();
                                        buf.extend_from_slice(data);
                                        return Ok(Some(RawFrame {
                                            width: w,
                                            height: h,
                                            format: PixelFormat::Rgba,
                                            data: buf,
                                            capture_ms: t0.elapsed().as_secs_f32() * 1000.0,
                                        }));
                                    }
                                }
                                return Ok(None);
                            }
                            if self.sck_started_at.elapsed() < Duration::from_secs(2) {
                                return Ok(None);
                            }
                            warn!("macOS ScreenCaptureKit timed out waiting for initial frame, falling back to CG capture");
                            self.sck = None;
                            self.sck_retry_after = Instant::now() + Duration::from_secs(10);
                        }
                        Err(RecvTimeoutError::Disconnected) => {
                            warn!("macOS ScreenCaptureKit stream disconnected, falling back");
                            self.sck = None;
                            self.sck_retry_after = Instant::now() + Duration::from_secs(3);
                        }
                    }
                }
            }
        }

        if self.cached_monitor.is_none() {
            self.cached_monitor = Some(primary_monitor()?);
        }
        let captured = match self.cached_monitor.as_ref().unwrap().capture_image() {
            Ok(img) => img,
            Err(_) => {
                let fresh = primary_monitor()?;
                let img = fresh.capture_image()?;
                self.cached_monitor = Some(fresh);
                img
            }
        };
        let w = captured.width();
        let h = captured.height();
        self.has_sent_initial = true;
        Ok(Some(RawFrame {
            width: w,
            height: h,
            format: PixelFormat::Rgba,
            data: captured.into_raw(),
            capture_ms: t0.elapsed().as_secs_f32() * 1000.0,
        }))
    }
}

#[cfg(target_os = "macos")]
struct MacJpegBudget {
    level: usize,
    since: Instant,
    bytes: usize,
    queued: Duration,
    quiet_windows: u8,
}

#[cfg(target_os = "macos")]
impl MacJpegBudget {
    const LEVELS: [(u32, u8); 5] = [(1536, 64), (1280, 56), (1120, 50), (960, 44), (800, 38)];

    fn new() -> Self {
        Self {
            level: 1,
            since: Instant::now(),
            bytes: 0,
            queued: Duration::ZERO,
            quiet_windows: 0,
        }
    }

    fn settings(&self, mut requested: StreamSettings) -> StreamSettings {
        let (limit, quality) = Self::LEVELS[self.level];
        requested.max_width = if requested.max_width == 0 { limit } else { limit.min(requested.max_width) };
        requested.quality = quality.min(requested.quality);
        requested
    }

    fn record(&mut self, bytes: usize, now: Instant) {
        self.bytes += bytes;
        let elapsed = now.duration_since(self.since);
        if elapsed < Duration::from_millis(750) {
            return;
        }
        let bytes_per_sec = self.bytes as f32 / elapsed.as_secs_f32();
        if self.queued > elapsed / 10 || bytes_per_sec > 900_000.0 {
            self.level = (self.level + 1).min(Self::LEVELS.len() - 1);
            self.quiet_windows = 0;
        } else if self.queued < elapsed / 50 && bytes_per_sec < 450_000.0 {
            self.quiet_windows += 1;
            if self.quiet_windows >= 4 {
                self.level = self.level.saturating_sub(1);
                self.quiet_windows = 0;
            }
        } else {
            self.quiet_windows = 0;
        }
        self.since = now;
        self.queued = Duration::ZERO;
        self.bytes = 0;
    }
}

/// Runs on the dedicated Encoder OS thread in parallel with Capture.
/// Windows prefers GPU hardware H.264 (Media Foundation MFT: NVENC/QSV/AMF),
/// falling back to OpenH264 and finally JPEG.
pub struct FrameEncoder {
    #[cfg(target_os = "macos")]
    queue_wait: Duration,
    #[cfg(target_os = "macos")]
    jpeg_budget: MacJpegBudget,
    #[cfg(target_os = "macos")]
    pub(crate) captures_since_log: u32,
    #[cfg(target_os = "macos")]
    vt: Option<vt_h264::Encoder>,
    #[cfg(target_os = "macos")]
    vt_failed: Option<vt_h264::Config>,
    #[cfg(target_os = "windows")]
    mf_h264: Option<MfH264Encoder>,
    #[cfg(target_os = "windows")]
    mf_hw_disabled: bool,
    #[cfg(target_os = "windows")]
    mf_sync_disabled: bool,
    #[cfg(target_os = "windows")]
    mf_bitrate: u32,
    #[cfg(target_os = "windows")]
    mf_fps: u8,
    #[cfg(target_os = "windows")]
    nv12_buf: Vec<u8>,
    h264: Option<H264Encoder>,
    h264_bitrate: u32,
    h264_fps: u8,
    yuv: PlanarYuv,
    rgb_buf: Vec<u8>,
    out_buf: Vec<u8>,
    need_keyframe: bool,
    frames_encoded: u64,
    last_log: Instant,
    frames_since_log: u32,
    bytes_since_log: usize,
}

impl FrameEncoder {
    pub fn new() -> Self {
        Self {
            #[cfg(target_os = "macos")]
            queue_wait: Duration::ZERO,
            #[cfg(target_os = "macos")]
            jpeg_budget: MacJpegBudget::new(),
            #[cfg(target_os = "macos")]
            captures_since_log: 0,
            #[cfg(target_os = "macos")]
            vt: None,
            #[cfg(target_os = "macos")]
            vt_failed: None,
            #[cfg(target_os = "windows")]
            mf_h264: None,
            #[cfg(target_os = "windows")]
            // NVIDIA MFT is only used for the stable 30 FPS profile. Higher
            // rates previously caused heap corruption in the async encoder.
            mf_hw_disabled: false,
            #[cfg(target_os = "windows")]
            mf_sync_disabled: false,
            #[cfg(target_os = "windows")]
            mf_bitrate: 0,
            #[cfg(target_os = "windows")]
            mf_fps: 0,
            #[cfg(target_os = "windows")]
            nv12_buf: Vec::new(),
            h264: None,
            h264_bitrate: 0,
            h264_fps: 0,
            yuv: PlanarYuv::new(),
            rgb_buf: Vec::with_capacity(1920 * 1080 * 3),
            out_buf: Vec::with_capacity(256 * 1024),
            need_keyframe: true,
            frames_encoded: 0,
            last_log: Instant::now(),
            frames_since_log: 0,
            bytes_since_log: 0,
        }
    }

    pub fn request_keyframe(&mut self) {
        self.need_keyframe = true;
    }

    #[cfg(target_os = "macos")]
    pub(crate) fn record_queue_wait(&mut self, wait: Duration) {
        self.queue_wait += wait;
        if self.vt.is_none() {
            self.jpeg_budget.queued += wait;
        }
    }

    #[cfg(target_os = "windows")]
    fn try_encode_mf_h264(
        &mut self,
        raw: &RawFrame,
        settings: StreamSettings,
    ) -> Result<Option<CaptureFrame>> {
        let t_conv = Instant::now();
        // Use the same pixel-centred downsampling as OpenH264, then interleave UV for MF.
        let (dst_w, dst_h) = self.yuv.fill_from_raw_with_limit(
            &raw.data,
            raw.width,
            raw.height,
            raw.format,
            settings.max_width,
            3840,
        );
        self.nv12_buf.clear();
        self.nv12_buf.extend_from_slice(&self.yuv.y);
        self.nv12_buf.reserve(self.yuv.u.len() * 2);
        for (&u, &v) in self.yuv.u.iter().zip(&self.yuv.v) {
            self.nv12_buf.extend_from_slice(&[u, v]);
        }
        let conv_ms = t_conv.elapsed().as_secs_f32() * 1000.0;

        let target_bps = target_bitrate(settings, dst_w, dst_h);
        let need_rebuild = match &self.mf_h264 {
            None => true,
            Some(enc) => {
                enc.width() != dst_w
                    || enc.height() != dst_h
                    || self.mf_bitrate != target_bps
                    || self.mf_fps != settings.fps
            }
        };

        if need_rebuild {
            self.mf_h264 = None;
            let enc = MfH264Encoder::new(
                dst_w,
                dst_h,
                settings.fps.clamp(1, 60) as u32,
                target_bps,
                !self.mf_hw_disabled,
            )?;
            self.mf_h264 = Some(enc);
            self.mf_bitrate = target_bps;
            self.mf_fps = settings.fps;
            self.need_keyframe = true;
        }

        let t_enc = Instant::now();
        let idr_interval = settings.keyframe_interval();
        let force_idr = self.need_keyframe || (self.frames_encoded % idr_interval == 0);
        let mf = self.mf_h264.as_mut().unwrap();
        let enc_label = if mf.is_hardware {
            format!("GPU {}", mf.adapter_name)
        } else {
            format!("MF {}", mf.adapter_name)
        };
        let encoded_opt = mf.encode_nv12(&self.nv12_buf, force_idr, &mut self.out_buf)?;
        let enc_ms = t_enc.elapsed().as_secs_f32() * 1000.0;

        let Some(is_key) = encoded_opt else {
            return Ok(None);
        };

        if is_key {
            self.need_keyframe = false;
        }
        self.frames_encoded += 1;

        let codec = if is_key {
            VideoCodec::H264Key
        } else {
            VideoCodec::H264Delta
        };
        let wire_bytes = encode_video_frame(codec, dst_w, dst_h, &self.out_buf);
        self.record_stats("GPU-H264", raw.capture_ms, conv_ms, enc_ms, wire_bytes.len(), dst_w, dst_h);

        Ok(Some(CaptureFrame {
            screen_width: raw.width,
            screen_height: raw.height,
            encoded_width: dst_w,
            encoded_height: dst_h,
            encoder_name: enc_label,
            capture_ms: raw.capture_ms,
            encode_ms: conv_ms + enc_ms,
            wire_bytes,
        }))
    }

    #[cfg(target_os = "macos")]
    fn encode_vt(&mut self, source: vt_h264::Source<'_>, config: vt_h264::Config) -> Result<CaptureFrame> {
        let (screen_width, screen_height, capture_ms, mode) = match source {
            vt_h264::Source::Pixels(raw) => (raw.width, raw.height, raw.capture_ms, "VideoToolbox"),
            vt_h264::Source::Surface(frame) => (frame.width, frame.height, frame.capture_ms, "VideoToolbox NV12"),
        };
        let start = Instant::now();
        if self.vt.as_ref().map(|encoder| encoder.config) != Some(config) {
            self.vt = None;
            self.vt = Some(vt_h264::Encoder::new(config)?);
            self.vt_failed = None;
            self.h264 = None;
            info!("VideoToolbox hardware H.264 initialized: {config:?}");
            #[cfg(debug_assertions)]
            eprintln!("[VideoToolbox] {config:?}");
        }
        let encoder = self.vt.as_mut().unwrap();
        let wire_bytes = encoder.encode(source, self.need_keyframe)?;
        self.need_keyframe = false;
        let encode_ms = start.elapsed().as_secs_f32() * 1000.0;
        self.record_stats(mode, capture_ms, 0.0, encode_ms, wire_bytes.len(), config.width, config.height);
        Ok(CaptureFrame {
            screen_width,
            screen_height,
            encoded_width: config.width,
            encoded_height: config.height,
            encoder_name: format!("GPU H.264 · {mode}"),
            capture_ms,
            encode_ms,
            wire_bytes,
        })
    }

    fn ensure_h264(&mut self, settings: StreamSettings) -> Result<&mut H264Encoder> {
        let target_bps = target_bitrate(settings, self.yuv.width as u32, self.yuv.height as u32);
        let need_rebuild = self.h264.is_none()
            || self.h264_bitrate != target_bps
            || self.h264_fps != settings.fps;

        if need_rebuild {
            let threads = std::thread::available_parallelism()
                .map(|n| n.get().clamp(2, 8) as u16)
                .unwrap_or(4);
            let cfg = EncoderConfig::new()
                .set_bitrate_bps(target_bps)
                .max_frame_rate(settings.fps.clamp(1, 60) as f32)
                .rate_control_mode(if settings.bitrate_kbps.is_some() {
                    RateControlMode::Bitrate
                } else {
                    RateControlMode::Quality
                })
                .usage_type(if cfg!(target_os = "macos") {
                    UsageType::CameraVideoRealTime
                } else {
                    UsageType::ScreenContentRealTime
                })
                .enable_skip_frame(false)
                .set_multiple_thread_idc(threads)
                .debug(false);

            let enc = H264Encoder::with_api_config(OpenH264API::from_source(), cfg)
                .map_err(|e| anyhow!("OpenH264 init failed: {e}"))?;
            self.h264 = Some(enc);
            self.h264_bitrate = target_bps;
            self.h264_fps = settings.fps;
            self.need_keyframe = true;
            info!(
                "H.264 encoder initialized (bitrate={}kbps, max_fps={}, threads={})",
                target_bps / 1000,
                settings.fps,
                threads
            );
        }

        Ok(self.h264.as_mut().unwrap())
    }

    #[cfg(target_os = "macos")]
    pub(crate) fn encode_surface(&mut self, frame: &mac_capture::Surface, settings: StreamSettings) -> Result<Option<CaptureFrame>> {
        if !settings.prefer_h264 || (settings.max_width != 0 && frame.width > settings.max_width) {
            return Ok(None);
        }
        let config = vt_h264::Config {
            width: frame.width,
            height: frame.height,
            fps: settings.fps.clamp(1, 60),
            bitrate: target_bitrate(settings, frame.width, frame.height),
            keyframe_interval: settings.keyframe_interval() as i32,
            nv12: true,
        };
        self.encode_vt(vt_h264::Source::Surface(frame), config).map(Some)
    }

    pub fn encode_frame(&mut self, raw: &RawFrame, settings: StreamSettings) -> Result<Option<CaptureFrame>> {
        if settings.prefer_h264 {
            #[cfg(target_os = "macos")]
            {
                let limit = mac_h264_limit(settings.max_width, u32::from(settings.fps));
                let (width, height) = h264_dimensions(raw.width, raw.height, limit);
                let config = vt_h264::Config {
                    width,
                    height,
                    fps: settings.fps.clamp(1, 60),
                    bitrate: target_bitrate(settings, width, height),
                    keyframe_interval: settings.keyframe_interval() as i32,
                    nv12: false,
                };
                if self.vt_failed != Some(config) {
                    match self.encode_vt(vt_h264::Source::Pixels(raw), config) {
                        Ok(frame) => return Ok(Some(frame)),
                        Err(err) => {
                            warn!("{err}, falling back to OpenH264");
                            self.vt = None;
                            self.vt_failed = Some(config);
                            self.need_keyframe = true;
                        }
                    }
                }
            }
            #[cfg(target_os = "windows")]
            if !self.mf_sync_disabled && settings.fps <= 30 {
                match self.try_encode_mf_h264(raw, settings) {
                    Ok(frame) => return Ok(frame),
                    Err(err) => {
                        let was_hw = self.mf_h264.as_ref().map(|m| m.is_hardware).unwrap_or(!self.mf_hw_disabled);
                        self.mf_h264 = None;
                        if was_hw && !self.mf_hw_disabled {
                            warn!("Windows GPU H.264 MFT failed ({err}), switching to Windows AVX2 sync H264 MFT");
                            self.mf_hw_disabled = true;
                            if let Ok(frame) = self.try_encode_mf_h264(raw, settings) {
                                return Ok(frame);
                            }
                            self.mf_h264 = None;
                            self.mf_sync_disabled = true;
                        } else {
                            warn!("Windows MF H.264 encoder unavailable, falling back to OpenH264: {err}");
                            self.mf_sync_disabled = true;
                        }
                    }
                }
            }

            match self.encode_h264(raw, settings) {
                Ok(frame) => return Ok(frame),
                Err(err) => {
                    warn!("H.264 encode error, falling back to JPEG: {err}");
                    self.h264 = None;
                }
            }
        }
        #[cfg(target_os = "macos")]
        {
            if self.vt.take().is_some() {
                self.jpeg_budget = MacJpegBudget::new();
            }
            self.need_keyframe = true;
        }
        self.encode_jpeg(raw, settings).map(Some)
    }

    fn encode_h264(&mut self, raw: &RawFrame, settings: StreamSettings) -> Result<Option<CaptureFrame>> {
        let t_conv = Instant::now();
        let (dst_w, dst_h) = self
            .yuv
            .fill_from_raw(&raw.data, raw.width, raw.height, raw.format, settings.max_width);
        let conv_ms = t_conv.elapsed().as_secs_f32() * 1000.0;

        let t_enc = Instant::now();
        let idr_interval = settings.keyframe_interval();
        let force_idr = self.need_keyframe || (self.frames_encoded % idr_interval == 0);
        let _ = self.ensure_h264(settings)?;
        let h264 = self.h264.as_mut().unwrap();
        if force_idr {
            h264.force_intra_frame();
        }
        let bitstream = h264
            .encode(&self.yuv)
            .map_err(|e| anyhow!("OpenH264 encode failed: {e}"))?;

        let frame_type = bitstream.frame_type();
        if matches!(frame_type, FrameType::Skip | FrameType::Invalid) {
            return Ok(None);
        }

        self.out_buf.clear();
        bitstream.write_vec(&mut self.out_buf);
        if self.out_buf.is_empty() {
            return Ok(None);
        }

        let enc_ms = t_enc.elapsed().as_secs_f32() * 1000.0;
        let is_key = matches!(frame_type, FrameType::IDR | FrameType::I);
        if is_key {
            self.need_keyframe = false;
        }
        self.frames_encoded += 1;

        let codec = if is_key {
            VideoCodec::H264Key
        } else {
            VideoCodec::H264Delta
        };
        let wire_bytes = encode_video_frame(codec, dst_w, dst_h, &self.out_buf);
        self.record_stats("H264", raw.capture_ms, conv_ms, enc_ms, wire_bytes.len(), dst_w, dst_h);

        Ok(Some(CaptureFrame {
            screen_width: raw.width,
            screen_height: raw.height,
            encoded_width: dst_w,
            encoded_height: dst_h,
            encoder_name: "CPU H.264".to_string(),
            capture_ms: raw.capture_ms,
            encode_ms: conv_ms + enc_ms,
            wire_bytes,
        }))
    }

    fn encode_jpeg(&mut self, raw: &RawFrame, settings: StreamSettings) -> Result<CaptureFrame> {
        #[cfg(target_os = "macos")]
        let settings = self.jpeg_budget.settings(settings);
        let t_conv = Instant::now();
        let (dst_w, dst_h) = downsample_to_rgb(
            &raw.data,
            raw.width,
            raw.height,
            raw.format,
            settings.max_width,
            &mut self.rgb_buf,
        );
        let conv_ms = t_conv.elapsed().as_secs_f32() * 1000.0;

        let t_enc = Instant::now();
        self.out_buf.clear();
        let q = settings.quality.clamp(20, 95);
        #[cfg(target_os = "macos")]
        let native = encode_mac_jpeg(&mut self.rgb_buf, dst_w, dst_h, q, &mut self.out_buf);
        #[cfg(not(target_os = "macos"))]
        let native = false;
        if !native {
            let mut enc = ImgJpegEncoder::new_with_quality(&mut self.out_buf, q);
            enc.encode(&self.rgb_buf, dst_w, dst_h, ExtendedColorType::Rgb8)?;
        }
        let enc_ms = t_enc.elapsed().as_secs_f32() * 1000.0;

        let wire_bytes = encode_video_frame(VideoCodec::Jpeg, dst_w, dst_h, &self.out_buf);
        #[cfg(target_os = "macos")]
        self.jpeg_budget.record(wire_bytes.len(), Instant::now());
        let encoder = if native { "macOS JPEG" } else { "JPEG" };
        self.record_stats(encoder, raw.capture_ms, conv_ms, enc_ms, wire_bytes.len(), dst_w, dst_h);

        Ok(CaptureFrame {
            screen_width: raw.width,
            screen_height: raw.height,
            encoded_width: dst_w,
            encoded_height: dst_h,
            encoder_name: encoder.to_string(),
            capture_ms: raw.capture_ms,
            encode_ms: conv_ms + enc_ms,
            wire_bytes,
        })
    }

    fn record_stats(
        &mut self,
        mode: &str,
        capture_ms: f32,
        conv_ms: f32,
        enc_ms: f32,
        wire_len: usize,
        dst_w: u32,
        dst_h: u32,
    ) {
        self.frames_since_log += 1;
        self.bytes_since_log += wire_len;
        if self.last_log.elapsed().as_secs() >= 3 {
            let secs = self.last_log.elapsed().as_secs_f32().max(0.001);
            let actual_fps = self.frames_since_log as f32 / secs;
            let kb_per_sec = (self.bytes_since_log as f32 / 1024.0) / secs;
            let summary = format!(
                "[{mode}] {actual_fps:.1} fps | {kb_per_sec:.0} KB/s | cap={capture_ms:.1}ms conv={conv_ms:.1}ms enc={enc_ms:.1}ms ({dst_w}x{dst_h})"
            );
            #[cfg(target_os = "macos")]
            let summary = {
                let busy = self.queue_wait.as_secs_f32() / secs * 100.0;
                self.queue_wait = Duration::ZERO;
                let capture_fps = std::mem::take(&mut self.captures_since_log) as f32 / secs;
                format!("{summary} capture_fps={capture_fps:.1} queue_wait={busy:.0}%")
            };
            info!("{summary}");
            #[cfg(all(debug_assertions, target_os = "macos"))]
            eprintln!("{summary}");
            self.last_log = Instant::now();
            self.frames_since_log = 0;
            self.bytes_since_log = 0;
        }
    }
}

fn target_bitrate(settings: StreamSettings, width: u32, height: u32) -> u32 {
    if let Some(kbps) = settings.bitrate_kbps {
        // The requested budget is for 1080p. Scale sublinearly above it to preserve desktop text.
        let pixels = width as f64 * height as f64;
        let scale = (pixels / (1920.0 * 1080.0)).sqrt().max(1.0);
        let limit = if cfg!(target_os = "macos") { 8_000.0 } else { 160_000.0 };
        return (kbps as f64 * scale).clamp(500.0, limit) as u32 * 1000;
    }
    bitrate_for_quality(settings.quality)
}

#[cfg(target_os = "macos")]
fn encode_mac_jpeg(rgb: &mut [u8], width: u32, height: u32, quality: u8, output: &mut Vec<u8>) -> bool {
    use objc2::{rc::autoreleasepool, runtime::AnyObject, AnyThread};
    use objc2_app_kit::{NSBitmapImageFileType, NSBitmapImageRep, NSDeviceRGBColorSpace, NSImageCompressionFactor};
    use objc2_foundation::{NSDictionary, NSNumber};

    let stride = width as usize * 3;
    if rgb.is_empty() || stride.checked_mul(height as usize) != Some(rgb.len()) {
        return false;
    }
    autoreleasepool(|_| unsafe {
        let mut planes = [std::ptr::null_mut(); 5];
        planes[0] = rgb.as_mut_ptr();
        let Some(bitmap) = NSBitmapImageRep::initWithBitmapDataPlanes_pixelsWide_pixelsHigh_bitsPerSample_samplesPerPixel_hasAlpha_isPlanar_colorSpaceName_bytesPerRow_bitsPerPixel(
            NSBitmapImageRep::alloc(), planes.as_mut_ptr(), width as isize, height as isize,
            8, 3, false, false, NSDeviceRGBColorSpace, stride as isize, 24,
        ) else {
            return false;
        };
        let factor = NSNumber::new_f32(f32::from(quality) / 100.0);
        let options = NSDictionary::from_slices(&[NSImageCompressionFactor], &[&*factor as &AnyObject]);
        let Some(data) = bitmap.representationUsingType_properties(NSBitmapImageFileType::JPEG, &options) else {
            return false;
        };
        output.extend_from_slice(data.as_bytes_unchecked());
        !output.is_empty()
    })
}

#[cfg(any(target_os = "macos", test))]
fn h264_dimensions(width: u32, height: u32, max_width: u32) -> (u32, u32) {
    bounded_dimensions(width, height, max_width, 3840)
}

fn bounded_dimensions(mut width: u32, mut height: u32, max_width: u32, encoder_limit: u32) -> (u32, u32) {
    let limit = if max_width == 0 { encoder_limit } else { max_width.min(encoder_limit) };
    if width > limit {
        height = (height as u64 * limit as u64 / width as u64) as u32;
        width = limit;
    }
    let max_height = encoder_limit.saturating_mul(9) / 16;
    if height > max_height {
        width = (width as u64 * max_height as u64 / height as u64) as u32;
        height = max_height;
    }
    ((width & !1).max(2), (height & !1).max(2))
}

#[cfg(target_os = "macos")]
fn mac_h264_limit(max_width: u32, fps: u32) -> u32 {
    if cfg!(target_arch = "x86_64") && fps >= 30 && (max_width == 0 || max_width > 1920) {
        1920
    } else {
        max_width
    }
}

#[cfg(target_os = "macos")]
fn bitrate_for_quality(quality: u8) -> u32 {
    match quality {
        0..=55 => 2_000_000,
        56..=72 => 4_000_000,
        _ => 8_000_000,
    }
}

#[cfg(not(target_os = "macos"))]
fn bitrate_for_quality(quality: u8) -> u32 {
    if quality <= 55 {
        8_000_000
    } else if quality <= 72 {
        15_000_000
    } else {
        32_000_000
    }
}

// Map destination pixel centres to source coordinates. At exactly 2:1 this averages
// all four neighbours, so a thin stroke cannot disappear between sampled pixels.
fn sample_scaled_rgb(
    raw: &[u8],
    src_w: u32,
    src_h: u32,
    format: PixelFormat,
    dst_w: u32,
    dst_h: u32,
    mut write: impl FnMut(usize, usize, [i32; 3]),
) {
    fn position(i: u32, src: u32, dst: u32) -> (usize, usize, i32) {
        let fixed = ((2 * u64::from(i) + 1) * u64::from(src) * 128 / u64::from(dst))
            .saturating_sub(128);
        let start = (fixed >> 8) as usize;
        (start, (start + 1).min(src as usize - 1), (fixed & 255) as i32)
    }

    let columns: Vec<_> = (0..dst_w).map(|x| position(x, src_w, dst_w)).collect();
    let stride = src_w as usize * 4;
    let channels = if format == PixelFormat::Bgra { [2, 1, 0] } else { [0, 1, 2] };
    for y in 0..dst_h {
        let (top, bottom, fy) = position(y, src_h, dst_h);
        let row0 = &raw[top * stride..(top + 1) * stride];
        let row1 = &raw[bottom * stride..(bottom + 1) * stride];
        for (x, &(left, right, fx)) in columns.iter().enumerate() {
            let rgb = channels.map(|ch| {
                let a = left * 4 + ch;
                let b = right * 4 + ch;
                let upper = i32::from(row0[a]) * (256 - fx) + i32::from(row0[b]) * fx;
                let lower = i32::from(row1[a]) * (256 - fx) + i32::from(row1[b]) * fx;
                (upper * (256 - fy) + lower * fy + 32768) >> 16
            });
            write(x, y as usize, rgb);
        }
    }
}

fn downsample_to_rgb(
    raw: &[u8],
    src_w: u32,
    src_h: u32,
    format: PixelFormat,
    max_width: u32,
    dst: &mut Vec<u8>,
) -> (u32, u32) {
    let is_bgra = format == PixelFormat::Bgra;

    if max_width == 0 || src_w <= max_width {
        let pixel_count = (src_w as usize) * (src_h as usize);
        dst.clear();
        dst.reserve(pixel_count * 3);
        if is_bgra {
            for px in raw.chunks_exact(4) {
                dst.push(px[2]);
                dst.push(px[1]);
                dst.push(px[0]);
            }
        } else {
            for px in raw.chunks_exact(4) {
                dst.push(px[0]);
                dst.push(px[1]);
                dst.push(px[2]);
            }
        }
        return (src_w, src_h);
    }

    let dst_w = max_width;
    let dst_h = (((src_h as u64) * (dst_w as u64)) / (src_w as u64)).max(1) as u32;
    dst.clear();
    dst.reserve((dst_w as usize) * (dst_h as usize) * 3);

    sample_scaled_rgb(raw, src_w, src_h, format, dst_w, dst_h, |_, _, [r, g, b]| {
        dst.extend_from_slice(&[r as u8, g as u8, b as u8]);
    });
    (dst_w, dst_h)
}

fn primary_monitor() -> Result<Monitor> {
    let monitors = Monitor::all()?;
    if monitors.is_empty() {
        return Err(anyhow!("no display monitor found"));
    }
    if let Some(primary) = monitors.iter().find(|m| m.is_primary().unwrap_or(false)) {
        return Ok(primary.clone());
    }
    Ok(monitors[0].clone())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn half_size_keeps_thin_strokes_in_both_codecs() {
        for format in [PixelFormat::Bgra, PixelFormat::Rgba] {
            let mut data = [255u8; 4 * 4 * 4];
            for row in data.chunks_exact_mut(16) {
                row[4..7].fill(0);
            }
            let mut rgb = Vec::new();
            assert_eq!(downsample_to_rgb(&data, 4, 4, format, 2, &mut rgb), (2, 2));
            assert_eq!(rgb, [128, 128, 128, 255, 255, 255].repeat(2));
            let mut yuv = PlanarYuv::new();
            assert_eq!(yuv.fill_from_raw(&data, 4, 4, format, 2), (2, 2));
            assert_eq!(yuv.y, [126, 235, 126, 235]);
        }
    }
}

#[cfg(all(test, target_os = "macos"))]
mod mac_tests {
    use super::*;

    #[test]
    fn native_surface_respects_retina_pixel_and_framerate_limits() {
        let fast_hd = if cfg!(target_arch = "x86_64") { (1920, 1200) } else { (3072, 1920) };
        for (limit, fps, expected) in [
            (1440, 60, (1440, 900)),
            (1920, 60, (1536, 960)),
            (3840, 60, fast_hd),
            (3840, 30, fast_hd),
            (3840, 24, (3072, 1920)),
        ] {
            let profile = MacCaptureProfile::from(StreamSettings {
                max_width: limit,
                fps,
                ..StreamSettings::default()
            });
            assert_eq!(profile.dimensions(1536, 960, 2.0), expected);
        }
    }

    #[test]
    fn mac_capture_matches_mobile_presets() {
        for (max_width, fps, kbps, expected, size) in [
            (1920, 24, 2400, 2_400_000, OutputSize::Logical),
            (3840, 30, 5000, 5_000_000, OutputSize::Native),
            (3840, 30, 32000, 8_000_000, OutputSize::Native),
        ] {
            let settings = StreamSettings {
                max_width,
                fps,
                bitrate_kbps: Some(kbps),
                local_cursor: true,
                ..StreamSettings::default()
            };
            let profile = MacCaptureProfile::from(settings);
            assert_eq!(profile.size, size);
            assert_eq!(profile.fps, u32::from(fps));
            assert!(!profile.capture_cursor);
            assert_eq!(target_bitrate(settings, 1920, 1080), expected);
            assert_eq!(settings.keyframe_interval(), u64::from(fps) * 10);
            let jpeg = MacCaptureProfile::from(StreamSettings { prefer_h264: false, ..settings });
            assert_eq!(jpeg.size, OutputSize::Logical);
        }
        assert_eq!(MacCaptureProfile::from(StreamSettings::default()).size, OutputSize::Logical);
    }

    #[test]
    fn jpeg_budget_reacts_to_throughput_and_backpressure_then_recovers_slowly() {
        let mut budget = MacJpegBudget::new();
        let requested = StreamSettings { max_width: 3840, quality: 90, fps: 20, prefer_h264: false, ..StreamSettings::default() };
        assert_eq!(budget.settings(requested).max_width, 1280);
        let second = Duration::from_secs(1);
        budget.record(1_500_000, budget.since + second);
        assert_eq!(budget.settings(requested).max_width, 1120);
        budget.queued = Duration::from_millis(200);
        budget.record(200_000, budget.since + second);
        assert_eq!(budget.settings(requested).max_width, 960);
        for _ in 0..3 {
            budget.record(150_000, budget.since + second);
        }
        assert_eq!(budget.settings(requested).max_width, 960);
        budget.record(150_000, budget.since + second);
        assert_eq!(budget.settings(requested).max_width, 1120);
        let low = budget.settings(StreamSettings { max_width: 640, quality: 30, ..requested });
        assert_eq!((low.max_width, low.quality), (640, 30));
    }

    #[test]
    fn h264_switches_preserve_decodable_keyframes() {
        use openh264::decoder::Decoder;
        let mut encoder = FrameEncoder::new();
        let raw = RawFrame {
            width: 640,
            height: 360,
            format: PixelFormat::Rgba,
            data: [220, 35, 10, 255].repeat(640 * 360),
            capture_ms: 0.0,
        };
        let mut settings = StreamSettings::default();
        for width in [640, 320, 640] {
            settings.max_width = width;
            settings.prefer_h264 = true;
            let mut decoder = Decoder::new().unwrap();
            for index in 0..4 {
                if index == 3 {
                    encoder.request_keyframe();
                }
                let frame = encoder.encode_frame(&raw, settings).unwrap().unwrap();
                let (codec, encoded_width, encoded_height, payload) =
                    protocol::decode_video_frame(&frame.wire_bytes).unwrap();
                if index == 0 || index == 3 {
                    assert_eq!(codec, VideoCodec::H264Key);
                }
                let decoded = decoder.decode(payload).unwrap().unwrap();
                assert_eq!(decoded.dimensions(), (encoded_width as usize, encoded_height as usize));
                assert_eq!(encoded_width, width);
            }
            settings.prefer_h264 = false;
            let jpeg = encoder.encode_frame(&raw, settings).unwrap().unwrap();
            assert_eq!(jpeg.wire_bytes[0], VideoCodec::Jpeg as u8);
        }
    }

    #[test]
    fn mac_jpeg_round_trip_preserves_color_and_dimensions() {
        let mut rgb = [230, 30, 10].repeat(65 * 32);
        let mut jpeg = Vec::new();
        assert!(encode_mac_jpeg(&mut rgb, 65, 32, 78, &mut jpeg));
        let image = image::load_from_memory(&jpeg).unwrap().to_rgb8();
        assert_eq!(image.dimensions(), (65, 32));
        let pixel = image.get_pixel(48, 19);
        assert!(pixel[0] > 200 && pixel[1] < 60 && pixel[2] < 40);
    }
}
