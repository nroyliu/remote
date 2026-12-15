use enigo::{Axis, Button, Coordinate, Direction, Enigo, Key, Keyboard, Mouse, Settings};
use protocol::{InputEvent, MouseButtonKind};
use std::thread;
use tokio::sync::mpsc;
use tracing::warn;

struct InputCommand {
    event: InputEvent,
    screen_w: u32,
    screen_h: u32,
}

/// Dedicated OS-thread wrapper around `Enigo` so input injection stays thread-safe
/// across Windows and macOS without blocking the async runtime.
#[derive(Clone)]
pub struct InputWorker {
    tx: mpsc::UnboundedSender<InputCommand>,
}

impl InputWorker {
    pub fn spawn() -> Self {
        let (tx, mut rx) = mpsc::unbounded_channel::<InputCommand>();
        thread::spawn(move || {
            let mut enigo = match Enigo::new(&Settings::default()) {
                Ok(e) => e,
                Err(err) => {
                    warn!("Failed to initialize Enigo input controller: {err}");
                    return;
                }
            };

            while let Some(cmd) = rx.blocking_recv() {
                apply_event(&mut enigo, cmd.event, cmd.screen_w, cmd.screen_h);
            }
        });
        Self { tx }
    }

    pub fn send(&self, event: InputEvent, screen_w: u32, screen_h: u32) {
        let _ = self.tx.send(InputCommand {
            event,
            screen_w,
            screen_h,
        });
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

fn apply_event(enigo: &mut Enigo, event: InputEvent, screen_w: u32, screen_h: u32) {
    match event {
        InputEvent::MouseMove { x, y } => {
            let (px, py) = to_abs_coords(x, y, screen_w, screen_h);
            let _ = enigo.move_mouse(px, py, Coordinate::Abs);
        }
        InputEvent::MouseDown { button, x, y } => {
            let (px, py) = to_abs_coords(x, y, screen_w, screen_h);
            let _ = enigo.move_mouse(px, py, Coordinate::Abs);
            let _ = enigo.button(map_button(button), Direction::Press);
        }
        InputEvent::MouseUp { button, x, y } => {
            let (px, py) = to_abs_coords(x, y, screen_w, screen_h);
            let _ = enigo.move_mouse(px, py, Coordinate::Abs);
            let _ = enigo.button(map_button(button), Direction::Release);
        }
        InputEvent::MouseWheel { delta_x, delta_y } => {
            if delta_y != 0 {
                let steps = (delta_y / 100).clamp(-10, 10);
                let steps = if steps == 0 {
                    delta_y.signum()
                } else {
                    steps
                };
                let _ = enigo.scroll(steps, Axis::Vertical);
            }
            if delta_x != 0 {
                let steps = (delta_x / 100).clamp(-10, 10);
                let steps = if steps == 0 {
                    delta_x.signum()
                } else {
                    steps
                };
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
            let mut chars = key.chars();
            if let (Some(ch), None) = (chars.next(), chars.next()) {
                Some(Key::Unicode(ch))
            } else {
                None
            }
        }
    }
}
