use enigo::{Axis, Button, Coordinate, Direction, Enigo, Key, Keyboard, Mouse, Settings};
use protocol::{InputEvent, MouseButtonKind};
use std::sync::{
    atomic::{AtomicBool, AtomicU64, Ordering},
    Arc,
};
use std::thread;
#[cfg(not(target_os = "windows"))]
use std::time::{Duration, Instant};
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::sync::mpsc;
use tracing::{info, warn};

const LOCAL_OVERRIDE_HOLD_MS: u64 = 3000;

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

#[cfg(target_os = "windows")]
mod win_mouse_hook {
    use super::now_ms;
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
    use windows::Win32::{
        Foundation::{LPARAM, LRESULT, WPARAM},
        UI::WindowsAndMessaging::{
            CallNextHookEx, DispatchMessageW, GetMessageW, SetWindowsHookExW, TranslateMessage,
            LLMHF_INJECTED, LLMHF_LOWER_IL_INJECTED, MSG, MSLLHOOKSTRUCT, WH_MOUSE_LL,
        },
    };

    static LAST_PHYSICAL_MOUSE_MS: AtomicU64 = AtomicU64::new(0);
    static HOOK_STARTED: AtomicBool = AtomicBool::new(false);

    unsafe extern "system" fn low_level_mouse_proc(
        n_code: i32,
        w_param: WPARAM,
        l_param: LPARAM,
    ) -> LRESULT {
        if n_code >= 0 && l_param.0 != 0 {
            let info = &*(l_param.0 as *const MSLLHOOKSTRUCT);
            // Only physical hardware mouse / touchpad events have neither injected bit set.
            let injected_mask = LLMHF_INJECTED | LLMHF_LOWER_IL_INJECTED;
            if (info.flags & injected_mask) == 0 {
                LAST_PHYSICAL_MOUSE_MS.store(now_ms(), Ordering::Relaxed);
            }
        }
        CallNextHookEx(None, n_code, w_param, l_param)
    }

    pub fn ensure_started() {
        if HOOK_STARTED
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_err()
        {
            return;
        }
        std::thread::spawn(|| unsafe {
            match SetWindowsHookExW(WH_MOUSE_LL, Some(low_level_mouse_proc), None, 0) {
                Ok(_hook) => {
                    tracing::info!("Windows WH_MOUSE_LL physical mouse detector active");
                    let mut msg = MSG::default();
                    while GetMessageW(&mut msg, None, 0, 0).as_bool() {
                        let _ = TranslateMessage(&msg);
                        DispatchMessageW(&msg);
                    }
                }
                Err(err) => {
                    tracing::warn!("Failed to install WH_MOUSE_LL hook: {err}");
                }
            }
        });
    }

    pub fn last_physical_mouse_ms() -> u64 {
        LAST_PHYSICAL_MOUSE_MS.load(Ordering::Relaxed)
    }
}

struct InputCommand {
    event: InputEvent,
    screen_w: u32,
    screen_h: u32,
}

#[cfg(not(target_os = "windows"))]
struct FallbackMoveDetector {
    last_injected_pos: Option<(i32, i32)>,
    override_until: Option<Instant>,
}

#[cfg(not(target_os = "windows"))]
impl FallbackMoveDetector {
    fn new() -> Self {
        Self {
            last_injected_pos: None,
            override_until: None,
        }
    }

    fn is_yielding(&mut self, enigo: &Enigo) -> bool {
        let now = Instant::now();
        let cur = enigo.location().ok();
        if let (Some((cx, cy)), Some((lx, ly))) = (cur, self.last_injected_pos) {
            if (cx - lx).abs() > 3 || (cy - ly).abs() > 3 {
                self.override_until = Some(now + Duration::from_millis(LOCAL_OVERRIDE_HOLD_MS));
                self.last_injected_pos = Some((cx, cy));
                return true;
            }
        }
        if let Some(until) = self.override_until {
            if now < until {
                if let Some(p) = cur {
                    self.last_injected_pos = Some(p);
                }
                return true;
            }
            self.override_until = None;
            self.last_injected_pos = cur;
        }
        false
    }

    fn record(&mut self, enigo: &Enigo, fallback: (i32, i32)) {
        self.last_injected_pos = Some(enigo.location().unwrap_or(fallback));
    }
}

