use serde::Deserialize;
use url::Url;

use crate::error::ChronicleError;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct PairingPayload {
    /// Normalized HTTP(S) origin (no trailing slash), e.g. `https://host.ts.net` or `http://192.168.1.10:8000`
    pub backend_url: String,
    /// Optional short-lived single-use pairing code (`chrn_pair_...`) exchanged once for a device API key
    pub pairing_code: Option<String>,
    /// Optional long-lived API key (`chrn_...`) pasted or scanned directly
    pub api_key: Option<String>,
}

#[derive(Debug, Deserialize)]
struct QrBundle {
    #[serde(alias = "backendUrl", alias = "backend_url", alias = "url")]
    backend_url: Option<String>,
    #[serde(alias = "pairingCode", alias = "pairing_code")]
    pairing_code: Option<String>,
    #[serde(alias = "apiKey", alias = "api_key", alias = "token")]
    api_key: Option<String>,
}

/// Normalize a user-entered or QR-scanned backend URL to an exact HTTP(S) origin without a trailing slash.
/// Accepts `https://...`, `http://...`, `wss://...`, `ws://...`, or bare hostnames like `chronicle.example.ts.net` (defaults to `https://`).
#[uniffi::export]
pub fn normalize_backend_url(raw: &str) -> Result<String, ChronicleError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(ChronicleError::InvalidUrl {
            message: "Backend URL cannot be empty".into(),
        });
    }

    let candidate = if trimmed.contains("://") {
        trimmed.to_string()
    } else {
        format!("https://{trimmed}")
    };

    let mut parsed = Url::parse(&candidate).map_err(|e| ChronicleError::InvalidUrl {
        message: format!("Could not parse URL '{trimmed}': {e}"),
    })?;

    match parsed.scheme() {
        "http" | "https" => {}
        "ws" => {
            parsed
                .set_scheme("http")
                .map_err(|_| ChronicleError::InvalidUrl {
                    message: "Failed to convert ws:// to http://".into(),
                })?;
        }
        "wss" => {
            parsed
                .set_scheme("https")
                .map_err(|_| ChronicleError::InvalidUrl {
                    message: "Failed to convert wss:// to https://".into(),
                })?;
        }
        other => {
            return Err(ChronicleError::InvalidUrl {
                message: format!("Unsupported URL scheme '{other}'"),
            });
        }
    }

    if parsed.host_str().is_none() {
        return Err(ChronicleError::InvalidUrl {
            message: "Backend URL must include a hostname".into(),
        });
    }

    let scheme = parsed.scheme();
    let host = parsed.host_str().unwrap();
    let origin = match parsed.port() {
        Some(port) => format!("{scheme}://{host}:{port}"),
        None => format!("{scheme}://{host}"),
    };
    Ok(origin)
}

/// Derive the `/ws/audio` WebSocket URL from a normalized or raw backend URL.
#[uniffi::export]
pub fn derive_audio_ws_url(backend_url: &str) -> Result<String, ChronicleError> {
    let origin = normalize_backend_url(backend_url)?;
    let ws_origin = if let Some(rest) = origin.strip_prefix("https://") {
        format!("wss://{rest}")
    } else if let Some(rest) = origin.strip_prefix("http://") {
        format!("ws://{rest}")
    } else {
        return Err(ChronicleError::InvalidUrl {
            message: format!("Unexpected scheme in '{origin}'"),
        });
    };
    Ok(format!("{ws_origin}/ws/audio"))
}

/// Parse a Chronicle QR code or pasted pairing payload.
/// Supports:
/// 1. 1-scan API-key JSON bundle: `{"backendUrl": "https://...", "apiKey": "chrn_..."}`
/// 2. Existing WebUI Connect App JSON bundle: `{"backendUrl": "https://...", "serviceManagerUrl": "..."}`
/// 3. Bare URL: `https://...` or `host.ts.net`
#[uniffi::export]
pub fn parse_pairing_payload(raw: &str) -> Result<PairingPayload, ChronicleError> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err(ChronicleError::InvalidPairingPayload {
            message: "Empty QR payload".into(),
        });
    }

    if trimmed.starts_with('{') {
        let bundle: QrBundle = serde_json::from_str(trimmed).map_err(|e| {
            ChronicleError::InvalidPairingPayload {
                message: format!("Invalid JSON pairing payload: {e}"),
            }
        })?;
        let url_raw = bundle
            .backend_url
            .ok_or_else(|| ChronicleError::InvalidPairingPayload {
                message: "Pairing JSON is missing backendUrl".into(),
            })?;
        let backend_url = normalize_backend_url(&url_raw)?;
        let pairing_code = bundle
            .pairing_code
            .map(|c| c.trim().to_string())
            .filter(|c| !c.is_empty());
        let api_key = bundle
            .api_key
            .map(|k| k.trim().to_string())
            .filter(|k| !k.is_empty());
        return Ok(PairingPayload {
            backend_url,
            pairing_code,
            api_key,
        });
    }

    let backend_url = normalize_backend_url(trimmed)?;
    Ok(PairingPayload {
        backend_url,
        pairing_code: None,
        api_key: None,
    })
}

/// Returns true if the bearer token looks like a long-lived Chronicle API key (`chrn_...`).
#[uniffi::export]
pub fn is_api_key(token: &str) -> bool {
    token.trim().starts_with("chrn_")
}
