#![cfg(target_os = "windows")]

use std::ffi::c_void;
use windows::Win32::Foundation::HANDLE;
use windows::Win32::System::StationsAndDesktops::{
    CloseDesktop, GetThreadDesktop, GetUserObjectInformationW, OpenInputDesktop, SetThreadDesktop,
    DESKTOP_ACCESS_FLAGS, DESKTOP_CONTROL_FLAGS, HDESK, UOI_NAME,
};
use windows::Win32::System::Threading::GetCurrentThreadId;

// Standard DESKTOP_ALL_ACCESS / generic read-write-switch rights needed for capture & SendInput.
const DESKTOP_ACCESS_ALL: u32 = 0x01FF;

fn desktop_name(desk: HDESK) -> Option<String> {
    unsafe {
        let mut buf = [0u16; 128];
        let mut needed = 0u32;
        if GetUserObjectInformationW(
            HANDLE(desk.0),
            UOI_NAME,
            Some(buf.as_mut_ptr() as *mut c_void),
            (buf.len() * 2) as u32,
            Some(&mut needed),
        )
        .is_ok()
        {
            let len = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
            return Some(String::from_utf16_lossy(&buf[..len]));
        }
        None
    }
}

/// Binds the calling OS thread to the currently active Windows input desktop
/// (e.g., `Default`, `Winlogon` lock screen, or UAC secure desktop).
/// Returns `true` if the thread switched to a different desktop.
pub fn sync_thread_to_active_desktop() -> bool {
    unsafe {
        let Ok(input_desk) = OpenInputDesktop(
            DESKTOP_CONTROL_FLAGS(0),
            false,
            DESKTOP_ACCESS_FLAGS(DESKTOP_ACCESS_ALL),
        ) else {
            return false;
        };

        let cur_desk = GetThreadDesktop(GetCurrentThreadId()).ok();
        let cur_name = cur_desk.and_then(desktop_name);
        let new_name = desktop_name(input_desk);

        if cur_name.is_some() && cur_name == new_name {
            let _ = CloseDesktop(input_desk);
            return false;
        }

        let switched = SetThreadDesktop(input_desk).is_ok();
        let _ = CloseDesktop(input_desk);
        if switched {
            tracing::info!(
                "Switched worker thread desktop: {:?} -> {:?}",
                cur_name,
                new_name
            );
        }
        switched
    }
}
