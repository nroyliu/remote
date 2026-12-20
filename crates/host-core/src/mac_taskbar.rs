use objc2::{rc::Retained, runtime::AnyObject};
use objc2_foundation::NSData;
use protocol::WindowInfo;

extern "C" {
    fn rd_taskbar_create() -> *mut AnyObject;
    fn rd_taskbar_clear(handle: *mut AnyObject);
    fn rd_taskbar_refresh(handle: *mut AnyObject) -> *mut NSData;
    fn rd_taskbar_toggle(handle: *mut AnyObject, id: u32) -> i32;
}

pub(crate) struct Taskbar {
    handle: Retained<AnyObject>,
    denied: bool,
}

impl Default for Taskbar {
    fn default() -> Self {
        Self {
            handle: unsafe { Retained::from_raw(rd_taskbar_create()) }
                .expect("Missing window list"),
            denied: false,
        }
    }
}

impl Taskbar {
    pub(crate) fn check_access(&mut self) -> Option<&'static str> {
        self.denied = false;
        None
    }

    pub(crate) fn refresh(&mut self) -> Vec<WindowInfo> {
        if self.denied {
            return Vec::new();
        }
        let handle = Retained::as_ptr(&self.handle).cast_mut();
        let Some(data) = (unsafe { Retained::from_raw(rd_taskbar_refresh(handle)) }) else {
            return Vec::new();
        };
        decode_snapshot(unsafe { data.as_bytes_unchecked() }).unwrap_or_else(|_| {
            unsafe { rd_taskbar_clear(handle) };
            tracing::warn!("Invalid macOS window list");
            Vec::new()
        })
    }

    pub(crate) fn toggle(&self, id: u32) -> Result<(), &'static str> {
        if self.denied {
            return Err("请先在 Mac 上允许辅助功能权限");
        }
        match unsafe { rd_taskbar_toggle(Retained::as_ptr(&self.handle).cast_mut(), id) } {
            0 => Ok(()),
            1 => Err("窗口已关闭，请选择其他窗口"),
            2 => Err("此应用暂时无法隐藏"),
            3 => Err("此窗口暂时无法还原"),
            _ => Err("无法切换到此窗口"),
        }
    }
}

fn decode_snapshot(bytes: &[u8]) -> serde_json::Result<Vec<WindowInfo>> {
    let mut windows: Vec<WindowInfo> = serde_json::from_slice(bytes)?;
    windows.sort_unstable_by_key(|window| window.id);
    Ok(windows)
}

#[cfg(test)]
mod tests {
    use super::*;
    use protocol::HostMessage;

    #[test]
    fn same_title_windows_keep_id_order_and_optional_icons() {
        let windows = decode_snapshot(
            br#"[
            {"id":7,"title":"Document","active":true,"minimized":false,"icon":"aWNvbg=="},
            {"id":3,"title":"Document","active":false,"minimized":true}
        ]"#,
        )
        .unwrap();
        let msg = serde_json::to_value(HostMessage::WindowList {
            windows,
            hide_on_repeat: true,
        })
        .unwrap();
        assert_eq!(msg["type"], "window_list");
        assert_eq!(msg["hide_on_repeat"], true);
        let rows = &msg["windows"];
        assert_eq!(rows[0]["id"], 3);
        assert_eq!(rows[0]["minimized"], true);
        assert!(rows[0].get("icon").is_none());
        assert_eq!(rows[1]["id"], 7);
        assert_eq!(rows[1]["active"], true);
        assert_eq!(rows[1]["icon"], "aWNvbg==");
    }

    #[test]
    fn empty_session_cannot_activate_arbitrary_ids() {
        let bar = Taskbar::default();
        assert!(bar.toggle(1).is_err());
        assert!(bar.toggle(u32::MAX).is_err());
    }
}
