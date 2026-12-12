//! Deterministic fault-injection simulation harness for Chronicle Audio V2 two-track architecture:
//! - Track A: Fast resumable parallel HTTP segment sync (`/api/audio/v2` + binary `CHRN` v1)
//! - Track B: Lean live WebSocket capture (`/ws/audio` + `StartCapture` + `CaptureChunkCommitted`)

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use futures_util::{SinkExt, StreamExt};
use prost::Message;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::Notify;
use tokio_tungstenite::accept_hdr_async;
use tokio_tungstenite::tungstenite::handshake::server::{Request, Response};
use tokio_tungstenite::tungstenite::Message as WsMessage;
use uuid::Uuid;

use crate::audio_session::{
    AudioRelaySession, AudioSessionListener, LiveTranscript, ReconnectPolicy, RelayConfig,
    RelayInputMode, RelayState, RelayStats, RelayStopReason,
};
use crate::ble_framing::{CanonicalOpusPacket, CaptureSourceKind};
use crate::proto::{now_timestamp, v2};
use crate::segment_sync::{
    merge_ranges, sha256_hex, EpochCoverage, SegmentIngestResponse, CHRN_HEADER_BYTES, CHRN_MAGIC,
    CHRN_VERSION,
};
use crate::spool::{
    get_unsent_audio_summary, sync_unsent_audio, CanonicalSpoolWriter, EpochIdentity, SyncProgress,
    SyncProgressListener,
};

// MARK: - Combined Mock Chronicle Server (Track A HTTP + Track B WS on one port)

#[derive(Debug, Default, Clone)]
struct StoredEpoch {
    committed_ranges: Vec<[u64; 2]>,
    sealed: bool,
    total_packets: Option<u64>,
    received_packets: HashMap<u64, Vec<u8>>,
    received_context_counts: HashMap<u64, u32>,
    received_start_us: HashMap<u64, i64>,
}

#[derive(Debug, Default)]
struct MockServerState {
    epochs: HashMap<(String, String), StoredEpoch>,
    ws_connections: usize,
    ws_live_epochs_started: Vec<(String, String)>,
    ws_packets_received: usize,
    http_put_count: usize,
    http_seal_count: usize,
    http_coverage_count: usize,

    // Fault injection knobs
    expected_token: String,
    drop_ws_after_n_packets: Option<usize>,
    ws_commit_only_up_to: Option<u64>,
    fail_put_seq_once_503: HashSet<u64>,
    fail_put_seq_permanent_500: HashSet<u64>,
    reject_all_401: bool,
    ws_drop_on_connect_count: usize,
}

impl MockServerState {
    fn new() -> Self {
        Self {
            expected_token: "test-token".into(),
            ..Default::default()
        }
    }

    fn coverage_for(&self, stream_id: &str, epoch_id: &str) -> EpochCoverage {
        let key = (stream_id.to_string(), epoch_id.to_string());
        if let Some(ep) = self.epochs.get(&key) {
            let merged = merge_ranges(&ep.committed_ranges);
            let contiguous_end = match merged.first() {
                Some([0, end]) => *end,
                _ => 0,
            };
            let complete = ep.sealed
                && ep.total_packets.is_some_and(|total| {
                    total == 0 || (merged.len() == 1 && merged[0] == [0, total])
                });
            EpochCoverage {
                stream_id: stream_id.to_string(),
                epoch_id: epoch_id.to_string(),
                sealed: ep.sealed,
                total_packets: ep.total_packets,
                committed_ranges: merged.clone(),
                contiguous_end,
                chunk_count: merged.len() as u64,
                complete,
                conversation_id: None,
                processing_state: if complete { "enqueued".into() } else { "open".into() },
            }
        } else {
            EpochCoverage {
                stream_id: stream_id.to_string(),
                epoch_id: epoch_id.to_string(),
                sealed: false,
                total_packets: None,
                committed_ranges: Vec::new(),
                contiguous_end: 0,
                chunk_count: 0,
                complete: false,
                conversation_id: None,
                processing_state: "open".into(),
            }
        }
    }
}

struct MockChronicleServer {
    base_url: String,
    shutdown: Arc<Notify>,
}

impl MockChronicleServer {
    async fn start(state: Arc<Mutex<MockServerState>>) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let shutdown = Arc::new(Notify::new());
        let shutdown_clone = Arc::clone(&shutdown);
        let state_clone = Arc::clone(&state);

        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = shutdown_clone.notified() => break,
                    accepted = listener.accept() => {
                        let Ok((stream, _)) = accepted else { break; };
                        let st = Arc::clone(&state_clone);
                        tokio::spawn(async move {
                            handle_tcp_connection(stream, st).await;
                        });
                    }
                }
            }
        });

        Self {
            base_url: format!("http://127.0.0.1:{}", addr.port()),
            shutdown,
        }
    }
}

impl Drop for MockChronicleServer {
    fn drop(&mut self) {
        self.shutdown.notify_waiters();
    }
}

