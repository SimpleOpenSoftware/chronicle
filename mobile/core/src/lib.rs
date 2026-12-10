uniffi::setup_scaffolding!();

pub mod api;
pub mod audio_session;
pub mod ble_framing;
pub mod error;
pub mod logs;
pub mod pairing;
pub mod proto;
pub mod segment_sync;
pub mod spool;

pub use api::{
    check_health, describe_transport_error, exchange_pairing_code, login_with_password,
    upload_manual_memory, verify_auth, BackendHealthState, HealthStatus, ImageAttachment,
    ManualMemoryResult, PairingExchangeResult, ServiceHealthItem, UserProfile,
};
pub use audio_session::{
    AudioRelaySession, AudioSessionListener, LiveTranscript, ReconnectPolicy, RelayConfig,
    RelayInputMode, RelayState, RelayStats, RelayStopReason,
};
pub use ble_framing::{
    ble_constants, classify_wearable_kind, is_supported_wearable_advertisement,
    validate_wearable_codec_id, BleConstants, CaptureSourceKind,
};
pub use error::ChronicleError;
pub use logs::{
    append_app_log, clear_app_logs, get_log_summary, init_app_log, read_recent_logs,
    upload_diagnostic_logs, LogSummary, LogUploadResult, MAX_LOG_BYTES, MAX_LOG_LINES,
};
pub use pairing::{
    derive_audio_ws_url, is_api_key, normalize_backend_url, parse_pairing_payload, PairingPayload,
};
pub use spool::{
    clear_unsent_audio, get_unsent_audio_summary, sync_unsent_audio, SyncAudioResult, SyncProgress,
    SyncProgressListener, UnsentAudioSummary, MAX_SPOOL_BYTES,
};

#[cfg(test)]
mod resilience_tests;

#[cfg(test)]
mod tests {
    use super::audio_session::{
        allowed_max_attempts, build_sample_client_hello_json, build_sample_media_envelope_bytes,
        build_sample_start_capture_json, busy_backoff_secs, classify_chronicle_error,
        classify_http_status, classify_protocol_error_code, classify_ws_connect_error,
        reconnect_backoff_secs, should_retry, FailureKind, MonotonicClockTracker, ReconnectPolicy,
    };
    use super::error::ChronicleError;
    use super::ble_framing::{
        classify_wearable_kind, is_supported_wearable_advertisement, opus_packet_duration_ms,
        parse_opus_toc, repack_two_single_frames, validate_wearable_codec_id, BleAudioFramer,
        CaptureSourceKind, WEARABLE_SERVICE_UUID,
    };
    use super::pairing::{
        derive_audio_ws_url, is_api_key, normalize_backend_url, parse_pairing_payload,
    };

    #[test]
    fn pairing_parses_all_supported_qr_and_manual_formats() {
        // 1. 1-scan temporary pairing-code bundle
        let temp_pair = parse_pairing_payload(
            r#"{"backendUrl":"https://chronicle.example.ts.net/","pairingCode":"chrn_pair_xyz987"}"#,
        )
        .unwrap();
        assert_eq!(temp_pair.backend_url, "https://chronicle.example.ts.net");
        assert_eq!(temp_pair.pairing_code.as_deref(), Some("chrn_pair_xyz987"));
        assert_eq!(temp_pair.api_key, None);

        // 2. Direct API-key bundle
        let one_scan = parse_pairing_payload(
            r#"{"backendUrl":"https://host.example.ts.net/","apiKey":"chrn_abc_secret123"}"#,
        )
        .unwrap();
        assert_eq!(one_scan.backend_url, "https://host.example.ts.net");
        assert_eq!(one_scan.pairing_code, None);
        assert_eq!(one_scan.api_key.as_deref(), Some("chrn_abc_secret123"));
        assert!(is_api_key(one_scan.api_key.as_deref().unwrap()));

        // 2. Existing WebUI Connect App JSON bundle (with serviceManagerUrl ignored)
        let webui = parse_pairing_payload(
            r#"{"backendUrl":"https://host.ts.net:8443/api","serviceManagerUrl":"http://host.ts.net:8775"}"#,
        )
        .unwrap();
        assert_eq!(webui.backend_url, "https://host.ts.net:8443");
        assert_eq!(webui.api_key, None);

        // 3. Bare hostname / manual entry
        let bare = parse_pairing_payload("chronicle.example.ts.net").unwrap();
        assert_eq!(bare.backend_url, "https://chronicle.example.ts.net");
        assert_eq!(
            derive_audio_ws_url(&bare.backend_url).unwrap(),
            "wss://chronicle.example.ts.net/ws/audio"
        );

        // 4. Local HTTP with port
        assert_eq!(
            normalize_backend_url("http://192.168.1.50:8000/").unwrap(),
            "http://192.168.1.50:8000"
        );
        assert_eq!(
            derive_audio_ws_url("http://192.168.1.50:8000").unwrap(),
            "ws://192.168.1.50:8000/ws/audio"
        );
    }

