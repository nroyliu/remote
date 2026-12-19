use crate::{HostAuthConfig, InputWorker, SessionMessage};
use base64::{engine::general_purpose::STANDARD, Engine};
use image::{codecs::png::PngEncoder, ExtendedColorType, ImageEncoder};
use protocol::{HostMessage, WindowInfo};
use std::{ptr, sync::Arc, time::Duration};
use tokio::sync::mpsc;
use windows::Win32::{
    Foundation::{CloseHandle, BOOL, HWND, LPARAM, WPARAM},
    Graphics::{
        Dwm::{DwmGetWindowAttribute, DWMWA_CLOAKED},
        Gdi::*,
    },
    System::Com::{
        CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER,
        COINIT_MULTITHREADED,
    },
    System::Threading::{
        OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32,
        PROCESS_QUERY_LIMITED_INFORMATION,
    },
    UI::{
        Accessibility::{CUIAutomation, IUIAutomation},
        WindowsAndMessaging::*,
    },
};

struct Entry {
    id: u32,
    hwnd: HWND,
    pid: u32,
    title: String,
    icon: Option<String>,
}

// Native handles stay on this session's worker. Viewers only see session-local IDs.
#[derive(Default)]
struct Taskbar {
    entries: Vec<Entry>,
    next_id: u32,
}

pub fn start(
    outgoing: mpsc::Sender<SessionMessage>,
    auth: Arc<dyn Fn() -> HostAuthConfig + Send + Sync>,
    input: InputWorker,
) -> mpsc::Sender<Option<u32>> {
    let (tx, mut rx) = mpsc::channel(4);
    std::thread::spawn(move || {
        let mut bar = Taskbar::default();
        while let Some(request) = rx.blocking_recv() {
            if rx.is_closed() || outgoing.is_closed() || !auth().allow_control {
                break;
            }
            if let Some(id) = request {
                let error = if input.is_local_override() {
                    Some("电脑端正在操作，请稍后再试")
                } else {
                    bar.toggle(id).err()
                };
                if let Some(message) = error {
                    let msg = HostMessage::WindowSwitchFailed {
                        message: message.into(),
                    };
                    let _ = outgoing
                        .blocking_send(SessionMessage::Text(serde_json::to_string(&msg).unwrap()));
                }
            }
            let windows = bar.refresh();
            if rx.is_closed() || !auth().allow_control {
                break;
            }
            let msg = HostMessage::WindowList { windows };
            if outgoing
                .blocking_send(SessionMessage::Text(serde_json::to_string(&msg).unwrap()))
                .is_err()
            {
                break;
            }
        }
    });
    tx
}

impl Taskbar {
    fn refresh(&mut self) -> Vec<WindowInfo> {
        unsafe extern "system" fn collect(hwnd: HWND, param: LPARAM) -> BOOL {
            let handles = &mut *(param.0 as *mut Vec<HWND>);
            handles.push(hwnd);
            BOOL(1)
        }
        let mut handles: Vec<HWND> = Vec::new();
        // EnumWindows invokes collect synchronously, while handles is exclusively borrowed.
        unsafe {
            let _ = EnumWindows(Some(collect), LPARAM(ptr::addr_of_mut!(handles) as isize));
        }
        let mut next = Vec::new();
        let mut app_icons = std::collections::HashMap::new();
        for hwnd in handles {
            let Some((pid, title)) = window_info(hwnd) else {
                continue;
            };
            let (id, icon) =
                if let Some(prev) = self.entries.iter().find(|e| e.hwnd == hwnd && e.pid == pid) {
                    (prev.id, None)
                } else {
                    self.next_id += 1;
                    let icon = app_icons
                        .entry(pid)
                        .or_insert_with(|| application_icon(pid));
                    (self.next_id, icon.clone().or_else(|| window_icon(hwnd)))
                };
            next.push(Entry {
                id,
                hwnd,
                pid,
                title,
                icon,
            });
            if next.len() == 128 {
                break;
            }
        }
        // Z-order changes on every activation. Keep each icon under the user's finger.
        next.sort_by_key(|e| e.id);
        self.entries = next;
        let foreground = unsafe { GetForegroundWindow() };
        self.entries
            .iter_mut()
            .map(|e| WindowInfo {
                id: e.id,
                title: e.title.clone(),
                icon: e.icon.take(),
                active: !unsafe { IsIconic(e.hwnd).as_bool() } && is_foreground(e.hwnd, foreground),
                minimized: unsafe { IsIconic(e.hwnd).as_bool() },
            })
            .collect()
    }

