use enigo::{Axis, Button, Coordinate, Direction, Enigo, Key, Keyboard, Mouse, Settings};
use protocol::{InputEvent, MouseButtonKind};
use std::sync::{
    atomic::{AtomicBool, AtomicU64, Ordering},
    Arc,
};
use std::thread;
#[cfg(not(any(target_os = "windows", target_os = "macos")))]
use std::time::{Duration, Instant};
use std::time::{SystemTime, UNIX_EPOCH};
use tokio::sync::mpsc;
use tracing::{info, warn};

const LOCAL_OVERRIDE_HOLD_MS: u64 = 3000;
#[cfg(target_os = "macos")]
const ENIGO_EVENT_MARKER: i64 = 0x5244_4553_4B01;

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

#[cfg(target_os = "macos")]
mod mac_mouse_hook {
    use super::{now_ms, ENIGO_EVENT_MARKER};
    use std::ffi::c_void;
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
    use std::time::Duration;

    const K_CG_SESSION_EVENT_TAP: u32 = 1;
    const K_CG_HEAD_INSERT_EVENT_TAP: u32 = 0;
    const K_CG_EVENT_TAP_OPTION_LISTEN_ONLY: u32 = 1;

    const K_CG_EVENT_LEFT_MOUSE_DOWN: u32 = 1;
    const K_CG_EVENT_LEFT_MOUSE_UP: u32 = 2;
    const K_CG_EVENT_RIGHT_MOUSE_DOWN: u32 = 3;
    const K_CG_EVENT_RIGHT_MOUSE_UP: u32 = 4;
    const K_CG_EVENT_MOUSE_MOVED: u32 = 5;
    const K_CG_EVENT_LEFT_MOUSE_DRAGGED: u32 = 6;
    const K_CG_EVENT_RIGHT_MOUSE_DRAGGED: u32 = 7;
    const K_CG_EVENT_SCROLL_WHEEL: u32 = 22;
    const K_CG_EVENT_OTHER_MOUSE_DOWN: u32 = 25;
    const K_CG_EVENT_OTHER_MOUSE_DRAGGED: u32 = 27;

    const K_CG_EVENT_TAP_DISABLED_BY_TIMEOUT: u32 = 0xFFFF_FFFE;
    const K_CG_EVENT_TAP_DISABLED_BY_USER_INPUT: u32 = 0xFFFF_FFFF;

    const K_CG_MOUSE_EVENT_DELTA_X: u32 = 4;
    const K_CG_MOUSE_EVENT_DELTA_Y: u32 = 5;
    const K_CG_EVENT_SOURCE_UNIX_PROCESS_ID: u32 = 41;
    const K_CG_EVENT_SOURCE_USER_DATA: u32 = 42;