/// Dedicated OS-thread wrapper around `Enigo` so input injection stays thread-safe
/// across Windows and macOS without blocking the async runtime.
#[derive(Clone)]
pub struct InputWorker {
    tx: mpsc::UnboundedSender<InputCommand>,
    local_priority_enabled: Arc<AtomicBool>,
    local_override_active: Arc<AtomicBool>,
    #[allow(dead_code)]
    last_local_fallback_ms: Arc<AtomicU64>,
}

impl InputWorker {
    pub fn spawn(local_priority_initial: bool) -> Self {
        #[cfg(target_os = "windows")]
        win_mouse_hook::ensure_started();

        let (tx, mut rx) = mpsc::unbounded_channel::<InputCommand>();
        let local_priority_enabled = Arc::new(AtomicBool::new(local_priority_initial));
        let local_override_active = Arc::new(AtomicBool::new(false));
        let last_local_fallback_ms = Arc::new(AtomicU64::new(0));

        let prio_flag = local_priority_enabled.clone();
        let override_flag = local_override_active.clone();

        thread::spawn(move || {
            let mut enigo = match Enigo::new(&Settings::default()) {
                Ok(e) => e,
                Err(err) => {
                    warn!("Failed to initialize Enigo input controller: {err}");
                    return;
                }
            };
            #[cfg(not(target_os = "windows"))]
            let mut fallback = FallbackMoveDetector::new();

            info!("Host input worker started");
            #[cfg(target_os = "windows")]
            let mut last_desk_check_ms: u64 = 0;

            while let Some(cmd) = rx.blocking_recv() {
                #[cfg(target_os = "windows")]
                {
                    let now = now_ms();
                    if now.saturating_sub(last_desk_check_ms) >= 250 {
                        last_desk_check_ms = now;
                        crate::desktop::sync_thread_to_active_desktop();
                    }
                }

                let yield_to_local = if prio_flag.load(Ordering::Relaxed) {
                    #[cfg(target_os = "windows")]
                    {
                        let last = win_mouse_hook::last_physical_mouse_ms();
                        let active = last > 0 && now_ms().saturating_sub(last) < LOCAL_OVERRIDE_HOLD_MS;
                        override_flag.store(active, Ordering::Relaxed);
                        active
                    }
                    #[cfg(not(target_os = "windows"))]
                    {
                        let active = fallback.is_yielding(&enigo);
                        override_flag.store(active, Ordering::Relaxed);
                        active
                    }
                } else {
                    override_flag.store(false, Ordering::Relaxed);
                    false
                };

                #[cfg(target_os = "windows")]
                apply_event(&mut enigo, yield_to_local, cmd.event, cmd.screen_w, cmd.screen_h);

                #[cfg(not(target_os = "windows"))]
                apply_event(
                    &mut enigo,
                    yield_to_local,
                    &mut fallback,
                    cmd.event,
                    cmd.screen_w,
                    cmd.screen_h,
                );
            }
        });

        Self {
            tx,
            local_priority_enabled,
            local_override_active,
            last_local_fallback_ms,
        }
    }

    pub fn send(&self, event: InputEvent, screen_w: u32, screen_h: u32) {
        let _ = self.tx.send(InputCommand {
            event,
            screen_w,
            screen_h,
        });
    }

    pub fn set_local_priority(&self, enabled: bool) {
        self.local_priority_enabled.store(enabled, Ordering::Relaxed);
        if !enabled {
            self.local_override_active.store(false, Ordering::Relaxed);
        }
    }

    pub fn is_local_override(&self) -> bool {
        if !self.local_priority_enabled.load(Ordering::Relaxed) {
            return false;
        }
        #[cfg(target_os = "windows")]
        {
            let last = win_mouse_hook::last_physical_mouse_ms();
            let active = last > 0 && now_ms().saturating_sub(last) < LOCAL_OVERRIDE_HOLD_MS;
            self.local_override_active.store(active, Ordering::Relaxed);
            active
        }
        #[cfg(not(target_os = "windows"))]
        {
            self.local_override_active.load(Ordering::Relaxed)
        }
    }
}

fn to_abs_coords(x: f64, y: f64, screen_w: u32, screen_h: u32) -> (i32, i32) {
    let max_x = screen_w.saturating_sub(1) as f64;
    let max_y = screen_h.saturating_sub(1) as f64;
    let px = (x.clamp(0.0, 1.0) * max_x).round() as i32;
    let py = (y.clamp(0.0, 1.0) * max_y).round() as i32;
    (px, py)
}

fn map_button(button: MouseButtonKind) -> Button {
    match button {
        MouseButtonKind::Left => Button::Left,
        MouseButtonKind::Right => Button::Right,
        MouseButtonKind::Middle => Button::Middle,
    }
}

