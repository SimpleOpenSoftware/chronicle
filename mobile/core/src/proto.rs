use chrono::{DateTime, Utc};
use pbjson_types::{Duration, Timestamp};
use prost::Message;
use uuid::Uuid;

use crate::error::ChronicleError;

pub mod v2 {
    include!(concat!(env!("OUT_DIR"), "/chronicle.audio.v2.rs"));
    include!(concat!(env!("OUT_DIR"), "/chronicle.audio.v2.serde.rs"));
}

pub const AUDIO_V2_SUBPROTOCOL: &str = "chronicle.audio.v2";

pub fn now_timestamp() -> Timestamp {
    timestamp_from_datetime(Utc::now())
}

pub fn timestamp_from_unix_ms(unix_ms: i64) -> Timestamp {
    let secs = unix_ms.div_euclid(1_000);
    let nanos = (unix_ms.rem_euclid(1_000) * 1_000_000) as i32;
    Timestamp {
        seconds: secs,
        nanos,
    }
}

pub fn timestamp_from_datetime(dt: DateTime<Utc>) -> Timestamp {
    Timestamp {
        seconds: dt.timestamp(),
        nanos: dt.timestamp_subsec_nanos() as i32,
    }
}

pub fn duration_from_ms(ms: u32) -> Duration {
    Duration {
        seconds: i64::from(ms / 1_000),
        nanos: ((ms % 1_000) * 1_000_000) as i32,
    }
}

pub fn opus_audio_spec(frame_duration_ms: u32, bitrate_bps: u32) -> v2::AudioSpec {
    v2::AudioSpec {
        codec: v2::AudioCodec::Opus as i32,
        sample_rate_hz: 16_000,
        channel_count: 1,
        frame_duration: Some(duration_from_ms(frame_duration_ms)),
        bitrate_bps,
    }
}

pub fn wrap_client_control(event: v2::client_control::Event) -> v2::ClientControl {
    wrap_client_control_with_id(Uuid::new_v4().to_string(), event)
}

pub fn wrap_client_control_with_id(
    event_id: String,
    event: v2::client_control::Event,
) -> v2::ClientControl {
    v2::ClientControl {
        event_id: Some(v2::EventId { value: event_id }),
        sent_at: Some(now_timestamp()),
        event: Some(event),
    }
}

pub fn encode_client_control_json(msg: &v2::ClientControl) -> Result<String, ChronicleError> {
    serde_json::to_string(msg)
        .map_err(|e| ChronicleError::protocol(format!("Failed to serialize ClientControl: {e}")))
}

/// Strict Protobuf JSON decoding against the generated canonical Audio V2 schema.
pub fn decode_server_control_json(text: &str) -> Result<v2::ServerControl, ChronicleError> {
    serde_json::from_str(text)
        .map_err(|e| ChronicleError::protocol(format!("Failed to parse ServerControl JSON: {e}")))
}

pub fn encode_media_envelope(msg: &v2::MediaEnvelope) -> Vec<u8> {
    msg.encode_to_vec()
}
