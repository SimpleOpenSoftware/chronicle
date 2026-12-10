use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{BufRead, BufReader, BufWriter, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime};

use futures_util::stream::{self, StreamExt};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::ble_framing::{CanonicalOpusPacket, CaptureSourceKind};
use crate::error::ChronicleError;
use crate::logs::log_event;
use crate::segment_sync::{
    context_packets_for_duration, covered_packet_count, encode_chrn_v1_segment,
    packets_per_chunk, plan_aligned_segments, uncovered_packet_ranges, EpochCoverage,
    SegmentHttpError, SegmentSyncClient, DEFAULT_ENCODER_DELAY_SAMPLES_48KHZ,
    SEGMENT_UPLOAD_CONCURRENCY,
};

/// Maximum total size of finalized local audio spool clips on disk (250 MiB).
pub const MAX_SPOOL_BYTES: u64 = 250 * 1024 * 1024;

const SPOOL_MAGIC: &[u8; 6] = b"CHRN2\n";
const RECORD_HEADER_LEN: usize = 8 + 8 + 4;
const MAX_OPUS_RECORD_BYTES: usize = 1_500;
const EMPTY_PART_CLEANUP_SECS: u64 = 5;
const PROGRESS_THROTTLE_MS: u64 = 200;
const MAX_TRANSIENT_ATTEMPTS: usize = 3;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EpochIdentity {
    pub source_id: String,
    pub device_kind: CaptureSourceKind,
    pub display_name: String,
    pub stream_id: String,
    pub encoder_epoch: String,
    pub frame_duration_ms: u32,
    pub bitrate_bps: u32,
    pub started_at_unix_ms: i64,
}

impl EpochIdentity {
    pub fn new(
        source_id: &str,
        device_kind: CaptureSourceKind,
        display_name: &str,
        frame_duration_ms: u32,
        bitrate_bps: u32,
        started_at_unix_ms: i64,
    ) -> Self {
        Self {
            source_id: source_id.to_string(),
            device_kind,
            display_name: display_name.to_string(),
            stream_id: Uuid::new_v4().simple().to_string(),
            encoder_epoch: Uuid::new_v4().simple().to_string(),
            frame_duration_ms,
            bitrate_bps,
            started_at_unix_ms,
        }
    }