    fn toggle(&self, id: u32) -> Result<(), &'static str> {
        self.select(id, true)
    }

    #[cfg(test)]
    fn activate(&self, id: u32) -> Result<(), &'static str> {
        self.select(id, false)
    }

    fn select(&self, id: u32, toggle: bool) -> Result<(), &'static str> {
        let e = self
            .entries
            .iter()
            .find(|e| e.id == id)
            .ok_or("窗口已关闭，请选择其他窗口")?;
        if window_info(e.hwnd).map(|(pid, _)| pid) != Some(e.pid) {
            return Err("窗口已关闭或移到其他桌面");
        }
        unsafe {
            // Decide at click time: the viewer's last snapshot may be up to a second old.
            if toggle && !IsIconic(e.hwnd).as_bool() && is_foreground(e.hwnd, GetForegroundWindow()) {
                let _ = SendMessageTimeoutW(
                    e.hwnd, WM_SYSCOMMAND, WPARAM(SC_MINIMIZE as usize), LPARAM(0),
                    SMTO_ABORTIFHUNG | SMTO_BLOCK, 350, None,
                );
                for _ in 0..25 {
                    if IsIconic(e.hwnd).as_bool() {return Ok(());}
                    std::thread::sleep(Duration::from_millis(20));
                }
                return Err("此窗口暂时无法最小化");
            }
            if IsIconic(e.hwnd).as_bool() {
                let _ = SendMessageTimeoutW(
                    e.hwnd,
                    WM_SYSCOMMAND,
                    WPARAM(SC_RESTORE as usize),
                    LPARAM(0),
                    SMTO_ABORTIFHUNG | SMTO_BLOCK,
                    350,
                    None,
                );
            }
            // A modal dialog owns focus while its parent is disabled.
            let popup = GetLastActivePopup(e.hwnd);
            let target =
                if IsWindowVisible(popup).as_bool() && GetAncestor(popup, GA_ROOTOWNER) == e.hwnd {
                    popup
                } else {
                    e.hwnd
                };
            if is_foreground(e.hwnd, GetForegroundWindow()) && !IsIconic(e.hwnd).as_bool() {
                return Ok(());
            }
            let accepted = SetForegroundWindow(target).as_bool();
            // A successful request can still be delayed by another process's message loop.
            let focus_after = if accepted { 6 } else { 0 };
            for attempt in 0..30 {
                if is_foreground(e.hwnd, GetForegroundWindow()) && !IsIconic(e.hwnd).as_bool() {
                    return Ok(());
                }
                if attempt == focus_after {
                    focus_window(target);
                }
                std::thread::sleep(Duration::from_millis(20));
            }
            if !IsWindow(e.hwnd).as_bool() {
                return Err("窗口已关闭");
            }
            if IsIconic(e.hwnd).as_bool() {
                return Err("窗口仍处于最小化状态，请稍后重试");
            }
        }
        Err("Windows 未将此窗口切到前台")
    }
}

unsafe fn focus_window(hwnd: HWND) {
    if CoInitializeEx(None, COINIT_MULTITHREADED).is_err() {
        return;
    }
    let automation: windows::core::Result<IUIAutomation> =
        CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER);
    if let Ok(ui) = automation {
        if let Ok(element) = ui.ElementFromHandle(hwnd) {
            let _ = element.SetFocus();
        }
    }
    CoUninitialize();
}

fn is_foreground(hwnd: HWND, foreground: HWND) -> bool {
    hwnd == foreground || unsafe { GetAncestor(foreground, GA_ROOTOWNER) == hwnd }
}

fn window_info(hwnd: HWND) -> Option<(u32, String)> {
    unsafe {
        if !IsWindowVisible(hwnd).as_bool() || hwnd == GetShellWindow() {
            return None;
        }
        let style = WINDOW_EX_STYLE(GetWindowLongW(hwnd, GWL_EXSTYLE) as u32);
        if !style.contains(WS_EX_APPWINDOW)
            && (style.contains(WS_EX_TOOLWINDOW)
                || style.contains(WS_EX_NOACTIVATE)
                || GetWindow(hwnd, GW_OWNER).is_ok())
        {
            return None;
        }
        let mut cloaked = 0u32;
        let _ = DwmGetWindowAttribute(hwnd, DWMWA_CLOAKED, ptr::addr_of_mut!(cloaked).cast(), 4);
        if cloaked != 0 {
            return None;
        }
        let mut title = [0u16; 512];
        let n = GetWindowTextW(hwnd, &mut title) as usize;
        if n == 0 {
            return None;
        }
        let mut pid = 0;
        if GetWindowThreadProcessId(hwnd, Some(&mut pid)) == 0 {
            return None;
        }
        Some((pid, String::from_utf16_lossy(&title[..n])))
    }
}