    type CGEventTapCallBack = unsafe extern "C" fn(
        proxy: *mut c_void,
        event_type: u32,
        event: *mut c_void,
        user_info: *mut c_void,
    ) -> *mut c_void;

    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGEventTapCreate(
            tap: u32,
            place: u32,
            options: u32,
            events_of_interest: u64,
            callback: CGEventTapCallBack,
            user_info: *mut c_void,
        ) -> *mut c_void;
        fn CGEventTapEnable(tap: *mut c_void, enable: bool);
        fn CGEventGetIntegerValueField(event: *mut c_void, field: u32) -> i64;
    }

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        static kCFRunLoopCommonModes: *const c_void;
        fn CFMachPortCreateRunLoopSource(
            allocator: *const c_void,
            port: *mut c_void,
            order: isize,
        ) -> *mut c_void;
        fn CFRunLoopGetCurrent() -> *mut c_void;
        fn CFRunLoopAddSource(rl: *mut c_void, source: *mut c_void, mode: *const c_void);
        fn CFRunLoopRun();
    }

    static LAST_PHYSICAL_MOUSE_MS: AtomicU64 = AtomicU64::new(0);
    static HOOK_STARTED: AtomicBool = AtomicBool::new(false);
    static TAP_PORT_PTR: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

    unsafe extern "C" fn event_tap_callback(
        _proxy: *mut c_void,
        event_type: u32,
        event: *mut c_void,
        _user_info: *mut c_void,
    ) -> *mut c_void {
        if event_type == K_CG_EVENT_TAP_DISABLED_BY_TIMEOUT
            || event_type == K_CG_EVENT_TAP_DISABLED_BY_USER_INPUT
        {
            let tap = TAP_PORT_PTR.load(Ordering::Relaxed) as *mut c_void;
            if !tap.is_null() {
                CGEventTapEnable(tap, true);
            }
            return event;
        }

        if event.is_null() {
            return event;
        }

        // Ignore events injected by our Enigo controller or any user-space process.
        // Real hardware mouse/trackpad HID events have source PID == 0 and no Enigo marker.
        let user_data = CGEventGetIntegerValueField(event, K_CG_EVENT_SOURCE_USER_DATA);
        if user_data == ENIGO_EVENT_MARKER {
            return event;
        }
        let source_pid = CGEventGetIntegerValueField(event, K_CG_EVENT_SOURCE_UNIX_PROCESS_ID);
        if source_pid != 0 {
            return event;
        }

        // Ignore synthetic zero-delta MouseMoved events generated by WindowServer focus changes.
        if event_type == K_CG_EVENT_MOUSE_MOVED {
            let dx = CGEventGetIntegerValueField(event, K_CG_MOUSE_EVENT_DELTA_X);
            let dy = CGEventGetIntegerValueField(event, K_CG_MOUSE_EVENT_DELTA_Y);
            if dx == 0 && dy == 0 {
                return event;
            }
        }

        LAST_PHYSICAL_MOUSE_MS.store(now_ms(), Ordering::Relaxed);
        event
    }

    pub fn ensure_started() {
        if HOOK_STARTED
            .compare_exchange(false, true, Ordering::SeqCst, Ordering::SeqCst)
            .is_err()
        {
            return;
        }

        std::thread::spawn(|| unsafe {
            let mask: u64 = (1 << K_CG_EVENT_LEFT_MOUSE_DOWN)
                | (1 << K_CG_EVENT_LEFT_MOUSE_UP)
                | (1 << K_CG_EVENT_RIGHT_MOUSE_DOWN)
                | (1 << K_CG_EVENT_RIGHT_MOUSE_UP)
                | (1 << K_CG_EVENT_MOUSE_MOVED)
                | (1 << K_CG_EVENT_LEFT_MOUSE_DRAGGED)
                | (1 << K_CG_EVENT_RIGHT_MOUSE_DRAGGED)
                | (1 << K_CG_EVENT_SCROLL_WHEEL)
                | (1 << K_CG_EVENT_OTHER_MOUSE_DOWN)
                | (1 << K_CG_EVENT_OTHER_MOUSE_DRAGGED);

            let mut warned = false;
            loop {
                let tap = CGEventTapCreate(
                    K_CG_SESSION_EVENT_TAP,
                    K_CG_HEAD_INSERT_EVENT_TAP,
                    K_CG_EVENT_TAP_OPTION_LISTEN_ONLY,
                    mask,
                    event_tap_callback,
                    std::ptr::null_mut(),
                );
                if tap.is_null() {
                    if !warned {
                        warned = true;
                        tracing::warn!(
                            "macOS CGEventTap unavailable (grant Accessibility permission to enable local mouse priority); retrying..."
                        );
                    }
                    std::thread::sleep(Duration::from_secs(2));
                    continue;
                }

                TAP_PORT_PTR.store(tap as usize, Ordering::Relaxed);
                let source = CFMachPortCreateRunLoopSource(std::ptr::null(), tap, 0);
                if source.is_null() {
                    tracing::warn!("Failed to create CFRunLoopSource for macOS CGEventTap");
                    return;
                }
                let run_loop = CFRunLoopGetCurrent();
                CFRunLoopAddSource(run_loop, source, kCFRunLoopCommonModes);
                CGEventTapEnable(tap, true);
                tracing::info!("macOS CGEventTap physical mouse detector active");
                CFRunLoopRun();
                return;
            }
        });
    }

    pub fn last_physical_mouse_ms() -> u64 {
        LAST_PHYSICAL_MOUSE_MS.load(Ordering::Relaxed)
    }
}