async fn handle_tcp_connection(stream: TcpStream, state: Arc<Mutex<MockServerState>>) {
    // Peek first bytes to distinguish WS upgrade (`/ws/audio`) from Track A REST HTTP.
    let mut peek_buf = [0u8; 4096];
    let Ok(n) = stream.peek(&mut peek_buf).await else {
        return;
    };
    if n == 0 {
        return;
    }
    let head = String::from_utf8_lossy(&peek_buf[..n]);
    if head.starts_with("GET /ws/audio") {
        handle_ws_connection(stream, state).await;
    } else {
        handle_http_connection(stream, state).await;
    }
}

async fn handle_http_connection(mut stream: TcpStream, state: Arc<Mutex<MockServerState>>) {
    loop {
        let Some((method, path, headers, body)) = read_http_request(&mut stream).await else {
            return;
        };

        let auth = headers
            .get("authorization")
            .cloned()
            .unwrap_or_default();
        let (expected_token, reject_401) = {
            let g = state.lock().unwrap();
            (g.expected_token.clone(), g.reject_all_401)
        };
        if reject_401 || auth != format!("Bearer {expected_token}") {
            write_http_response(&mut stream, 401, r#"{"detail":"Unauthorized"}"#).await;
            continue;
        }

        // Route: /api/audio/v2/streams/{stream_id}/epochs/{epoch_id}/(coverage|seal|segments/{seq})
        let parts: Vec<&str> = path.trim_start_matches('/').split('/').collect();
        if parts.len() < 8
            || parts[0] != "api"
            || parts[1] != "audio"
            || parts[2] != "v2"
            || parts[3] != "streams"
            || parts[5] != "epochs"
        {
            write_http_response(&mut stream, 404, r#"{"detail":"Not found"}"#).await;
            continue;
        }
        let stream_id = parts[4].to_string();
        let epoch_id = parts[6].to_string();

        if method == "GET" && parts.len() == 8 && parts[7] == "coverage" {
            let cov = {
                let mut g = state.lock().unwrap();
                g.http_coverage_count += 1;
                g.coverage_for(&stream_id, &epoch_id)
            };
            let json = serde_json::to_string(&cov).unwrap();
            write_http_response(&mut stream, 200, &json).await;
        } else if method == "PUT" && parts.len() == 9 && parts[7] == "segments" {
            let Ok(seq_start) = parts[8].parse::<u64>() else {
                write_http_response(&mut stream, 422, r#"{"detail":"bad seq_start"}"#).await;
                continue;
            };

            // Verify optional SHA-256 header
            if let Some(expected_sha) = headers.get("x-chronicle-content-sha256") {
                let actual_sha = sha256_hex(&body);
                if &actual_sha != expected_sha {
                    write_http_response(&mut stream, 400, r#"{"detail":"sha256 mismatch"}"#).await;
                    continue;
                }
            }

            // Fault injection checks
            let fault_status = {
                let mut g = state.lock().unwrap();
                if g.fail_put_seq_permanent_500.contains(&seq_start) {
                    Some(500)
                } else if g.fail_put_seq_once_503.remove(&seq_start) {
                    Some(503)
                } else {
                    None
                }
            };
            if let Some(code) = fault_status {
                write_http_response(&mut stream, code, r#"{"detail":"injected fault"}"#).await;
                continue;
            }

            // Validate CHRN v1 header & payload
            match parse_chrn_v1(&body, seq_start) {
                Ok((ctx_count, start_us, packets)) => {
                    let seq_end = seq_start + packets.len() as u64;
                    let sha = sha256_hex(&body);
                    {
                        let mut g = state.lock().unwrap();
                        g.http_put_count += 1;
                        let ep = g
                            .epochs
                            .entry((stream_id.clone(), epoch_id.clone()))
                            .or_default();
                        ep.committed_ranges.push([seq_start, seq_end]);
                        ep.committed_ranges = merge_ranges(&ep.committed_ranges);
                        ep.received_context_counts.insert(seq_start, ctx_count);
                        ep.received_start_us.insert(seq_start, start_us);
                        for (i, p) in packets.into_iter().enumerate() {
                            ep.received_packets.insert(seq_start + i as u64, p);
                        }
                    }
                    let resp = SegmentIngestResponse {
                        stream_id,
                        epoch_id,
                        seq_start,
                        seq_end,
                        chunks_written: 1,
                        chunks_deduped: 0,
                        chunk_ids: vec![format!("chunk-{seq_start}")],
                        committed_sha256: sha,
                    };
                    let json = serde_json::to_string(&resp).unwrap();
                    write_http_response(&mut stream, 200, &json).await;
                }
                Err(msg) => {
                    write_http_response(
                        &mut stream,
                        400,
                        &format!(r#"{{"detail":"{msg}"}}"#),
                    )
                    .await;
                }
            }
        } else if method == "POST" && parts.len() == 8 && parts[7] == "seal" {
            let Ok(payload) = serde_json::from_slice::<serde_json::Value>(&body) else {
                write_http_response(&mut stream, 400, r#"{"detail":"bad json"}"#).await;
                continue;
            };
            let total_packets = payload["total_packets"].as_u64().unwrap_or(0);
            let cov = {
                let mut g = state.lock().unwrap();
                g.http_seal_count += 1;
                let ep = g
                    .epochs
                    .entry((stream_id.clone(), epoch_id.clone()))
                    .or_default();
                ep.sealed = true;
                ep.total_packets = Some(total_packets);
                g.coverage_for(&stream_id, &epoch_id)
            };
            let json = serde_json::to_string(&cov).unwrap();
            write_http_response(&mut stream, 200, &json).await;
        } else {
            write_http_response(&mut stream, 404, r#"{"detail":"Unknown route"}"#).await;
        }
    }
}

fn parse_chrn_v1(body: &[u8], seq_start: u64) -> Result<(u32, i64, Vec<Vec<u8>>), String> {
    if body.len() < CHRN_HEADER_BYTES {
        return Err("body shorter than 32-byte CHRN header".into());
    }
    if &body[0..4] != CHRN_MAGIC || body[4] != CHRN_VERSION {
        return Err("bad CHRN magic or version".into());
    }
    let dur_ms = u16::from_le_bytes(body[6..8].try_into().unwrap());
    if dur_ms != 20 && dur_ms != 60 {
        return Err(format!("invalid duration {dur_ms}"));
    }
    let start_us = i64::from_le_bytes(body[16..24].try_into().unwrap());
    let ctx_count = u32::from_le_bytes(body[24..28].try_into().unwrap());
    let pkt_count = u32::from_le_bytes(body[28..32].try_into().unwrap());
    if seq_start == 0 && ctx_count != 0 {
        return Err("seq_start=0 cannot carry context packets".into());
    }
    let mut cursor = CHRN_HEADER_BYTES;
    let total = (ctx_count + pkt_count) as usize;
    let mut all = Vec::with_capacity(total);
    for _ in 0..total {
        if cursor + 2 > body.len() {
            return Err("truncated packet length".into());
        }
        let len = u16::from_le_bytes(body[cursor..cursor + 2].try_into().unwrap()) as usize;
        cursor += 2;
        if cursor + len > body.len() {
            return Err("truncated packet payload".into());
        }
        all.push(body[cursor..cursor + len].to_vec());
        cursor += len;
    }
    if cursor != body.len() {
        return Err("trailing bytes in CHRN body".into());
    }
    let primary = all.split_off(ctx_count as usize);
    Ok((ctx_count, start_us, primary))
}

async fn read_http_request(
    stream: &mut TcpStream,
) -> Option<(String, String, HashMap<String, String>, Vec<u8>)> {
    let mut buf = Vec::new();
    let mut tmp = [0u8; 4096];
    let header_end = loop {
        let n = stream.read(&mut tmp).await.ok()?;
        if n == 0 {
            return None;
        }
        buf.extend_from_slice(&tmp[..n]);
        if let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos + 4;
        }
    };
    let head_str = String::from_utf8_lossy(&buf[..header_end]).to_string();
    let mut lines = head_str.lines();
    let req_line = lines.next()?;
    let mut parts = req_line.split_whitespace();
    let method = parts.next()?.to_string();
    let path = parts.next()?.to_string();
    let mut headers = HashMap::new();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
        }
    }
    let content_len = headers
        .get("content-length")
        .and_then(|v| v.parse::<usize>().ok())
        .unwrap_or(0);
    let mut body = buf[header_end..].to_vec();
    while body.len() < content_len {
        let remaining = content_len - body.len();
        let mut chunk = vec![0u8; remaining.min(65536)];
        let n = stream.read(&mut chunk).await.ok()?;
        if n == 0 {
            return None;
        }
        body.extend_from_slice(&chunk[..n]);
    }
    body.truncate(content_len);
    Some((method, path, headers, body))
}

async fn write_http_response(stream: &mut TcpStream, status: u16, body: &str) {
    let reason = match status {
        200 => "OK",
        400 => "Bad Request",
        401 => "Unauthorized",
        404 => "Not Found",
        409 => "Conflict",
        422 => "Unprocessable Entity",
        503 => "Service Unavailable",
        _ => "Internal Server Error",
    };
    let resp = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: keep-alive\r\n\r\n{body}",
        body.len()
    );
    let _ = stream.write_all(resp.as_bytes()).await;
}

async fn handle_ws_connection(stream: TcpStream, state: Arc<Mutex<MockServerState>>) {
    let should_drop_early = {
        let mut g = state.lock().unwrap();
        g.ws_connections += 1;
        if g.ws_drop_on_connect_count > 0 {
            g.ws_drop_on_connect_count -= 1;
            true
        } else {
            false
        }
    };
    if should_drop_early {
        drop(stream);
        return;
    }

    let ws_stream = match accept_hdr_async(stream, |_req: &Request, mut resp: Response| {
        resp.headers_mut().insert(
            "sec-websocket-protocol",
            "chronicle.audio.v2".parse().unwrap(),
        );
        Ok(resp)
    })
    .await
    {
        Ok(ws) => ws,
        Err(_) => return,
    };

    let (mut sink, mut rx) = ws_stream.split();
    let mut active_stream_id = String::new();
    let mut active_epoch_id = String::new();
    let mut active_binding: Option<v2::CaptureBinding> = None;
    let mut session_packets: u64 = 0;

    while let Some(Ok(msg)) = rx.next().await {
        match msg {
            WsMessage::Ping(p) => {
                let _ = sink.send(WsMessage::Pong(p)).await;
            }
            WsMessage::Text(text) => {
                let Ok(ctrl) = serde_json::from_str::<v2::ClientControl>(&text) else {
                    continue;
                };
                match ctrl.event {
                    Some(v2::client_control::Event::Hello(hello)) => {
                        let (expected_token, reject_401) = {
                            let g = state.lock().unwrap();
                            (g.expected_token.clone(), g.reject_all_401)
                        };
                        if reject_401 || hello.bearer_token != expected_token {
                            send_srv_ctrl(
                                &mut sink,
                                v2::server_control::Event::Error(v2::ProtocolError {
                                    code: v2::ProtocolErrorCode::AuthenticationFailed as i32,
                                    detail: "authentication failed".into(),
                                    rejected_event_id: ctrl.event_id,
                                }),
                            )
                            .await;
                            let _ = sink.close().await;
                            return;
                        }
                        send_srv_ctrl(
                            &mut sink,
                            v2::server_control::Event::Hello(v2::ServerHello {
                                client_id: Some(v2::ClientId {
                                    value: "test-client".into(),
                                }),
                                connection_id: Some(v2::ConnectionId {
                                    value: Uuid::new_v4().to_string(),
                                }),
                            }),
                        )
                        .await;
                    }
                    Some(v2::client_control::Event::StartCapture(start)) => {
                        active_stream_id = start.stream_id.clone();
                        active_epoch_id = start.epoch_id.clone();
                        session_packets = 0;
                        let binding = v2::CaptureBinding {
                            capture_session_id: Some(v2::CaptureSessionId {
                                value: format!("live-{}", Uuid::new_v4().simple()),
                            }),
                            voice_session_id: None,
                            capture_epoch: start.capture_epoch,
                        };
                        active_binding = Some(binding.clone());
                        {
                            let mut g = state.lock().unwrap();
                            g.ws_live_epochs_started
                                .push((active_stream_id.clone(), active_epoch_id.clone()));
                        }
                        send_srv_ctrl(
                            &mut sink,
                            v2::server_control::Event::CaptureStarted(v2::CaptureStarted {
                                binding: Some(binding),
                                audio_spec: start.audio_spec,
                            }),
                        )
                        .await;
                    }
                    Some(v2::client_control::Event::StopCapture(_)) => {
                        let commit_cap = { state.lock().unwrap().ws_commit_only_up_to };
                        let commit_end = commit_cap.map(|c| c.min(session_packets)).unwrap_or(session_packets);
                        if commit_end > 0 {
                            {
                                let mut g = state.lock().unwrap();
                                let ep = g
                                    .epochs
                                    .entry((active_stream_id.clone(), active_epoch_id.clone()))
                                    .or_default();
                                ep.committed_ranges.push([0, commit_end]);
                                ep.committed_ranges = merge_ranges(&ep.committed_ranges);
                                ep.sealed = true;
                                ep.total_packets = Some(commit_end);
                            }
                            send_srv_ctrl(
                                &mut sink,
                                v2::server_control::Event::CaptureChunkCommitted(
                                    v2::CaptureChunkCommitted {
                                        binding: active_binding.clone(),
                                        stream_id: active_stream_id.clone(),
                                        epoch_id: active_epoch_id.clone(),
                                        seq_start: 0,
                                        seq_end: commit_end,
                                        chunk_id: "live-chunk-0".into(),
                                        content_sha256: "00".repeat(32),
                                        captured_at: Some(now_timestamp()),
                                    },
                                ),
                            )
                            .await;
                        }
                        if commit_cap.is_none() {
                            send_srv_ctrl(
                                &mut sink,
                                v2::server_control::Event::CaptureStopped(v2::CaptureStopped {
                                    binding: active_binding.clone(),
                                }),
                            )
                            .await;
                        } else {
                            // Simulate abrupt drop before CaptureStopped
                            let _ = sink.close().await;
                        }
                        return;
                    }
                    _ => {}
                }
            }
            WsMessage::Binary(bin) => {
                if let Ok(env) = v2::MediaEnvelope::decode(bin.as_ref()) {
                    if let Some(v2::media_envelope::Media::Capture(pkt)) = env.media {
                        session_packets = session_packets.max(pkt.sequence + 1);
                        let drop_now = {
                            let mut g = state.lock().unwrap();
                            g.ws_packets_received += 1;
                            if let Some(limit) = g.drop_ws_after_n_packets {
                                if g.ws_packets_received >= limit {
                                    g.drop_ws_after_n_packets = None;
                                    // Simulate backend live_session.py sealing on disconnect!
                                    let ep = g
                                        .epochs
                                        .entry((active_stream_id.clone(), active_epoch_id.clone()))
                                        .or_default();
                                    ep.committed_ranges.push([0, session_packets]);
                                    ep.committed_ranges = merge_ranges(&ep.committed_ranges);
                                    ep.sealed = true;
                                    ep.total_packets = Some(session_packets);
                                    true
                                } else {
                                    false
                                }
                            } else {
                                false
                            }
                        };
                        if drop_now {
                            return;
                        }
                    }
                }
            }
            WsMessage::Close(_) => return,
            _ => {}
        }
    }
}

async fn send_srv_ctrl(
    sink: &mut futures_util::stream::SplitSink<
        tokio_tungstenite::WebSocketStream<TcpStream>,
        WsMessage,
    >,
    event: v2::server_control::Event,
) {
    let ctrl = v2::ServerControl {
        event_id: Some(v2::EventId {
            value: Uuid::new_v4().to_string(),
        }),
        sent_at: Some(now_timestamp()),
        event: Some(event),
    };
    let json = serde_json::to_string(&ctrl).unwrap();
    let _ = sink.send(WsMessage::Text(json.into())).await;
}

// MARK: - Test Listeners & Helpers

#[derive(Default)]
struct RecordingListener {
    states: Mutex<Vec<RelayState>>,
    errors: Mutex<Vec<String>>,
    notify: Notify,
}

impl RecordingListener {
    async fn wait_for<F>(&self, timeout: Duration, mut pred: F) -> bool
    where
        F: FnMut(&[RelayState]) -> bool,
    {
        let start = Instant::now();
        loop {
            {
                let g = self.states.lock().unwrap();
                if pred(&g) {
                    return true;
                }
            }
            let Some(rem) = timeout.checked_sub(start.elapsed()) else {
                return false;
            };
            let _ = tokio::time::timeout(rem.min(Duration::from_millis(50)), self.notify.notified()).await;
        }
    }
}

impl AudioSessionListener for RecordingListener {
    fn on_state_changed(&self, state: RelayState) {
        self.states.lock().unwrap().push(state);
        self.notify.notify_waiters();
    }
    fn on_transcript(&self, _update: LiveTranscript) {}
    fn on_stats(&self, _stats: RelayStats) {}
    fn on_error(&self, message: String) {
        self.errors.lock().unwrap().push(message);
    }
}

#[derive(Default)]
struct ProgressRecorder {
    updates: Mutex<Vec<SyncProgress>>,
}

impl SyncProgressListener for ProgressRecorder {
    fn on_progress(&self, progress: SyncProgress) {
        self.updates.lock().unwrap().push(progress);
    }
}

fn temp_spool_dir(label: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("chronicle-sim-{label}-{}", Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    dir
}

fn write_test_chrn2_clip(spool_dir: &PathBuf, packet_count: usize) -> (EpochIdentity, PathBuf) {
    let start_ms = 1_796_860_800_000i64;
    let id = EpochIdentity::new(
        "omi-sim",
        CaptureSourceKind::Omi,
        "Omi Sim",
        20,
        32_000,
        start_ms,
    );
    let mut writer = CanonicalSpoolWriter::create(spool_dir, id.clone()).unwrap();
    for i in 0..packet_count {
        writer
            .append_packet(&CanonicalOpusPacket {
                frame_duration_ms: 20,
                opus_payload: vec![0xb8, (i & 0xff) as u8, ((i >> 8) & 0xff) as u8, 0x42, 0x99],
                device_monotonic_us: (i as u64) * 20_000,
                captured_at_unix_ms: start_ms + (i as i64) * 20,
            })
            .unwrap();
    }
    let path = writer.finalize_for_recovery().unwrap().unwrap();
    (id, path)
}

// MARK: - Simulation Scenarios

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn sim_01_live_ws_clean_stop_confirms_commit_and_deletes_spool() {
    let state = Arc::new(Mutex::new(MockServerState::new()));
    let server = MockChronicleServer::start(Arc::clone(&state)).await;
    let spool = temp_spool_dir("live-clean");
    let listener = Arc::new(RecordingListener::default());

    let session = AudioRelaySession::start(
        RelayConfig {
            backend_url: server.base_url.clone(),
            bearer_token: "test-token".into(),
            source_id: "omi-sim".into(),
            device_kind: CaptureSourceKind::Omi,
            display_name: "Omi Sim".into(),
            input_mode: RelayInputMode::RawOpus20ms,
            bitrate_bps: 32_000,
            reconnect_policy: ReconnectPolicy::UntilStopped,
            spool_dir: Some(spool.to_string_lossy().to_string()),
        },
        listener.clone(),
    )
    .unwrap();

    for i in 0..40u64 {
        session.push_opus_frame(vec![0xb8, i as u8, 1, 2], i * 20_000, 1_796_860_800_000 + (i as i64) * 20);
    }

    assert!(listener
        .wait_for(Duration::from_secs(5), |s| s
            .iter()
            .any(|st| matches!(st, RelayState::Streaming { .. })))
        .await);

    tokio::time::sleep(Duration::from_millis(120)).await;
    session.stop(RelayStopReason::UserRequested);

    assert!(listener
        .wait_for(Duration::from_secs(5), |s| s
            .iter()
            .any(|st| matches!(st, RelayState::Stopped)))
        .await);

    assert_eq!(state.lock().unwrap().ws_packets_received, 40);
    assert_eq!(
        get_unsent_audio_summary(spool.to_string_lossy().to_string()).clip_count,
        0,
        "Fully committed live epoch must delete local spool immediately"
    );

    let _ = std::fs::remove_dir_all(&spool);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn sim_02_live_incomplete_commit_retains_spool_for_track_a() {
    let state = Arc::new(Mutex::new(MockServerState::new()));
    state.lock().unwrap().ws_commit_only_up_to = Some(20);
    let server = MockChronicleServer::start(Arc::clone(&state)).await;
    let spool = temp_spool_dir("live-incomplete");
    let listener = Arc::new(RecordingListener::default());

    let session = AudioRelaySession::start(
        RelayConfig {
            backend_url: server.base_url.clone(),
            bearer_token: "test-token".into(),
            source_id: "omi-sim".into(),
            device_kind: CaptureSourceKind::Omi,
            display_name: "Omi Sim".into(),
            input_mode: RelayInputMode::RawOpus20ms,
            bitrate_bps: 32_000,
            reconnect_policy: ReconnectPolicy::Off,
            spool_dir: Some(spool.to_string_lossy().to_string()),
        },
        listener.clone(),
    )
    .unwrap();

    for i in 0..40u64 {
        session.push_opus_frame(vec![0xb8, i as u8, 3, 4], i * 20_000, 1_796_860_800_000 + (i as i64) * 20);
    }
    assert!(listener
        .wait_for(Duration::from_secs(5), |s| s
            .iter()
            .any(|st| matches!(st, RelayState::Streaming { .. })))
        .await);
    tokio::time::sleep(Duration::from_millis(120)).await;
    session.stop(RelayStopReason::UserRequested);

    assert!(listener
        .wait_for(Duration::from_secs(5), |s| s
            .iter()
            .any(|st| matches!(st, RelayState::Stopped)))
        .await);

    // Wait briefly so background Track A auto-sync finishes sealing the continuation tail!
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if get_unsent_audio_summary(spool.to_string_lossy().to_string()).clip_count == 0
            && state.lock().unwrap().http_seal_count >= 1
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    let g = state.lock().unwrap();
    assert!(
        g.http_put_count >= 1 && g.http_seal_count >= 1,
        "Incomplete live stop must retain spool and complete uncommitted tail via Track A HTTP"
    );
    let _ = std::fs::remove_dir_all(&spool);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn sim_03_elevator_drop_rotates_epoch_and_backfills_via_track_a_while_live_resumes() {
    let state = Arc::new(Mutex::new(MockServerState::new()));
    // Drop first WS right after 10 live packets arrive (simulating entering elevator)
    state.lock().unwrap().drop_ws_after_n_packets = Some(10);
    let server = MockChronicleServer::start(Arc::clone(&state)).await;
    let spool = temp_spool_dir("elevator");
    let listener = Arc::new(RecordingListener::default());

    let session = AudioRelaySession::start(
        RelayConfig {
            backend_url: server.base_url.clone(),
            bearer_token: "test-token".into(),
            source_id: "omi-sim".into(),
            device_kind: CaptureSourceKind::Omi,
            display_name: "Omi Sim".into(),
            input_mode: RelayInputMode::RawOpus20ms,
            bitrate_bps: 32_000,
            reconnect_policy: ReconnectPolicy::UntilStopped,
            spool_dir: Some(spool.to_string_lossy().to_string()),
        },
        listener.clone(),
    )
    .unwrap();

    // Stream 30 packets (drop happens at pkt 10; pkts 10..30 keep recording locally!)
    for i in 0..30u64 {
        session.push_opus_frame(vec![0xb8, i as u8, 7, 8], i * 20_000, 1_796_860_800_000 + (i as i64) * 20);
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    // Wait for reconnect attempt after elevator drop, then simulate exiting elevator (Wi-Fi back)
    assert!(listener
        .wait_for(Duration::from_secs(6), |s| s
            .iter()
            .filter(|st| matches!(st, RelayState::Streaming { .. }))
            .count()
            >= 1
            && s.iter().any(|st| matches!(st, RelayState::Reconnecting { .. })))
        .await);
    session.notify_network_changed();

    // Wait for reconnected WS to rotate the offline clip and enter WaitingForAudio
    assert!(listener
        .wait_for(Duration::from_secs(4), |s| s
            .iter()
            .any(|st| matches!(st, RelayState::WaitingForAudio)))
        .await);

    // Push fresh live audio after exiting elevator -> starts fresh live epoch #2
    for i in 30..45u64 {
        session.push_opus_frame(vec![0xb8, i as u8, 9, 10], i * 20_000, 1_796_860_800_000 + (i as i64) * 20);
        tokio::time::sleep(Duration::from_millis(10)).await;
    }

    assert!(listener
        .wait_for(Duration::from_secs(6), |s| s
            .iter()
            .filter(|st| matches!(st, RelayState::Streaming { .. }))
            .count()
            >= 2)
        .await);

    tokio::time::sleep(Duration::from_millis(150)).await;
    session.stop(RelayStopReason::UserRequested);
    assert!(listener
        .wait_for(Duration::from_secs(5), |s| s
            .iter()
            .any(|st| matches!(st, RelayState::Stopped)))
        .await);

    // Wait for background Track A backfill of the elevator clip to complete
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if get_unsent_audio_summary(spool.to_string_lossy().to_string()).clip_count == 0
            && state.lock().unwrap().http_seal_count >= 1
        {
            break;
        }
        tokio::time::sleep(Duration::from_millis(50)).await;
    }

    let g = state.lock().unwrap();
    assert_eq!(g.ws_live_epochs_started.len(), 2, "Must open fresh epoch on live reconnect");
    assert_ne!(g.ws_live_epochs_started[0].1, g.ws_live_epochs_started[1].1);
    assert!(g.http_put_count >= 1, "Offline elevator tail must upload via Track A HTTP");
    assert_eq!(
        get_unsent_audio_summary(spool.to_string_lossy().to_string()).clip_count,
        0
    );

    let _ = std::fs::remove_dir_all(&spool);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn sim_04_track_a_parallel_sync_resumes_from_checkpoint_and_retries_503() {
    let state = Arc::new(Mutex::new(MockServerState::new()));
    let spool = temp_spool_dir("track-a-resume");
    let (id, _clip_path) = write_test_chrn2_clip(&spool, 5_500);

    // Pre-seed server with first 1,000 packets already durable, and inject one 503 on seq=1000
    {
        let mut g = state.lock().unwrap();
        let ep = g
            .epochs
            .entry((id.stream_id.clone(), id.encoder_epoch.clone()))
            .or_default();
        ep.committed_ranges.push([0, 1_000]);
        g.fail_put_seq_once_503.insert(1_000);
    }

    let server = MockChronicleServer::start(Arc::clone(&state)).await;
    let progress = Arc::new(ProgressRecorder::default());

    let res = sync_unsent_audio(
        spool.to_string_lossy().to_string(),
        server.base_url.clone(),
        "test-token".into(),
        Some(progress.clone()),
    )
    .await
    .unwrap();

    assert_eq!(res.synced_clips, 1);
    assert_eq!(res.failed_clips, 0);
    assert_eq!(res.remaining_clips, 0);
    assert_eq!(res.synced_bytes, res.total_bytes);
    assert_eq!(
        get_unsent_audio_summary(spool.to_string_lossy().to_string()).clip_count,
        0
    );

    // Verify server received exact contiguous [0, 5500), with 4-packet warm-up context on seq=1000 & seq=5000
    let g = state.lock().unwrap();
    let cov = g.coverage_for(&id.stream_id, &id.encoder_epoch);
    assert!(cov.complete);
    assert_eq!(cov.committed_ranges, vec![[0, 5_500]]);
    let ep = &g.epochs[&(id.stream_id.clone(), id.encoder_epoch.clone())];
    assert_eq!(ep.received_context_counts.get(&1_000), Some(&4));
    assert_eq!(ep.received_context_counts.get(&5_000), Some(&4));

    // Verify monotonic progress starting from pre-existing 1,000/5,500 checkpoint
    let updates = progress.updates.lock().unwrap();
    assert!(updates.iter().any(|u| u.current_clip_packets_synced == 1_000));
    assert_eq!(updates.last().unwrap().current_clip_packets_synced, 5_500);

    let _ = std::fs::remove_dir_all(&spool);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn sim_05_track_a_partial_seal_continuation_split_preserves_every_packet() {
    let state = Arc::new(Mutex::new(MockServerState::new()));
    let spool = temp_spool_dir("track-a-partial-seal");
    let (id, _clip_path) = write_test_chrn2_clip(&spool, 1_200);

    // Simulate backend live_session.py having flushed & sealed [0, 620) on WS disconnect
    {
        let mut g = state.lock().unwrap();
        let ep = g
            .epochs
            .entry((id.stream_id.clone(), id.encoder_epoch.clone()))
            .or_default();
        ep.committed_ranges.push([0, 620]);
        ep.sealed = true;
        ep.total_packets = Some(620);
    }

    let server = MockChronicleServer::start(Arc::clone(&state)).await;
    let res = sync_unsent_audio(
        spool.to_string_lossy().to_string(),
        server.base_url.clone(),
        "test-token".into(),
        None,
    )
    .await
    .unwrap();

    assert_eq!(res.synced_clips, 1);
    assert_eq!(res.remaining_clips, 0);
    assert_eq!(
        get_unsent_audio_summary(spool.to_string_lossy().to_string()).clip_count,
        0
    );

    let g = state.lock().unwrap();
    let cont_epoch = id.continuation_epoch_id(620);
    let cont_cov = g.coverage_for(&id.stream_id, &cont_epoch);
    assert!(cont_cov.complete);
    assert_eq!(cont_cov.total_packets, Some(580));
    assert_eq!(cont_cov.committed_ranges, vec![[0, 580]]);

    // Continuation epoch seq=0 MUST have 0 context packets and exact original wall-clock timestamp of pkt 620
    let cont_ep = &g.epochs[&(id.stream_id.clone(), cont_epoch)];
    assert_eq!(cont_ep.received_context_counts.get(&0), Some(&0));
    assert_eq!(
        cont_ep.received_start_us.get(&0),
        Some(&((1_796_860_800_000i64 + 620 * 20) * 1_000))
    );
    // Packet 0 of continuation must equal packet 620 of original clip
    assert_eq!(
        cont_ep.received_packets.get(&0).unwrap(),
        &vec![0xb8, (620 & 0xff) as u8, ((620 >> 8) & 0xff) as u8, 0x42, 0x99]
    );

    let _ = std::fs::remove_dir_all(&spool);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn sim_06_track_a_partial_failure_keeps_clip_and_reports_remaining_synced_bytes() {
    let state = Arc::new(Mutex::new(MockServerState::new()));
    // Second segment at seq=4000 fails permanently with 500 while seq=0 succeeds
    state.lock().unwrap().fail_put_seq_permanent_500.insert(4_000);
    let server = MockChronicleServer::start(Arc::clone(&state)).await;
    let spool = temp_spool_dir("track-a-partial-fail");
    let (_id, clip_path) = write_test_chrn2_clip(&spool, 5_000);

    let res = sync_unsent_audio(
        spool.to_string_lossy().to_string(),
        server.base_url.clone(),
        "test-token".into(),
        None,
    )
    .await
    .unwrap();

    assert_eq!(res.synced_clips, 0);
    assert_eq!(res.failed_clips, 1);
    assert_eq!(res.remaining_clips, 1);
    assert!(res.remaining_synced_bytes > 0, "Must preserve partial server-committed bytes");
    assert!(res.remaining_synced_bytes < res.remaining_total_bytes);
    assert!(clip_path.exists(), "Incomplete clip must NEVER be deleted");

    let _ = std::fs::remove_dir_all(&spool);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn sim_07_permanent_401_auth_stops_cleanly_without_deleting_clips() {
    let state = Arc::new(Mutex::new(MockServerState::new()));
    state.lock().unwrap().reject_all_401 = true;
    let server = MockChronicleServer::start(Arc::clone(&state)).await;
    let spool = temp_spool_dir("auth-401");
    let (_id, clip_path) = write_test_chrn2_clip(&spool, 100);

    // Track A HTTP sync stops immediately on 401 and keeps clip
    let res = sync_unsent_audio(
        spool.to_string_lossy().to_string(),
        server.base_url.clone(),
        "test-token".into(),
        None,
    )
    .await
    .unwrap();
    assert_eq!(res.failed_clips, 1);
    assert!(clip_path.exists());

    // Track B live WS transitions straight to Failed(requires_reauth=true) without spinning
    let listener = Arc::new(RecordingListener::default());
    let _session = AudioRelaySession::start(
        RelayConfig {
            backend_url: server.base_url.clone(),
            bearer_token: "test-token".into(),
            source_id: "omi-sim".into(),
            device_kind: CaptureSourceKind::Omi,
            display_name: "Omi Sim".into(),
            input_mode: RelayInputMode::RawOpus20ms,
            bitrate_bps: 32_000,
            reconnect_policy: ReconnectPolicy::UntilStopped,
            spool_dir: Some(spool.to_string_lossy().to_string()),
        },
        listener.clone(),
    )
    .unwrap();

    assert!(listener
        .wait_for(Duration::from_secs(5), |s| s
            .iter()
            .any(|st| matches!(st, RelayState::Failed { requires_reauth: true, .. })))
        .await);
    assert_eq!(state.lock().unwrap().ws_connections, 1);

    let _ = std::fs::remove_dir_all(&spool);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn sim_08_network_change_wakes_reconnect_backoff_immediately() {
    let state = Arc::new(Mutex::new(MockServerState::new()));
    state.lock().unwrap().ws_drop_on_connect_count = 2; // Force backoff (1s then 2s)
    let server = MockChronicleServer::start(Arc::clone(&state)).await;
    let spool = temp_spool_dir("net-wakeup");
    let listener = Arc::new(RecordingListener::default());

    let session = AudioRelaySession::start(
        RelayConfig {
            backend_url: server.base_url.clone(),
            bearer_token: "test-token".into(),
            source_id: "omi-sim".into(),
            device_kind: CaptureSourceKind::Omi,
            display_name: "Omi Sim".into(),
            input_mode: RelayInputMode::RawOpus20ms,
            bitrate_bps: 32_000,
            reconnect_policy: ReconnectPolicy::UntilStopped,
            spool_dir: Some(spool.to_string_lossy().to_string()),
        },
        listener.clone(),
    )
    .unwrap();

    session.push_opus_frame(vec![0xb8, 1, 2, 3], 0, 1_796_860_800_000);

    // Wait for first Reconnecting state, then wake immediately with notify_network_changed
    assert!(listener
        .wait_for(Duration::from_secs(3), |s| s
            .iter()
            .any(|st| matches!(st, RelayState::Reconnecting { attempt: 1, .. })))
        .await);
    session.notify_network_changed();

    assert!(listener
        .wait_for(Duration::from_secs(3), |s| s
            .iter()
            .any(|st| matches!(st, RelayState::Reconnecting { attempt: 2, .. })))
        .await);
    let woke_at = Instant::now();
    session.notify_network_changed();

    assert!(listener
        .wait_for(Duration::from_secs(3), |s| s
            .iter()
            .any(|st| matches!(st, RelayState::Streaming { .. })))
        .await);
    assert!(
        woke_at.elapsed() < Duration::from_millis(1200),
        "notify_network_changed must interrupt 2s backoff immediately (took {:?})",
        woke_at.elapsed()
    );

    session.stop(RelayStopReason::UserRequested);
    assert!(listener
        .wait_for(Duration::from_secs(5), |s| s
            .iter()
            .any(|st| matches!(st, RelayState::Stopped)))
        .await);

    let _ = std::fs::remove_dir_all(&spool);
}
