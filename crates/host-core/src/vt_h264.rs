use crate::capture::{PixelFormat, RawFrame};
use crate::mac_capture::Surface;
use anyhow::{ensure, Context, Result};
use objc2::rc::Retained;
use objc2_foundation::NSData;
use protocol::{encode_video_frame, VideoCodec};
use std::ffi::c_void;
use std::ptr::{self, NonNull};

extern "C" {
    fn rd_vt_create(
        width: i32,
        height: i32,
        fps: i32,
        bitrate: i32,
        keyframe_interval: i32,
        nv12: bool,
        result: *mut *mut c_void,
    ) -> i32;
    fn rd_vt_destroy(session: *mut c_void);
    fn rd_vt_encode(
        session: *mut c_void,
        surface: *mut c_void,
        pixels: *const u8,
        width: u32,
        height: u32,
        bgra: bool,
        frame: i64,
        fps: i32,
        force: bool,
        keyframe: *mut bool,
        result: *mut *mut NSData,
    ) -> i32;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Config {
    pub width: u32,
    pub height: u32,
    pub fps: u8,
    pub bitrate: u32,
    pub keyframe_interval: i32,
    pub nv12: bool,
}

pub(crate) enum Source<'a> {
    Pixels(&'a RawFrame),
    Surface(&'a Surface),
}

pub(crate) struct Encoder {
    session: NonNull<c_void>,
    pub config: Config,
    frame: i64,
}

impl Encoder {
    pub fn new(config: Config) -> Result<Self> {
        let mut session = ptr::null_mut();
        let status = unsafe {
            rd_vt_create(
                config.width as i32,
                config.height as i32,
                config.fps.into(),
                config.bitrate as i32,
                config.keyframe_interval,
                config.nv12,
                &mut session,
            )
        };
        ensure!(status == 0, "VideoToolbox initialization failed: {status}");
        Ok(Self {
            session: NonNull::new(session).context("Missing compression session")?,
            config,
            frame: 0,
        })
    }

    pub fn encode(&mut self, source: Source<'_>, force: bool) -> Result<Vec<u8>> {
        let (surface, pixels, width, height, bgra) = match source {
            Source::Pixels(raw) => {
                let stride = raw.width as usize * 4;
                ensure!(
                    !raw.data.is_empty()
                        && stride.checked_mul(raw.height as usize) == Some(raw.data.len()),
                    "Invalid screen buffer size"
                );
                (
                    ptr::null_mut(),
                    raw.data.as_ptr(),
                    raw.width,
                    raw.height,
                    raw.format == PixelFormat::Bgra,
                )
            }
            Source::Surface(frame) => (
                frame.as_ptr(),
                ptr::null(),
                frame.width,
                frame.height,
                false,
            ),
        };
        let mut data = ptr::null_mut();
        let mut keyframe = false;
        let status = unsafe {
            rd_vt_encode(
                self.session.as_ptr(),
                surface,
                pixels,
                width,
                height,
                bgra,
                self.frame,
                self.config.fps.into(),
                force || self.frame == 0,
                &mut keyframe,
                &mut data,
            )
        };
        ensure!(status == 0, "VideoToolbox encoding failed: {status}");
        let data = unsafe { Retained::from_raw(data) }.context("Missing encoded frame")?;
        ensure!(
            keyframe || (!force && self.frame > 0),
            "Missing H.264 keyframe"
        );
        self.frame += 1;
        let codec = if keyframe {
            VideoCodec::H264Key
        } else {
            VideoCodec::H264Delta
        };
        Ok(encode_video_frame(
            codec,
            self.config.width,
            self.config.height,
            unsafe { data.as_bytes_unchecked() },
        ))
    }
}

impl Drop for Encoder {
    fn drop(&mut self) {
        unsafe { rd_vt_destroy(self.session.as_ptr()) };
    }
}