enum InputCommand {
    Event {
        session: u64,
        event: InputEvent,
        screen_w: u32,
        screen_h: u32,
    },
    ReleaseSession(u64),
}

pub(crate) struct SessionInput {
    id: u64,
    tx: mpsc::UnboundedSender<InputCommand>,
}

impl SessionInput {
    pub fn send(&self, event: InputEvent, screen_w: u32, screen_h: u32) {
        let _ = self.tx.send(InputCommand::Event {
            session: self.id,
            event,
            screen_w,
            screen_h,
        });
    }

    pub fn release_all(&self) {
        let _ = self.tx.send(InputCommand::ReleaseSession(self.id));
    }
}

impl Drop for SessionInput {
    fn drop(&mut self) {
        self.release_all();
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Control {
    Key(Key),
    Button(Button),
}

impl Control {
    fn inject(self, enigo: &mut Enigo, direction: Direction) -> bool {
        let result = match self {
            Self::Key(key) => enigo.key(key, direction),
            Self::Button(button) => enigo.button(button, direction),
        };
        if result.is_err() {
            warn!(?direction, "Remote input injection failed");
        }
        result.is_ok()
    }
}

#[derive(Default)]
struct HeldInputs(Vec<(u64, Control)>);

impl HeldInputs {
    fn press(&mut self, session: u64, control: Control, enigo: &mut Enigo) {
        if control.inject(enigo, Direction::Press) && !self.0.contains(&(session, control)) {
            self.0.push((session, control));
        }
    }

    fn release(&mut self, session: u64, control: Control, release: impl FnOnce(Control) -> bool) {
        if let Some(index) = self.0.iter().position(|entry| *entry == (session, control)) {
            let shared = self
                .0
                .iter()
                .any(|&(owner, held)| owner != session && held == control);
            if shared || release(control) {
                self.0.remove(index);
            }
        }
    }

    fn release_session(&mut self, session: u64, mut release: impl FnMut(Control) -> bool) {
        for index in (0..self.0.len()).rev() {
            let (owner, control) = self.0[index];
            if owner == session {
                self.release(session, control, &mut release);
            }
        }
    }
}

#[cfg(not(any(target_os = "windows", target_os = "macos")))]
struct FallbackMoveDetector {
    last_injected_pos: Option<(i32, i32)>,
    override_until: Option<Instant>,
}

#[cfg(not(any(target_os = "windows", target_os = "macos")))]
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

    fn record(&mut self, _enigo: &Enigo, fallback: (i32, i32)) {
        self.last_injected_pos = Some(fallback);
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
        #[cfg(target_os = "macos")]
        mac_mouse_hook::ensure_started();

        let (tx, mut rx) = mpsc::unbounded_channel::<InputCommand>();
        let local_priority_enabled = Arc::new(AtomicBool::new(local_priority_initial));
        let local_override_active = Arc::new(AtomicBool::new(false));
        let last_local_fallback_ms = Arc::new(AtomicU64::new(0));

        let prio_flag = local_priority_enabled.clone();
        let override_flag = local_override_active.clone();

        thread::spawn(move || {
            #[cfg(target_os = "macos")]
            let settings = Settings {
                event_source_user_data: Some(ENIGO_EVENT_MARKER),
                ..Settings::default()
            };
            #[cfg(not(target_os = "macos"))]
            let settings = Settings::default();

            let mut enigo = match Enigo::new(&settings) {
                Ok(e) => e,
                Err(err) => {
                    warn!("Failed to initialize Enigo input controller: {err}");
                    return;
                }
            };
            #[cfg(not(any(target_os = "windows", target_os = "macos")))]
            let mut fallback = FallbackMoveDetector::new();

            info!("Host input worker started");
            let mut held = HeldInputs::default();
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

                let (session, event, screen_w, screen_h) = match cmd {
                    InputCommand::ReleaseSession(session) => {
                        held.release_session(session, |control| {
                            control.inject(&mut enigo, Direction::Release)
                        });
                        continue;
                    }
                    InputCommand::Event {
                        session,
                        event,
                        screen_w,
                        screen_h,
                    } => (session, event, screen_w, screen_h),
                };

                let yield_to_local = if prio_flag.load(Ordering::Relaxed) {
                    #[cfg(target_os = "windows")]
                    {
                        let last = win_mouse_hook::last_physical_mouse_ms();
                        let active =
                            last > 0 && now_ms().saturating_sub(last) < LOCAL_OVERRIDE_HOLD_MS;
                        override_flag.store(active, Ordering::Relaxed);
                        active
                    }
                    #[cfg(target_os = "macos")]
                    {
                        let last = mac_mouse_hook::last_physical_mouse_ms();
                        let active =
                            last > 0 && now_ms().saturating_sub(last) < LOCAL_OVERRIDE_HOLD_MS;
                        override_flag.store(active, Ordering::Relaxed);
                        active
                    }
                    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
                    {
                        let active = fallback.is_yielding(&enigo);
                        override_flag.store(active, Ordering::Relaxed);
                        active
                    }
                } else {
                    override_flag.store(false, Ordering::Relaxed);
                    false
                };

                apply_event(
                    &mut enigo,
                    &mut held,
                    session,
                    yield_to_local,
                    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
                    &mut fallback,
                    event,
                    (screen_w, screen_h),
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

    pub(crate) fn session(&self) -> SessionInput {
        static NEXT_ID: AtomicU64 = AtomicU64::new(1);
        SessionInput {
            id: NEXT_ID.fetch_add(1, Ordering::Relaxed),
            tx: self.tx.clone(),
        }
    }

    pub fn set_local_priority(&self, enabled: bool) {
        self.local_priority_enabled
            .store(enabled, Ordering::Relaxed);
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
        #[cfg(target_os = "macos")]
        {
            let last = mac_mouse_hook::last_physical_mouse_ms();
            let active = last > 0 && now_ms().saturating_sub(last) < LOCAL_OVERRIDE_HOLD_MS;
            self.local_override_active.store(active, Ordering::Relaxed);
            active
        }
        #[cfg(not(any(target_os = "windows", target_os = "macos")))]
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

fn apply_event(
    enigo: &mut Enigo,
    held: &mut HeldInputs,
    session: u64,
    yield_to_local: bool,
    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
    fallback: &mut FallbackMoveDetector,
    event: InputEvent,
    screen: (u32, u32),
) {
    // On macOS Retina displays, captured frames are in physical pixels while CGEvent / Enigo
    // expects logical display points (`enigo.main_display()`).
    #[cfg(target_os = "macos")]
    let screen = enigo
        .main_display()
        .map(|(w, h)| (w.max(1) as u32, h.max(1) as u32))
        .unwrap_or(screen);

    let move_pointer = |enigo: &mut Enigo, horizontal, vertical| {
        let (px, py) = to_abs_coords(horizontal, vertical, screen.0, screen.1);
        let _ = enigo.move_mouse(px, py, Coordinate::Abs);
        #[cfg(not(any(target_os = "windows", target_os = "macos")))]
        fallback.record(enigo, (px, py));
    };
    #[cfg(not(any(target_os = "windows", target_os = "macos")))]
    let mut move_pointer = move_pointer;

    match event {
        InputEvent::MouseMove { x, y } => {
            if yield_to_local {
                return;
            }
            move_pointer(enigo, x, y);
        }
        InputEvent::MouseDown { button, x, y } => {
            if yield_to_local {
                return;
            }
            move_pointer(enigo, x, y);
            held.press(session, Control::Button(map_button(button)), enigo);
        }
        InputEvent::MouseUp { button, x, y } => {
            held.release(session, Control::Button(map_button(button)), |control| {
                if !yield_to_local {
                    move_pointer(enigo, x, y);
                }
                control.inject(enigo, Direction::Release)
            });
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
                held.press(session, Control::Key(mapped), enigo);
                return;
            }
            #[cfg(target_os = "macos")]
            if key.chars().count() == 1 && !key.contains(char::is_control) {
                let _ = enigo.text(&key);
            }
        }
        InputEvent::KeyUp { key, code } => {
            if let Some(mapped) = map_key(&key, &code) {
                held.release(session, Control::Key(mapped), |control| {
                    control.inject(enigo, Direction::Release)
                });
            }
        }
        InputEvent::Text { text } => {
            if !text.is_empty() {
                let _ = enigo.text(&text);
            }
        }
    }
}

fn map_key(_key: &str, code: &str) -> Option<Key> {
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

            #[cfg(target_os = "macos")]
            {
                mac_keycode(code).map(|native| Key::Other(u32::from(native)))
            }
            #[cfg(not(target_os = "macos"))]
            {
                let mut chars = _key.chars();
                let character = chars.next()?;
                chars.next().is_none().then_some(Key::Unicode(character))
            }
        }
    }
}

#[cfg(target_os = "macos")]
fn mac_keycode(code: &str) -> Option<u16> {
    use core_graphics::event::KeyCode;

    Some(match code {
        "KeyA" => KeyCode::ANSI_A,
        "KeyB" => KeyCode::ANSI_B,
        "KeyC" => KeyCode::ANSI_C,
        "KeyD" => KeyCode::ANSI_D,
        "KeyE" => KeyCode::ANSI_E,
        "KeyF" => KeyCode::ANSI_F,
        "KeyG" => KeyCode::ANSI_G,
        "KeyH" => KeyCode::ANSI_H,
        "KeyI" => KeyCode::ANSI_I,
        "KeyJ" => KeyCode::ANSI_J,
        "KeyK" => KeyCode::ANSI_K,
        "KeyL" => KeyCode::ANSI_L,
        "KeyM" => KeyCode::ANSI_M,
        "KeyN" => KeyCode::ANSI_N,
        "KeyO" => KeyCode::ANSI_O,
        "KeyP" => KeyCode::ANSI_P,
        "KeyQ" => KeyCode::ANSI_Q,
        "KeyR" => KeyCode::ANSI_R,
        "KeyS" => KeyCode::ANSI_S,
        "KeyT" => KeyCode::ANSI_T,
        "KeyU" => KeyCode::ANSI_U,
        "KeyV" => KeyCode::ANSI_V,
        "KeyW" => KeyCode::ANSI_W,
        "KeyX" => KeyCode::ANSI_X,
        "KeyY" => KeyCode::ANSI_Y,
        "KeyZ" => KeyCode::ANSI_Z,
        "Digit0" => KeyCode::ANSI_0,
        "Digit1" => KeyCode::ANSI_1,
        "Digit2" => KeyCode::ANSI_2,
        "Digit3" => KeyCode::ANSI_3,
        "Digit4" => KeyCode::ANSI_4,
        "Digit5" => KeyCode::ANSI_5,
        "Digit6" => KeyCode::ANSI_6,
        "Digit7" => KeyCode::ANSI_7,
        "Digit8" => KeyCode::ANSI_8,
        "Digit9" => KeyCode::ANSI_9,
        "Minus" => KeyCode::ANSI_MINUS,
        "Equal" => KeyCode::ANSI_EQUAL,
        "BracketLeft" => KeyCode::ANSI_LEFT_BRACKET,
        "BracketRight" => KeyCode::ANSI_RIGHT_BRACKET,
        "Backslash" => KeyCode::ANSI_BACKSLASH,
        "Semicolon" => KeyCode::ANSI_SEMICOLON,
        "Quote" => KeyCode::ANSI_QUOTE,
        "Backquote" => KeyCode::ANSI_GRAVE,
        "Comma" => KeyCode::ANSI_COMMA,
        "Period" => KeyCode::ANSI_PERIOD,
        "Slash" => KeyCode::ANSI_SLASH,
        "Numpad0" => KeyCode::ANSI_KEYPAD_0,
        "Numpad1" => KeyCode::ANSI_KEYPAD_1,
        "Numpad2" => KeyCode::ANSI_KEYPAD_2,
        "Numpad3" => KeyCode::ANSI_KEYPAD_3,
        "Numpad4" => KeyCode::ANSI_KEYPAD_4,
        "Numpad5" => KeyCode::ANSI_KEYPAD_5,
        "Numpad6" => KeyCode::ANSI_KEYPAD_6,
        "Numpad7" => KeyCode::ANSI_KEYPAD_7,
        "Numpad8" => KeyCode::ANSI_KEYPAD_8,
        "Numpad9" => KeyCode::ANSI_KEYPAD_9,
        "NumpadMultiply" => KeyCode::ANSI_KEYPAD_MULTIPLY,
        "NumpadAdd" => KeyCode::ANSI_KEYPAD_PLUS,
        "NumpadSubtract" => KeyCode::ANSI_KEYPAD_MINUS,
        "NumpadDecimal" => KeyCode::ANSI_KEYPAD_DECIMAL,
        "NumpadDivide" => KeyCode::ANSI_KEYPAD_DIVIDE,
        _ => return None,
    })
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reset_releases_only_this_sessions_inputs_in_reverse_order() {
        let command = Control::Key(Key::Meta);
        let control = Control::Key(Key::Control);
        let mouse = Control::Button(Button::Left);
        let mut held = HeldInputs(vec![(1, command), (1, control), (2, control), (1, mouse)]);
        let mut released = Vec::new();
        held.release_session(1, |input| {
            released.push(input);
            true
        });
        assert_eq!(released, [mouse, command]);
        assert_eq!(held.0, [(2, control)]);
        held.release_session(1, |_| panic!("duplicate reset"));
        held.release(1, mouse, |_| panic!("late mouse up"));
    }

    #[test]
    fn reset_retries_a_failed_key_up_without_closing_the_session() {
        let shift = Control::Key(Key::Shift);
        let mut held = HeldInputs(vec![(1, shift)]);
        held.release(1, shift, |_| false);
        assert_eq!(held.0, [(1, shift)]);
        held.release_session(1, |input| input == shift);
        assert!(held.0.is_empty());
    }

    #[test]
    fn in_session_reset_preserves_queue_order_and_accepts_more_input() {
        let (tx, mut receiver) = mpsc::unbounded_channel();
        let input = SessionInput { id: 7, tx };
        let event = InputEvent::KeyDown {
            key: "Meta".into(),
            code: "MetaLeft".into(),
        };
        input.send(event, 800, 600);
        input.release_all();
        input.send(InputEvent::MouseMove { x: 0.5, y: 0.5 }, 800, 600);
        assert!(matches!(
            receiver.try_recv(),
            Ok(InputCommand::Event {
                session: 7,
                event: InputEvent::KeyDown { .. },
                ..
            })
        ));
        assert!(matches!(
            receiver.try_recv(),
            Ok(InputCommand::ReleaseSession(7))
        ));
        assert!(matches!(
            receiver.try_recv(),
            Ok(InputCommand::Event {
                session: 7,
                event: InputEvent::MouseMove { .. },
                ..
            })
        ));
        drop(input);
        assert!(matches!(
            receiver.try_recv(),
            Ok(InputCommand::ReleaseSession(7))
        ));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn mobile_keys_resolve_to_distinct_mac_keycodes() {
        for (key, code, expected) in [
            ("a", "KeyA", 0),
            ("b", "KeyB", 11),
            ("Z", "KeyZ", 6),
            ("5", "Digit5", 23),
            ("%", "Digit5", 23),
            (".", "Period", 47),
            ("?", "Slash", 44),
        ] {
            assert_eq!(map_key(key, code), Some(Key::Other(expected)), "{code}");
        }
        assert_eq!(map_key("中文", ""), None);
        assert_eq!(map_key("é", "Unidentified"), None);
        assert_eq!(map_key("Shift", "ShiftLeft"), Some(Key::Shift));
        assert_eq!(map_key("Backspace", "Backspace"), Some(Key::Backspace));
    }
}
