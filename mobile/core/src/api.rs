use std::collections::HashMap;
use std::sync::Once;
use std::time::Duration;

use reqwest::multipart::{Form, Part};
use reqwest::{redirect, Client};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::error::ChronicleError;
use crate::logs::{log_event, redact_secrets};
use crate::pairing::normalize_backend_url;

static RUSTLS_INIT: Once = Once::new();

pub fn ensure_rustls_provider() {
    RUSTLS_INIT.call_once(|| {
        #[allow(deprecated)]
        let _ = rustls::crypto::ring::default_provider().install_default();
    });
}

pub(crate) fn build_http_client(
    follow_redirects: bool,
    timeout_secs: u64,
) -> Result<Client, ChronicleError> {
    ensure_rustls_provider();
    let mut builder = Client::builder()
        .timeout(Duration::from_secs(timeout_secs))
        .connect_timeout(Duration::from_secs(10));
    if !follow_redirects {
        builder = builder.redirect(redirect::Policy::none());
    }
    builder
        .build()
        .map_err(|e| ChronicleError::network(format!("Failed to build HTTP client: {e}")))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum BackendHealthState {
    Online,
    Degraded,
    CriticalDown,
    Restarting,
    Unreachable,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ServiceHealthItem {
    pub name: String,
    pub healthy: bool,
    pub critical: bool,
    pub detail: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct HealthStatus {
    pub state: BackendHealthState,
    pub reachable: bool,
    pub status_code: Option<u16>,
    pub headline: String,
    pub detail: String,
    pub version: Option<String>,
    pub services: Vec<ServiceHealthItem>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct UserProfile {
    pub id: String,
    pub email: String,
    pub display_name: Option<String>,
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct ImageAttachment {
    pub filename: String,
    pub mime_type: String,
    pub bytes: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct ManualMemoryResult {
    pub status: String,
    pub memory_id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PairingExchangeResult {
    pub token: String,
    pub email: String,
    pub key_name: String,
}

#[derive(Debug, Serialize)]
struct PairingExchangeRequest<'a> {
    pairing_code: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    device_name: Option<&'a str>,
}

#[derive(Debug, Deserialize)]
struct PairingExchangeResponse {
    token: String,
    email: String,
    name: String,
}

#[derive(Debug, Deserialize)]
struct LoginResponse {
    access_token: String,
}

#[derive(Debug, Deserialize)]
struct UserMeResponse {
    id: String,
    email: String,
    display_name: Option<String>,
}

#[derive(Debug, Deserialize)]
struct ManualMemoryResponse {
    status: Option<String>,
    memory_id: String,
}

#[derive(Debug, Deserialize)]
struct HealthServicePayload {
    healthy: Option<bool>,
    critical: Option<bool>,
    status: Option<String>,
}

#[derive(Debug, Deserialize)]
struct HealthPayload {
    status: Option<String>,
    version: Option<String>,
    critical_services_healthy: Option<bool>,
    overall_healthy: Option<bool>,
    message: Option<String>,
    services: Option<HashMap<String, HealthServicePayload>>,
}

fn contains_status_code(haystack: &str, code: &str) -> bool {
    let bytes = haystack.as_bytes();
    let needle = code.as_bytes();
    if needle.is_empty() || bytes.len() < needle.len() {
        return false;
    }
    let mut i = 0;
    while i + needle.len() <= bytes.len() {
        if &bytes[i..i + needle.len()] == needle {
            let left_ok = i == 0 || !bytes[i - 1].is_ascii_digit();
            let right_ok =
                i + needle.len() == bytes.len() || !bytes[i + needle.len()].is_ascii_digit();
            if left_ok && right_ok {
                return true;
            }
        }
        i += 1;
    }
    false
}

fn clean_raw_error(raw: &str) -> String {
    let redacted = redact_secrets(raw);
    let mut s = redacted.trim().to_string();

    // Strip common internal transport / Rust wrapper prefixes iteratively.
    let prefixes = [
        "Network error:",
        "Audio protocol error:",
        "WebSocket connection failed:",
        "WebSocket read error:",
        "WebSocket error:",
        "Failed to send audio packet:",
        "Failed to send control frame:",
        "Heartbeat send failed:",
        "HTTP error:",
        "IO error:",
    ];
    loop {
        let mut stripped = false;
        for prefix in prefixes {
            if let Some(rest) = s.strip_prefix(prefix) {
                s = rest.trim().to_string();
                stripped = true;
            }
        }
        if !stripped {
            break;
        }
    }

    // Strip reqwest debug boilerplate such as `error sending request for url (...): ...`
    if let Some(rest) = s.strip_prefix("error sending request for url (") {
        if let Some(idx) = rest.find("):") {
            let after = rest[idx + 2..].trim();
            if !after.is_empty() {
                s = after.to_string();
            } else {
                s = "Request failed".to_string();
            }
        }
    }

    // Drop embedded Rust debug structs like `Os { code: ..., kind: ..., message: "..." }`
    if let Some(os_idx) = s.find("Os {") {
        let before = s[..os_idx].trim().trim_end_matches(':').trim();
        if !before.is_empty() {
            s = before.to_string();
        }
    }

    // Collapse whitespace and keep concise.
    let collapsed = s.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        return "Connection error".to_string();
    }
    if collapsed.len() > 120 {
        let mut end = 117;
        while end > 0 && !collapsed.is_char_boundary(end) {
            end -= 1;
        }
        format!("{}...", collapsed[..end].trim_end())
    } else {
        collapsed
    }
}

/// Translate raw HTTP/WebSocket/network errors into concise, user-facing English.
#[uniffi::export]
pub fn describe_transport_error(raw: &str) -> String {
    let trimmed = raw.trim();
    // Strip ChronicleError's own `Network error:` display wrapper before keyword matching
    // so non-network inner messages aren't misclassified, while still matching real OS/HTTP "network" errors.
    let match_target = trimmed
        .strip_prefix("Network error:")
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(trimmed);
    let lower = match_target.to_ascii_lowercase();

    if contains_status_code(&lower, "502") || lower.contains("bad gateway") {
        return "Server is restarting or offline (502)".to_string();
    }
    if contains_status_code(&lower, "503") || lower.contains("service unavailable") {
        return "Server is starting up or unavailable (503)".to_string();
    }
    if contains_status_code(&lower, "504") || lower.contains("gateway timeout") {
        return "Server timed out behind proxy (504)".to_string();
    }
    if contains_status_code(&lower, "401")
        || contains_status_code(&lower, "403")
        || lower.contains("unauthorized")
        || lower.contains("forbidden")
        || lower.contains("authentication failed")
        || lower.contains("invalid token")
        || lower.contains("token expired")
    {
        return "Session expired — re-pair in Settings".to_string();
    }
    if lower.contains("timed out") || lower.contains("timeout") {
        return "Server timed out — check Tailscale or network".to_string();
    }
    if lower.contains("dns")
        || lower.contains("failed to lookup")
        || lower.contains("connection refused")
        || lower.contains("reset")
        || lower.contains("network")
        || lower.contains("unreachable")
    {
        return "Can't reach server — check Tailscale or network".to_string();
    }

    clean_raw_error(match_target)
}

fn clean_service_detail(status: Option<&str>, healthy: bool) -> String {
    if let Some(raw) = status {
        let trimmed = raw
            .trim()
            .trim_start_matches(['✅', '❌', '⚠', '\u{fe0f}', ' '])
            .trim();
        if !trimmed.is_empty() {
            return trimmed.to_string();
        }
    }
    if healthy {
        "Healthy".to_string()
    } else {
        "Offline".to_string()
    }
}

/// Pure helper to parse Chronicle `/health` JSON into a rich `HealthStatus`.
pub(crate) fn parse_health_json(status_code: u16, body: &str) -> HealthStatus {
    let parsed: HealthPayload = match serde_json::from_str(body) {
        Ok(p) => p,
        Err(_) => {
            return HealthStatus {
                state: BackendHealthState::Online,
                reachable: true,
                status_code: Some(status_code),
                headline: "Connected".to_string(),
                detail: "All services healthy".to_string(),
                version: None,
                services: Vec::new(),
            };
        }
    };

    let version = parsed
        .version
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty());

    let mut services: Vec<ServiceHealthItem> = Vec::new();
    if let Some(map) = parsed.services.as_ref() {
        // Known services in canonical order; critical items sorted to the front below.
        let known_keys: &[(&str, &str, bool)] = &[
            ("mongodb", "Database", true),
            ("redis", "Queue", true),
            ("workers", "Workers", true),
            ("llm", "LLM", false),
            ("memory_service", "Memory", false),
        ];

        for &(key, display_name, default_critical) in known_keys {
            if let Some(svc) = map.get(key) {
                let healthy = svc.healthy.unwrap_or(true);
                let critical = svc.critical.unwrap_or(default_critical);
                let detail = clean_service_detail(svc.status.as_deref(), healthy);
                services.push(ServiceHealthItem {
                    name: display_name.to_string(),
                    healthy,
                    critical,
                    detail,
                });
            }
        }

        // Map `speech_to_text` (preferred) or `speech_to_text_streaming` -> "Transcription"
        if let Some(svc) = map
            .get("speech_to_text")
            .or_else(|| map.get("speech_to_text_streaming"))
        {
            let healthy = svc.healthy.unwrap_or(true);
            let critical = svc.critical.unwrap_or(false);
            let detail = clean_service_detail(svc.status.as_deref(), healthy);
            // Insert Transcription right after critical items (before LLM/Memory).
            let insert_idx = services
                .iter()
                .position(|s| s.name == "LLM" || s.name == "Memory")
                .unwrap_or(services.len());
            services.insert(
                insert_idx,
                ServiceHealthItem {
                    name: "Transcription".to_string(),
                    healthy,
                    critical,
                    detail,
                },
            );
        }

        // Stable sort so critical services always appear first.
        services.sort_by_key(|item| !item.critical);
    }

    let status_lower = parsed.status.as_deref().map(str::to_ascii_lowercase);
    let any_critical_down = parsed.critical_services_healthy == Some(false)
        || status_lower.as_deref() == Some("critical");

    if any_critical_down {
        let down_critical: Vec<&str> = services
            .iter()
            .filter(|s| s.critical && !s.healthy)
            .map(|s| s.name.as_str())
            .collect();
        let detail = if !down_critical.is_empty() {
            format!("{} unavailable", down_critical.join(", "))
        } else if let Some(msg) = parsed
            .message
            .as_deref()
            .map(str::trim)
            .filter(|m| !m.is_empty())
        {
            msg.to_string()
        } else {
            "Critical backend services unavailable".to_string()
        };
        return HealthStatus {
            state: BackendHealthState::CriticalDown,
            reachable: false,
            status_code: Some(status_code),
            headline: "Server degraded".to_string(),
            detail,
            version,
            services,
        };
    }

    let is_degraded = parsed.overall_healthy == Some(false)
        || status_lower.as_deref() == Some("degraded");

    if is_degraded {
        let down_optional: Vec<&str> = services
            .iter()
            .filter(|s| !s.healthy)
            .map(|s| s.name.as_str())
            .collect();
        let detail = if !down_optional.is_empty() {
            format!("Audio ready · {} offline", down_optional.join(", "))
        } else {
            "Audio ready · some optional services offline".to_string()
        };
        return HealthStatus {
            state: BackendHealthState::Degraded,
            reachable: true,
            status_code: Some(status_code),
            headline: "Connected".to_string(),
            detail,
            version,
            services,
        };
    }

    HealthStatus {
        state: BackendHealthState::Online,
        reachable: true,
        status_code: Some(status_code),
        headline: "Connected".to_string(),
        detail: "All services healthy".to_string(),
        version,
        services,
    }
}

/// Check whether a Chronicle backend is reachable via `GET /health`.
#[uniffi::export(async_runtime = "tokio")]
pub async fn check_health(backend_url: String) -> Result<HealthStatus, ChronicleError> {
    let origin = normalize_backend_url(&backend_url)?;
    let client = build_http_client(true, 10)?;
    let url = format!("{origin}/health");

    match client.get(&url).send().await {
        Ok(resp) => {
            let status = resp.status();
            let code = status.as_u16();
            if matches!(code, 502 | 503 | 504) {
                let detail = describe_transport_error(&format!("HTTP {code}"));
                log_event("WARN", "health", format!("Backend restarting (HTTP {code}): {detail}"));
                return Ok(HealthStatus {
                    state: BackendHealthState::Restarting,
                    reachable: false,
                    status_code: Some(code),
                    headline: "Server restarting".to_string(),
                    detail,
                    version: None,
                    services: Vec::new(),
                });
            }
            if status.is_success() {
                let body = resp.text().await.unwrap_or_default();
                let health = parse_health_json(code, &body);
                log_event(
                    if health.state == BackendHealthState::Online {
                        "INFO"
                    } else {
                        "WARN"
                    },
                    "health",
                    format!(
                        "Health {:?}: {} ({})",
                        health.state, health.headline, health.detail
                    ),
                );
                return Ok(health);
            }
            let detail = describe_transport_error(&format!("HTTP {code}"));
            log_event("WARN", "health", format!("Health HTTP error {code}: {detail}"));
            Ok(HealthStatus {
                state: BackendHealthState::Unreachable,
                reachable: false,
                status_code: Some(code),
                headline: format!("Server error (HTTP {code})"),
                detail,
                version: None,
                services: Vec::new(),
            })
        }
        Err(err) => {
            let detail = describe_transport_error(&err.to_string());
            log_event("WARN", "health", format!("Health unreachable: {detail}"));
            Ok(HealthStatus {
                state: BackendHealthState::Unreachable,
                reachable: false,
                status_code: None,
                headline: "Server offline".to_string(),
                detail,
                version: None,
                services: Vec::new(),
            })
        }
    }
}

/// Sign in with email and password via `POST /auth/jwt/login` (without following redirects).
/// Returns the JWT bearer token.
#[uniffi::export(async_runtime = "tokio")]
pub async fn login_with_password(
    backend_url: String,
    email: String,
    password: String,
) -> Result<String, ChronicleError> {
    let origin = normalize_backend_url(&backend_url)?;
    let client = build_http_client(false, 15)?;
    let url = format!("{origin}/auth/jwt/login");

    let resp = client
        .post(&url)
        .form(&[("username", email.trim()), ("password", password.as_str())])
        .send()
        .await
        .map_err(|e| ChronicleError::network(describe_transport_error(&e.to_string())))?;

    let status = resp.status();
    if status.as_u16() == 400 || status.as_u16() == 401 || status.as_u16() == 403 {
        return Err(ChronicleError::AuthenticationFailed {
            message: format!("Invalid email or password (HTTP {})", status.as_u16()),
        });
    }
    if !status.is_success() {
        return Err(ChronicleError::HttpStatus {
            status: status.as_u16(),
            message: describe_transport_error(&format!("HTTP {}", status.as_u16())),
        });
    }

    let parsed: LoginResponse = resp.json().await.map_err(|e| {
        ChronicleError::AuthenticationFailed {
            message: format!("Unexpected login response: {e}"),
        }
    })?;
    if parsed.access_token.trim().is_empty() {
        return Err(ChronicleError::AuthenticationFailed {
            message: "Server returned an empty access token".into(),
        });
    }
    log_event("INFO", "auth", "Signed in with password");
    Ok(parsed.access_token)
}

/// Verify a bearer token (either JWT or `chrn_...` API key) via `GET /users/me`.
#[uniffi::export(async_runtime = "tokio")]
pub async fn verify_auth(
    backend_url: String,
    bearer_token: String,
) -> Result<UserProfile, ChronicleError> {
    let origin = normalize_backend_url(&backend_url)?;
    let token = bearer_token.trim();
    if token.is_empty() {
        return Err(ChronicleError::AuthenticationFailed {
            message: "Bearer token is empty".into(),
        });
    }

    let client = build_http_client(false, 15)?;
    let url = format!("{origin}/users/me");

    let resp = client
        .get(&url)
        .bearer_auth(token)
        .send()
        .await
        .map_err(|e| ChronicleError::network(describe_transport_error(&e.to_string())))?;

    let status = resp.status();
    if status.as_u16() == 401 || status.as_u16() == 403 {
        log_event("WARN", "auth", format!("Auth verification rejected (HTTP {})", status.as_u16()));
        return Err(ChronicleError::AuthenticationFailed {
            message: format!("Token rejected (HTTP {})", status.as_u16()),
        });
    }
    if !status.is_success() {
        return Err(ChronicleError::HttpStatus {
            status: status.as_u16(),
            message: describe_transport_error(&format!("HTTP {}", status.as_u16())),
        });
    }

    let user: UserMeResponse = resp
        .json()
        .await
        .map_err(|e| ChronicleError::network(format!("Invalid /users/me response: {e}")))?;

    Ok(UserProfile {
        id: user.id,
        email: user.email,
        display_name: user.display_name,
    })
}

/// Exchange a 1-time QR pairing code (`chrn_pair_...`) for a dedicated long-lived device API key
/// via `POST /api/api-keys/pair/exchange`.
#[uniffi::export(async_runtime = "tokio")]
pub async fn exchange_pairing_code(
    backend_url: String,
    pairing_code: String,
    device_name: Option<String>,
) -> Result<PairingExchangeResult, ChronicleError> {
    let origin = normalize_backend_url(&backend_url)?;
    let code = pairing_code.trim();
    if code.is_empty() {
        return Err(ChronicleError::AuthenticationFailed {
            message: "Pairing code is empty".into(),
        });
    }
    let trimmed_name = device_name
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());

    let client = build_http_client(false, 15)?;
    let url = format!("{origin}/api/api-keys/pair/exchange");

    let resp = client
        .post(&url)
        .json(&PairingExchangeRequest {
            pairing_code: code,
            device_name: trimmed_name,
        })
        .send()
        .await
        .map_err(|e| ChronicleError::network(describe_transport_error(&e.to_string())))?;

    let status = resp.status();
    if status.as_u16() == 401 || status.as_u16() == 403 {
        return Err(ChronicleError::AuthenticationFailed {
            message: "Pairing QR expired or already used. Generate a new one on the System page."
                .into(),
        });
    }
    if !status.is_success() {
        let body = resp.text().await.unwrap_or_default();
        return Err(ChronicleError::HttpStatus {
            status: status.as_u16(),
            message: if body.is_empty() {
                describe_transport_error(&format!("HTTP {}", status.as_u16()))
            } else {
                body
            },
        });
    }

    let parsed: PairingExchangeResponse = resp.json().await.map_err(|e| {
        ChronicleError::network(format!("Invalid pairing exchange response: {e}"))
    })?;
    if parsed.token.trim().is_empty() {
        return Err(ChronicleError::AuthenticationFailed {
            message: "Server returned an empty API key".into(),
        });
    }
    log_event("INFO", "auth", format!("Paired device key '{}'", parsed.name));
    Ok(PairingExchangeResult {
        token: parsed.token,
        email: parsed.email,
        key_name: parsed.name,
    })
}

/// Upload 1..=8 JPEG/PNG/WebP images to `POST /api/manual-memories` with idempotent `request_id`.
#[uniffi::export(async_runtime = "tokio")]
pub async fn upload_manual_memory(
    backend_url: String,
    bearer_token: String,
    attachments: Vec<ImageAttachment>,
    note: Option<String>,
    request_id: Option<String>,
    source_application: Option<String>,
) -> Result<ManualMemoryResult, ChronicleError> {
    let origin = normalize_backend_url(&backend_url)?;
    let token = bearer_token.trim();
    if token.is_empty() {
        return Err(ChronicleError::AuthenticationFailed {
            message: "Sign in before saving a memory".into(),
        });
    }
    if attachments.is_empty() || attachments.len() > 8 {
        return Err(ChronicleError::InvalidState {
            message: format!(
                "Manual memory requires 1-8 images (received {})",
                attachments.len()
            ),
        });
    }

    let req_id = request_id
        .map(|s| s.trim().to_string())
        .filter(|s| s.len() >= 8)
        .unwrap_or_else(|| Uuid::new_v4().to_string());

    let mut form = Form::new().text("request_id", req_id);

    if let Some(n) = note.map(|s| s.trim().to_string()).filter(|s| !s.is_empty()) {
        form = form.text("note", n);
    }
    if let Some(src) = source_application
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
    {
        form = form.text("source_application", src);
    }

    for (idx, att) in attachments.into_iter().enumerate() {
        if att.bytes.is_empty() {
            return Err(ChronicleError::InvalidState {
                message: format!("Attachment {} is empty", idx + 1),
            });
        }
        if att.bytes.len() > 10 * 1024 * 1024 {
            return Err(ChronicleError::InvalidState {
                message: format!("Attachment {} exceeds 10 MiB limit", idx + 1),
            });
        }
        let filename = if att.filename.trim().is_empty() {
            format!("photo-{}.jpg", idx + 1)
        } else {
            att.filename
        };
        let mime = if att.mime_type.trim().is_empty() {
            "image/jpeg".to_string()
        } else {
            att.mime_type
        };
        let part = Part::bytes(att.bytes)
            .file_name(filename)
            .mime_str(&mime)
            .map_err(|e| ChronicleError::InvalidState {
                message: format!("Invalid attachment MIME type '{mime}': {e}"),
            })?;
        form = form.part("attachments", part);
    }

    let client = build_http_client(false, 60)?;
    let url = format!("{origin}/api/manual-memories");

    let resp = client
        .post(&url)
        .bearer_auth(token)
        .multipart(form)
        .send()
        .await
        .map_err(|e| ChronicleError::network(describe_transport_error(&e.to_string())))?;

    let status = resp.status();
    if status.as_u16() == 401 || status.as_u16() == 403 {
        return Err(ChronicleError::AuthenticationFailed {
            message: format!("Upload unauthorized (HTTP {})", status.as_u16()),
        });
    }
    if !status.is_success() {
        let body = resp.text().await.unwrap_or_default();
        return Err(ChronicleError::HttpStatus {
            status: status.as_u16(),
            message: if body.is_empty() {
                describe_transport_error(&format!("HTTP {}", status.as_u16()))
            } else {
                body
            },
        });
    }

    let parsed: ManualMemoryResponse = resp
        .json()
        .await
        .map_err(|e| ChronicleError::network(format!("Invalid manual memory response: {e}")))?;

    Ok(ManualMemoryResult {
        status: parsed.status.unwrap_or_else(|| "created".into()),
        memory_id: parsed.memory_id,
    })
}