    pub fn continuation_epoch_id(&self, split_at_packet: u64) -> String {
        let suffix = format!("-c{split_at_packet}");
        let max_prefix = 128usize.saturating_sub(suffix.len());
        let prefix: String = self.encoder_epoch.chars().take(max_prefix).collect();
        format!("{prefix}{suffix}")
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SpoolPacket {
    pub captured_at_unix_ms: i64,
    pub device_monotonic_us: u64,
    pub opus_payload: Vec<u8>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SpoolClip {
    pub path: PathBuf,
    pub clip_id: String,
    pub identity: EpochIdentity,
    pub packets: Vec<SpoolPacket>,
    pub file_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct UnsentAudioSummary {
    pub clip_count: u32,
    pub total_duration_secs: u32,
    pub total_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SyncProgress {
    pub synced_clips: u32,
    pub total_clips: u32,
    pub synced_bytes: u64,
    pub total_bytes: u64,
    pub current_clip_index: u32,
    pub current_clip_packets_synced: u64,
    pub current_clip_packets_total: u64,
    pub current_clip_bytes_synced: u64,
    pub current_clip_bytes_total: u64,
    pub bytes_per_sec: u64,
    pub current_detail: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SyncAudioResult {
    pub synced_clips: u32,
    pub failed_clips: u32,
    pub remaining_clips: u32,
    pub synced_bytes: u64,
    pub total_bytes: u64,
    pub remaining_synced_bytes: u64,
    pub remaining_total_bytes: u64,
    pub last_error: Option<String>,
}

#[uniffi::export(with_foreign)]
pub trait SyncProgressListener: Send + Sync {
    fn on_progress(&self, progress: SyncProgress);
}

static OPEN_PART_FILES: OnceLock<Mutex<HashSet<PathBuf>>> = OnceLock::new();
static SPOOL_SYNC_LOCKS: OnceLock<Mutex<HashMap<PathBuf, Arc<tokio::sync::Mutex<()>>>>> =
    OnceLock::new();

fn open_parts() -> &'static Mutex<HashSet<PathBuf>> {
    OPEN_PART_FILES.get_or_init(|| Mutex::new(HashSet::new()))
}

fn spool_sync_lock(spool_dir: &Path) -> Arc<tokio::sync::Mutex<()>> {
    let map_lock = SPOOL_SYNC_LOCKS.get_or_init(|| Mutex::new(HashMap::new()));
    let mut map = map_lock.lock().expect("spool sync lock map poisoned");
    Arc::clone(
        map.entry(spool_dir.to_path_buf())
            .or_insert_with(|| Arc::new(tokio::sync::Mutex::new(()))),
    )
}

fn register_open_part(path: &Path) {
    if let Ok(mut set) = open_parts().lock() {
        set.insert(path.to_path_buf());
    }
}

fn unregister_open_part(path: &Path) {
    if let Ok(mut set) = open_parts().lock() {
        set.remove(path);
    }
}

fn is_open_part(path: &Path) -> bool {
    open_parts()
        .lock()
        .map(|set| set.contains(path))
        .unwrap_or(false)
}

/// Active local spool file writer for one capture epoch.
///
/// Writes to `<clip_id>.part` while recording so background sync ignores it.
/// On confirmed full live commit, delete it via `discard_confirmed`.
/// On stop/disconnect with uncommitted packets, call `finalize_for_recovery` to atomically
/// rename it to `<clip_id>.chrn2` for Track A parallel HTTP sync.
pub struct CanonicalSpoolWriter {
    spool_dir: PathBuf,
    part_path: PathBuf,
    final_path: PathBuf,
    clip_id: String,
    identity: EpochIdentity,
    writer: Option<BufWriter<File>>,
    packet_count: u64,
    bytes_written: u64,
    closed: bool,
}

impl CanonicalSpoolWriter {
    pub fn create(spool_dir: &Path, identity: EpochIdentity) -> Result<Self, ChronicleError> {
        fs::create_dir_all(spool_dir).map_err(|e| ChronicleError::InvalidState {
            message: format!("Failed to create spool directory: {e}"),
        })?;

        let clip_id = format!(
            "clip_{}_{}",
            identity.started_at_unix_ms.max(0),
            &identity.encoder_epoch[..8.min(identity.encoder_epoch.len())]
        );
        let part_path = spool_dir.join(format!("{clip_id}.part"));
        let final_path = spool_dir.join(format!("{clip_id}.chrn2"));

        let file = File::create(&part_path).map_err(|e| ChronicleError::InvalidState {
            message: format!("Failed to create spool file: {e}"),
        })?;
        let mut writer = BufWriter::new(file);

        let header_json =
            serde_json::to_string(&identity).map_err(|e| ChronicleError::InvalidState {
                message: format!("Failed to serialize spool header: {e}"),
            })?;
        writer
            .write_all(SPOOL_MAGIC)
            .and_then(|_| writer.write_all(header_json.as_bytes()))
            .and_then(|_| writer.write_all(b"\n"))
            .and_then(|_| writer.flush())
            .map_err(|e| ChronicleError::InvalidState {
                message: format!("Failed to write spool header: {e}"),
            })?;

        let bytes_written = (SPOOL_MAGIC.len() + header_json.len() + 1) as u64;
        register_open_part(&part_path);
        log_event(
            "INFO",
            "spool",
            format!(
                "Opened local spool clip {clip_id} (stream={}, epoch={}, {}ms Opus)",
                identity.stream_id, identity.encoder_epoch, identity.frame_duration_ms
            ),
        );

        Ok(Self {
            spool_dir: spool_dir.to_path_buf(),
            part_path,
            final_path,
            clip_id,
            identity,
            writer: Some(writer),
            packet_count: 0,
            bytes_written,
            closed: false,
        })
    }

    pub fn identity(&self) -> &EpochIdentity {
        &self.identity
    }

    pub fn packet_count(&self) -> u64 {
        self.packet_count
    }

    /// Append one canonical Opus packet and return its 0-based epoch sequence number.
    pub fn append_packet(&mut self, pkt: &CanonicalOpusPacket) -> Result<u64, ChronicleError> {
        if self.closed {
            return Err(ChronicleError::InvalidState {
                message: "Cannot append to closed spool segment".into(),
            });
        }
        if pkt.opus_payload.is_empty() || pkt.opus_payload.len() > MAX_OPUS_RECORD_BYTES {
            return Err(ChronicleError::protocol(format!(
                "Invalid Opus payload length for spool: {}",
                pkt.opus_payload.len()
            )));
        }

        let seq = self.packet_count;
        let writer = self.writer.as_mut().ok_or_else(|| ChronicleError::InvalidState {
            message: "Spool writer unavailable".into(),
        })?;

        let mut rec_hdr = [0u8; RECORD_HEADER_LEN];
        rec_hdr[0..8].copy_from_slice(&pkt.captured_at_unix_ms.to_le_bytes());
        rec_hdr[8..16].copy_from_slice(&pkt.device_monotonic_us.to_le_bytes());
        rec_hdr[16..20].copy_from_slice(&(pkt.opus_payload.len() as u32).to_le_bytes());

        writer
            .write_all(&rec_hdr)
            .and_then(|_| writer.write_all(&pkt.opus_payload))
            .map_err(|e| ChronicleError::InvalidState {
                message: format!("Failed to write spool packet: {e}"),
            })?;

        self.packet_count += 1;
        self.bytes_written += (RECORD_HEADER_LEN + pkt.opus_payload.len()) as u64;

        if self.packet_count % 25 == 0 {
            let _ = writer.flush();
        }
        Ok(seq)
    }

    pub fn flush(&mut self) -> Result<(), ChronicleError> {
        if let Some(writer) = self.writer.as_mut() {
            writer.flush().map_err(|e| ChronicleError::InvalidState {
                message: format!("Failed to flush spool: {e}"),
            })?;
        }
        Ok(())
    }

    /// Delete the local spool file once the server has durably committed and sealed the entire epoch.
    pub fn discard_confirmed(mut self) {
        self.closed = true;
        if let Some(mut writer) = self.writer.take() {
            let _ = writer.flush();
        }
        unregister_open_part(&self.part_path);
        let _ = fs::remove_file(&self.part_path);
        let _ = fs::remove_file(&self.final_path);
        log_event(
            "INFO",
            "spool",
            format!(
                "Deleted confirmed live spool clip {} ({} packets)",
                self.clip_id, self.packet_count
            ),
        );
    }

    /// Flush and atomically rename `.part` -> `.chrn2` so Track A HTTP sync uploads remaining audio.
    pub fn finalize_for_recovery(mut self) -> Result<Option<PathBuf>, ChronicleError> {
        self.closed = true;
        if let Some(mut writer) = self.writer.take() {
            let _ = writer.flush();
        }
        unregister_open_part(&self.part_path);

        if self.packet_count == 0 {
            let _ = fs::remove_file(&self.part_path);
            return Ok(None);
        }

        fs::rename(&self.part_path, &self.final_path).map_err(|e| {
            ChronicleError::InvalidState {
                message: format!("Failed to finalize spool clip: {e}"),
            }
        })?;

        let evicted = enforce_spool_cap(&self.spool_dir, MAX_SPOOL_BYTES);
        log_event(
            "INFO",
            "spool",
            format!(
                "Retained local spool clip {} for Track A sync ({} packets, {} bytes, evicted={})",
                self.clip_id, self.packet_count, self.bytes_written, evicted
            ),
        );
        Ok(Some(self.final_path.clone()))
    }
}

impl Drop for CanonicalSpoolWriter {
    fn drop(&mut self) {
        if !self.closed {
            self.closed = true;
            if let Some(mut writer) = self.writer.take() {
                let _ = writer.flush();
            }
            unregister_open_part(&self.part_path);
            if self.packet_count > 0 {
                let _ = fs::rename(&self.part_path, &self.final_path);
                let _ = enforce_spool_cap(&self.spool_dir, MAX_SPOOL_BYTES);
            } else {
                let _ = fs::remove_file(&self.part_path);
            }
        }
    }
}

/// Recover orphaned `.part` files (not actively open by a running session) into `.chrn2` clips.
pub(crate) fn recover_orphaned_parts(spool_dir: &Path) {
    let Ok(entries) = fs::read_dir(spool_dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("part") {
            continue;
        }
        if is_open_part(&path) {
            continue;
        }
        let age_secs = entry
            .metadata()
            .ok()
            .and_then(|m| m.modified().ok())
            .and_then(|t| SystemTime::now().duration_since(t).ok())
            .map(|d| d.as_secs())
            .unwrap_or(EMPTY_PART_CLEANUP_SECS);

        match read_clip_file(&path) {
            Ok(Some(clip)) if !clip.packets.is_empty() => {
                let final_path = path.with_extension("chrn2");
                if fs::rename(&path, &final_path).is_ok() {
                    log_event(
                        "INFO",
                        "spool",
                        format!(
                            "Recovered orphaned local clip {} ({} packets)",
                            clip.clip_id,
                            clip.packets.len()
                        ),
                    );
                }
            }
            _ => {
                if age_secs >= EMPTY_PART_CLEANUP_SECS {
                    let _ = fs::remove_file(&path);
                }
            }
        }
    }
}

pub(crate) fn read_clip_file(path: &Path) -> Result<Option<SpoolClip>, ChronicleError> {
    let meta = match fs::metadata(path) {
        Ok(m) => m,
        Err(_) => return Ok(None),
    };
    let file_bytes = meta.len();
    let file = File::open(path).map_err(|e| ChronicleError::InvalidState {
        message: format!("Failed to open spool file: {e}"),
    })?;
    let mut reader = BufReader::new(file);

    let mut magic = [0u8; 6];
    if reader.read_exact(&mut magic).is_err() || &magic != SPOOL_MAGIC {
        return Ok(None);
    }

    let mut header_line = String::new();
    if reader.read_line(&mut header_line).is_err() {
        return Ok(None);
    }
    let identity: EpochIdentity = match serde_json::from_str(header_line.trim()) {
        Ok(id) => id,
        Err(_) => return Ok(None),
    };
    if identity.frame_duration_ms != 20 && identity.frame_duration_ms != 60 {
        return Ok(None);
    }

    let mut packets = Vec::new();
    let mut rec_hdr = [0u8; RECORD_HEADER_LEN];
    loop {
        match reader.read_exact(&mut rec_hdr) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof => break,
            Err(_) => break,
        }
        let captured_at_unix_ms = i64::from_le_bytes(rec_hdr[0..8].try_into().unwrap());
        let device_monotonic_us = u64::from_le_bytes(rec_hdr[8..16].try_into().unwrap());
        let payload_len = u32::from_le_bytes(rec_hdr[16..20].try_into().unwrap()) as usize;
        if payload_len == 0 || payload_len > MAX_OPUS_RECORD_BYTES {
            break;
        }
        let mut opus_payload = vec![0u8; payload_len];
        if reader.read_exact(&mut opus_payload).is_err() {
            break;
        }
        packets.push(SpoolPacket {
            captured_at_unix_ms,
            device_monotonic_us,
            opus_payload,
        });
    }

    let clip_id = path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("clip")
        .to_string();

    Ok(Some(SpoolClip {
        path: path.to_path_buf(),
        clip_id,
        identity,
        packets,
        file_bytes,
    }))
}

pub(crate) fn list_finalized_clips(spool_dir: &Path) -> Vec<SpoolClip> {
    recover_orphaned_parts(spool_dir);
    let Ok(entries) = fs::read_dir(spool_dir) else {
        return Vec::new();
    };
    let mut clips = Vec::new();
    for entry in entries.flatten() {
        let path = entry.path();
        if path.extension().and_then(|e| e.to_str()) != Some("chrn2") {
            continue;
        }
        match read_clip_file(&path) {
            Ok(Some(clip)) if !clip.packets.is_empty() => clips.push(clip),
            _ => {
                let _ = fs::remove_file(&path);
            }
        }
    }
    clips.sort_by(|a, b| {
        a.identity
            .started_at_unix_ms
            .cmp(&b.identity.started_at_unix_ms)
            .then_with(|| a.clip_id.cmp(&b.clip_id))
    });
    clips
}

pub(crate) fn enforce_spool_cap(spool_dir: &Path, max_bytes: u64) -> u32 {
    let clips = list_finalized_clips(spool_dir);
    let mut total: u64 = clips.iter().map(|c| c.file_bytes).sum();
    let mut evicted = 0u32;
    for clip in clips {
        if total <= max_bytes {
            break;
        }
        if fs::remove_file(&clip.path).is_ok() {
            total = total.saturating_sub(clip.file_bytes);
            evicted += 1;
        }
    }
    evicted
}

#[uniffi::export]
pub fn get_unsent_audio_summary(spool_dir: String) -> UnsentAudioSummary {
    let dir = Path::new(spool_dir.trim());
    if spool_dir.trim().is_empty() || !dir.exists() {
        return UnsentAudioSummary {
            clip_count: 0,
            total_duration_secs: 0,
            total_bytes: 0,
        };
    }
    let clips = list_finalized_clips(dir);
    let clip_count = clips.len() as u32;
    let total_bytes: u64 = clips.iter().map(|c| c.file_bytes).sum();
    let total_ms: u64 = clips
        .iter()
        .map(|c| c.packets.len() as u64 * u64::from(c.identity.frame_duration_ms))
        .sum();
    let total_duration_secs = ((total_ms + 500) / 1_000) as u32;
    UnsentAudioSummary {
        clip_count,
        total_duration_secs,
        total_bytes,
    }
}

#[uniffi::export]
pub fn clear_unsent_audio(spool_dir: String) -> Result<u32, ChronicleError> {
    let dir = Path::new(spool_dir.trim());
    if spool_dir.trim().is_empty() || !dir.exists() {
        return Ok(0);
    }
    let clips = list_finalized_clips(dir);
    let mut removed = 0u32;
    for clip in clips {
        if fs::remove_file(&clip.path).is_ok() {
            removed += 1;
        }
    }
    if removed > 0 {
        log_event("INFO", "spool", format!("Cleared {removed} unsent local clip(s)"));
    }
    Ok(removed)
}

/// Sync all finalized local `.chrn2` clips to Chronicle over Track A parallel HTTP segment sync:
/// `GET /coverage` -> parallel `PUT /segments/{seq_start}` (`CHRN` v1) -> `POST /seal`.
///
/// Each local `.chrn2` clip is deleted ONLY after the server confirms `complete == true`.
#[uniffi::export(async_runtime = "tokio")]
pub async fn sync_unsent_audio(
    spool_dir: String,
    backend_url: String,
    bearer_token: String,
    listener: Option<Arc<dyn SyncProgressListener>>,
) -> Result<SyncAudioResult, ChronicleError> {
    let dir = PathBuf::from(spool_dir.trim());
    if spool_dir.trim().is_empty() || !dir.exists() {
        return Ok(SyncAudioResult {
            synced_clips: 0,
            failed_clips: 0,
            remaining_clips: 0,
            synced_bytes: 0,
            total_bytes: 0,
            remaining_synced_bytes: 0,
            remaining_total_bytes: 0,
            last_error: None,
        });
    }

    let token = bearer_token.trim().to_string();
    if token.is_empty() {
        return Err(ChronicleError::AuthenticationFailed {
            message: "Sign in before syncing unsent audio".into(),
        });
    }

    let sync_lock = spool_sync_lock(&dir);
    let _sync_guard = sync_lock.lock().await;

    let client = SegmentSyncClient::new(&backend_url, &token)?;
    let clips = list_finalized_clips(&dir);
    let total_clips = clips.len() as u32;
    let total_bytes: u64 = clips.iter().map(|c| c.file_bytes).sum();

    if total_clips == 0 {
        return Ok(SyncAudioResult {
            synced_clips: 0,
            failed_clips: 0,
            remaining_clips: 0,
            synced_bytes: 0,
            total_bytes: 0,
            remaining_synced_bytes: 0,
            remaining_total_bytes: 0,
            last_error: None,
        });
    }

    log_event(
        "INFO",
        "spool",
        format!(
            "Starting Track A parallel HTTP sync ({total_clips} clip(s), {total_bytes} bytes)"
        ),
    );

    let mut synced_clips = 0u32;
    let mut failed_clips = 0u32;
    let mut completed_bytes = 0u64;
    let mut partial_bytes_reported = 0u64;
    let mut last_error: Option<String> = None;

    for (idx, clip) in clips.iter().enumerate() {
        let clip_index = (idx as u32) + 1;
        let reporter = Arc::new(Mutex::new(ClipProgressReporter::new(
            listener.clone(),
            synced_clips,
            total_clips,
            completed_bytes,
            total_bytes,
            clip_index,
            clip.packets.len() as u64,
            clip.file_bytes,
        )));

        match sync_single_clip(&client, clip, Arc::clone(&reporter)).await {
            Ok(()) => {
                if let Err(e) = fs::remove_file(&clip.path) {
                    log_event(
                        "WARN",
                        "spool",
                        format!(
                            "Clip {} completed on server but failed local delete: {e}",
                            clip.clip_id
                        ),
                    );
                }
                synced_clips += 1;
                completed_bytes = completed_bytes.saturating_add(clip.file_bytes);
                if let Ok(mut guard) = reporter.lock() {
                    guard.synced_clips = synced_clips;
                    guard.completed_bytes = completed_bytes;
                    guard.emit_clip_complete();
                }
            }
            Err(err) => {
                let partial_bytes = reporter
                    .lock()
                    .map(|g| g.best_covered_bytes)
                    .unwrap_or(0);
                partial_bytes_reported = partial_bytes_reported.saturating_add(partial_bytes);
                failed_clips += 1;
                let msg = err.to_string();
                log_event(
                    "ERROR",
                    "spool",
                    format!(
                        "Failed Track A sync for clip {} (server covered {partial_bytes}/{} bytes): {msg}",
                        clip.clip_id, clip.file_bytes
                    ),
                );
                let stop_all = matches!(err, SegmentHttpError::Unauthorized(_));
                last_error = Some(msg);
                if stop_all {
                    break;
                }
            }
        }
    }

    let remaining_clips = total_clips.saturating_sub(synced_clips);
    let remaining_total_bytes = total_bytes.saturating_sub(completed_bytes);
    let remaining_synced_bytes = partial_bytes_reported.min(remaining_total_bytes);
    let synced_bytes = completed_bytes
        .saturating_add(remaining_synced_bytes)
        .min(total_bytes);

    log_event(
        "INFO",
        "spool",
        format!(
            "Track A sync finished: synced={synced_clips}/{total_clips} failed={failed_clips} remaining={remaining_clips} bytes={synced_bytes}/{total_bytes}"
        ),
    );

    Ok(SyncAudioResult {
        synced_clips,
        failed_clips,
        remaining_clips,
        synced_bytes,
        total_bytes,
        remaining_synced_bytes,
        remaining_total_bytes,
        last_error,
    })
}

struct ClipProgressReporter {
    listener: Option<Arc<dyn SyncProgressListener>>,
    synced_clips: u32,
    total_clips: u32,
    completed_bytes: u64,
    total_bytes: u64,
    current_clip_index: u32,
    clip_packets_total: u64,
    clip_bytes_total: u64,
    best_covered_packets: u64,
    best_covered_bytes: u64,
    transfer_started_at: Option<Instant>,
    transfer_bytes_sent: u64,
    last_emit_at: Option<Instant>,
}

impl ClipProgressReporter {
    #[allow(clippy::too_many_arguments)]
    fn new(
        listener: Option<Arc<dyn SyncProgressListener>>,
        synced_clips: u32,
        total_clips: u32,
        completed_bytes: u64,
        total_bytes: u64,
        current_clip_index: u32,
        clip_packets_total: u64,
        clip_bytes_total: u64,
    ) -> Self {
        Self {
            listener,
            synced_clips,
            total_clips,
            completed_bytes,
            total_bytes,
            current_clip_index,
            clip_packets_total,
            clip_bytes_total,
            best_covered_packets: 0,
            best_covered_bytes: 0,
            transfer_started_at: None,
            transfer_bytes_sent: 0,
            last_emit_at: None,
        }
    }

    fn packets_to_bytes(&self, packets: u64) -> u64 {
        if self.clip_packets_total == 0 {
            return self.clip_bytes_total;
        }
        let clamped = packets.min(self.clip_packets_total);
        ((clamped as u128 * self.clip_bytes_total as u128) / self.clip_packets_total as u128) as u64
    }

    fn bytes_per_sec(&self) -> u64 {
        let Some(started) = self.transfer_started_at else {
            return 0;
        };
        let elapsed_ms = started.elapsed().as_millis() as u64;
        if elapsed_ms < 100 || self.transfer_bytes_sent == 0 {
            return 0;
        }
        ((self.transfer_bytes_sent as u128 * 1_000u128) / elapsed_ms as u128) as u64
    }

    fn emit_phase(&mut self, detail: &str) {
        self.emit(detail, true);
    }

    fn record_server_coverage(&mut self, covered_packets: u64, detail: &str) {
        let clamped = covered_packets.min(self.clip_packets_total);
        if clamped > self.best_covered_packets {
            self.best_covered_packets = clamped;
            self.best_covered_bytes = self.packets_to_bytes(clamped);
        }
        self.emit(detail, true);
    }

    fn record_uploaded_segment(&mut self, delta_packets: u64, wire_bytes: u64) {
        if self.transfer_started_at.is_none() {
            self.transfer_started_at = Some(Instant::now());
        }
        self.transfer_bytes_sent = self.transfer_bytes_sent.saturating_add(wire_bytes);
        let new_packets = self
            .best_covered_packets
            .saturating_add(delta_packets)
            .min(self.clip_packets_total);
        self.best_covered_packets = new_packets;
        self.best_covered_bytes = self.packets_to_bytes(new_packets);
        let force = new_packets >= self.clip_packets_total;
        self.emit("Uploading…", force);
    }

    fn emit_clip_complete(&mut self) {
        self.best_covered_packets = self.clip_packets_total;
        self.best_covered_bytes = self.clip_bytes_total;
        let Some(listener) = &self.listener else {
            return;
        };
        listener.on_progress(SyncProgress {
            synced_clips: self.synced_clips,
            total_clips: self.total_clips,
            synced_bytes: self.completed_bytes.min(self.total_bytes),
            total_bytes: self.total_bytes,
            current_clip_index: self.current_clip_index,
            current_clip_packets_synced: self.clip_packets_total,
            current_clip_packets_total: self.clip_packets_total,
            current_clip_bytes_synced: self.clip_bytes_total,
            current_clip_bytes_total: self.clip_bytes_total,
            bytes_per_sec: self.bytes_per_sec(),
            current_detail: "Confirmed on server".into(),
        });
    }

    fn emit(&mut self, detail: &str, force: bool) {
        let Some(listener) = &self.listener else {
            return;
        };
        if !force {
            if let Some(last) = self.last_emit_at {
                if last.elapsed() < Duration::from_millis(PROGRESS_THROTTLE_MS) {
                    return;
                }
            }
        }
        self.last_emit_at = Some(Instant::now());
        let overall_synced = self
            .completed_bytes
            .saturating_add(self.best_covered_bytes)
            .min(self.total_bytes);
        listener.on_progress(SyncProgress {
            synced_clips: self.synced_clips,
            total_clips: self.total_clips,
            synced_bytes: overall_synced,
            total_bytes: self.total_bytes,
            current_clip_index: self.current_clip_index,
            current_clip_packets_synced: self.best_covered_packets,
            current_clip_packets_total: self.clip_packets_total,
            current_clip_bytes_synced: self.best_covered_bytes,
            current_clip_bytes_total: self.clip_bytes_total,
            bytes_per_sec: self.bytes_per_sec(),
            current_detail: detail.to_string(),
        });
    }
}

async fn with_transient_retry<T, F, Fut>(label: &str, mut op: F) -> Result<T, SegmentHttpError>
where
    F: FnMut() -> Fut,
    Fut: std::future::Future<Output = Result<T, SegmentHttpError>>,
{
    let mut attempt = 0usize;
    loop {
        attempt += 1;
        match op().await {
            Ok(val) => return Ok(val),
            Err(err) if err.is_retryable() && attempt < MAX_TRANSIENT_ATTEMPTS => {
                let backoff_ms = 250u64 * (1u64 << (attempt - 1));
                log_event(
                    "WARN",
                    "spool",
                    format!("{label} transient error (attempt {attempt}/{MAX_TRANSIENT_ATTEMPTS}): {err}; retrying in {backoff_ms}ms"),
                );
                tokio::time::sleep(Duration::from_millis(backoff_ms)).await;
            }
            Err(err) => return Err(err),
        }
    }
}

async fn sync_single_clip(
    client: &SegmentSyncClient,
    clip: &SpoolClip,
    reporter: Arc<Mutex<ClipProgressReporter>>,
) -> Result<(), SegmentHttpError> {
    let total_packets = clip.packets.len() as u64;
    if total_packets == 0 {
        return Ok(());
    }

    let id = &clip.identity;
    let packet_duration_ms = id.frame_duration_ms as u16;
    if let Ok(mut g) = reporter.lock() {
        g.emit_phase("Checking server coverage…");
    }

    let base_cov = with_transient_retry("GET base coverage", || {
        client.get_coverage(&id.stream_id, &id.encoder_epoch)
    })
    .await?;

    // Case 1: Base epoch already sealed and 100% complete covering all local packets.
    if base_cov.complete && base_cov.total_packets.unwrap_or(0) >= total_packets {
        if let Ok(mut g) = reporter.lock() {
            g.record_server_coverage(total_packets, "Already saved on server");
        }
        return Ok(());
    }

    // Case 2: Live WS disconnect caused the backend to flush & seal `[0..K)` where `K < total_packets`.
    // Ensure `[0..K)` is complete on base epoch, then upload uncommitted tail `[K..total_packets)`
    // under deterministic continuation epoch `{epoch_id}-c{K}` preserving original wall-clock times.
    if base_cov.sealed {
        if let Some(sealed_end) = base_cov.total_packets {
            if sealed_end < total_packets {
                log_event(
                    "INFO",
                    "spool",
                    format!(
                        "Clip {} base epoch {} already sealed at {sealed_end}/{total_packets} packets; syncing tail under continuation epoch",
                        clip.clip_id, id.encoder_epoch
                    ),
                );
                if !base_cov.complete && sealed_end > 0 {
                    sync_packet_slice_to_epoch(
                        client,
                        &id.stream_id,
                        &id.encoder_epoch,
                        &id.source_id,
                        packet_duration_ms,
                        &clip.packets[..sealed_end as usize],
                        Some(base_cov),
                        0,
                        Arc::clone(&reporter),
                    )
                    .await?;
                } else if let Ok(mut g) = reporter.lock() {
                    g.record_server_coverage(sealed_end, "Resuming after live disconnect…");
                }

                let cont_epoch = id.continuation_epoch_id(sealed_end);
                sync_packet_slice_to_epoch(
                    client,
                    &id.stream_id,
                    &cont_epoch,
                    &id.source_id,
                    packet_duration_ms,
                    &clip.packets[sealed_end as usize..],
                    None,
                    sealed_end,
                    reporter,
                )
                .await?;
                return Ok(());
            }
        }
    }

    // Case 3: Normal open/resumed Track A epoch sync across the entire clip.
    sync_packet_slice_to_epoch(
        client,
        &id.stream_id,
        &id.encoder_epoch,
        &id.source_id,
        packet_duration_ms,
        &clip.packets,
        Some(base_cov),
        0,
        reporter,
    )
    .await
}

#[allow(clippy::too_many_arguments)]
async fn sync_packet_slice_to_epoch(
    client: &SegmentSyncClient,
    stream_id: &str,
    epoch_id: &str,
    source_id: &str,
    packet_duration_ms: u16,
    packets: &[SpoolPacket],
    initial_coverage: Option<EpochCoverage>,
    progress_packet_offset: u64,
    reporter: Arc<Mutex<ClipProgressReporter>>,
) -> Result<(), SegmentHttpError> {
    let slice_len = packets.len() as u64;
    if slice_len == 0 {
        return Ok(());
    }

    let chunk_packets = packets_per_chunk(packet_duration_ms)
        .map_err(|e| SegmentHttpError::ClientError(400, e.to_string()))?;
    let ctx_count = context_packets_for_duration(packet_duration_ms)
        .map_err(|e| SegmentHttpError::ClientError(400, e.to_string()))?;

    let coverage = match initial_coverage {
        Some(c) => c,
        None => {
            with_transient_retry("GET coverage", || client.get_coverage(stream_id, epoch_id))
                .await?
        }
    };

    if coverage.complete && coverage.total_packets.unwrap_or(0) >= slice_len {
        if let Ok(mut g) = reporter.lock() {
            g.record_server_coverage(
                progress_packet_offset.saturating_add(slice_len),
                "Already saved on server",
            );
        }
        return Ok(());
    }

    let already_covered = covered_packet_count(&coverage.committed_ranges, slice_len);
    if let Ok(mut g) = reporter.lock() {
        let detail = if already_covered > 0 {
            "Resuming from server checkpoint…"
        } else {
            "Uploading…"
        };
        g.record_server_coverage(progress_packet_offset.saturating_add(already_covered), detail);
    }

    let uncovered = uncovered_packet_ranges(&coverage.committed_ranges, slice_len);
    if !uncovered.is_empty() {
        let packet_lengths: Vec<usize> = packets.iter().map(|p| p.opus_payload.len()).collect();
        let segments = plan_aligned_segments(&uncovered, &packet_lengths, chunk_packets);

        let mut results = stream::iter(segments.into_iter().map(|(seg_start, seg_end)| {
            let client = client.clone();
            let reporter = Arc::clone(&reporter);
            async move {
                let start_idx = seg_start as usize;
                let end_idx = seg_end as usize;

                // Backend rejects context packets on seq_start == 0 (`segment_sync.py:455`).
                let context_refs: Vec<&[u8]> = if start_idx >= ctx_count && seg_start > 0 {
                    packets[start_idx - ctx_count..start_idx]
                        .iter()
                        .map(|p| p.opus_payload.as_slice())
                        .collect()
                } else {
                    Vec::new()
                };
                let primary_refs: Vec<&[u8]> = packets[start_idx..end_idx]
                    .iter()
                    .map(|p| p.opus_payload.as_slice())
                    .collect();

                let start_captured_at_us = packets[start_idx]
                    .captured_at_unix_ms
                    .max(1)
                    .saturating_mul(1_000);
                let is_final = seg_end == slice_len;

                let body = encode_chrn_v1_segment(
                    &primary_refs,
                    &context_refs,
                    packet_duration_ms,
                    DEFAULT_ENCODER_DELAY_SAMPLES_48KHZ,
                    0,
                    start_captured_at_us,
                    is_final,
                )
                .map_err(|e| SegmentHttpError::ClientError(400, e.to_string()))?;

                let wire_bytes = body.len() as u64;
                let delta_packets = seg_end - seg_start;

                with_transient_retry(&format!("PUT segments/{seg_start}"), || {
                    client.put_segment(
                        stream_id,
                        epoch_id,
                        seg_start,
                        body.clone(),
                        source_id,
                        "continuous",
                        "recovery",
                    )
                })
                .await?;

                if let Ok(mut g) = reporter.lock() {
                    g.record_uploaded_segment(delta_packets, wire_bytes);
                }
                Ok::<(), SegmentHttpError>(())
            }
        }))
        .buffer_unordered(SEGMENT_UPLOAD_CONCURRENCY);

        while let Some(res) = results.next().await {
            res?;
        }
    }

    if let Ok(mut g) = reporter.lock() {
        g.emit_phase("Confirming durable storage…");
    }

    let sealed = with_transient_retry("POST seal", || {
        client.seal_epoch(
            stream_id,
            epoch_id,
            source_id,
            slice_len,
            0,
            "continuous",
            "recovery",
        )
    })
    .await?;

    if !sealed.complete {
        return Err(SegmentHttpError::Transient(format!(
            "Epoch {epoch_id} sealed with incomplete server coverage (contiguous_end={}/{slice_len})",
            sealed.contiguous_end
        )));
    }

    if let Ok(mut g) = reporter.lock() {
        g.record_server_coverage(
            progress_packet_offset.saturating_add(slice_len),
            "Confirmed on server",
        );
    }

    Ok(())
}
