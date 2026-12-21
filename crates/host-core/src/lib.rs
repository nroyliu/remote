pub mod audio;
pub mod capture;
pub mod clipboard;
#[cfg(target_os = "windows")]
pub mod desktop;
#[cfg(target_os = "windows")]
pub mod dxgi;
pub mod input;
#[cfg(target_os = "macos")]
mod mac_capture;
#[cfg(target_os = "windows")]
pub mod mf_h264;
pub mod session;
#[cfg(target_os = "windows")]
mod taskbar;
#[cfg(target_os = "macos")]
#[path = "mac_taskbar.rs"]
mod taskbar;
#[cfg(target_os = "macos")]
mod vt_h264;

pub use capture::{CaptureFrame, FrameEncoder, ScreenCapturer, StreamSettings};
pub use input::InputWorker;
pub use session::{
    run_host_session, ApprovalDecision, ApprovalHandler, ControlRequest, HostAuthConfig,
    SessionMessage,
};
