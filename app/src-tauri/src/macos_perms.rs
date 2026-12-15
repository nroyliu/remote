use serde::Serialize;

#[derive(Debug, Clone, Serialize)]
pub struct MacPermissionsDto {
    pub is_macos: bool,
    pub screen_recording: bool,
    pub accessibility: bool,
}

#[cfg(target_os = "macos")]
mod imp {
    use super::MacPermissionsDto;
    use std::process::Command;

    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGPreflightScreenCaptureAccess() -> bool;
        fn CGRequestScreenCaptureAccess() -> bool;
    }

    #[link(name = "ApplicationServices", kind = "framework")]
    extern "C" {
        fn AXIsProcessTrusted() -> bool;
    }

    pub fn check() -> MacPermissionsDto {
        unsafe {
            MacPermissionsDto {
                is_macos: true,
                screen_recording: CGPreflightScreenCaptureAccess(),
                accessibility: AXIsProcessTrusted(),
            }
        }
    }

    pub fn request_and_open(kind: &str) {
        match kind {
            "screen" => {
                unsafe {
                    let _ = CGRequestScreenCaptureAccess();
                }
                let _ = Command::new("open")
                    .arg("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
                    .spawn();
            }
            "accessibility" => {
                let _ = Command::new("open")
                    .arg("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
                    .spawn();
            }
            _ => {
                let _ = Command::new("open")
                    .arg("x-apple.systempreferences:com.apple.preference.security")
                    .spawn();
            }
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod imp {
    use super::MacPermissionsDto;

    pub fn check() -> MacPermissionsDto {
        MacPermissionsDto {
            is_macos: false,
            screen_recording: true,
            accessibility: true,
        }
    }

    pub fn request_and_open(_kind: &str) {}
}

pub fn check_permissions() -> MacPermissionsDto {
    imp::check()
}

pub fn request_and_open_settings(kind: &str) {
    imp::request_and_open(kind);
}
