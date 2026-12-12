use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

use chrono::Utc;
use serde::Deserialize;

use crate::api::{build_http_client, describe_transport_error};
use crate::error::ChronicleError;
use crate::pairing::normalize_backend_url;

pub const MAX_LOG_BYTES: u64 = 512 * 1024;
pub const MAX_LOG_LINES: usize = 2000;
const LOG_FILENAME: &str = "chronicle-app.log";

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LogSummary {
    pub line_count: u32,
    pub size_bytes: u64,
    pub max_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct LogUploadResult {
    pub upload_id: String,
    pub size_bytes: u64,
}

#[derive(Debug, Deserialize)]
struct LogUploadResponse {
    upload_id: String,
    size_bytes: u64,
}

pub(crate) struct LogStore {
    log_path: Option<PathBuf>,
    lines: Vec<String>,
    size_bytes: u64,
    max_bytes: u64,
    max_lines: usize,
}

impl LogStore {
    pub(crate) fn new_in_memory(max_bytes: u64, max_lines: usize) -> Self {
        Self {
            log_path: None,
            lines: Vec::new(),
            size_bytes: 0,
            max_bytes,
            max_lines,
        }
    }

    #[cfg(test)]
    pub(crate) fn new_with_dir(dir: &Path, max_bytes: u64, max_lines: usize) -> Self {
        let mut store = Self::new_in_memory(max_bytes, max_lines);
        store.init_dir(dir);
        store
    }

    pub(crate) fn init_dir(&mut self, dir: &Path) {
        if dir.as_os_str().is_empty() {
            return;
        }
        let _ = fs::create_dir_all(dir);
        let path = dir.join(LOG_FILENAME);

        let mut merged_lines: Vec<String> = Vec::new();
        if let Ok(existing) = fs::read_to_string(&path) {
            for line in existing.lines() {
                if !line.is_empty() {
                    merged_lines.push(redact_secrets(line));
                }
            }
        }
        let had_pre_init = !self.lines.is_empty();
        merged_lines.append(&mut self.lines);

        self.log_path = Some(path);
        self.lines = merged_lines;
        self.recompute_size();

        let trimmed = self.enforce_caps();
        if trimmed || had_pre_init {
            self.rewrite_file_atomic();
        }
    }

    pub(crate) fn append(&mut self, level: &str, tag: &str, message: &str) {
        let formatted = format_log_line(level, tag, message);
        let line_bytes = (formatted.len() + 1) as u64;
        self.lines.push(formatted);
        self.size_bytes = self.size_bytes.saturating_add(line_bytes);

        if self.size_bytes > self.max_bytes || self.lines.len() > self.max_lines {
            self.enforce_caps();
            self.rewrite_file_atomic();
        } else if let Some(path) = &self.log_path {
            if let Some(parent) = path.parent() {
                let _ = fs::create_dir_all(parent);
            }
            if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(path) {
                if let Some(last) = self.lines.last() {
                    let _ = writeln!(file, "{last}");
                }
            }
        }
    }

    pub(crate) fn summary(&self) -> LogSummary {
        LogSummary {
            line_count: self.lines.len() as u32,
            size_bytes: self.size_bytes,
            max_bytes: self.max_bytes,
        }
    }

    pub(crate) fn read_recent(&self, max_lines: u32) -> String {
        if max_lines == 0 || self.lines.is_empty() {
            return String::new();
        }
        let keep = max_lines as usize;
        let start = self.lines.len().saturating_sub(keep);
        self.lines[start..].join("\n")
    }

    pub(crate) fn read_all(&self) -> String {
        self.lines.join("\n")
    }

    pub(crate) fn clear(&mut self) {
        self.lines.clear();
        self.size_bytes = 0;
        if let Some(path) = &self.log_path {
            let _ = fs::remove_file(path);
        }
    }

    fn recompute_size(&mut self) {
        self.size_bytes = self.lines.iter().map(|l| (l.len() + 1) as u64).sum();
    }

    fn enforce_caps(&mut self) -> bool {
        if self.size_bytes <= self.max_bytes && self.lines.len() <= self.max_lines {
            return false;
        }
        if self.lines.len() > 1 {
            // Trim oldest ~40% of lines first to amortize rewrites.
            let drop_count = ((self.lines.len() * 2) / 5).max(1).min(self.lines.len() - 1);
            self.lines.drain(0..drop_count);
            self.recompute_size();
        }
        // If still over cap, continue dropping oldest lines until within both caps.
        while (self.size_bytes > self.max_bytes || self.lines.len() > self.max_lines)
            && self.lines.len() > 1
        {
            let removed = self.lines.remove(0);
            self.size_bytes = self.size_bytes.saturating_sub((removed.len() + 1) as u64);
        }
        // Edge case: a single remaining line exceeds max_bytes.
        if self.size_bytes > self.max_bytes && self.lines.len() == 1 {
            let max_chars = self.max_bytes.saturating_sub(1) as usize;
            let truncated = truncate_utf8(&self.lines[0], max_chars);
            self.lines[0] = truncated;
            self.recompute_size();
        }
        true
    }

    fn rewrite_file_atomic(&self) {
        let Some(path) = &self.log_path else {
            return;
        };
        if let Some(parent) = path.parent() {
            let _ = fs::create_dir_all(parent);
        }
        let tmp_path = path.with_extension("log.tmp");
        let Ok(mut file) = fs::File::create(&tmp_path) else {
            return;
        };
        for line in &self.lines {
            if writeln!(file, "{line}").is_err() {
                let _ = fs::remove_file(&tmp_path);
                return;
            }
        }
        if file.flush().is_err() {
            let _ = fs::remove_file(&tmp_path);
            return;
        }
        drop(file);
        if fs::rename(&tmp_path, path).is_err() {
            let _ = fs::remove_file(&tmp_path);
        }
    }
}

static LOG_STORE: OnceLock<Mutex<LogStore>> = OnceLock::new();

fn global_store() -> &'static Mutex<LogStore> {
    LOG_STORE.get_or_init(|| Mutex::new(LogStore::new_in_memory(MAX_LOG_BYTES, MAX_LOG_LINES)))
}

