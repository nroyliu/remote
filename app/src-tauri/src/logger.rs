use std::{
    collections::VecDeque,
    io::{self, Write},
    sync::{Mutex, OnceLock},
};
use tracing_subscriber::fmt::MakeWriter;

const MAX_LOG_LINES: usize = 800;

static LOG_BUFFER: OnceLock<Mutex<VecDeque<String>>> = OnceLock::new();

fn buffer() -> &'static Mutex<VecDeque<String>> {
    LOG_BUFFER.get_or_init(|| Mutex::new(VecDeque::with_capacity(MAX_LOG_LINES)))
}

pub fn push_log_line(line: String) {
    let trimmed = line.trim_end_matches(&['\r', '\n'][..]);
    if trimmed.is_empty() {
        return;
    }
    if let Ok(mut guard) = buffer().lock() {
        if guard.len() >= MAX_LOG_LINES {
            guard.pop_front();
        }
        guard.push_back(trimmed.to_string());
    }
}

pub fn get_all_logs() -> Vec<String> {
    buffer()
        .lock()
        .map(|g| g.iter().cloned().collect())
        .unwrap_or_default()
}

pub fn clear_all_logs() {
    if let Ok(mut guard) = buffer().lock() {
        guard.clear();
    }
}

#[derive(Clone, Copy)]
pub struct MemoryLogMakeWriter;

pub struct MemoryLogWriter {
    line_buf: Vec<u8>,
}

impl<'a> MakeWriter<'a> for MemoryLogMakeWriter {
    type Writer = MemoryLogWriter;

    fn make_writer(&'a self) -> Self::Writer {
        MemoryLogWriter {
            line_buf: Vec::with_capacity(256),
        }
    }
}

impl Write for MemoryLogWriter {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let _ = io::stdout().write_all(buf);
        self.line_buf.extend_from_slice(buf);
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        let _ = io::stdout().flush();
        Ok(())
    }
}

impl Drop for MemoryLogWriter {
    fn drop(&mut self) {
        if !self.line_buf.is_empty() {
            let text = String::from_utf8_lossy(&self.line_buf);
            for line in text.lines() {
                push_log_line(line.to_string());
            }
        }
    }
}