#[cfg(target_os = "windows")]
fn apply_event(
    enigo: &mut Enigo,
    yield_to_local: bool,
    event: InputEvent,
    screen_w: u32,
    screen_h: u32,
) {
    match event {
        InputEvent::MouseMove { x, y } => {
            if yield_to_local {
                return;
            }
            let (px, py) = to_abs_coords(x, y, screen_w, screen_h);
            let _ = enigo.move_mouse(px, py, Coordinate::Abs);
        }
        InputEvent::MouseDown { button, x, y } => {
            if yield_to_local {
                return;
            }
            let (px, py) = to_abs_coords(x, y, screen_w, screen_h);
            let _ = enigo.move_mouse(px, py, Coordinate::Abs);
            let _ = enigo.button(map_button(button), Direction::Press);
        }
        InputEvent::MouseUp { button, x, y } => {
            if yield_to_local {
                return;
            }
            let (px, py) = to_abs_coords(x, y, screen_w, screen_h);
            let _ = enigo.move_mouse(px, py, Coordinate::Abs);
            let _ = enigo.button(map_button(button), Direction::Release);
        }
        InputEvent::MouseWheel { delta_x, delta_y } => {
            if yield_to_local {
                return;
            }
            if delta_y != 0 {
                let steps = (delta_y / 100).clamp(-10, 10);
                let steps = if steps == 0 { delta_y.signum() } else { steps };
                let _ = enigo.scroll(steps, Axis::Vertical);
            }
            if delta_x != 0 {
                let steps = (delta_x / 100).clamp(-10, 10);
                let steps = if steps == 0 { delta_x.signum() } else { steps };
                let _ = enigo.scroll(steps, Axis::Horizontal);
            }
        }
        InputEvent::KeyDown { key, code } => {
            if let Some(mapped) = map_key(&key, &code) {
                let _ = enigo.key(mapped, Direction::Press);
            }
        }
        InputEvent::KeyUp { key, code } => {
            if let Some(mapped) = map_key(&key, &code) {
                let _ = enigo.key(mapped, Direction::Release);
            }
        }
        InputEvent::Text { text } => {
            if !text.is_empty() {
                let _ = enigo.text(&text);
            }
        }
    }
}

#[cfg(not(target_os = "windows"))]
fn apply_event(
    enigo: &mut Enigo,
    yield_to_local: bool,
    fallback: &mut FallbackMoveDetector,
    event: InputEvent,
    screen_w: u32,
    screen_h: u32,
) {
    match event {
        InputEvent::MouseMove { x, y } => {
            if yield_to_local {
                return;
            }
            let (px, py) = to_abs_coords(x, y, screen_w, screen_h);
            let _ = enigo.move_mouse(px, py, Coordinate::Abs);
            fallback.record(enigo, (px, py));
        }
        InputEvent::MouseDown { button, x, y } => {
            if yield_to_local {
                return;
            }
            let (px, py) = to_abs_coords(x, y, screen_w, screen_h);
            let _ = enigo.move_mouse(px, py, Coordinate::Abs);
            let _ = enigo.button(map_button(button), Direction::Press);
            fallback.record(enigo, (px, py));
        }
        InputEvent::MouseUp { button, x, y } => {
            if yield_to_local {
                return;
            }
            let (px, py) = to_abs_coords(x, y, screen_w, screen_h);
            let _ = enigo.move_mouse(px, py, Coordinate::Abs);
            let _ = enigo.button(map_button(button), Direction::Release);
            fallback.record(enigo, (px, py));
        }
        InputEvent::MouseWheel { delta_x, delta_y } => {
            if yield_to_local {
                return;
            }
            if delta_y != 0 {
                let steps = (delta_y / 100).clamp(-10, 10);
                let steps = if steps == 0 { delta_y.signum() } else { steps };
                let _ = enigo.scroll(steps, Axis::Vertical);
            }
            if delta_x != 0 {
                let steps = (delta_x / 100).clamp(-10, 10);
                let steps = if steps == 0 { delta_x.signum() } else { steps };
                let _ = enigo.scroll(steps, Axis::Horizontal);
            }
        }
        InputEvent::KeyDown { key, code } => {
            if let Some(mapped) = map_key(&key, &code) {
                let _ = enigo.key(mapped, Direction::Press);
            }
        }
        InputEvent::KeyUp { key, code } => {
            if let Some(mapped) = map_key(&key, &code) {
                let _ = enigo.key(mapped, Direction::Release);
            }
        }
        InputEvent::Text { text } => {
            if !text.is_empty() {
                let _ = enigo.text(&text);
            }
        }
    }
}