    #[test]
    fn wearable_discovery_and_codec_validation_support_omi_3_0_15_and_neo_1() {
        assert!(is_supported_wearable_advertisement(
            Some("Omi".into()),
            vec![]
        ));
        assert!(is_supported_wearable_advertisement(
            Some("Neo 1".into()),
            vec![]
        ));
        assert!(is_supported_wearable_advertisement(
            None,
            vec![WEARABLE_SERVICE_UUID.to_uppercase()]
        ));
        assert!(!is_supported_wearable_advertisement(
            Some("AirPods".into()),
            vec!["0000180d-0000-1000-8000-00805f9b34fb".into()]
        ));

        assert_eq!(
            classify_wearable_kind(Some("Neo 1".into()), Some("NeoSapien".into()), true),
            CaptureSourceKind::Neo
        );
        assert_eq!(
            classify_wearable_kind(Some("Omi".into()), Some("Based Hardware".into()), false),
            CaptureSourceKind::Omi
        );

        // Neo 1 = codec 20, Omi 3.0.15 = codec 21
        assert!(validate_wearable_codec_id(20).is_ok());
        assert!(validate_wearable_codec_id(21).is_ok());
        assert!(validate_wearable_codec_id(1).is_err());

        let c = super::ble_constants();
        assert_eq!(c.omi_settings_service_uuid, "19b10010-e8f2-537e-4f6c-d104768a1214");
        assert_eq!(c.omi_led_dim_ratio_char_uuid, "19b10011-e8f2-537e-4f6c-d104768a1214");
        assert_eq!(c.omi_mic_gain_char_uuid, "19b10012-e8f2-537e-4f6c-d104768a1214");
        assert_eq!(c.omi_charging_status_char_uuid, "19b10013-e8f2-537e-4f6c-d104768a1214");
        assert_eq!(c.omi_features_char_uuid, "19b10021-e8f2-537e-4f6c-d104768a1214");
        assert_eq!(c.omi_haptic_char_uuid, "cab1ab96-2ea5-4f4d-bb56-874b72cfc984");
        assert_eq!(c.neo_settings_service_uuid, "6553aac8-99fa-405d-9e90-e9fa061d873e");
        assert_eq!(c.neo_watchdog_toggle_char_uuid, "6553aacb-99fa-405d-9e90-e9fa061d873e");
        assert_eq!(c.neo_watchdog_heartbeat_char_uuid, "6553aaca-99fa-405d-9e90-e9fa061d873e");
        assert_eq!(c.neo_imu_status_char_uuid, "6553aac0-99fa-405d-9e90-e9fa061d873e");
        assert_eq!(c.neo_system_reset_char_uuid, "6553aac9-99fa-405d-9e90-e9fa061d873e");
        assert_eq!(c.nus_tx_char_uuid, "6e400003-b5a3-f393-e0a9-e50e24dcca9e");
    }

    #[test]
    fn opus_toc_detection_matches_real_neo_and_omi_hardware() {
        // Neo 1 (0.5.7+6): toc=0xb0 -> CELT WB 10 ms mono code=0
        let neo_toc = parse_opus_toc(0xb0);
        assert_eq!(neo_toc.frame_duration_us, 10_000);
        assert_eq!(neo_toc.frame_code, 0);
        assert!(!neo_toc.stereo);
        assert_eq!(opus_packet_duration_ms(&[0xb0, 1, 2, 3]), Some(10));

        // Omi (3.0.15): toc=0xb8 -> CELT WB 20 ms mono code=0
        let omi_toc = parse_opus_toc(0xb8);
        assert_eq!(omi_toc.frame_duration_us, 20_000);
        assert_eq!(omi_toc.frame_code, 0);
        assert!(!omi_toc.stereo);
        assert_eq!(opus_packet_duration_ms(&[0xb8, 1, 2, 3]), Some(20));

        // Older Omi: toc=0x58 (config=11) -> SILK WB 60 ms mono code=0
        let old_omi_toc = parse_opus_toc(0x58);
        assert_eq!(old_omi_toc.frame_duration_us, 60_000);
        assert_eq!(opus_packet_duration_ms(&[0x58, 1, 2, 3]), Some(60));
    }