fn truncate_utf8(s: &str, max_bytes: usize) -> String {
    if s.len() <= max_bytes {
        return s.to_string();
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    s[..end].to_string()
}

fn is_token_char(b: u8) -> bool {
    b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-' | b'.' | b'+' | b'/' | b'=')
}

/// Redact Chronicle API keys (`chrn_...`) and `Bearer ...` tokens from any string.
pub(crate) fn redact_secrets(input: &str) -> String {
    let bytes = input.as_bytes();
    let len = bytes.len();
    let mut out = String::with_capacity(len);
    let mut i = 0;

    while i < len {
        // Redact `Bearer <token>` (case-insensitive)
        if i + 7 <= len
            && bytes[i..i + 6].eq_ignore_ascii_case(b"bearer")
            && bytes[i + 6].is_ascii_whitespace()
            && (i == 0 || !bytes[i - 1].is_ascii_alphanumeric())
        {
            out.push_str("Bearer ");
            i += 6;
            while i < len && bytes[i].is_ascii_whitespace() {
                i += 1;
            }
            let token_start = i;
            while i < len && !bytes[i].is_ascii_whitespace() && !matches!(bytes[i], b'"' | b'\'' | b',' | b')' | b'}' | b';') {
                i += 1;
            }
            if i > token_start {
                out.push_str("[REDACTED]");
            }
            continue;
        }

        // Redact `chrn_<token>`
        if i + 5 <= len
            && &bytes[i..i + 5] == b"chrn_"
            && (i == 0 || !bytes[i - 1].is_ascii_alphanumeric())
        {
            i += 5;
            while i < len && is_token_char(bytes[i]) {
                i += 1;
            }
            out.push_str("[REDACTED_KEY]");
            continue;
        }

        // Advance one UTF-8 character safely
        let ch = input[i..].chars().next().expect("valid char boundary");
        out.push(ch);
        i += ch.len_utf8();
    }

    out
}

fn format_log_line(level: &str, tag: &str, message: &str) -> String {
    let ts = Utc::now().format("%Y-%m-%dT%H:%M:%S%.3fZ");
    let clean_level = {
        let trimmed = level.trim();
        if trimmed.is_empty() {
            "INFO".to_string()
        } else {
            trimmed.to_ascii_uppercase()
        }
    };
    let clean_tag = {
        let trimmed = tag.trim();
        if trimmed.is_empty() {
            "app"
        } else {
            trimmed
        }
    };
    let single_line = message
        .replace('\r', " ")
        .replace('\n', " ");
    let clean_msg = redact_secrets(single_line.trim());
    format!("{ts} [{clean_level}] [{clean_tag}] {clean_msg}")
}

/// Internal Rust helper for recording key lifecycle transitions without per-packet spam.
pub(crate) fn log_event(level: &str, tag: &str, message: impl AsRef<str>) {
    if let Ok(mut store) = global_store().lock() {
        store.append(level, tag, message.as_ref());
    }
}

#[uniffi::export]
pub fn init_app_log(log_dir: String) {
    let trimmed = log_dir.trim();
    if trimmed.is_empty() {
        return;
    }
    if let Ok(mut store) = global_store().lock() {
        store.init_dir(Path::new(trimmed));
    }
}

#[uniffi::export]
pub fn append_app_log(level: String, tag: String, message: String) {
    log_event(&level, &tag, message);
}

#[uniffi::export]
pub fn get_log_summary() -> LogSummary {
    match global_store().lock() {
        Ok(store) => store.summary(),
        Err(_) => LogSummary {
            line_count: 0,
            size_bytes: 0,
            max_bytes: MAX_LOG_BYTES,
        },
    }
}

#[uniffi::export]
pub fn read_recent_logs(max_lines: u32) -> String {
    match global_store().lock() {
        Ok(store) => store.read_recent(max_lines),
        Err(_) => String::new(),
    }
}

#[uniffi::export]
pub fn clear_app_logs() {
    if let Ok(mut store) = global_store().lock() {
        store.clear();
    }
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn upload_diagnostic_logs(
    backend_url: String,
    bearer_token: String,
    platform: String,
    app_version: String,
    build_version: String,
    device_id: String,
) -> Result<LogUploadResult, ChronicleError> {
    let origin = normalize_backend_url(&backend_url)?;
    let token = bearer_token.trim();
    if token.is_empty() {
        return Err(ChronicleError::AuthenticationFailed {
            message: "Sign in before uploading diagnostic logs".into(),
        });
    }

    let body = match global_store().lock() {
        Ok(store) => store.read_all(),
        Err(_) => String::new(),
    };
    if body.trim().is_empty() {
        return Err(ChronicleError::InvalidState {
            message: "No logs recorded yet".into(),
        });
    }

    let client = build_http_client(false, 30)?;
    let url = format!("{origin}/api/client-diagnostics");

    let mut req = client
        .post(&url)
        .bearer_auth(token)
        .header("Content-Type", "text/plain; charset=utf-8");

    if !platform.trim().is_empty() {
        req = req.header("X-Chronicle-Platform", platform.trim());
    }
    if !app_version.trim().is_empty() {
        req = req.header("X-Chronicle-App-Version", app_version.trim());
    }
    if !build_version.trim().is_empty() {
        req = req.header("X-Chronicle-Build-Version", build_version.trim());
    }
    if !device_id.trim().is_empty() {
        req = req.header("X-Chronicle-Device-ID", device_id.trim());
    }

    let resp = req
        .body(body)
        .send()
        .await
        .map_err(|e| ChronicleError::network(describe_transport_error(&e.to_string())))?;

    let status = resp.status();
    let code = status.as_u16();
    if code == 401 || code == 403 {
        log_event("WARN", "logs", format!("Diagnostic upload rejected (HTTP {code})"));
        return Err(ChronicleError::AuthenticationFailed {
            message: describe_transport_error(&format!("HTTP {code}")),
        });
    }
    if !status.is_success() {
        let resp_body = resp.text().await.unwrap_or_default();
        let friendly = if matches!(code, 502 | 503 | 504) {
            describe_transport_error(&format!("HTTP {code}"))
        } else if resp_body.trim().is_empty() {
            format!("Diagnostic log upload failed (HTTP {code})")
        } else {
            describe_transport_error(&resp_body)
        };
        log_event("WARN", "logs", format!("Diagnostic upload failed: {friendly}"));
        return Err(ChronicleError::HttpStatus {
            status: code,
            message: friendly,
        });
    }

    let parsed: LogUploadResponse = resp.json().await.map_err(|e| {
        ChronicleError::network(format!("Invalid diagnostic upload response: {e}"))
    })?;

    log_event(
        "INFO",
        "logs",
        format!(
            "Uploaded diagnostic logs (id={}, bytes={})",
            parsed.upload_id, parsed.size_bytes
        ),
    );

    Ok(LogUploadResult {
        upload_id: parsed.upload_id,
        size_bytes: parsed.size_bytes,
    })
}
