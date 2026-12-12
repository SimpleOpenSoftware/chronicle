use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use futures_util::{SinkExt, StreamExt};
use tokio::runtime::Runtime;
use tokio::sync::{mpsc, watch, Notify};
use tokio_tungstenite::connect_async;
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::header::SEC_WEBSOCKET_PROTOCOL;
use tokio_tungstenite::tungstenite::Error as WsError;
use tokio_tungstenite::tungstenite::Message as WsMessage;

use crate::api::ensure_rustls_provider;
use crate::ble_framing::{BleAudioFramer, CanonicalOpusPacket, CaptureSourceKind};
use crate::error::ChronicleError;
use crate::logs::log_event;
use crate::pairing::derive_audio_ws_url;
use crate::proto::{
    decode_server_control_json, encode_client_control_json, encode_media_envelope,
    opus_audio_spec, timestamp_from_unix_ms, v2, wrap_client_control, AUDIO_V2_SUBPROTOCOL,
};
use crate::segment_sync::{covered_packet_count, DEFAULT_ENCODER_DELAY_SAMPLES_48KHZ};
use crate::spool::{sync_unsent_audio, CanonicalSpoolWriter, EpochIdentity};

static RELAY_RUNTIME: OnceLock<Runtime> = OnceLock::new();
const CONNECT_TIMEOUT: Duration = Duration::from_secs(12);
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(10);
const STOP_ACK_TIMEOUT: Duration = Duration::from_secs(8);
const WS_PING_INTERVAL: Duration = Duration::from_secs(10);
const WS_PONG_TIMEOUT: Duration = Duration::from_secs(10);
const WS_PROBE_PONG_TIMEOUT: Duration = Duration::from_secs(3);
const HOT_RING_CAPACITY: usize = 512;
const LIVE_DRAIN_BATCH_MAX: usize = 32;

