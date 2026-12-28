//! Bounded, rate-limited ring logger shared by plugin console, validation warnings,
//! and runtime diagnostics, with plain-text `.log` export.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::VecDeque;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

pub const MAX_LOG_ENTRIES: usize = 2000;
pub const MAX_ENTRY_BYTES: usize = 2048;
pub const MAX_ENTRIES_PER_MINUTE: usize = 240;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum LogLevel {
    Debug,
    Info,
    Warn,
    Error,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LogEntry {
    pub timestamp_ms: u64,
    pub level: LogLevel,
    pub source: String,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub details: Option<Value>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LogSnapshot {
    pub entries: Vec<LogEntry>,
    pub dropped: u64,
}

#[derive(Debug)]
struct RingState {
    entries: VecDeque<LogEntry>,
    dropped: u64,
    window_start: Instant,
    window_count: usize,
}

impl Default for RingState {
    fn default() -> Self {
        Self {
            entries: VecDeque::with_capacity(64),
            dropped: 0,
            window_start: Instant::now(),
            window_count: 0,
        }
    }
}

#[derive(Debug, Clone, Default)]
pub struct PluginLogs {
    inner: Arc<Mutex<RingState>>,
}

impl PluginLogs {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn push(
        &self,
        level: LogLevel,
        source: impl Into<String>,
        message: impl Into<String>,
        details: Option<Value>,
    ) {
        let mut guard = self.inner.lock().unwrap();
        let now_inst = Instant::now();
        if now_inst.duration_since(guard.window_start) >= Duration::from_secs(60) {
            guard.window_start = now_inst;
            guard.window_count = 0;
        }
        if guard.window_count >= MAX_ENTRIES_PER_MINUTE {
            guard.dropped += 1;
            return;
        }
        guard.window_count += 1;

        let timestamp_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);

        let mut entry = LogEntry {
            timestamp_ms,
            level,
            source: truncate_utf8(&source.into(), 64),
            message: truncate_utf8(&message.into(), 1024),
            details,
        };

        enforce_entry_byte_limit(&mut entry);

        if guard.entries.len() >= MAX_LOG_ENTRIES {
            guard.entries.pop_front();
            guard.dropped += 1;
        }
        guard.entries.push_back(entry);
    }

    pub fn snapshot(&self) -> LogSnapshot {
        let guard = self.inner.lock().unwrap();
        LogSnapshot {
            entries: guard.entries.iter().cloned().collect(),
            dropped: guard.dropped,
        }
    }

    pub fn clear(&self) {
        let mut guard = self.inner.lock().unwrap();
        guard.entries.clear();
        guard.dropped = 0;
        guard.window_count = 0;
        guard.window_start = Instant::now();
    }

    /// Formats all buffered logs into a human-readable UTF-8 `.log` export string.
    pub fn export_text(&self, plugin_id: &str) -> String {
        let snap = self.snapshot();
        let mut out = format!(
            "# OVP Plugin Log Export\n# pluginId: {plugin_id}\n# entries: {}\n# dropped: {}\n\n",
            snap.entries.len(),
            snap.dropped
        );
        for e in &snap.entries {
            let lvl = match e.level {
                LogLevel::Debug => "DEBUG",
                LogLevel::Info => "INFO",
                LogLevel::Warn => "WARN",
                LogLevel::Error => "ERROR",
            };
            out.push_str(&format!(
                "[{}] [{}] [{}] {}",
                e.timestamp_ms, lvl, e.source, e.message
            ));
            if let Some(details) = &e.details {
                if let Ok(text) = serde_json::to_string(details) {
                    out.push_str(" | ");
                    out.push_str(&text);
                }
            }
            out.push('\n');
        }
        out
    }
}

fn enforce_entry_byte_limit(entry: &mut LogEntry) {
    let serialized_len = |e: &LogEntry| serde_json::to_string(e).map(|s| s.len()).unwrap_or(usize::MAX);
    if serialized_len(entry) <= MAX_ENTRY_BYTES {
        return;
    }
    if let Some(details) = entry.details.take() {
        let raw = serde_json::to_string(&details).unwrap_or_default();
        let trimmed = truncate_utf8(&raw, 512);
        entry.details = Some(Value::String(format!("{trimmed}…(truncated)")));
    }
    if serialized_len(entry) > MAX_ENTRY_BYTES {
        entry.details = None;
        entry.message = truncate_utf8(&entry.message, MAX_ENTRY_BYTES / 2);
    }
}

fn truncate_utf8(input: &str, max_bytes: usize) -> String {
    if input.len() <= max_bytes {
        return input.to_string();
    }
    let mut end = max_bytes;
    while end > 0 && !input.is_char_boundary(end) {
        end -= 1;
    }
    input[..end].to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn enforces_rate_limit_and_byte_cap_and_exports_log() {
        let logs = PluginLogs::new();
        logs.push(
            LogLevel::Info,
            "plugin",
            "hello",
            Some(json!({ "blob": "x".repeat(4000) })),
        );
        let snap = logs.snapshot();
        assert_eq!(snap.entries.len(), 1);
        assert!(serde_json::to_string(&snap.entries[0]).unwrap().len() <= MAX_ENTRY_BYTES);

        for i in 0..(MAX_ENTRIES_PER_MINUTE + 10) {
            logs.push(LogLevel::Debug, "burst", format!("msg-{i}"), None);
        }
        let snap2 = logs.snapshot();
        assert_eq!(snap2.entries.len(), MAX_ENTRIES_PER_MINUTE);
        assert_eq!(snap2.dropped, 11);

        let exported = logs.export_text("demo.source");
        assert!(exported.contains("# pluginId: demo.source"));
        assert!(exported.contains("# dropped: 11"));
    }
}