const ICON_SIZE: i32 = 128;

// WM_GETICON commonly returns 16/32px even on a high-density monitor. Ask the
// executable for its large icon resource and only fall back to the window icon.
fn application_icon(pid: u32) -> Option<String> {
    unsafe {
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).ok()?;
        let mut path = [0u16; 260];
        let mut length = path.len() as u32;
        let result = QueryFullProcessImageNameW(
            process,
            PROCESS_NAME_WIN32,
            windows::core::PWSTR(path.as_mut_ptr()),
            &mut length,
        );
        let _ = CloseHandle(process);
        result.ok()?;
        let name = String::from_utf16_lossy(&path[..length as usize]);
        // Shell hosts display windows for multiple unrelated applications.
        if [
            "ApplicationFrameHost.exe",
            "explorer.exe",
            "rundll32.exe",
            "mmc.exe",
        ]
        .iter()
        .any(|host| {
            name.rsplit('\\')
                .next()
                .is_some_and(|n| n.eq_ignore_ascii_case(host))
        }) {
            return None;
        }
        let mut icons = [HICON::default()];
        if PrivateExtractIconsW(&path, 0, ICON_SIZE, ICON_SIZE, Some(&mut icons), None, 0) != 1
            || icons[0].is_invalid()
        {
            return None;
        }
        let png = encode_icon(icons[0]);
        let _ = DestroyIcon(icons[0]);
        png
    }
}

fn window_icon(hwnd: HWND) -> Option<String> {
    unsafe {
        let mut handle = 0;
        // Bound the wait for an unresponsive application. The icon is borrowed.
        for kind in [ICON_BIG, ICON_SMALL2, ICON_SMALL] {
            let sent = SendMessageTimeoutW(
                hwnd,
                WM_GETICON,
                WPARAM(kind as usize),
                LPARAM(384),
                SMTO_ABORTIFHUNG | SMTO_BLOCK,
                40,
                Some(&mut handle),
            );
            if sent.0 == 0 || handle != 0 {
                break;
            }
        }
        if handle == 0 {
            handle = GetClassLongPtrW(hwnd, GCLP_HICON);
        }
        if handle == 0 {
            handle = GetClassLongPtrW(hwnd, GCLP_HICONSM);
        }
        if handle == 0 {
            return None;
        }
        encode_icon(HICON(handle as *mut _))
    }
}

unsafe fn encode_icon(icon: HICON) -> Option<String> {
    let dc = CreateCompatibleDC(None);
    if dc.is_invalid() {
        return None;
    }
    let pixels = render_icon(dc, icon);
    let _ = DeleteDC(dc);
    let mut png = Vec::new();
    PngEncoder::new(&mut png)
        .write_image(
            &pixels?,
            ICON_SIZE as u32,
            ICON_SIZE as u32,
            ExtendedColorType::Rgba8,
        )
        .ok()?;
    Some(STANDARD.encode(png))
}