    #[test]
    fn neo_10ms_frames_repack_to_canonical_20ms_and_handle_gaps() {
        // Different sizes -> RFC 6716 code=2
        let f1 = vec![0xb0, 0x11, 0x22, 0x33]; // 3-byte body
        let f2 = vec![0xb0, 0xaa, 0xbb, 0xcc, 0xdd]; // 4-byte body
        let repacked = repack_two_single_frames(&f1, &f2).unwrap();
        assert_eq!(repacked[0], 0xb2); // code=2
        assert_eq!(repacked[1], 3); // length of body1
        assert_eq!(&repacked[2..5], &[0x11, 0x22, 0x33]);
        assert_eq!(&repacked[5..9], &[0xaa, 0xbb, 0xcc, 0xdd]);
        assert_eq!(opus_packet_duration_ms(&repacked), Some(20));

        // Equal sizes -> RFC 6716 code=1
        let f3 = vec![0xb0, 0x01, 0x02, 0x03];
        let repacked_eq = repack_two_single_frames(&f1, &f3).unwrap();
        assert_eq!(repacked_eq[0], 0xb1); // code=1
        assert_eq!(&repacked_eq[1..], &[0x11, 0x22, 0x33, 0x01, 0x02, 0x03]);
        assert_eq!(opus_packet_duration_ms(&repacked_eq), Some(20));

        // End-to-end BleAudioFramer with Neo 1 BLE 3-byte header + sequence gap
        let mut framer = BleAudioFramer::new();
        let mk = |seq: u16, frag: u8, payload: &[u8]| {
            let mut v = vec![(seq & 0xff) as u8, (seq >> 8) as u8, frag];
            v.extend_from_slice(payload);
            v
        };

        // Packet 0 arrives (buffered until packet 1's frag=0 flushes it)
        assert!(framer
            .push_notification(&mk(10, 0, &f1), 100_000, 1_700_000_000_000)
            .unwrap()
            .is_none());
        // Packet 1 arrives -> flushes pkt 10 (buffered as first 10ms half)
        assert!(framer
            .push_notification(&mk(11, 0, &f2), 110_000, 1_700_000_000_010)
            .unwrap()
            .is_none());
        // Packet 15 arrives (gap!) -> flushes pkt 11 -> pairs 10+11 into 20ms!
        let out = framer
            .push_notification(&mk(15, 0, &f3), 150_000, 1_700_000_000_050)
            .unwrap()
            .expect("should emit 20ms repacked packet for seq 10+11");
        assert_eq!(out.frame_duration_ms, 20);
        assert_eq!(out.device_monotonic_us, 100_000);
        assert_eq!(out.opus_payload, repacked);

        // Packet 17 arrives (gap after 15) -> flushes 15 (stored as orphan half)
        assert!(framer
            .push_notification(&mk(17, 0, &f1), 170_000, 1_700_000_000_070)
            .unwrap()
            .is_none());
        // Flush pkt 17 -> seq 17 != 15+1 so 15 is dropped as orphan, 17 becomes new pending half
        assert!(framer.flush().unwrap().is_none());
        assert_eq!(framer.dropped_orphan_10ms, 1);
    }

    #[test]
    fn omi_20ms_with_ble_fragmentation_reassembles_cleanly() {
        let mut framer = BleAudioFramer::new();
        let mut p0_frag0 = vec![1, 0, 0, 0xb8, 0x10, 0x20];
        let p0_frag1 = vec![1, 0, 1, 0x30, 0x40];
        let p1_frag0 = vec![2, 0, 0, 0xb8, 0x50, 0x60];

        assert!(framer.push_notification(&p0_frag0, 1_000, 1_700_000_000_000).unwrap().is_none());
        assert!(framer.push_notification(&p0_frag1, 1_500, 1_700_000_000_001).unwrap().is_none());
        let out = framer
            .push_notification(&p1_frag0, 21_000, 1_700_000_000_020)
            .unwrap()
            .expect("fragmented 20ms Omi packet should emit cleanly");
        assert_eq!(out.frame_duration_ms, 20);
        assert_eq!(out.device_monotonic_us, 1_000);
        assert_eq!(out.opus_payload, vec![0xb8, 0x10, 0x20, 0x30, 0x40]);
        p0_frag0.clear();
    }

    #[test]
    fn monotonic_clock_starts_at_zero_and_strictly_increases() {
        let mut clock = MonotonicClockTracker::default();
        assert_eq!(clock.next_offset_us(500_000, 20_000), 0);
        assert_eq!(clock.next_offset_us(520_000, 20_000), 20_000);
        // Hardware jitter repeating same timestamp still advances strictly
        assert_eq!(clock.next_offset_us(520_000, 20_000), 40_000);
        assert_eq!(clock.next_offset_us(560_000, 20_000), 60_000);
    }

