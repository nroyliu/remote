use anyhow::{anyhow, Result};
use image::{codecs::jpeg::JpegEncoder as ImgJpegEncoder, ExtendedColorType};
use openh264::{
    encoder::{Encoder as H264Encoder, EncoderConfig, FrameType, RateControlMode, UsageType},
    formats::YUVSource,
    OpenH264API,
};
use protocol::{encode_video_frame, VideoCodec};
use std::time::Instant;
use tracing::{info, warn};
use xcap::Monitor;

#[cfg(target_os = "windows")]
use crate::desktop;
#[cfg(target_os = "windows")]
use crate::dxgi::{DxgiCaptureStatus, DxgiCapturer};
#[cfg(target_os = "windows")]
use crate::mf_h264::MfH264Encoder;

#[derive(Debug, Clone, Copy)]
pub struct StreamSettings {
    pub fps: u8,
    pub quality: u8,
    pub max_width: u32,
    pub prefer_h264: bool,
}

impl Default for StreamSettings {
    fn default() -> Self {
        Self {
            fps: 60,
            quality: 68,
            max_width: 1920,
            prefer_h264: true,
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
        let mut dst_w = if max_width == 0 || src_w <= max_width {
            src_w
        } else {
            max_width
        };
        let mut dst_h = if dst_w == src_w {
            src_h
        } else {
            (((src_h as u64) * (dst_w as u64)) / (src_w as u64)).max(2) as u32
        };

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

        // Precompute X lookup table once per frame.
        let mut x_offsets = Vec::with_capacity(w);
        for x in 0..w {
            let sx = (((x as u64) * (src_w as u64)) / (w as u64)) as usize;
            x_offsets.push(sx * 4);
        }

        let is_bgra = format == PixelFormat::Bgra;
        let row_stride = (src_w as usize) * 4;

        // Fast integer BT.601 approximation using bit-shifts; eliminates bounds checks via slicing.
        for y in 0..h {
            let sy = (((y as u64) * (src_h as u64)) / (h as u64)) as usize;
            let row = &raw[sy * row_stride..(sy + 1) * row_stride];
            let y_row = &mut self.y[y * w..(y + 1) * w];

            if y & 1 == 0 {
                let uv_row_idx = (y >> 1) * uv_w;
                let u_row = &mut self.u[uv_row_idx..uv_row_idx + uv_w];
                let v_row = &mut self.v[uv_row_idx..uv_row_idx + uv_w];

                for (x, &x_off) in x_offsets.iter().enumerate() {
                    let (r, g, b) = if is_bgra {
                        (row[x_off + 2] as i32, row[x_off + 1] as i32, row[x_off] as i32)
                    } else {
                        (row[x_off] as i32, row[x_off + 1] as i32, row[x_off + 2] as i32)
                    };
                    y_row[x] = (((66 * r + 129 * g + 25 * b + 128) >> 8) + 16) as u8;
                    if x & 1 == 0 {
                        let ux = x >> 1;
                        u_row[ux] = (((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128) as u8;
                        v_row[ux] = (((112 * r - 94 * g - 18 * b + 128) >> 8) + 128) as u8;
                    }
                }
            } else {
                for (x, &x_off) in x_offsets.iter().enumerate() {
                    let (r, g, b) = if is_bgra {
                        (row[x_off + 2] as i32, row[x_off + 1] as i32, row[x_off] as i32)
                    } else {
                        (row[x_off] as i32, row[x_off + 1] as i32, row[x_off + 2] as i32)
                    };
                    y_row[x] = (((66 * r + 129 * g + 25 * b + 128) >> 8) + 16) as u8;
                }
            }
        }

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

/// Runs on the dedicated Capture OS thread (holds OS handles that may be `!Send`).
pub struct ScreenCapturer {
    #[cfg(target_os = "windows")]
    dxgi: Option<DxgiCapturer>,
    #[cfg(target_os = "windows")]
    dxgi_retry_after: Instant,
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

        Self {
            #[cfg(target_os = "windows")]
            dxgi,
            #[cfg(target_os = "windows")]
            dxgi_retry_after: Instant::now(),
            cached_monitor: primary_monitor().ok(),
            has_sent_initial: false,
        }
    }

    pub fn primary_dimensions() -> Result<(u32, u32)> {
        let monitor = primary_monitor()?;
        Ok((monitor.width(), monitor.height()))
    }

    pub fn is_using_dxgi(&self) -> bool {
        #[cfg(target_os = "windows")]
        {
            self.dxgi.is_some()
        }
        #[cfg(not(target_os = "windows"))]
        {
            false
        }
    }

    /// Captures a new raw frame into a recycled buffer. Returns `Ok(None)` if DXGI reports no screen change.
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
                        self.dxgi_retry_after = Instant::now() + std::time::Duration::from_secs(2);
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
                        self.dxgi_retry_after =
                            Instant::now() + std::time::Duration::from_millis(250);
                        desktop::sync_thread_to_active_desktop();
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
        let (dst_w, dst_h) = fill_nv12_from_raw(
            &raw.data,
            raw.width,
            raw.height,
            raw.format,
            settings.max_width,
            &mut self.nv12_buf,
        );
        let conv_ms = t_conv.elapsed().as_secs_f32() * 1000.0;

        let target_bps = bitrate_for_quality(settings.quality);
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
        let force_idr = self.need_keyframe || (self.frames_encoded % (settings.fps.max(1) as u64) == 0);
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
        let target_bps = bitrate_for_quality(settings.quality);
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
                .rate_control_mode(RateControlMode::Bitrate)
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
        let force_idr = self.need_keyframe || (self.frames_encoded % (settings.fps.max(1) as u64) == 0);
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

fn bitrate_for_quality(quality: u8) -> u32 {
    if quality <= 55 {
        6_000_000
    } else if quality <= 72 {
        10_000_000
    } else {
        16_000_000
    }
}

#[cfg(target_os = "windows")]
fn fill_nv12_from_raw(
    raw: &[u8],
    src_w: u32,
    src_h: u32,
    format: PixelFormat,
    max_width: u32,
    dst: &mut Vec<u8>,
) -> (u32, u32) {
    let mut dst_w = if max_width == 0 || src_w <= max_width {
        src_w
    } else {
        max_width
    };
    let mut dst_h = if dst_w == src_w {
        src_h
    } else {
        (((src_h as u64) * (dst_w as u64)) / (src_w as u64)).max(2) as u32
    };
    dst_w = (dst_w & !1).max(2);
    dst_h = (dst_h & !1).max(2);

    let w = dst_w as usize;
    let h = dst_h as usize;
    let y_size = w * h;
    let total = y_size + y_size / 2;
    dst.resize(total, 128);

    let (y_plane, uv_plane) = dst.split_at_mut(y_size);
    let mut x_offsets = Vec::with_capacity(w);
    for x in 0..w {
        let sx = (((x as u64) * (src_w as u64)) / (w as u64)) as usize;
        x_offsets.push(sx * 4);
    }

    let is_bgra = format == PixelFormat::Bgra;
    let row_stride = (src_w as usize) * 4;

    for y in 0..h {
        let sy = (((y as u64) * (src_h as u64)) / (h as u64)) as usize;
        let row = &raw[sy * row_stride..(sy + 1) * row_stride];
        let y_row = &mut y_plane[y * w..(y + 1) * w];

        if y & 1 == 0 {
            let uv_row = &mut uv_plane[(y >> 1) * w..((y >> 1) + 1) * w];
            for (x, &x_off) in x_offsets.iter().enumerate() {
                let (r, g, b) = if is_bgra {
                    (row[x_off + 2] as i32, row[x_off + 1] as i32, row[x_off] as i32)
                } else {
                    (row[x_off] as i32, row[x_off + 1] as i32, row[x_off + 2] as i32)
                };
                y_row[x] = (((66 * r + 129 * g + 25 * b + 128) >> 8) + 16) as u8;
                if x & 1 == 0 {
                    uv_row[x] = (((-38 * r - 74 * g + 112 * b + 128) >> 8) + 128) as u8;
                    uv_row[x + 1] = (((112 * r - 94 * g - 18 * b + 128) >> 8) + 128) as u8;
                }
            }
        } else {
            for (x, &x_off) in x_offsets.iter().enumerate() {
                let (r, g, b) = if is_bgra {
                    (row[x_off + 2] as i32, row[x_off + 1] as i32, row[x_off] as i32)
                } else {
                    (row[x_off] as i32, row[x_off + 1] as i32, row[x_off + 2] as i32)
                };
                y_row[x] = (((66 * r + 129 * g + 25 * b + 128) >> 8) + 16) as u8;
            }
        }
    }

    (dst_w, dst_h)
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

    let mut x_offsets = Vec::with_capacity(dst_w as usize);
    for x in 0..dst_w {
        let sx = (((x as u64) * (src_w as u64)) / (dst_w as u64)) as usize;
        x_offsets.push(sx * 4);
    }

    let row_stride = (src_w as usize) * 4;
    for y in 0..dst_h {
        let sy = (((y as u64) * (src_h as u64)) / (dst_h as u64)) as usize;
        let row_start = sy * row_stride;
        if is_bgra {
            for &x_off in &x_offsets {
                let idx = row_start + x_off;
                dst.push(raw[idx + 2]);
                dst.push(raw[idx + 1]);
                dst.push(raw[idx]);
            }
        } else {
            for &x_off in &x_offsets {
                let idx = row_start + x_off;
                dst.push(raw[idx]);
                dst.push(raw[idx + 1]);
                dst.push(raw[idx + 2]);
            }
        }
    }

    (dst_w, dst_h)
}

fn primary_monitor() -> Result<Monitor> {
    let monitors = Monitor::all()?;
    if monitors.is_empty() {
        return Err(anyhow!("no display monitor found"));
    }
    if let Some(primary) = monitors.iter().find(|m| m.is_primary()) {
        return Ok(primary.clone());
    }
    Ok(monitors[0].clone())
}