fn map_key(key: &str, code: &str) -> Option<Key> {
    match code {
        "Enter" | "NumpadEnter" => Some(Key::Return),
        "Backspace" => Some(Key::Backspace),
        "Tab" => Some(Key::Tab),
        "Escape" => Some(Key::Escape),
        "Space" => Some(Key::Space),
        "ArrowUp" => Some(Key::UpArrow),
        "ArrowDown" => Some(Key::DownArrow),
        "ArrowLeft" => Some(Key::LeftArrow),
        "ArrowRight" => Some(Key::RightArrow),
        "Delete" => Some(Key::Delete),
        "Home" => Some(Key::Home),
        "End" => Some(Key::End),
        "PageUp" => Some(Key::PageUp),
        "PageDown" => Some(Key::PageDown),
        "ShiftLeft" | "ShiftRight" => Some(Key::Shift),
        "ControlLeft" | "ControlRight" => Some(Key::Control),
        "AltLeft" | "AltRight" => Some(Key::Alt),
        "MetaLeft" | "MetaRight" => Some(Key::Meta),
        "CapsLock" => Some(Key::CapsLock),
        "F1" => Some(Key::F1),
        "F2" => Some(Key::F2),
        "F3" => Some(Key::F3),
        "F4" => Some(Key::F4),
        "F5" => Some(Key::F5),
        "F6" => Some(Key::F6),
        "F7" => Some(Key::F7),
        "F8" => Some(Key::F8),
        "F9" => Some(Key::F9),
        "F10" => Some(Key::F10),
        "F11" => Some(Key::F11),
        "F12" => Some(Key::F12),
        _ => {
            // On Windows, map physical key codes (KeyA..KeyZ, Digit0..Digit9, OEM punctuation)
            // directly to native Win32 Virtual-Key codes so Shift, CapsLock, lock-screen password
            // fields, and Ctrl/Alt shortcuts all work natively.
            #[cfg(target_os = "windows")]
            if let Some(vk) = code_to_windows_vk(code) {
                return Some(Key::Other(vk));
            }

            let mut chars = key.chars();
            if let (Some(ch), None) = (chars.next(), chars.next()) {
                Some(Key::Unicode(ch))
            } else {
                None
            }
        }
    }
}

#[cfg(target_os = "windows")]
fn code_to_windows_vk(code: &str) -> Option<u32> {
    if let Some(letter) = code.strip_prefix("Key") {
        let bytes = letter.as_bytes();
        if bytes.len() == 1 && bytes[0].is_ascii_uppercase() {
            return Some(bytes[0] as u32); // VK_A (0x41) .. VK_Z (0x5A)
        }
    }
    if let Some(digit) = code.strip_prefix("Digit") {
        let bytes = digit.as_bytes();
        if bytes.len() == 1 && bytes[0].is_ascii_digit() {
            return Some(bytes[0] as u32); // VK_0 (0x30) .. VK_9 (0x39)
        }
    }
    if let Some(numpad) = code.strip_prefix("Numpad") {
        let bytes = numpad.as_bytes();
        if bytes.len() == 1 && bytes[0].is_ascii_digit() {
            return Some(0x60 + (bytes[0] - b'0') as u32); // VK_NUMPAD0..9
        }
    }
    match code {
        "Minus" => Some(0xBD),        // VK_OEM_MINUS
        "Equal" => Some(0xBB),        // VK_OEM_PLUS
        "BracketLeft" => Some(0xDB),  // VK_OEM_4
        "BracketRight" => Some(0xDD), // VK_OEM_6
        "Backslash" => Some(0xDC),    // VK_OEM_5
        "Semicolon" => Some(0xBA),    // VK_OEM_1
        "Quote" => Some(0xDE),        // VK_OEM_7
        "Backquote" => Some(0xC0),    // VK_OEM_3
        "Comma" => Some(0xBC),        // VK_OEM_COMMA
        "Period" => Some(0xBE),       // VK_OEM_PERIOD
        "Slash" => Some(0xBF),        // VK_OEM_2
        "NumpadMultiply" => Some(0x6A),
        "NumpadAdd" => Some(0x6B),
        "NumpadSubtract" => Some(0x6D),
        "NumpadDecimal" => Some(0x6E),
        "NumpadDivide" => Some(0x6F),
        "Insert" => Some(0x2D),
        "NumLock" => Some(0x90),
        _ => None,
    }
}