    #[test]
    fn audio_v2_lean_live_controls_and_chrn_v1_golden_vector() {
        use super::proto::{decode_server_control_json, v2};
        use super::segment_sync::{
            covered_packet_count, encode_chrn_v1_segment, plan_aligned_segments, sha256_hex,
            uncovered_packet_ranges, CHRN_HEADER_BYTES,
        };
        use super::spool::EpochIdentity;

        let hello_json =
            build_sample_client_hello_json("chrn_test_123", "ios-test", CaptureSourceKind::IosPhone, "iPhone")
                .unwrap();
        assert!(hello_json.contains("DEVICE_KIND_IOS_PHONE"));
        assert!(hello_json.contains("chrn_test_123"));

        let id = EpochIdentity::new("omi-1", CaptureSourceKind::Omi, "Omi", 20, 32_000, 1_796_860_800_000);
        let start_json = build_sample_start_capture_json(&id).unwrap();
        assert!(start_json.contains("startCapture"));
        assert!(start_json.contains("PROCESSING_PROFILE_SOURCE_NATIVE"));
        assert!(start_json.contains("DELIVERY_CLASS_LIVE"));
        assert!(start_json.contains(&id.stream_id));
        assert!(start_json.contains(&id.encoder_epoch));
        assert!(start_json.contains("0.02"));

        let media = build_sample_media_envelope_bytes("sess-1", 0, vec![0xb8, 1, 2, 3]);
        assert!(!media.is_empty());

        // Strict decode of ServerControl carrying CaptureChunkCommitted (field 25)
        let ack_json = r#"{
            "eventId": { "value": "srv-evt-1" },
            "captureChunkCommitted": {
                "binding": { "captureSessionId": { "value": "sess-1" }, "captureEpoch": "1" },
                "streamId": "stream-a",
                "epochId": "epoch-a",
                "seqStart": "0",
                "seqEnd": "500",
                "chunkId": "chunk-1",
                "contentSha256": "abcd"
            }
        }"#;
        let parsed = decode_server_control_json(ack_json).unwrap();
        match parsed.event {
            Some(v2::server_control::Event::CaptureChunkCommitted(ack)) => {
                assert_eq!(ack.stream_id, "stream-a");
                assert_eq!(ack.epoch_id, "epoch-a");
                assert_eq!(ack.seq_start, 0);
                assert_eq!(ack.seq_end, 500);
                assert_eq!(ack.chunk_id, "chunk-1");
            }
            other => panic!("Expected CaptureChunkCommitted, got {other:?}"),
        }

