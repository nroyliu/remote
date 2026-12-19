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
        let cap_w = if max_width == 0 { 3840 } else { max_width.min(3840) };
        let cap_h = 2160u32;

        let mut dst_w = src_w;
        let mut dst_h = src_h;
        if dst_w > cap_w {
            dst_h = (((dst_h as u64) * (cap_w as u64)) / (dst_w as u64)).max(2) as u32;
            dst_w = cap_w;
        }
        if dst_h > cap_h {
            dst_w = (((dst_w as u64) * (cap_h as u64)) / (dst_h as u64)).max(2) as u32;
            dst_h = cap_h;
        }

        // I420 requires even width and height.
        dst_w = (dst_w & !1).max(2);
        dst_h = (dst_h & !1).max(2);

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
struct MacScreenRecorder {
    recorder: VideoRecorder,
    rx: Option<Receiver<XcapFrame>>,
}

#[cfg(target_os = "macos")]
impl MacScreenRecorder {
    fn start_for(monitor: &Monitor, capture_cursor: bool) -> Result<Self> {
        let opts = VideoRecorderOptions::default()
            .fps(60)
            .captures_cursor(capture_cursor)
            .excludes_own_windows(false)
            .output_size(OutputSize::Native);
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
    capture_cursor: bool,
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

        #[cfg(target_os = "macos")]
        let sck = cached_monitor.as_ref().and_then(|mon| {
            match MacScreenRecorder::start_for(mon, true) {
                Ok(rec) => {
                    info!(
                        "Using macOS ScreenCaptureKit ({}x{} logical, native Retina pixels)",
                        mon.width().unwrap_or(0),
                        mon.height().unwrap_or(0)
                    );
                    Some(rec)
                }
                Err(err) => {
                    warn!("macOS ScreenCaptureKit unavailable, falling back to CG capture: {err}");
                    None
                }
            }
        });

        Self {
            #[cfg(target_os = "windows")]
            dxgi,
            #[cfg(target_os = "windows")]
            dxgi_retry_after: Instant::now(),
            #[cfg(target_os = "macos")]
            sck,
            #[cfg(target_os = "macos")]
            capture_cursor: true,
            #[cfg(target_os = "macos")]
            sck_retry_after: Instant::now() + Duration::from_secs(5),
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
    pub fn set_capture_cursor(&mut self, enabled: bool) {
        if self.capture_cursor != enabled {
            self.capture_cursor = enabled;
            self.sck = None;
            self.last_sck_frame = None;
            self.sck_retry_after = Instant::now();
        }
    }

    pub fn is_using_dxgi(&self) -> bool {
        #[cfg(target_os = "windows")]
        {
            self.dxgi.is_some()
        }
        #[cfg(target_os = "macos")]
        {
            self.sck.is_some()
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
                if let Ok(mon) = primary_monitor() {
                    match MacScreenRecorder::start_for(&mon, self.capture_cursor) {
                        Ok(rec) => {
                            info!("macOS ScreenCaptureKit recovered");
                            self.sck = Some(rec);
                            self.sck_started_at = Instant::now();
                            self.cached_monitor = Some(mon);
                        }
                        Err(_) => {
                            self.sck_retry_after = Instant::now() + Duration::from_secs(5);
                        }
                    }
                }
            }

            if let Some(sck) = self.sck.as_ref() {
                if let Some(rx) = sck.rx.as_ref() {
                    match rx.recv_timeout(Duration::from_millis(timeout_ms.max(16) as u64)) {
                        Ok(frame) => {
                            self.has_sent_initial = true;
                            self.last_sck_emit = Instant::now();
                            self.last_sck_frame = Some((frame.width, frame.height, frame.raw.clone()));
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

/// Runs on the dedicated Encoder OS thread in parallel with Capture.
/// Windows prefers GPU hardware H.264 (Media Foundation MFT: NVENC/QSV/AMF),
/// falling back to OpenH264 and finally JPEG.
pub struct FrameEncoder {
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
            #[cfg(target_os = "windows")]
            mf_h264: None,
            #[cfg(target_os = "windows")]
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

    #[cfg(target_os = "windows")]
    fn try_encode_mf_h264(
        &mut self,
        raw: &RawFrame,
        settings: StreamSettings,
    ) -> Result<Option<CaptureFrame>> {
        let t_conv = Instant::now();
        // Use the same pixel-centred downsampling as OpenH264, then interleave UV for MF.
        let (dst_w, dst_h) = self.yuv.fill_from_raw(
            &raw.data, raw.width, raw.height, raw.format, settings.max_width,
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
                .usage_type(UsageType::ScreenContentRealTime)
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

    pub fn encode_frame(&mut self, raw: &RawFrame, settings: StreamSettings) -> Result<Option<CaptureFrame>> {
        if settings.prefer_h264 {
            #[cfg(target_os = "windows")]
            if !self.mf_sync_disabled {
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
        let mut enc = ImgJpegEncoder::new_with_quality(&mut self.out_buf, q);
        enc.encode(&self.rgb_buf, dst_w, dst_h, ExtendedColorType::Rgb8)?;
        let enc_ms = t_enc.elapsed().as_secs_f32() * 1000.0;

        let wire_bytes = encode_video_frame(VideoCodec::Jpeg, dst_w, dst_h, &self.out_buf);
        self.record_stats("JPEG", raw.capture_ms, conv_ms, enc_ms, wire_bytes.len(), dst_w, dst_h);

        Ok(CaptureFrame {
            screen_width: raw.width,
            screen_height: raw.height,
            encoded_width: dst_w,
            encoded_height: dst_h,
            encoder_name: "JPEG".to_string(),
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
            info!(
                "[{}] {:.1} fps | {:.0} KB/s | cap={:.1}ms conv={:.1}ms enc={:.1}ms ({}x{})",
                mode, actual_fps, kb_per_sec, capture_ms, conv_ms, enc_ms, dst_w, dst_h
            );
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
        return (kbps as f64 * scale).clamp(500.0, 32_000.0) as u32 * 1000;
    }
    let quality = settings.quality;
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