unsafe fn render_icon(dc: HDC, icon: HICON) -> Option<Vec<u8>> {
    let mut info = BITMAPINFO::default();
    info.bmiHeader.biSize = std::mem::size_of::<BITMAPINFOHEADER>() as u32;
    info.bmiHeader.biWidth = ICON_SIZE;
    info.bmiHeader.biHeight = -ICON_SIZE;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    let mut bits = ptr::null_mut();
    let bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS, &mut bits, None, 0).ok()?;
    let old = SelectObject(dc, bitmap);
    let mut rgba = Vec::new();
    if !old.is_invalid() && !bits.is_null() {
        let pixels = bits.cast::<u8>();
        ptr::write_bytes(pixels, 0, (ICON_SIZE * ICON_SIZE * 4) as usize);
        if DrawIconEx(dc, 0, 0, icon, ICON_SIZE, ICON_SIZE, 0, None, DI_NORMAL).is_ok() {
            let _ = GdiFlush();
            rgba =
                std::slice::from_raw_parts(pixels, (ICON_SIZE * ICON_SIZE * 4) as usize).to_vec();
        }
        let _ = SelectObject(dc, old);
    }
    let _ = DeleteObject(bitmap);
    if rgba.chunks_exact(4).all(|p| p[3] == 0) {
        return None;
    }
    for px in rgba.chunks_exact_mut(4) {
        px.swap(0, 2);
        let alpha = u32::from(px[3]);
        if alpha > 0 && alpha < 255 {
            for c in &mut px[..3] {
                *c = (u32::from(*c) * 255 / alpha).min(255) as u8;
            }
        }
    }
    Some(rgba)
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows::core::w;

    #[test]
    #[ignore = "fixture for switch_across_processes"]
    fn window_fixture() {
        let Ok(title) = std::env::var("REMOTEDESK_TEST_TITLE") else {
            return;
        };
        let title = windows::core::HSTRING::from(title);
        unsafe {
            let hwnd = CreateWindowExW(
                WS_EX_APPWINDOW,
                w!("STATIC"),
                &title,
                WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                60,
                60,
                300,
                140,
                None,
                None,
                None,
                None,
            )
            .unwrap();
            let mut msg = MSG::default();
            while IsWindow(hwnd).as_bool() && GetMessageW(&mut msg, None, 0, 0).as_bool() {
                DispatchMessageW(&msg);
            }
        }
    }

    #[test]
    #[ignore = "requires an interactive Windows desktop"]
    fn switch_across_processes() {
        struct Fixture(std::process::Child);
        impl Drop for Fixture {
            fn drop(&mut self) {
                let _ = self.0.kill();
                let _ = self.0.wait();
            }
        }
        let launch = |suffix: &str| {
            let title = format!("RemoteDesk window {} {suffix}", std::process::id());
            let child = std::process::Command::new(std::env::current_exe().unwrap())
                .args(["window_fixture", "--ignored"])
                .env("REMOTEDESK_TEST_TITLE", &title)
                .spawn()
                .unwrap();
            (Fixture(child), title)
        };
        let (first, a) = launch("A");
        let (_second, b) = launch("B");
        std::thread::sleep(Duration::from_millis(500));
        let mut bar = Taskbar::default();
        bar.refresh();
        let find = |title: &str| {
            let e = bar.entries.iter().find(|e| e.title == title).unwrap();
            (e.id, e.hwnd)
        };
        let (id_a, hwnd_a) = find(&a);
        let (id_b, _) = find(&b);
        for _ in 0..5 {
            bar.activate(id_a).unwrap();
            bar.activate(id_b).unwrap();
        }
        unsafe {
            let _ = ShowWindowAsync(hwnd_a, SW_MINIMIZE);
        }
        for _ in 0..50 {
            if unsafe { IsIconic(hwnd_a).as_bool() } {
                break;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(bar.refresh().iter().any(|w| w.id == id_a && w.minimized));
        bar.activate(id_a).unwrap();
        bar.toggle(id_a).unwrap();
        assert!(bar.refresh().iter().any(|w| w.id == id_a && w.minimized && !w.active));
        bar.toggle(id_a).unwrap();
        assert!(bar.refresh().iter().any(|w| w.id == id_a && w.active && !w.minimized));
        drop(first);
        assert!(bar.activate(id_a).is_err());
    }

    #[test]
    #[ignore = "requires an interactive Windows desktop"]
    fn switch_two_test_windows() {
        unsafe {
            let make = |title| {
                CreateWindowExW(
                    WS_EX_APPWINDOW,
                    w!("STATIC"),
                    title,
                    WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                    60,
                    60,
                    300,
                    140,
                    None,
                    None,
                    None,
                    None,
                )
                .unwrap()
            };
            let first = make(w!("RemoteDesk test A"));
            let second = make(w!("RemoteDesk test B"));
            let icon = LoadIconW(None, IDI_APPLICATION).unwrap();
            SendMessageW(
                first,
                WM_SETICON,
                WPARAM(ICON_BIG as usize),
                LPARAM(icon.0 as isize),
            );
            let mut bar = Taskbar::default();
            let rows = bar.refresh();
            let a = rows
                .iter()
                .find(|w| w.title == "RemoteDesk test A")
                .unwrap();
            let b = rows
                .iter()
                .find(|w| w.title == "RemoteDesk test B")
                .unwrap();
            println!(
                "{} windows, {} icons",
                rows.len(),
                rows.iter().filter(|w| w.icon.is_some()).count()
            );
            let png = STANDARD.decode(a.icon.as_ref().unwrap()).unwrap();
            let image = image::load_from_memory(&png).unwrap();
            assert_eq!((image.width(), image.height()), (128, 128));
            println!(
                "PNG dimensions: {}x{}, largest base64: {}",
                image.width(),
                image.height(),
                rows.iter()
                    .filter_map(|r| r.icon.as_ref().map(String::len))
                    .max()
                    .unwrap()
            );
            bar.activate(a.id).unwrap();
            bar.activate(b.id).unwrap();
            let _ = ShowWindow(first, SW_MINIMIZE);
            assert!(bar
                .refresh()
                .iter()
                .any(|r| r.id == a.id && r.minimized && r.icon.is_none()));
            bar.activate(a.id).unwrap();
            DestroyWindow(first).unwrap();
            assert!(bar.activate(a.id).is_err());
            DestroyWindow(second).unwrap();
        }
    }
}