        // Unknown fields MUST still be strictly rejected
        let bad_json = r#"{
            "eventId": { "value": "srv-evt-2" },
            "totallyUnknownField": true
        }"#;
        assert!(decode_server_control_json(bad_json).is_err());

        // Exact golden 32-byte CHRN v1 header vector from Chronicle Track A spec:
        // 3 x 20ms packets, encoder_delay=312, is_final_segment=true, end_trim=0,
        // start_captured_at_us=1796860800000000 (2026-12-10T00:00:00Z), context_packet_count=0
        let p1 = [0xb8u8, 0x01, 0x02];
        let p2 = [0xb8u8, 0x03, 0x04];
        let p3 = [0xb8u8, 0x05, 0x06];
        let frame = encode_chrn_v1_segment(
            &[&p1, &p2, &p3],
            &[],
            20,
            312,
            0,
            1_796_860_800_000_000,
            true,
        )
        .unwrap();
        let header_hex: String = frame[..CHRN_HEADER_BYTES]
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect();
        assert_eq!(
            header_hex,
            "4348524e01011400380100000000000000e0b1413c6206000000000003000000"
        );
        assert_eq!(frame.len(), 32 + 3 * (2 + 3));
        assert_eq!(sha256_hex(&frame).len(), 64);

        // Reject OggS-wrapped payload
        assert!(encode_chrn_v1_segment(&[b"OggS1234"], &[], 20, 312, 0, 1_796_860_800_000_000, false).is_err());

        // Coverage range math + chunk-aligned segment planner
        assert_eq!(covered_packet_count(&[[0, 500], [1000, 1500]], 2000), 1000);
        assert_eq!(
            uncovered_packet_ranges(&[[0, 500], [1000, 1500]], 2000),
            vec![(500, 1000), (1500, 2000)]
        );
        let lengths = vec![100usize; 9000];
        let planned = plan_aligned_segments(&[(0, 9000)], &lengths, 500);
        assert_eq!(planned, vec![(0, 4000), (4000, 8000), (8000, 9000)]);
    }

    #[test]
    fn reconnect_backoff_follows_capped_exponential_schedule() {
        let sequence: Vec<u32> = (1..=7).map(reconnect_backoff_secs).collect();
        assert_eq!(sequence, vec![1, 2, 4, 8, 15, 30, 30]);
        assert_eq!(reconnect_backoff_secs(0), 1);
        assert_eq!(reconnect_backoff_secs(100), 30);
    }

    #[test]
    fn reconnect_policy_retry_limits_match_contract() {
        // Off: never retry
        assert_eq!(allowed_max_attempts(ReconnectPolicy::Off), Some(0));
        assert!(!should_retry(ReconnectPolicy::Off, 1));
        assert!(!should_retry(ReconnectPolicy::Off, 5));

        // MaxAttempts { count: 5 }: attempts 1..=5 allowed, 6+ rejected
        let max5 = ReconnectPolicy::MaxAttempts { count: 5 };
        assert_eq!(allowed_max_attempts(max5), Some(5));
        for attempt in 1..=5 {
            assert!(should_retry(max5, attempt));
        }
        assert!(!should_retry(max5, 6));
        assert!(!should_retry(max5, 10));

        // MaxAttempts { count: 0 }: behaves like no retries
        let max0 = ReconnectPolicy::MaxAttempts { count: 0 };
        assert_eq!(allowed_max_attempts(max0), Some(0));
        assert!(!should_retry(max0, 1));

        // UntilStopped: unlimited retries
        assert_eq!(allowed_max_attempts(ReconnectPolicy::UntilStopped), None);
        assert!(should_retry(ReconnectPolicy::UntilStopped, 1));
        assert!(should_retry(ReconnectPolicy::UntilStopped, 1000));
    }

    #[test]
    fn failure_classification_separates_permanent_auth_from_transient_network() {
        use tokio_tungstenite::tungstenite::http::Response;
        use tokio_tungstenite::tungstenite::Error as WsError;

        let http_err = |status: u16| {
            WsError::Http(
                Response::builder()
                    .status(status)
                    .body(None)
                    .expect("valid HTTP response"),
            )
        };

        // HTTP 401 and 403 are permanent auth failures
        assert_eq!(classify_http_status(401), FailureKind::PermanentAuth);
        assert_eq!(classify_http_status(403), FailureKind::PermanentAuth);
        assert_eq!(
            classify_ws_connect_error(&http_err(401)),
            FailureKind::PermanentAuth
        );
        assert_eq!(
            classify_ws_connect_error(&http_err(403)),
            FailureKind::PermanentAuth
        );
        assert!(FailureKind::PermanentAuth.requires_reauth());
        assert!(!FailureKind::PermanentConfig.requires_reauth());

        // HTTP 5xx (e.g. backend restart behind reverse proxy) are transient
        for status in [500, 502, 503, 504] {
            assert_eq!(classify_http_status(status), FailureKind::TransientTransport);
            assert_eq!(
                classify_ws_connect_error(&http_err(status)),
                FailureKind::TransientTransport
            );
        }

        // EOF, timeout, connection refused, and closed WS are transient
        let eof = WsError::Io(std::io::Error::new(
            std::io::ErrorKind::UnexpectedEof,
            "unexpected eof",
        ));
        let timeout = WsError::Io(std::io::Error::new(
            std::io::ErrorKind::TimedOut,
            "timed out",
        ));
        let refused = WsError::Io(std::io::Error::new(
            std::io::ErrorKind::ConnectionRefused,
            "connection refused",
        ));
        assert_eq!(classify_ws_connect_error(&eof), FailureKind::TransientTransport);
        assert_eq!(classify_ws_connect_error(&timeout), FailureKind::TransientTransport);
        assert_eq!(classify_ws_connect_error(&refused), FailureKind::TransientTransport);
        assert_eq!(
            classify_ws_connect_error(&WsError::ConnectionClosed),
            FailureKind::TransientTransport
        );

        // Strict typed error classification: non-auth messages containing "expired" stay transient!
        assert_eq!(
            classify_chronicle_error(&ChronicleError::AuthenticationFailed {
                message: "bad token".into(),
            }),
            FailureKind::PermanentAuth
        );
        assert_eq!(
            classify_chronicle_error(&ChronicleError::protocol("lease expired on server")),
            FailureKind::TransientTransport
        );
        assert_eq!(
            classify_protocol_error_code(super::proto::v2::ProtocolErrorCode::SystemBusy as i32),
            FailureKind::TransientBusy
        );
        assert_eq!(
            classify_protocol_error_code(
                super::proto::v2::ProtocolErrorCode::AuthenticationFailed as i32
            ),
            FailureKind::PermanentAuth
        );
        assert_eq!(
            classify_protocol_error_code(
                super::proto::v2::ProtocolErrorCode::StaleBinding as i32
            ),
            FailureKind::TransientTransport
        );
        assert_eq!(
            classify_chronicle_error(&ChronicleError::network("Timed out waiting for CaptureStarted")),
            FailureKind::TransientTransport
        );
        assert_eq!(busy_backoff_secs(1), 2);
        assert_eq!(busy_backoff_secs(5), 30);
    }

    #[test]
    fn describe_transport_error_translates_proxy_auth_and_network_errors() {
        use super::api::describe_transport_error;

        assert_eq!(
            describe_transport_error("WebSocket connection failed: HTTP error: 502 Bad Gateway"),
            "Server is restarting or offline (502)"
        );
        assert_eq!(
            describe_transport_error("Bad Gateway from reverse proxy"),
            "Server is restarting or offline (502)"
        );
        assert_eq!(
            describe_transport_error("HTTP 503 Service Unavailable"),
            "Server is starting up or unavailable (503)"
        );
        assert_eq!(
            describe_transport_error("HTTP 504 Gateway Timeout"),
            "Server timed out behind proxy (504)"
        );
        assert_eq!(
            describe_transport_error("HTTP 401 Unauthorized"),
            "Session expired — re-pair in Settings"
        );
        assert_eq!(
            describe_transport_error("Server rejected hello: 403 forbidden"),
            "Session expired — re-pair in Settings"
        );
        assert_eq!(
            describe_transport_error("operation timed out after 15s"),
            "Server timed out — check Tailscale or network"
        );
        assert_eq!(
            describe_transport_error(
                "error sending request for url (https://chronicle.example.ts.net/health): dns error: failed to lookup address information"
            ),
            "Can't reach server — check Tailscale or network"
        );
        assert_eq!(
            describe_transport_error("WebSocket connection failed: IO error: Connection refused"),
            "Can't reach server — check Tailscale or network"
        );
        assert_eq!(
            describe_transport_error("Connection reset by peer"),
            "Can't reach server — check Tailscale or network"
        );
        // Cleaned fallback strips noisy prefixes & secrets
        let fallback = describe_transport_error(
            "Network error: WebSocket error: unexpected frame with chrn_secret123",
        );
        assert!(!fallback.contains("Network error:"));
        assert!(!fallback.contains("chrn_secret123"));
        assert!(fallback.contains("[REDACTED_KEY]"));
    }

    #[test]
    fn parse_health_json_handles_online_degraded_and_critical_down() {
        use super::api::{parse_health_json, BackendHealthState};

        // 1. All healthy
        let online_json = r#"{
            "status": "healthy",
            "version": "v1.4.2",
            "critical_services_healthy": true,
            "overall_healthy": true,
            "services": {
                "llm": { "healthy": true, "critical": false, "status": "✅ Connected" },
                "mongodb": { "healthy": true, "critical": true, "status": "✅ Connected" },
                "redis": { "healthy": true, "critical": true, "status": "✅ Connected" },
                "workers": { "healthy": true, "critical": true, "status": "✅ 4 workers" },
                "speech_to_text": { "healthy": true, "critical": false, "status": "✅ Deepgram" },
                "memory_service": { "healthy": true, "critical": false, "status": "✅ Vault ready" }
            }
        }"#;
        let online = parse_health_json(200, online_json);
        assert_eq!(online.state, BackendHealthState::Online);
        assert!(online.reachable);
        assert_eq!(online.status_code, Some(200));
        assert_eq!(online.headline, "Connected");
        assert_eq!(online.detail, "All services healthy");
        assert_eq!(online.version.as_deref(), Some("v1.4.2"));
        assert_eq!(online.services.len(), 6);
        // Critical services must be ordered first
        let names: Vec<&str> = online.services.iter().map(|s| s.name.as_str()).collect();
        assert_eq!(
            names,
            vec!["Database", "Queue", "Workers", "Transcription", "LLM", "Memory"]
        );
        assert!(online.services[0].critical);
        assert!(online.services[1].critical);
        assert!(online.services[2].critical);
        assert!(!online.services[3].critical);
        assert_eq!(online.services[0].detail, "Connected");

        // 2. Degraded (optional service down, audio still ready)
        let degraded_json = r#"{
            "status": "degraded",
            "version": "v1.4.2",
            "critical_services_healthy": true,
            "overall_healthy": false,
            "services": {
                "mongodb": { "healthy": true, "critical": true, "status": "✅ Connected" },
                "speech_to_text_streaming": { "healthy": true, "critical": false, "status": "✅ Parakeet" },
                "llm": { "healthy": false, "critical": false, "status": "⚠️ Timeout" },
                "memory_service": { "healthy": true, "critical": false, "status": "✅ Ready" }
            }
        }"#;
        let degraded = parse_health_json(200, degraded_json);
        assert_eq!(degraded.state, BackendHealthState::Degraded);
        assert!(degraded.reachable);
        assert_eq!(degraded.headline, "Connected");
        assert!(degraded.detail.contains("Audio ready"));
        assert!(degraded.detail.contains("LLM"));
        assert!(degraded.services.iter().any(|s| s.name == "Transcription"));

        // 3. Critical service down
        let critical_json = r#"{
            "status": "critical",
            "critical_services_healthy": false,
            "overall_healthy": false,
            "message": "Critical services unavailable",
            "services": {
                "mongodb": { "healthy": false, "critical": true, "status": "❌ Connection Timeout (5s)" },
                "redis": { "healthy": true, "critical": true, "status": "✅ Connected" }
            }
        }"#;
        let critical = parse_health_json(200, critical_json);
        assert_eq!(critical.state, BackendHealthState::CriticalDown);
        assert!(!critical.reachable);
        assert_eq!(critical.headline, "Server degraded");
        assert!(critical.detail.contains("Database"));
    }

    #[test]
    fn canonical_spool_round_trip_release_orphan_recovery_and_eviction() {
        use super::ble_framing::CanonicalOpusPacket;
        use super::spool::{
            clear_unsent_audio, enforce_spool_cap, get_unsent_audio_summary, read_clip_file,
            CanonicalSpoolWriter, EpochIdentity,
        };

        let tmp = std::env::temp_dir().join(format!(
            "chronicle-spool-test-{}",
            uuid::Uuid::new_v4()
        ));
        std::fs::create_dir_all(&tmp).unwrap();

        // 1. Write + finalize_for_recovery + read back round trip (CHRN2)
        let id1 = EpochIdentity::new(
            "neo-test-1",
            CaptureSourceKind::Neo,
            "Neo 1",
            20,
            32_000,
            1_700_000_001_000,
        );
        assert_eq!(id1.stream_id.len(), 32);
        assert_eq!(id1.encoder_epoch.len(), 32);

        let mut writer = CanonicalSpoolWriter::create(&tmp, id1.clone()).unwrap();
        for i in 0..50u64 {
            let seq = writer
                .append_packet(&CanonicalOpusPacket {
                    frame_duration_ms: 20,
                    opus_payload: vec![0xb8, (i & 0xff) as u8, 0xaa, 0xbb],
                    device_monotonic_us: 100_000 + i * 20_000,
                    captured_at_unix_ms: 1_700_000_001_000 + (i as i64) * 20,
                })
                .unwrap();
            assert_eq!(seq, i);
        }
        // Active `.part` file must NOT appear as an unsent clip while live
        assert_eq!(
            get_unsent_audio_summary(tmp.to_string_lossy().to_string()).clip_count,
            0
        );

        let clip_path = writer
            .finalize_for_recovery()
            .unwrap()
            .expect("retained clip");
        assert_eq!(clip_path.extension().and_then(|e| e.to_str()), Some("chrn2"));

        let read_back = read_clip_file(&clip_path).unwrap().expect("readable clip");
        assert_eq!(read_back.identity, id1);
        assert_eq!(read_back.packets.len(), 50);
        assert_eq!(read_back.packets[0].captured_at_unix_ms, 1_700_000_001_000);
        assert_eq!(read_back.packets[0].device_monotonic_us, 100_000);
        assert_eq!(read_back.packets[0].opus_payload, vec![0xb8, 0, 0xaa, 0xbb]);
        assert_eq!(read_back.packets[49].captured_at_unix_ms, 1_700_000_001_980);

        let summary = get_unsent_audio_summary(tmp.to_string_lossy().to_string());
        assert_eq!(summary.clip_count, 1);
        assert_eq!(summary.total_duration_secs, 1);
        assert!(summary.total_bytes > 0);

        // 2. Confirmed-durable clip is cleanly deleted from disk
        let id_confirmed = EpochIdentity::new(
            "neo-test-1",
            CaptureSourceKind::Neo,
            "Neo 1",
            20,
            32_000,
            1_700_000_001_500,
        );
        let mut confirmed_writer = CanonicalSpoolWriter::create(&tmp, id_confirmed).unwrap();
        confirmed_writer
            .append_packet(&CanonicalOpusPacket {
                frame_duration_ms: 20,
                opus_payload: vec![0xb8, 1, 2, 3],
                device_monotonic_us: 150_000,
                captured_at_unix_ms: 1_700_000_001_500,
            })
            .unwrap();
        confirmed_writer.discard_confirmed();
        assert_eq!(
            get_unsent_audio_summary(tmp.to_string_lossy().to_string()).clip_count,
            1
        );

        // 3. Orphaned .part file (dropped without finalize/discard, e.g. crash) is recovered on summary
        let id2 = EpochIdentity::new(
            "neo-test-1",
            CaptureSourceKind::Neo,
            "Neo 1",
            20,
            32_000,
            1_700_000_002_000,
        );
        {
            let mut orphan_writer = CanonicalSpoolWriter::create(&tmp, id2).unwrap();
            for i in 0..50u64 {
                orphan_writer
                    .append_packet(&CanonicalOpusPacket {
                        frame_duration_ms: 20,
                        opus_payload: vec![0xb8, 0x22, 0x33, 0x44],
                        device_monotonic_us: 200_000 + i * 20_000,
                        captured_at_unix_ms: 1_700_000_002_000 + (i as i64) * 20,
                    })
                    .unwrap();
            }
        }
        let summary2 = get_unsent_audio_summary(tmp.to_string_lossy().to_string());
        assert_eq!(summary2.clip_count, 2);
        assert_eq!(summary2.total_duration_secs, 2);

        // 4. Third clip + enforce small byte cap evicts oldest clip(s) first
        let id3 = EpochIdentity::new(
            "neo-test-1",
            CaptureSourceKind::Neo,
            "Neo 1",
            20,
            32_000,
            1_700_000_003_000,
        );
        let mut writer3 = CanonicalSpoolWriter::create(&tmp, id3).unwrap();
        for i in 0..50u64 {
            writer3
                .append_packet(&CanonicalOpusPacket {
                    frame_duration_ms: 20,
                    opus_payload: vec![0xb8, 0x99, 0x88, 0x77],
                    device_monotonic_us: 300_000 + i * 20_000,
                    captured_at_unix_ms: 1_700_000_003_000 + (i as i64) * 20,
                })
                .unwrap();
        }
        let newest_path = writer3.finalize_for_recovery().unwrap().expect("third clip");
        let newest_bytes = std::fs::metadata(&newest_path).unwrap().len();

        let evicted = enforce_spool_cap(&tmp, newest_bytes + 64);
        assert_eq!(evicted, 2);
        assert!(!clip_path.exists());
        assert!(newest_path.exists());

        let cleared = clear_unsent_audio(tmp.to_string_lossy().to_string()).unwrap();
        assert_eq!(cleared, 1);
        assert_eq!(
            get_unsent_audio_summary(tmp.to_string_lossy().to_string()).clip_count,
            0
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn bounded_log_store_redacts_secrets_and_trims_to_cap() {
        use super::logs::{redact_secrets, LogStore};

        // 1. Secret redaction
        let redacted = redact_secrets(
            "Auth header Bearer eyJhbGciOiJIUzI1NiJ9.payload.sig and apiKey=chrn_live_9876543210",
        );
        assert!(!redacted.contains("eyJhbGciOiJIUzI1NiJ9"));
        assert!(!redacted.contains("chrn_live_9876543210"));
        assert!(redacted.contains("Bearer [REDACTED]"));
        assert!(redacted.contains("[REDACTED_KEY]"));

        // 2. Bounded append, persistence, and size-cap trimming
        let tmp = std::env::temp_dir().join(format!(
            "chronicle-logs-test-{}",
            uuid::Uuid::new_v4()
        ));
        std::fs::create_dir_all(&tmp).unwrap();

        let cap_bytes: u64 = 1024;
        let mut store = LogStore::new_with_dir(&tmp, cap_bytes, 50);
        for i in 0..40 {
            store.append(
                "info",
                "relay",
                &format!("event #{i} token=chrn_secret_{i} header=Bearer tok_{i}"),
            );
        }

        let summary = store.summary();
        assert!(summary.size_bytes <= cap_bytes);
        assert!(summary.line_count > 0);
        assert!(summary.line_count < 40);

        let recent = store.read_recent(5);
        assert!(!recent.contains("chrn_secret_"));
        assert!(!recent.contains("tok_"));
        assert!(recent.contains("[REDACTED_KEY]"));
        assert!(recent.contains("Bearer [REDACTED]"));
        assert!(recent.contains("event #39"));
        assert!(recent.contains("[INFO] [relay]"));

        // Reload from disk verifies atomic rewrite persisted the trimmed bounded log
        let reloaded = LogStore::new_with_dir(&tmp, cap_bytes, 50);
        assert_eq!(reloaded.summary().line_count, summary.line_count);
        assert!(reloaded.summary().size_bytes <= cap_bytes);

        let _ = std::fs::remove_dir_all(&tmp);
    }
}
