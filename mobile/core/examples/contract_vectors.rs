//! Emits live Track B WebSocket controls + Track A binary CHRN v1 frames as JSON for
//! cross-language verification against the Chronicle Python codec and segment parser.

use chronicle_mobile_core::ble_framing::CaptureSourceKind;
use chronicle_mobile_core::proto::{
    encode_client_control_json, encode_media_envelope, opus_audio_spec, timestamp_from_unix_ms,
    v2, wrap_client_control,
};
use chronicle_mobile_core::segment_sync::{
    encode_chrn_v1_segment, sha256_hex, DEFAULT_ENCODER_DELAY_SAMPLES_48KHZ,
};
use chronicle_mobile_core::spool::EpochIdentity;

fn hex_encode(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn main() {
    let identity = EpochIdentity::new(
        "omi-vector-test",
        CaptureSourceKind::Omi,
        "Omi Vector",
        20,
        32_000,
        1_796_860_800_000,
    );

    let hello = wrap_client_control(v2::client_control::Event::Hello(v2::ClientHello {
        bearer_token: "chrn_vector_token".into(),
        source_id: Some(v2::CaptureSourceId {
            value: identity.source_id.clone(),
        }),
        device_kind: v2::DeviceKind::Omi as i32,
        display_name: identity.display_name.clone(),
        supported_uplink: vec![opus_audio_spec(20, 32_000), opus_audio_spec(60, 32_000)],
        supported_downlink: Vec::new(),
    }));

    let start = wrap_client_control(v2::client_control::Event::StartCapture(v2::StartCapture {
        capture_epoch: 1,
        processing_profile: v2::ProcessingProfile::SourceNative as i32,
        data_purpose: v2::DataPurpose::NormalCapture as i32,
        delivery_class: v2::DeliveryClass::Live as i32,
        audio_spec: Some(opus_audio_spec(20, 32_000)),
        capabilities: None,
        memory_space_id: None,
        identify_live_speakers: false,
        speaker_filter: None,
        discussion_mode: false,
        transcription_engine: v2::LiveTranscriptionEngine::Configured as i32,
        stream_id: identity.stream_id.clone(),
        epoch_id: identity.encoder_epoch.clone(),
        start_sequence: 0,
        encoder_delay_samples_48khz: DEFAULT_ENCODER_DELAY_SAMPLES_48KHZ,
        deliberate: false,
    }));

    let binding = v2::CaptureBinding {
        capture_session_id: Some(v2::CaptureSessionId {
            value: "vector-session-1".into(),
        }),
        voice_session_id: None,
        capture_epoch: 1,
    };

    let media = encode_media_envelope(&v2::MediaEnvelope {
        media: Some(v2::media_envelope::Media::Capture(v2::CaptureMediaPacket {
            binding: Some(binding.clone()),
            sequence: 0,
            captured_at: Some(timestamp_from_unix_ms(1_796_860_800_000)),
            monotonic_offset_us: 0,
            delivery_class: v2::DeliveryClass::Live as i32,
            opus_payload: vec![0xb8, 0x01, 0x02, 0x03],
            device_monotonic_timestamp_us: Some(100_000),
        })),
    });

    let stop = wrap_client_control(v2::client_control::Event::StopCapture(v2::StopCapture {
        binding: Some(binding),
        reason: v2::StopReason::UserRequested as i32,
    }));

    let p1 = [0xb8u8, 0x01, 0x02];
    let p2 = [0xb8u8, 0x03, 0x04];
    let p3 = [0xb8u8, 0x05, 0x06];
    let chrn = encode_chrn_v1_segment(
        &[&p1, &p2, &p3],
        &[],
        20,
        DEFAULT_ENCODER_DELAY_SAMPLES_48KHZ,
        0,
        1_796_860_800_000_000,
        true,
    )
    .expect("valid CHRN v1 vector");

    let out = serde_json::json!({
        "hello": encode_client_control_json(&hello).unwrap(),
        "start_capture": encode_client_control_json(&start).unwrap(),
        "media_hex": hex_encode(&media),
        "stop_capture": encode_client_control_json(&stop).unwrap(),
        "chrn_v1_hex": hex_encode(&chrn),
        "chrn_v1_sha256": sha256_hex(&chrn),
    });
    println!("{}", serde_json::to_string_pretty(&out).unwrap());
}
