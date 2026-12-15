use anyhow::Result;
use arboard::Clipboard;

/// Maximum clipboard text length synchronized automatically (256 KB).
pub const MAX_CLIPBOARD_BYTES: usize = 256 * 1024;

pub fn get_clipboard_text() -> Option<String> {
    let mut cb = Clipboard::new().ok()?;
    let text = cb.get_text().ok()?;
    if text.is_empty() || text.len() > MAX_CLIPBOARD_BYTES {
        return None;
    }
    Some(text)
}

pub fn set_clipboard_text(text: &str) -> Result<()> {
    if text.len() > MAX_CLIPBOARD_BYTES {
        return Ok(());
    }
    let mut cb = Clipboard::new()?;
    cb.set_text(text.to_string())?;
    Ok(())
}