fn relay_runtime() -> &'static Runtime {
    RELAY_RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .thread_name("chronicle-relay")
            .build()
            .expect("failed to initialize Chronicle Tokio runtime")
    })
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum RelayInputMode {
    /// Raw 20 ms 16 kHz mono Opus frames from phone mic (AVAudioConverter / MediaCodec)
    RawOpus20ms,
    /// Raw BLE notifications from wearable characteristic `19b10001` (auto-detects 10/20/60 ms & repacks 10ms->20ms)
    BleWearable,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum RelayStopReason {
    UserRequested,
    AudioDisconnect,
    TemporarilyUnavailable,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum ReconnectPolicy {
    Off,
    MaxAttempts { count: u32 },
    UntilStopped,
}

impl From<RelayStopReason> for v2::StopReason {
    fn from(value: RelayStopReason) -> Self {
        match value {
            RelayStopReason::UserRequested => v2::StopReason::UserRequested,
            RelayStopReason::AudioDisconnect => v2::StopReason::AudioDisconnect,
            RelayStopReason::TemporarilyUnavailable => v2::StopReason::TemporarilyUnavailable,
        }
    }
}

impl From<CaptureSourceKind> for v2::DeviceKind {
    fn from(value: CaptureSourceKind) -> Self {
        match value {
            CaptureSourceKind::IosPhone => v2::DeviceKind::IosPhone,
            CaptureSourceKind::AndroidPhone => v2::DeviceKind::AndroidPhone,
            CaptureSourceKind::Omi => v2::DeviceKind::Omi,
            CaptureSourceKind::Neo => v2::DeviceKind::Neo,
        }
    }
}

#[derive(Debug, Clone, uniffi::Record)]
pub struct RelayConfig {
    pub backend_url: String,
    pub bearer_token: String,
    pub source_id: String,
    pub device_kind: CaptureSourceKind,
    pub display_name: String,
    pub input_mode: RelayInputMode,
    /// Bitrate hint for AudioSpec metadata (e.g., 24_000 for phone mic, 32_000 for wearables)
    pub bitrate_bps: u32,
    pub reconnect_policy: ReconnectPolicy,
    /// Optional directory path for persistent canonical spool files.
    pub spool_dir: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum RelayState {
    Connecting,
    WaitingForAudio,
    CatchingUp {
        recovered_packets: u64,
        total_backlog: u64,
    },
    Streaming {
        capture_session_id: String,
        frame_duration_ms: u32,
    },
    Reconnecting {
        attempt: u32,
        max_attempts: Option<u32>,
        next_retry_secs: u32,
        last_error: String,
        recording_locally: bool,
        is_server_busy: bool,
    },
    Stopping,
    Stopped,
    Failed {
        message: String,
        requires_reauth: bool,
    },
}

#[derive(Debug, Clone, PartialEq, uniffi::Record)]
pub struct LiveTranscript {
    pub text: String,
    pub is_final: bool,
    pub speaker_name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct RelayStats {
    pub packets_sent: u64,
    pub bytes_sent: u64,
    pub frame_duration_ms: u32,
    pub dropped_queue_packets: u64,
    pub spooled_packets: u64,
    pub framing_errors: u64,
}

#[uniffi::export(with_foreign)]
pub trait AudioSessionListener: Send + Sync {
    fn on_state_changed(&self, state: RelayState);
    fn on_transcript(&self, update: LiveTranscript);
    fn on_stats(&self, stats: RelayStats);
    fn on_error(&self, message: String);
}

enum RelayCommand {
    RawOpus {
        bytes: Vec<u8>,
        device_monotonic_us: u64,
        captured_at_unix_ms: i64,
    },
    BleNotification {
        bytes: Vec<u8>,
        device_monotonic_us: u64,
        captured_at_unix_ms: i64,
    },
}

/// Active Audio V2 live session with decoupled local spool recording and Track B WebSocket uplink.
///
/// - Task A (Local Recorder) drains incoming BLE/mic frames to disk with ZERO network waits.
/// - Task B (Live Uplink) streams raw Opus packets over lean `WS /ws/audio` (`StartCapture` +
///   `CaptureMediaPacket`), confirming durable server writes via `CaptureChunkCommitted`.
///   On mid-recording disconnect + reconnect, any offline/interrupted clip is finalized locally
///   and handed to Track A parallel HTTP segment sync while live WS resumes immediately on a fresh
///   epoch with zero backlog.
#[derive(uniffi::Object)]
pub struct AudioRelaySession {
    tx: mpsc::Sender<RelayCommand>,
    stop_tx: watch::Sender<Option<RelayStopReason>>,
    network_gen_tx: watch::Sender<u64>,
    token_tx: watch::Sender<String>,
    dropped_counter: Arc<AtomicU64>,
}

#[uniffi::export]
impl AudioRelaySession {
    #[uniffi::constructor]
    pub fn start(
        config: RelayConfig,
        listener: Arc<dyn AudioSessionListener>,
    ) -> Result<Arc<Self>, ChronicleError> {
        let ws_url = derive_audio_ws_url(&config.backend_url)?;
        if config.bearer_token.trim().is_empty() {
            return Err(ChronicleError::AuthenticationFailed {
                message: "Bearer token is required to stream audio".into(),
            });
        }
        if config.source_id.trim().is_empty() {
            return Err(ChronicleError::InvalidState {
                message: "source_id cannot be empty".into(),
            });
        }

        let (tx, rx) = mpsc::channel::<RelayCommand>(2048);
        let (stop_tx, stop_rx) = watch::channel::<Option<RelayStopReason>>(None);
        let (network_gen_tx, network_gen_rx) = watch::channel::<u64>(0);
        let (token_tx, token_rx) = watch::channel::<String>(config.bearer_token.trim().to_string());
        let dropped_counter = Arc::new(AtomicU64::new(0));
        let dropped_for_task = Arc::clone(&dropped_counter);

        relay_runtime().spawn(async move {
            run_session(
                ws_url,
                config,
                rx,
                stop_rx,
                network_gen_rx,
                token_rx,
                listener,
                dropped_for_task,
            )
            .await;
        });

        Ok(Arc::new(Self {
            tx,
            stop_tx,
            network_gen_tx,
            token_tx,
            dropped_counter,
        }))
    }

    pub fn push_opus_frame(
        &self,
        opus_bytes: Vec<u8>,
        device_monotonic_us: u64,
        captured_at_unix_ms: i64,
    ) {
        if opus_bytes.is_empty() {
            return;
        }
        if self
            .tx
            .try_send(RelayCommand::RawOpus {
                bytes: opus_bytes,
                device_monotonic_us,
                captured_at_unix_ms,
            })
            .is_err()
        {
            self.dropped_counter.fetch_add(1, Ordering::Relaxed);
        }
    }

    pub fn push_ble_notification(
        &self,
        notification_bytes: Vec<u8>,
        device_monotonic_us: u64,
        captured_at_unix_ms: i64,
    ) {
        if notification_bytes.len() <= 3 {
            return;
        }
        if self
            .tx
            .try_send(RelayCommand::BleNotification {
                bytes: notification_bytes,
                device_monotonic_us,
                captured_at_unix_ms,
            })
            .is_err()
        {
            self.dropped_counter.fetch_add(1, Ordering::Relaxed);
        }
    }

    pub fn stop(&self, reason: RelayStopReason) {
        let _ = self.stop_tx.send(Some(reason));
    }

    pub fn retry_now(&self) {
        let next = self.network_gen_tx.borrow().wrapping_add(1);
        let _ = self.network_gen_tx.send(next);
    }

    pub fn notify_network_changed(&self) {
        let next = self.network_gen_tx.borrow().wrapping_add(1);
        let _ = self.network_gen_tx.send(next);
    }

    pub fn update_bearer_token(&self, bearer_token: String) {
        let trimmed = bearer_token.trim().to_string();
        if !trimmed.is_empty() {
            let _ = self.token_tx.send(trimmed);
        }
    }
}

/// Strictly advancing monotonic offset tracker.
#[derive(Debug, Default)]
pub struct MonotonicClockTracker {
    origin_us: Option<u64>,
    last_offset_us: Option<u64>,
}

impl MonotonicClockTracker {
    pub fn next_offset_us(&mut self, device_monotonic_us: u64, fallback_step_us: u64) -> u64 {
        let origin = *self.origin_us.get_or_insert(device_monotonic_us);
        let raw_offset = device_monotonic_us.saturating_sub(origin);
        let offset = match self.last_offset_us {
            None => 0,
            Some(prev) if raw_offset > prev => raw_offset,
            Some(prev) => prev.saturating_add(fallback_step_us.max(1)),
        };
        self.last_offset_us = Some(offset);
        offset
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum FailureKind {
    PermanentAuth,
    PermanentConfig,
    TransientBusy,
    TransientTransport,
}

impl FailureKind {
    pub fn is_permanent(self) -> bool {
        matches!(self, Self::PermanentAuth | Self::PermanentConfig)
    }

    pub fn requires_reauth(self) -> bool {
        matches!(self, Self::PermanentAuth)
    }

    pub fn is_busy(self) -> bool {
        matches!(self, Self::TransientBusy)
    }
}

/// Capped exponential backoff schedule (1-indexed attempt): 1, 2, 4, 8, 15, 30, 30, ...
pub(crate) fn reconnect_backoff_secs(attempt: u32) -> u32 {
    match attempt {
        0 | 1 => 1,
        2 => 2,
        3 => 4,
        4 => 8,
        5 => 15,
        _ => 30,
    }
}

/// Gentler backoff schedule for `SYSTEM_BUSY` server backpressure: 2, 4, 8, 15, 30, 30, ...
pub(crate) fn busy_backoff_secs(attempt: u32) -> u32 {
    match attempt {
        0 | 1 => 2,
        2 => 4,
        3 => 8,
        4 => 15,
        _ => 30,
    }
}

pub(crate) fn allowed_max_attempts(policy: ReconnectPolicy) -> Option<u32> {
    match policy {
        ReconnectPolicy::Off => Some(0),
        ReconnectPolicy::MaxAttempts { count } => Some(count),
        ReconnectPolicy::UntilStopped => None,
    }
}

pub(crate) fn should_retry(policy: ReconnectPolicy, next_attempt: u32) -> bool {
    match policy {
        ReconnectPolicy::Off => false,
        ReconnectPolicy::MaxAttempts { count } => next_attempt <= count,
        ReconnectPolicy::UntilStopped => true,
    }
}

pub(crate) fn classify_http_status(status: u16) -> FailureKind {
    if status == 401 || status == 403 {
        FailureKind::PermanentAuth
    } else if status == 400 || status == 404 || status == 410 || status == 422 {
        FailureKind::PermanentConfig
    } else {
        FailureKind::TransientTransport
    }
}

#[cfg(test)]
pub(crate) fn classify_chronicle_error(err: &ChronicleError) -> FailureKind {
    match err {
        ChronicleError::AuthenticationFailed { .. } => FailureKind::PermanentAuth,
        ChronicleError::UnsupportedCodec { .. }
        | ChronicleError::InvalidUrl { .. }
        | ChronicleError::InvalidPairingPayload { .. } => FailureKind::PermanentConfig,
        ChronicleError::HttpStatus { status, .. } => classify_http_status(*status),
        ChronicleError::Protocol { .. }
        | ChronicleError::Network { .. }
        | ChronicleError::InvalidState { .. } => FailureKind::TransientTransport,
    }
}

pub(crate) fn classify_ws_connect_error(err: &WsError) -> FailureKind {
    match err {
        WsError::Http(resp) => classify_http_status(resp.status().as_u16()),
        WsError::Url(_) => FailureKind::PermanentConfig,
        _ => FailureKind::TransientTransport,
    }
}

pub(crate) fn classify_protocol_error_code(code: i32) -> FailureKind {
    match v2::ProtocolErrorCode::try_from(code).unwrap_or(v2::ProtocolErrorCode::Unspecified) {
        v2::ProtocolErrorCode::AuthenticationFailed => FailureKind::PermanentAuth,
        v2::ProtocolErrorCode::SystemBusy => FailureKind::TransientBusy,
        v2::ProtocolErrorCode::UnsupportedAudioFormat => FailureKind::PermanentConfig,
        _ => FailureKind::TransientTransport,
    }
}

#[derive(Debug)]
struct LiveAttemptError {
    kind: FailureKind,
    message: String,
    had_session: bool,
}

impl LiveAttemptError {
    fn new(kind: FailureKind, message: impl Into<String>, had_session: bool) -> Self {
        Self {
            kind,
            message: message.into(),
            had_session,
        }
    }
}

// MARK: - Shared Non-Blocking Local Spool State (Task A writes, Task B tails)

#[derive(Clone)]
struct HotPacket {
    seq: u64,
    opus_payload: Vec<u8>,
    captured_at_unix_ms: i64,
    device_monotonic_us: u64,
}

struct RecorderInner {
    writer: Option<CanonicalSpoolWriter>,
    identity: Option<EpochIdentity>,
    hot_ring: VecDeque<HotPacket>,
    total_packets: u64,
    frame_duration_ms: u32,
    framing_errors: u64,
    input_closed: bool,
    stop_reason: Option<RelayStopReason>,
    spool_io_error: Option<String>,
}

struct SharedRecorder {
    inner: Mutex<RecorderInner>,
    notify: Notify,
    spool_dir: Option<PathBuf>,
    config: RelayConfig,
}

impl SharedRecorder {
    fn new(config: RelayConfig, initial_frame_ms: u32) -> Self {
        let spool_dir = config
            .spool_dir
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(PathBuf::from);
        Self {
            inner: Mutex::new(RecorderInner {
                writer: None,
                identity: None,
                hot_ring: VecDeque::with_capacity(HOT_RING_CAPACITY),
                total_packets: 0,
                frame_duration_ms: initial_frame_ms,
                framing_errors: 0,
                input_closed: false,
                stop_reason: None,
                spool_io_error: None,
            }),
            notify: Notify::new(),
            spool_dir,
            config,
        }
    }

    fn record_packet(&self, pkt: CanonicalOpusPacket) {
        let mut guard = self.inner.lock().expect("recorder mutex poisoned");
        if guard.identity.is_none() {
            let identity = EpochIdentity::new(
                &self.config.source_id,
                self.config.device_kind,
                &self.config.display_name,
                pkt.frame_duration_ms,
                self.config.bitrate_bps,
                pkt.captured_at_unix_ms,
            );
            guard.frame_duration_ms = pkt.frame_duration_ms;
            if let Some(dir) = &self.spool_dir {
                match CanonicalSpoolWriter::create(dir, identity.clone()) {
                    Ok(writer) => {
                        guard.writer = Some(writer);
                    }
                    Err(e) => {
                        guard.spool_io_error = Some(e.to_string());
                        log_event("ERROR", "spool", format!("Failed to open live spool: {e}"));
                    }
                }
            }
            guard.identity = Some(identity);
        }

        let seq = if let Some(writer) = guard.writer.as_mut() {
            match writer.append_packet(&pkt) {
                Ok(s) => s,
                Err(e) => {
                    guard.spool_io_error = Some(e.to_string());
                    log_event("ERROR", "spool", format!("Spool write failed: {e}"));
                    guard.total_packets
                }
            }
        } else {
            guard.total_packets
        };

        guard.total_packets = seq + 1;
        if guard.hot_ring.len() >= HOT_RING_CAPACITY {
            guard.hot_ring.pop_front();
        }
        guard.hot_ring.push_back(HotPacket {
            seq,
            opus_payload: pkt.opus_payload,
            captured_at_unix_ms: pkt.captured_at_unix_ms,
            device_monotonic_us: pkt.device_monotonic_us,
        });
        drop(guard);
        self.notify.notify_waiters();
    }

    fn record_framing_error(&self) {
        let mut guard = self.inner.lock().expect("recorder mutex poisoned");
        guard.framing_errors += 1;
    }

    fn mark_input_closed(&self, reason: RelayStopReason) {
        let mut guard = self.inner.lock().expect("recorder mutex poisoned");
        if let Some(writer) = guard.writer.as_mut() {
            let _ = writer.flush();
        }
        guard.input_closed = true;
        guard.stop_reason = Some(reason);
        drop(guard);
        self.notify.notify_waiters();
    }

    fn snapshot_status(&self) -> (Option<EpochIdentity>, u64, u32, u64, bool, Option<RelayStopReason>) {
        let guard = self.inner.lock().expect("recorder mutex poisoned");
        (
            guard.identity.clone(),
            guard.total_packets,
            guard.frame_duration_ms,
            guard.framing_errors,
            guard.input_closed,
            guard.stop_reason,
        )
    }

    /// True if the current epoch has packets buffered from seq=0 without overflowing `hot_ring`.
    fn can_stream_current_epoch_from_start(&self) -> bool {
        let guard = self.inner.lock().expect("recorder mutex poisoned");
        match guard.hot_ring.front() {
            Some(first) => first.seq == 0,
            None => guard.total_packets == 0,
        }
    }

    /// Drain up to `max_packets` hot packets starting at `next_seq`.
    fn take_hot_packets(&self, next_seq: u64, max_packets: usize) -> Vec<HotPacket> {
        let guard = self.inner.lock().expect("recorder mutex poisoned");
        let mut out = Vec::new();
        for pkt in &guard.hot_ring {
            if pkt.seq < next_seq {
                continue;
            }
            if pkt.seq != next_seq + out.len() as u64 {
                break;
            }
            out.push(pkt.clone());
            if out.len() >= max_packets {
                break;
            }
        }
        out
    }

    /// Finalize the current epoch into `.chrn2` (if non-empty) and reset state so the next
    /// arriving packet starts a fresh live epoch at `seq = 0`.
    fn rotate_epoch_for_live(&self) -> Option<PathBuf> {
        let mut guard = self.inner.lock().expect("recorder mutex poisoned");
        let finalized = guard
            .writer
            .take()
            .and_then(|w| w.finalize_for_recovery().ok().flatten());
        guard.identity = None;
        guard.hot_ring.clear();
        guard.total_packets = 0;
        finalized
    }

    /// Delete the active `.part` file once the live WS confirmed 100% durable commit & stop.
    fn discard_confirmed_epoch(&self) {
        let mut guard = self.inner.lock().expect("recorder mutex poisoned");
        if let Some(writer) = guard.writer.take() {
            writer.discard_confirmed();
        }
        guard.identity = None;
        guard.hot_ring.clear();
        guard.total_packets = 0;
    }

    /// Finalize the active `.part` into `.chrn2` on shutdown when not fully confirmed live.
    fn finalize_current_epoch(&self) -> Option<PathBuf> {
        let mut guard = self.inner.lock().expect("recorder mutex poisoned");
        guard
            .writer
            .take()
            .and_then(|w| w.finalize_for_recovery().ok().flatten())
    }
}

// MARK: - Task A: Non-Blocking Local Recorder

async fn run_local_recorder(
    input_mode: RelayInputMode,
    mut rx: mpsc::Receiver<RelayCommand>,
    mut stop_rx: watch::Receiver<Option<RelayStopReason>>,
    shared: Arc<SharedRecorder>,
) {
    let mut framer = BleAudioFramer::new();

    loop {
        if let Some(reason) = *stop_rx.borrow() {
            flush_framer(&mut framer, &shared);
            shared.mark_input_closed(reason);
            return;
        }

        tokio::select! {
            biased;
            changed = stop_rx.changed() => {
                let reason = stop_rx.borrow().unwrap_or(RelayStopReason::UserRequested);
                // Drain any packets already queued in `rx` before finalizing.
                while let Ok(cmd) = rx.try_recv() {
                    process_input_cmd(input_mode, cmd, &mut framer, &shared);
                }
                flush_framer(&mut framer, &shared);
                shared.mark_input_closed(reason);
                let _ = changed;
                return;
            }
            maybe_cmd = rx.recv() => {
                match maybe_cmd {
                    Some(cmd) => process_input_cmd(input_mode, cmd, &mut framer, &shared),
                    None => {
                        flush_framer(&mut framer, &shared);
                        shared.mark_input_closed(RelayStopReason::AudioDisconnect);
                        return;
                    }
                }
            }
        }
    }
}

fn process_input_cmd(
    input_mode: RelayInputMode,
    cmd: RelayCommand,
    framer: &mut BleAudioFramer,
    shared: &SharedRecorder,
) {
    match cmd {
        RelayCommand::RawOpus {
            bytes,
            device_monotonic_us,
            captured_at_unix_ms,
        } => {
            if bytes.len() > 1_500 || bytes.starts_with(b"OggS") {
                shared.record_framing_error();
                return;
            }
            let frame_ms = if input_mode == RelayInputMode::RawOpus20ms {
                20
            } else {
                crate::ble_framing::opus_packet_duration_ms(&bytes).unwrap_or(20) as u32
            };
            if frame_ms != 20 && frame_ms != 60 {
                shared.record_framing_error();
                return;
            }
            shared.record_packet(CanonicalOpusPacket {
                opus_payload: bytes,
                frame_duration_ms: frame_ms,
                device_monotonic_us,
                captured_at_unix_ms,
            });
        }
        RelayCommand::BleNotification {
            bytes,
            device_monotonic_us,
            captured_at_unix_ms,
        } => match framer.push_notification(&bytes, device_monotonic_us, captured_at_unix_ms) {
            Ok(Some(pkt)) => shared.record_packet(pkt),
            Ok(None) => {}
            Err(_) => shared.record_framing_error(),
        },
    }
}

fn flush_framer(framer: &mut BleAudioFramer, shared: &SharedRecorder) {
    match framer.flush() {
        Ok(Some(pkt)) => shared.record_packet(pkt),
        Ok(None) => {}
        Err(_) => shared.record_framing_error(),
    }
}

// MARK: - Task B: Lean Track B Live WebSocket Uplink

#[allow(clippy::too_many_arguments)]
async fn run_session(
    ws_url: String,
    config: RelayConfig,
    rx: mpsc::Receiver<RelayCommand>,
    mut stop_rx: watch::Receiver<Option<RelayStopReason>>,
    mut network_gen_rx: watch::Receiver<u64>,
    token_rx: watch::Receiver<String>,
    listener: Arc<dyn AudioSessionListener>,
    dropped_counter: Arc<AtomicU64>,
) {
    ensure_rustls_provider();
    let initial_frame_ms = if config.input_mode == RelayInputMode::RawOpus20ms {
        20
    } else {
        0
    };
    let shared = Arc::new(SharedRecorder::new(config.clone(), initial_frame_ms));

    let recorder_handle = tokio::spawn(run_local_recorder(
        config.input_mode,
        rx,
        stop_rx.clone(),
        Arc::clone(&shared),
    ));

    let mut attempt: u32 = 0;
    let mut capture_epoch_counter: u64 = 0;
    let mut ws_had_prior_session = false;
    let mut cumulative_packets_sent: u64 = 0;
    let mut cumulative_bytes_sent: u64 = 0;

    let mut final_failure: Option<(String, bool)> = None;

    loop {
        if stop_rx.borrow().is_some() {
            break;
        }

        // If a previous live WS dropped or offline audio exceeded the live hot ring,
        // rotate the interrupted/offline clip into `.chrn2` and dispatch Track A HTTP sync
        // in the background so live WS resumes with 0 ms backlog.
        if ws_had_prior_session || !shared.can_stream_current_epoch_from_start() {
            if let Some(path) = shared.rotate_epoch_for_live() {
                log_event(
                    "INFO",
                    "audio_session",
                    format!(
                        "Rotated offline/interrupted clip {} to Track A HTTP sync before live reconnect",
                        path.display()
                    ),
                );
                spawn_background_track_a_sync(&config, &token_rx);
            }
        }

        listener.on_state_changed(RelayState::Connecting);
        capture_epoch_counter += 1;
        let current_token = token_rx.borrow().clone();

        match run_live_ws_attempt(
            &ws_url,
            &config,
            &current_token,
            capture_epoch_counter,
            &shared,
            &mut stop_rx,
            &mut network_gen_rx,
            &listener,
            &dropped_counter,
            &mut cumulative_packets_sent,
            &mut cumulative_bytes_sent,
        )
        .await
        {
            Ok(LiveExit::CleanStopped { retained_unconfirmed }) => {
                if retained_unconfirmed {
                    spawn_background_track_a_sync(&config, &token_rx);
                }
                break;
            }
            Err(err) => {
                if err.had_session {
                    ws_had_prior_session = true;
                    attempt = 0;
                }
                if stop_rx.borrow().is_some() {
                    break;
                }
                log_event(
                    "WARN",
                    "audio_session",
                    format!("Live WS attempt ended ({:?}): {}", err.kind, err.message),
                );

                if err.kind.is_permanent() {
                    listener.on_error(err.message.clone());
                    final_failure = Some((err.message, err.kind.requires_reauth()));
                    break;
                }

                attempt = attempt.saturating_add(1);
                if !should_retry(config.reconnect_policy, attempt) {
                    listener.on_error(err.message.clone());
                    final_failure = Some((err.message, false));
                    break;
                }

                let wait_secs = if err.kind.is_busy() {
                    busy_backoff_secs(attempt)
                } else {
                    reconnect_backoff_secs(attempt)
                };
                let recording_locally = shared.spool_dir.is_some();
                listener.on_state_changed(RelayState::Reconnecting {
                    attempt,
                    max_attempts: allowed_max_attempts(config.reconnect_policy),
                    next_retry_secs: wait_secs,
                    last_error: err.message,
                    recording_locally,
                    is_server_busy: err.kind.is_busy(),
                });

                // Wait for backoff timer, stop signal, or immediate network-change/retry_now wakeup.
                let sleep = tokio::time::sleep(Duration::from_secs(u64::from(wait_secs)));
                tokio::pin!(sleep);
                tokio::select! {
                    biased;
                    _ = stop_rx.changed() => {
                        if stop_rx.borrow().is_some() {
                            break;
                        }
                    }
                    _ = network_gen_rx.changed() => {
                        log_event("INFO", "audio_session", "Network change/retry_now woke reconnect backoff");
                    }
                    _ = &mut sleep => {}
                }
            }
        }
    }

    // Wait briefly for Task A to finish flushing any queued packets if stop was requested.
    if stop_rx.borrow().is_none() {
        recorder_handle.abort();
    } else {
        let _ = tokio::time::timeout(Duration::from_secs(2), recorder_handle).await;
    }

    // Finalize any unconfirmed local spool clip into `.chrn2` so zero audio is ever lost.
    if let Some(path) = shared.finalize_current_epoch() {
        log_event(
            "INFO",
            "audio_session",
            format!("Finalized unconfirmed clip {} on session exit", path.display()),
        );
        if final_failure.is_none() {
            spawn_background_track_a_sync(&config, &token_rx);
        }
    }

    if let Some((message, requires_reauth)) = final_failure {
        listener.on_state_changed(RelayState::Failed {
            message,
            requires_reauth,
        });
    } else {
        listener.on_state_changed(RelayState::Stopped);
    }
}

fn spawn_background_track_a_sync(config: &RelayConfig, token_rx: &watch::Receiver<String>) {
    let Some(spool_dir) = config.spool_dir.clone().filter(|s| !s.trim().is_empty()) else {
        return;
    };
    let backend_url = config.backend_url.clone();
    let token = token_rx.borrow().clone();
    if token.trim().is_empty() {
        return;
    }
    relay_runtime().spawn(async move {
        match sync_unsent_audio(spool_dir, backend_url, token, None).await {
            Ok(res) => {
                log_event(
                    "INFO",
                    "audio_session",
                    format!(
                        "Background Track A sync done: synced={} failed={} remaining={}",
                        res.synced_clips, res.failed_clips, res.remaining_clips
                    ),
                );
            }
            Err(err) => {
                log_event(
                    "WARN",
                    "audio_session",
                    format!("Background Track A sync error: {err}"),
                );
            }
        }
    });
}

enum LiveExit {
    CleanStopped { retained_unconfirmed: bool },
}

type WsStream =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

#[allow(clippy::too_many_arguments)]
async fn run_live_ws_attempt(
    ws_url: &str,
    config: &RelayConfig,
    bearer_token: &str,
    capture_epoch: u64,
    shared: &SharedRecorder,
    stop_rx: &mut watch::Receiver<Option<RelayStopReason>>,
    network_gen_rx: &mut watch::Receiver<u64>,
    listener: &Arc<dyn AudioSessionListener>,
    dropped_counter: &Arc<AtomicU64>,
    cumulative_packets_sent: &mut u64,
    cumulative_bytes_sent: &mut u64,
) -> Result<LiveExit, LiveAttemptError> {
    // 1. Dial WebSocket with connect timeout + stop/network-change cancellation.
    let mut request = ws_url
        .into_client_request()
        .map_err(|e| LiveAttemptError::new(FailureKind::PermanentConfig, format!("Invalid WS URL: {e}"), false))?;
    request.headers_mut().insert(
        SEC_WEBSOCKET_PROTOCOL,
        AUDIO_V2_SUBPROTOCOL.parse().expect("valid subprotocol header"),
    );

    let (ws_stream, _) = tokio::select! {
        biased;
        _ = stop_rx.changed(), if stop_rx.borrow().is_none() => {
            return Ok(LiveExit::CleanStopped { retained_unconfirmed: false });
        }
        _ = network_gen_rx.changed() => {
            return Err(LiveAttemptError::new(
                FailureKind::TransientTransport,
                "Network changed during connect",
                false,
            ));
        }
        dial = tokio::time::timeout(CONNECT_TIMEOUT, connect_async(request)) => {
            match dial {
                Ok(Ok(pair)) => pair,
                Ok(Err(e)) => {
                    return Err(LiveAttemptError::new(
                        classify_ws_connect_error(&e),
                        format!("WebSocket connect failed: {e}"),
                        false,
                    ));
                }
                Err(_) => {
                    return Err(LiveAttemptError::new(
                        FailureKind::TransientTransport,
                        "WebSocket connect timed out",
                        false,
                    ));
                }
            }
        }
    };

    let (mut ws_sink, mut ws_rx) = ws_stream.split();

    // 2. ClientHello -> ServerHello handshake.
    let hello = build_client_hello(
        bearer_token,
        &config.source_id,
        config.device_kind,
        &config.display_name,
        config.bitrate_bps,
    );
    send_control_json(&mut ws_sink, hello, false).await?;
    await_server_hello(&mut ws_rx).await?;

    // 3. Wait for the first canonical audio packet so we know `stream_id`, `epoch_id`, and `frame_duration_ms`.
    let identity = loop {
        let (maybe_id, _, _, _, input_closed, _) = shared.snapshot_status();
        if let Some(id) = maybe_id {
            break id;
        }
        if input_closed || stop_rx.borrow().is_some() {
            let _ = ws_sink.close().await;
            return Ok(LiveExit::CleanStopped { retained_unconfirmed: false });
        }

        listener.on_state_changed(RelayState::WaitingForAudio);

        let notified = shared.notify.notified();
        tokio::pin!(notified);
        let ping_tick = tokio::time::sleep(WS_PING_INTERVAL);
        tokio::pin!(ping_tick);

        tokio::select! {
            biased;
            _ = stop_rx.changed() => {
                if stop_rx.borrow().is_some() {
                    let _ = ws_sink.close().await;
                    return Ok(LiveExit::CleanStopped { retained_unconfirmed: false });
                }
            }
            _ = &mut notified => {}
            _ = &mut ping_tick => {
                ws_sink
                    .send(WsMessage::Ping(Vec::new().into()))
                    .await
                    .map_err(|e| LiveAttemptError::new(FailureKind::TransientTransport, format!("WS ping failed while waiting for audio: {e}"), false))?;
            }
            incoming = ws_rx.next() => {
                match incoming {
                    Some(Ok(WsMessage::Ping(payload))) => {
                        let _ = ws_sink.send(WsMessage::Pong(payload)).await;
                    }
                    Some(Ok(WsMessage::Pong(_))) => {}
                    Some(Ok(WsMessage::Text(text))) => {
                        if let Ok(ctrl) = decode_server_control_json(&text) {
                            if let Some(v2::server_control::Event::Error(err)) = ctrl.event {
                                return Err(LiveAttemptError::new(
                                    classify_protocol_error_code(err.code),
                                    format!("Server error: {}", err.detail),
                                    false,
                                ));
                            }
                        }
                    }
                    Some(Ok(WsMessage::Close(_))) | None => {
                        return Err(LiveAttemptError::new(
                            FailureKind::TransientTransport,
                            "WebSocket closed while waiting for audio",
                            false,
                        ));
                    }
                    Some(Err(e)) => {
                        return Err(LiveAttemptError::new(
                            FailureKind::TransientTransport,
                            format!("WebSocket error while waiting for audio: {e}"),
                            false,
                        ));
                    }
                    _ => {}
                }
            }
        }
    };

    // 4. Send lean StartCapture with source coordinates (fields 13..17) -> await CaptureStarted.
    let start_ctrl = build_start_capture(capture_epoch, &identity);
    send_control_json(&mut ws_sink, start_ctrl, false).await?;
    let binding = await_capture_started(&mut ws_rx, &mut ws_sink).await?;
    let capture_session_id = binding
        .capture_session_id
        .as_ref()
        .map(|s| s.value.clone())
        .unwrap_or_default();

    log_event(
        "INFO",
        "audio_session",
        format!(
            "Track B live WS active: session={} stream={} epoch={} ({}ms Opus)",
            capture_session_id, identity.stream_id, identity.encoder_epoch, identity.frame_duration_ms
        ),
    );
    listener.on_state_changed(RelayState::Streaming {
        capture_session_id: capture_session_id.clone(),
        frame_duration_ms: identity.frame_duration_ms,
    });

    // 5. Stream raw Opus packets freely with feed() + batch flush(), listening for CaptureChunkCommitted.
    let mut clock = MonotonicClockTracker::default();
    let fallback_step_us = u64::from(identity.frame_duration_ms) * 1_000;
    let mut next_seq: u64 = 0;
    let mut committed_ranges: Vec<[u64; 2]> = Vec::new();
    let mut last_stats_at = Instant::now();
    let mut last_pong_at = Instant::now();
    let mut awaiting_probe_pong: Option<Instant> = None;
    let mut ping_interval = tokio::time::interval(WS_PING_INTERVAL);
    ping_interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    ping_interval.tick().await;

    loop {
        // Drain any immediately available hot packets in a single batched TCP/TLS flush!
        let batch = shared.take_hot_packets(next_seq, LIVE_DRAIN_BATCH_MAX);
        if !batch.is_empty() {
            for pkt in &batch {
                let offset_us = clock.next_offset_us(pkt.device_monotonic_us, fallback_step_us);
                let envelope = v2::MediaEnvelope {
                    media: Some(v2::media_envelope::Media::Capture(v2::CaptureMediaPacket {
                        binding: Some(binding.clone()),
                        sequence: pkt.seq,
                        captured_at: Some(timestamp_from_unix_ms(pkt.captured_at_unix_ms)),
                        monotonic_offset_us: offset_us,
                        delivery_class: v2::DeliveryClass::Live as i32,
                        opus_payload: pkt.opus_payload.clone(),
                        device_monotonic_timestamp_us: Some(pkt.device_monotonic_us),
                    })),
                };
                let wire = encode_media_envelope(&envelope);
                *cumulative_bytes_sent = cumulative_bytes_sent.saturating_add(wire.len() as u64);
                *cumulative_packets_sent = cumulative_packets_sent.saturating_add(1);
                ws_sink
                    .feed(WsMessage::Binary(wire.into()))
                    .await
                    .map_err(|e| {
                        LiveAttemptError::new(
                            FailureKind::TransientTransport,
                            format!("WS feed failed: {e}"),
                            true,
                        )
                    })?;
                next_seq = pkt.seq + 1;
            }
            ws_sink.flush().await.map_err(|e| {
                LiveAttemptError::new(
                    FailureKind::TransientTransport,
                    format!("WS flush failed: {e}"),
                    true,
                )
            })?;

            if last_stats_at.elapsed() >= Duration::from_millis(500) {
                last_stats_at = Instant::now();
                let (_, total_pkts, frame_ms, framing_errors, _, _) = shared.snapshot_status();
                listener.on_stats(RelayStats {
                    packets_sent: *cumulative_packets_sent,
                    bytes_sent: *cumulative_bytes_sent,
                    frame_duration_ms: frame_ms,
                    dropped_queue_packets: dropped_counter.load(Ordering::Relaxed),
                    spooled_packets: total_pkts,
                    framing_errors,
                });
            }
            continue;
        }

        // Check if Task A has finished draining after a stop request.
        let (_, total_pkts, _, _, input_closed, stop_reason) = shared.snapshot_status();
        if input_closed && next_seq >= total_pkts {
            let reason = stop_reason.unwrap_or(RelayStopReason::UserRequested);
            listener.on_state_changed(RelayState::Stopping);
            let stop_ctrl = wrap_client_control(v2::client_control::Event::StopCapture(
                v2::StopCapture {
                    binding: Some(binding.clone()),
                    reason: v2::StopReason::from(reason) as i32,
                },
            ));
            let _ = send_control_json(&mut ws_sink, stop_ctrl, true).await;

            let stopped_ok = await_capture_stopped(
                &mut ws_rx,
                &mut ws_sink,
                &mut committed_ranges,
                listener,
            )
            .await;

            let _ = ws_sink.close().await;

            let covered = covered_packet_count(&committed_ranges, total_pkts);
            let retained_unconfirmed = if stopped_ok && (total_pkts == 0 || covered >= total_pkts) {
                shared.discard_confirmed_epoch();
                log_event(
                    "INFO",
                    "audio_session",
                    format!(
                        "Clean live stop confirmed: covered={covered}/{total_pkts}; local spool deleted"
                    ),
                );
                false
            } else {
                log_event(
                    "WARN",
                    "audio_session",
                    format!(
                        "Live stop incomplete (stopped_ok={stopped_ok}, covered={covered}/{total_pkts}); retaining spool for Track A sync"
                    ),
                );
                shared.finalize_current_epoch().is_some()
            };
            return Ok(LiveExit::CleanStopped { retained_unconfirmed });
        }

        // Check liveness probe / pong deadlines.
        if let Some(probe_sent_at) = awaiting_probe_pong {
            if probe_sent_at.elapsed() >= WS_PROBE_PONG_TIMEOUT {
                return Err(LiveAttemptError::new(
                    FailureKind::TransientTransport,
                    "Live WebSocket failed fast post-network-change probe",
                    true,
                ));
            }
        }
        if last_pong_at.elapsed() >= WS_PING_INTERVAL + WS_PONG_TIMEOUT {
            return Err(LiveAttemptError::new(
                FailureKind::TransientTransport,
                "Live WebSocket keepalive pong timeout",
                true,
            ));
        }

        let notified = shared.notify.notified();
        tokio::pin!(notified);

        tokio::select! {
            biased;
            _ = &mut notified => {}
            _ = network_gen_rx.changed() => {
                // Network path changed: probe existing socket with a Ping; drop fast if dead.
                ws_sink
                    .send(WsMessage::Ping(b"probe".to_vec().into()))
                    .await
                    .map_err(|e| LiveAttemptError::new(FailureKind::TransientTransport, format!("Post-network-change probe failed: {e}"), true))?;
                awaiting_probe_pong = Some(Instant::now());
            }
            _ = ping_interval.tick() => {
                ws_sink
                    .send(WsMessage::Ping(Vec::new().into()))
                    .await
                    .map_err(|e| LiveAttemptError::new(FailureKind::TransientTransport, format!("Keepalive ping failed: {e}"), true))?;
            }
            incoming = ws_rx.next() => {
                match incoming {
                    Some(Ok(WsMessage::Ping(payload))) => {
                        last_pong_at = Instant::now();
                        let _ = ws_sink.send(WsMessage::Pong(payload)).await;
                    }
                    Some(Ok(WsMessage::Pong(_))) => {
                        last_pong_at = Instant::now();
                        awaiting_probe_pong = None;
                    }
                    Some(Ok(WsMessage::Text(text))) => {
                        last_pong_at = Instant::now();
                        awaiting_probe_pong = None;
                        handle_live_server_control(&text, &mut committed_ranges, listener)?;
                    }
                    Some(Ok(WsMessage::Binary(_))) => {
                        last_pong_at = Instant::now();
                    }
                    Some(Ok(WsMessage::Close(frame))) => {
                        let detail = frame
                            .map(|f| format!("code={} reason={}", f.code, f.reason))
                            .unwrap_or_else(|| "no close frame".into());
                        return Err(LiveAttemptError::new(
                            FailureKind::TransientTransport,
                            format!("Server closed WebSocket ({detail})"),
                            true,
                        ));
                    }
                    Some(Err(e)) => {
                        return Err(LiveAttemptError::new(
                            FailureKind::TransientTransport,
                            format!("WebSocket read error: {e}"),
                            true,
                        ));
                    }
                    None => {
                        return Err(LiveAttemptError::new(
                            FailureKind::TransientTransport,
                            "WebSocket stream ended",
                            true,
                        ));
                    }
                    _ => {}
                }
            }
        }
    }
}

fn handle_live_server_control(
    text: &str,
    committed_ranges: &mut Vec<[u64; 2]>,
    listener: &Arc<dyn AudioSessionListener>,
) -> Result<(), LiveAttemptError> {
    let ctrl = decode_server_control_json(text).map_err(|e| {
        LiveAttemptError::new(
            FailureKind::TransientTransport,
            format!("Malformed ServerControl: {e}"),
            true,
        )
    })?;
    match ctrl.event {
        Some(v2::server_control::Event::CaptureChunkCommitted(ack)) => {
            if ack.seq_end > ack.seq_start {
                committed_ranges.push([ack.seq_start, ack.seq_end]);
            }
        }
        Some(v2::server_control::Event::TranscriptUpdate(tx)) => {
            if !tx.text.trim().is_empty() {
                listener.on_transcript(LiveTranscript {
                    text: tx.text,
                    is_final: tx.is_final,
                    speaker_name: tx.speaker_name,
                });
            }
        }
        Some(v2::server_control::Event::Error(err)) => {
            return Err(LiveAttemptError::new(
                classify_protocol_error_code(err.code),
                format!("Server protocol error: {}", err.detail),
                true,
            ));
        }
        _ => {}
    }
    Ok(())
}

async fn send_control_json(
    ws_sink: &mut futures_util::stream::SplitSink<WsStream, WsMessage>,
    msg: v2::ClientControl,
    had_session: bool,
) -> Result<(), LiveAttemptError> {
    let json = encode_client_control_json(&msg).map_err(|e| {
        LiveAttemptError::new(FailureKind::PermanentConfig, e.to_string(), had_session)
    })?;
    ws_sink
        .send(WsMessage::Text(json.into()))
        .await
        .map_err(|e| {
            LiveAttemptError::new(
                FailureKind::TransientTransport,
                format!("WS send control failed: {e}"),
                had_session,
            )
        })
}

async fn await_server_hello(
    ws_rx: &mut futures_util::stream::SplitStream<WsStream>,
) -> Result<v2::ServerHello, LiveAttemptError> {
    let deadline = tokio::time::sleep(HANDSHAKE_TIMEOUT);
    tokio::pin!(deadline);

    loop {
        tokio::select! {
            _ = &mut deadline => {
                return Err(LiveAttemptError::new(
                    FailureKind::TransientTransport,
                    "Timed out waiting for ServerHello",
                    false,
                ));
            }
            incoming = ws_rx.next() => {
                match incoming {
                    Some(Ok(WsMessage::Text(text))) => {
                        let ctrl = decode_server_control_json(&text).map_err(|e| {
                            LiveAttemptError::new(FailureKind::TransientTransport, format!("Invalid ServerHello JSON: {e}"), false)
                        })?;
                        match ctrl.event {
                            Some(v2::server_control::Event::Hello(hello)) => return Ok(hello),
                            Some(v2::server_control::Event::Error(err)) => {
                                return Err(LiveAttemptError::new(
                                    classify_protocol_error_code(err.code),
                                    format!("Handshake rejected: {}", err.detail),
                                    false,
                                ));
                            }
                            _ => {}
                        }
                    }
                    Some(Ok(WsMessage::Close(frame))) => {
                        let code = frame.as_ref().map(|f| u16::from(f.code)).unwrap_or(1006);
                        let kind = if code == 1008 {
                            FailureKind::PermanentAuth
                        } else {
                            FailureKind::TransientTransport
                        };
                        return Err(LiveAttemptError::new(
                            kind,
                            format!("Server closed connection during hello (code {code})"),
                            false,
                        ));
                    }
                    Some(Err(e)) => {
                        return Err(LiveAttemptError::new(
                            FailureKind::TransientTransport,
                            format!("WebSocket error during hello: {e}"),
                            false,
                        ));
                    }
                    None => {
                        return Err(LiveAttemptError::new(
                            FailureKind::TransientTransport,
                            "WebSocket closed before ServerHello",
                            false,
                        ));
                    }
                    _ => {}
                }
            }
        }
    }
}

async fn await_capture_started(
    ws_rx: &mut futures_util::stream::SplitStream<WsStream>,
    ws_sink: &mut futures_util::stream::SplitSink<WsStream, WsMessage>,
) -> Result<v2::CaptureBinding, LiveAttemptError> {
    let deadline = tokio::time::sleep(HANDSHAKE_TIMEOUT);
    tokio::pin!(deadline);

    loop {
        tokio::select! {
            _ = &mut deadline => {
                return Err(LiveAttemptError::new(
                    FailureKind::TransientTransport,
                    "Timed out waiting for CaptureStarted",
                    false,
                ));
            }
            incoming = ws_rx.next() => {
                match incoming {
                    Some(Ok(WsMessage::Ping(payload))) => {
                        let _ = ws_sink.send(WsMessage::Pong(payload)).await;
                    }
                    Some(Ok(WsMessage::Text(text))) => {
                        let ctrl = decode_server_control_json(&text).map_err(|e| {
                            LiveAttemptError::new(FailureKind::TransientTransport, format!("Invalid CaptureStarted JSON: {e}"), false)
                        })?;
                        match ctrl.event {
                            Some(v2::server_control::Event::CaptureStarted(started)) => {
                                return started.binding.ok_or_else(|| {
                                    LiveAttemptError::new(
                                        FailureKind::TransientTransport,
                                        "CaptureStarted missing binding",
                                        false,
                                    )
                                });
                            }
                            Some(v2::server_control::Event::Error(err)) => {
                                return Err(LiveAttemptError::new(
                                    classify_protocol_error_code(err.code),
                                    format!("StartCapture rejected: {}", err.detail),
                                    false,
                                ));
                            }
                            _ => {}
                        }
                    }
                    Some(Ok(WsMessage::Close(_))) | None => {
                        return Err(LiveAttemptError::new(
                            FailureKind::TransientTransport,
                            "WebSocket closed before CaptureStarted",
                            false,
                        ));
                    }
                    Some(Err(e)) => {
                        return Err(LiveAttemptError::new(
                            FailureKind::TransientTransport,
                            format!("WebSocket error before CaptureStarted: {e}"),
                            false,
                        ));
                    }
                    _ => {}
                }
            }
        }
    }
}

async fn await_capture_stopped(
    ws_rx: &mut futures_util::stream::SplitStream<WsStream>,
    ws_sink: &mut futures_util::stream::SplitSink<WsStream, WsMessage>,
    committed_ranges: &mut Vec<[u64; 2]>,
    listener: &Arc<dyn AudioSessionListener>,
) -> bool {
    let deadline = tokio::time::sleep(STOP_ACK_TIMEOUT);
    tokio::pin!(deadline);

    loop {
        tokio::select! {
            _ = &mut deadline => return false,
            incoming = ws_rx.next() => {
                match incoming {
                    Some(Ok(WsMessage::Ping(payload))) => {
                        let _ = ws_sink.send(WsMessage::Pong(payload)).await;
                    }
                    Some(Ok(WsMessage::Text(text))) => {
                        let Ok(ctrl) = decode_server_control_json(&text) else {
                            continue;
                        };
                        match ctrl.event {
                            Some(v2::server_control::Event::CaptureChunkCommitted(ack)) => {
                                if ack.seq_end > ack.seq_start {
                                    committed_ranges.push([ack.seq_start, ack.seq_end]);
                                }
                            }
                            Some(v2::server_control::Event::TranscriptUpdate(tx)) => {
                                if !tx.text.trim().is_empty() {
                                    listener.on_transcript(LiveTranscript {
                                        text: tx.text,
                                        is_final: tx.is_final,
                                        speaker_name: tx.speaker_name,
                                    });
                                }
                            }
                            Some(v2::server_control::Event::CaptureStopped(_)) => return true,
                            Some(v2::server_control::Event::Error(_)) => return false,
                            _ => {}
                        }
                    }
                    Some(Ok(WsMessage::Close(_))) | Some(Err(_)) | None => return false,
                    _ => {}
                }
            }
        }
    }
}

pub(crate) fn build_client_hello(
    bearer_token: &str,
    source_id: &str,
    device_kind: CaptureSourceKind,
    display_name: &str,
    bitrate_bps: u32,
) -> v2::ClientControl {
    wrap_client_control(v2::client_control::Event::Hello(v2::ClientHello {
        bearer_token: bearer_token.to_string(),
        source_id: Some(v2::CaptureSourceId {
            value: source_id.to_string(),
        }),
        device_kind: v2::DeviceKind::from(device_kind) as i32,
        display_name: display_name.to_string(),
        supported_uplink: vec![
            opus_audio_spec(20, bitrate_bps),
            opus_audio_spec(60, bitrate_bps),
        ],
        supported_downlink: Vec::new(),
    }))
}

pub(crate) fn build_start_capture(capture_epoch: u64, identity: &EpochIdentity) -> v2::ClientControl {
    let profile = match identity.device_kind {
        CaptureSourceKind::IosPhone | CaptureSourceKind::AndroidPhone => {
            v2::ProcessingProfile::Ambient
        }
        CaptureSourceKind::Omi | CaptureSourceKind::Neo => v2::ProcessingProfile::SourceNative,
    };
    wrap_client_control(v2::client_control::Event::StartCapture(v2::StartCapture {
        capture_epoch,
        processing_profile: profile as i32,
        data_purpose: v2::DataPurpose::NormalCapture as i32,
        delivery_class: v2::DeliveryClass::Live as i32,
        audio_spec: Some(opus_audio_spec(
            identity.frame_duration_ms,
            identity.bitrate_bps,
        )),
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
    }))
}

#[cfg(test)]
pub(crate) fn build_sample_client_hello_json(
    bearer_token: &str,
    source_id: &str,
    device_kind: CaptureSourceKind,
    display_name: &str,
) -> Result<String, ChronicleError> {
    encode_client_control_json(&build_client_hello(
        bearer_token,
        source_id,
        device_kind,
        display_name,
        24_000,
    ))
}

#[cfg(test)]
pub(crate) fn build_sample_start_capture_json(identity: &EpochIdentity) -> Result<String, ChronicleError> {
    encode_client_control_json(&build_start_capture(1, identity))
}

#[cfg(test)]
pub(crate) fn build_sample_media_envelope_bytes(
    session_id: &str,
    sequence: u64,
    opus_payload: Vec<u8>,
) -> Vec<u8> {
    encode_media_envelope(&v2::MediaEnvelope {
        media: Some(v2::media_envelope::Media::Capture(v2::CaptureMediaPacket {
            binding: Some(v2::CaptureBinding {
                capture_session_id: Some(v2::CaptureSessionId {
                    value: session_id.to_string(),
                }),
                voice_session_id: None,
                capture_epoch: 1,
            }),
            sequence,
            captured_at: Some(timestamp_from_unix_ms(1_796_860_800_000)),
            monotonic_offset_us: sequence * 20_000,
            delivery_class: v2::DeliveryClass::Live as i32,
            opus_payload,
            device_monotonic_timestamp_us: Some(sequence * 20_000),
        })),
    })
}
