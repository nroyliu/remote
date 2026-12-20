use anyhow::{ensure, Context, Result};
use std::ffi::c_void;
use std::ptr::{self, NonNull};
use std::time::{Duration, Instant};

extern "C" {
    fn rd_sck_start(display: u32, width: u32, height: u32, fps: i32, capture_cursor: bool) -> *mut c_void;
    fn rd_sck_next(
        handle: *mut c_void,
        timeout: u32,
        repeat: bool,
        result: *mut *mut c_void,
    ) -> i32;
    fn rd_sck_destroy(handle: *mut c_void);
    fn CVPixelBufferRelease(buffer: *mut c_void);
}

pub(crate) struct Surface {
    buffer: NonNull<c_void>,
    pub width: u32,
    pub height: u32,
    pub capture_ms: f32,
}

unsafe impl Send for Surface {}

impl Surface {
    pub fn as_ptr(&self) -> *mut c_void {
        self.buffer.as_ptr()
    }
}

impl Drop for Surface {
    fn drop(&mut self) {
        unsafe { CVPixelBufferRelease(self.buffer.as_ptr()) };
    }
}

pub(crate) struct Stream {
    handle: NonNull<c_void>,
    width: u32,
    height: u32,
    started: Instant,
    last_frame: Option<Instant>,
}

impl Stream {
    pub fn new(display: u32, width: u32, height: u32, fps: u32, capture_cursor: bool) -> Result<Self> {
        let handle = unsafe { rd_sck_start(display, width, height, fps as i32, capture_cursor) };
        Ok(Self {
            handle: NonNull::new(handle).context("Failed to start ScreenCaptureKit NV12")?,
            width,
            height,
            started: Instant::now(),
            last_frame: None,
        })
    }

    pub fn next(&mut self, timeout: u32) -> Result<Option<Surface>> {
        let start = Instant::now();
        let repeat = self
            .last_frame
            .is_some_and(|last| last.elapsed() >= Duration::from_secs(1));
        let mut buffer = ptr::null_mut();
        let status = unsafe { rd_sck_next(self.handle.as_ptr(), timeout, repeat, &mut buffer) };
        ensure!(status >= 0, "ScreenCaptureKit NV12 stream stopped");
        if status == 0 {
            ensure!(
                self.last_frame.is_some() || self.started.elapsed() < Duration::from_secs(2),
                "ScreenCaptureKit NV12 initial frame timed out"
            );
            return Ok(None);
        }
        self.last_frame = Some(Instant::now());
        Ok(Some(Surface {
            buffer: NonNull::new(buffer).context("Missing ScreenCaptureKit surface")?,
            width: self.width,
            height: self.height,
            capture_ms: start.elapsed().as_secs_f32() * 1000.0,
        }))
    }
}

impl Drop for Stream {
    fn drop(&mut self) {
        unsafe { rd_sck_destroy(self.handle.as_ptr()) };
    }
}
