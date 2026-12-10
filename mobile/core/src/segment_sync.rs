use std::fmt::Write as _;
use std::time::Duration;

use reqwest::header::{AUTHORIZATION, CONTENT_TYPE};
use reqwest::StatusCode;
use ring::digest::{digest, SHA256};
use serde::{Deserialize, Serialize};

use crate::api::{describe_transport_error, ensure_rustls_provider};
use crate::error::ChronicleError;

pub const CHRN_MAGIC: &[u8; 4] = b"CHRN";
pub const CHRN_VERSION: u8 = 1;
pub const CHRN_HEADER_BYTES: usize = 32;
pub const FLAG_IS_FINAL_SEGMENT: u8 = 0x01;

pub const MAX_SEGMENT_BODY_BYTES: usize = 8 * 1024 * 1024;
/// Target soft payload cap per PUT so parallel uploads stay responsive and well under 8 MiB.
pub const TARGET_SEGMENT_BODY_BYTES: usize = 2 * 1024 * 1024;
pub const MAX_SEGMENT_PACKET_COUNT: usize = 12_000;
pub const MAX_CONTEXT_PACKET_COUNT: usize = 6;
pub const MIN_OPUS_PACKET_BYTES: usize = 1;
pub const MAX_OPUS_PACKET_BYTES: usize = 1_500;
pub const DEFAULT_ENCODER_DELAY_SAMPLES_48KHZ: u32 = 312;
pub const MAX_ENCODER_DELAY_SAMPLES_48KHZ: u32 = 5_760;

/// Number of chunks grouped into one HTTP PUT (~80 seconds of audio per PUT).
pub const CHUNKS_PER_SEGMENT: usize = 8;
/// Default parallel HTTP PUT concurrency per clip.
pub const SEGMENT_UPLOAD_CONCURRENCY: usize = 3;

const OPUS_SEGMENT_CONTENT_TYPE: &str = "application/vnd.chronicle.opus-segment";

pub fn packets_per_chunk(packet_duration_ms: u16) -> Result<usize, ChronicleError> {
    match packet_duration_ms {
        20 => Ok(500),
        60 => Ok(167),
        other => Err(ChronicleError::protocol(format!(
            "Unsupported packet_duration_ms={other}; expected 20 or 60"
        ))),
    }
}

pub fn context_packets_for_duration(packet_duration_ms: u16) -> Result<usize, ChronicleError> {
    match packet_duration_ms {
        20 => Ok(4), // 80ms = 3,840 samples @ 48kHz
        60 => Ok(2), // 120ms = 5,760 samples @ 48kHz
        other => Err(ChronicleError::protocol(format!(
            "Unsupported packet_duration_ms={other}; expected 20 or 60"
        ))),
    }
}

pub fn packet_samples_48khz(packet_duration_ms: u16) -> Result<u32, ChronicleError> {
    match packet_duration_ms {
        20 => Ok(960),
        60 => Ok(2_880),
        other => Err(ChronicleError::protocol(format!(
            "Unsupported packet_duration_ms={other}; expected 20 or 60"
        ))),
    }
}

pub fn sha256_hex(data: &[u8]) -> String {
    let hash = digest(&SHA256, data);
    let mut out = String::with_capacity(64);
    for byte in hash.as_ref() {
        let _ = write!(&mut out, "{byte:02x}");
    }
    out
}

/// Encode raw mono Opus packets into Chronicle's Track A binary `CHRN` v1 wire frame.
///
/// Header layout (32 bytes, little-endian `<4sBBHIIqII`):
/// - `0..4`:   magic `"CHRN"`
/// - `4`:      version (`1`)
/// - `5`:      flags (`0x01` = `is_final_segment`)
/// - `6..8`:   `packet_duration_ms: u16` (`20` or `60`)
/// - `8..12`:  `encoder_delay_samples_48khz: u32` (`0..=5760`)
/// - `12..16`: `end_trim_samples: u32` (`0` unless `is_final_segment`, `< packet_samples_48khz`)
/// - `16..24`: `start_captured_at_us: i64` (UTC Unix epoch microseconds of primary packet 0)
/// - `24..28`: `context_packet_count: u32` (`0..=6`)
/// - `28..32`: `packet_count: u32` (`1..=12000`)
/// Followed by `(context_packet_count + packet_count)` records of `[len: u16 LE][raw Opus bytes]`.
pub fn encode_chrn_v1_segment(
    packets: &[&[u8]],
    context_packets: &[&[u8]],
    packet_duration_ms: u16,
    encoder_delay_samples_48khz: u32,
    end_trim_samples: u32,
    start_captured_at_us: i64,
    is_final_segment: bool,
) -> Result<Vec<u8>, ChronicleError> {
    let pkt_samples = packet_samples_48khz(packet_duration_ms)?;
    if encoder_delay_samples_48khz > MAX_ENCODER_DELAY_SAMPLES_48KHZ {
        return Err(ChronicleError::protocol(format!(
            "encoder_delay_samples_48khz={encoder_delay_samples_48khz} exceeds max {MAX_ENCODER_DELAY_SAMPLES_48KHZ}"
        )));
    }
    if !is_final_segment && end_trim_samples != 0 {
        return Err(ChronicleError::protocol(
            "end_trim_samples must be 0 unless is_final_segment is true",
        ));
    }
    if end_trim_samples >= pkt_samples {
        return Err(ChronicleError::protocol(format!(
            "end_trim_samples={end_trim_samples} must be < {pkt_samples}"
        )));
    }
    if start_captured_at_us <= 0 {
        return Err(ChronicleError::protocol(
            "start_captured_at_us must be positive UTC epoch microseconds",
        ));
    }
    if context_packets.len() > MAX_CONTEXT_PACKET_COUNT {
        return Err(ChronicleError::protocol(format!(
            "context_packet_count={} exceeds max {MAX_CONTEXT_PACKET_COUNT}",
            context_packets.len()
        )));
    }
    if packets.is_empty() || packets.len() > MAX_SEGMENT_PACKET_COUNT {
        return Err(ChronicleError::protocol(format!(
            "packet_count={} must be in 1..={MAX_SEGMENT_PACKET_COUNT}",
            packets.len()
        )));
    }

    let payload_estimate: usize = context_packets
        .iter()
        .chain(packets.iter())
        .map(|p| 2 + p.len())
        .sum();
    let total_size = CHRN_HEADER_BYTES + payload_estimate;
    if total_size > MAX_SEGMENT_BODY_BYTES {
        return Err(ChronicleError::protocol(format!(
            "Encoded CHRN segment size {total_size} exceeds {MAX_SEGMENT_BODY_BYTES} byte limit"
        )));
    }

    let mut buf = Vec::with_capacity(total_size);
    buf.extend_from_slice(CHRN_MAGIC);
    buf.push(CHRN_VERSION);
    buf.push(if is_final_segment {
        FLAG_IS_FINAL_SEGMENT
    } else {
        0
    });
    buf.extend_from_slice(&packet_duration_ms.to_le_bytes());
    buf.extend_from_slice(&encoder_delay_samples_48khz.to_le_bytes());
    buf.extend_from_slice(&end_trim_samples.to_le_bytes());
    buf.extend_from_slice(&start_captured_at_us.to_le_bytes());
    buf.extend_from_slice(&(context_packets.len() as u32).to_le_bytes());
    buf.extend_from_slice(&(packets.len() as u32).to_le_bytes());

    for raw in context_packets.iter().chain(packets.iter()) {
        if raw.len() < MIN_OPUS_PACKET_BYTES || raw.len() > MAX_OPUS_PACKET_BYTES {
            return Err(ChronicleError::protocol(format!(
                "Opus packet length {} outside {MIN_OPUS_PACKET_BYTES}..={MAX_OPUS_PACKET_BYTES}",
                raw.len()
            )));
        }
        if raw.starts_with(b"OggS") {
            return Err(ChronicleError::protocol(
                "Raw Opus packets must not be Ogg-wrapped",
            ));
        }
        buf.extend_from_slice(&(raw.len() as u16).to_le_bytes());
        buf.extend_from_slice(raw);
    }

    Ok(buf)
}

/// Merge overlapping/adjacent `[start, end)` packet intervals into sorted disjoint ranges.
pub fn merge_ranges(ranges: &[[u64; 2]]) -> Vec<[u64; 2]> {
    let mut cleaned: Vec<[u64; 2]> = ranges
        .iter()
        .copied()
        .filter(|[start, end]| end > start)
        .collect();
    cleaned.sort_unstable_by_key(|r| (r[0], r[1]));
    let mut merged: Vec<[u64; 2]> = Vec::with_capacity(cleaned.len());
    for [start, end] in cleaned {
        if let Some(last) = merged.last_mut() {
            if start <= last[1] {
                if end > last[1] {
                    last[1] = end;
                }
                continue;
            }
        }
        merged.push([start, end]);
    }
    merged
}

/// Count how many packets in `[0, total_packets)` are covered by `committed_ranges` in O(M).
pub fn covered_packet_count(committed_ranges: &[[u64; 2]], total_packets: u64) -> u64 {
    if total_packets == 0 {
        return 0;
    }
    let merged = merge_ranges(committed_ranges);
    let mut covered = 0u64;
    for [start, end] in merged {
        if start >= total_packets {
            break;
        }
        let clamped_end = end.min(total_packets);
        covered = covered.saturating_add(clamped_end.saturating_sub(start));
    }
    covered
}

/// Return sorted uncovered `[start, end)` packet ranges within `[0, total_packets)` in O(M).
pub fn uncovered_packet_ranges(committed_ranges: &[[u64; 2]], total_packets: u64) -> Vec<(u64, u64)> {
    if total_packets == 0 {
        return Vec::new();
    }
    let merged = merge_ranges(committed_ranges);
    let mut missing = Vec::new();
    let mut cursor = 0u64;
    for [start, end] in merged {
        if start >= total_packets {
            break;
        }
        let clamped_start = start.max(cursor);
        if clamped_start > cursor {
            missing.push((cursor, clamped_start));
        }
        cursor = cursor.max(end.min(total_packets));
        if cursor >= total_packets {
            break;
        }
    }
    if cursor < total_packets {
        missing.push((cursor, total_packets));
    }
    missing
}

/// Split uncovered packet gaps into chunk-aligned segments bounded by packet count and byte cap.
pub fn plan_aligned_segments(
    uncovered: &[(u64, u64)],
    packet_lengths: &[usize],
    chunk_packets: usize,
) -> Vec<(u64, u64)> {
    let target_packets = (chunk_packets * CHUNKS_PER_SEGMENT).min(MAX_SEGMENT_PACKET_COUNT);
    let mut plan = Vec::new();

    for &(gap_start, gap_end) in uncovered {
        let mut cursor = gap_start;
        while cursor < gap_end {
            let max_end = gap_end.min(cursor.saturating_add(target_packets as u64));
            let mut seg_end = cursor;
            let mut byte_est = CHRN_HEADER_BYTES + (MAX_CONTEXT_PACKET_COUNT * (2 + MAX_OPUS_PACKET_BYTES));

            // Advance in chunk-sized strides whenever possible so retries dedupe 100% cleanly.
            while seg_end < max_end {
                let next_boundary = if chunk_packets > 0 && seg_end % (chunk_packets as u64) == 0 {
                    max_end.min(seg_end.saturating_add(chunk_packets as u64))
                } else if chunk_packets > 0 {
                    let rem = chunk_packets as u64 - (seg_end % (chunk_packets as u64));
                    max_end.min(seg_end.saturating_add(rem))
                } else {
                    max_end
                };

                let mut stride_bytes = 0usize;
                for seq in seg_end..next_boundary {
                    stride_bytes += 2 + packet_lengths.get(seq as usize).copied().unwrap_or(100);
                }

                if seg_end > cursor && byte_est + stride_bytes > TARGET_SEGMENT_BODY_BYTES {
                    break;
                }
                if byte_est + stride_bytes > MAX_SEGMENT_BODY_BYTES {
                    // Single stride exceeded 8 MiB (extreme packet sizes): fall back to packet-by-packet.
                    let mut pkt_end = seg_end;
                    while pkt_end < next_boundary {
                        let pkt_bytes =
                            2 + packet_lengths.get(pkt_end as usize).copied().unwrap_or(100);
                        if pkt_end > cursor && byte_est + pkt_bytes > TARGET_SEGMENT_BODY_BYTES {
                            break;
                        }
                        byte_est += pkt_bytes;
                        pkt_end += 1;
                    }
                    seg_end = pkt_end.max(cursor + 1);
                    break;
                }

                byte_est += stride_bytes;
                seg_end = next_boundary;
            }

            if seg_end <= cursor {
                seg_end = (cursor + 1).min(gap_end);
            }
            plan.push((cursor, seg_end));
            cursor = seg_end;
        }
    }

    plan
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EpochCoverage {
    pub stream_id: String,
    pub epoch_id: String,
    pub sealed: bool,
    pub total_packets: Option<u64>,
    pub committed_ranges: Vec<[u64; 2]>,
    pub contiguous_end: u64,
    pub chunk_count: u64,
    pub complete: bool,
    pub conversation_id: Option<String>,
    pub processing_state: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SegmentIngestResponse {
    pub stream_id: String,
    pub epoch_id: String,
    pub seq_start: u64,
    pub seq_end: u64,
    pub chunks_written: u64,
    pub chunks_deduped: u64,
    pub chunk_ids: Vec<String>,
    pub committed_sha256: String,
}

#[derive(Debug, Clone, Serialize)]
struct SealEpochRequest<'a> {
    capture_source_id: &'a str,
    total_packets: u64,
    end_trim_samples: u32,
    recording_mode: &'a str,
    delivery_class: &'a str,
    memory_space_id: Option<&'a str>,
}

#[derive(Debug, Clone)]
pub enum SegmentHttpError {
    Unauthorized(String),
    Conflict(String),
    ClientError(u16, String),
    Transient(String),
}

impl SegmentHttpError {
    pub fn is_retryable(&self) -> bool {
        matches!(self, Self::Transient(_))
    }

    pub fn into_chronicle_error(self) -> ChronicleError {
        match self {
            Self::Unauthorized(message) => ChronicleError::AuthenticationFailed { message },
            Self::Conflict(message) => ChronicleError::Protocol { message },
            Self::ClientError(status, message) => ChronicleError::HttpStatus { status, message },
            Self::Transient(message) => ChronicleError::Network { message },
        }
    }
}

impl std::fmt::Display for SegmentHttpError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Unauthorized(m)
            | Self::Conflict(m)
            | Self::ClientError(_, m)
            | Self::Transient(m) => f.write_str(m),
        }
    }
}

#[derive(Clone)]
pub struct SegmentSyncClient {
    base_url: String,
    bearer_token: String,
    client: reqwest::Client,
}

impl SegmentSyncClient {
    pub fn new(backend_url: &str, bearer_token: &str) -> Result<Self, ChronicleError> {
        ensure_rustls_provider();
        let client = reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(10))
            .timeout(Duration::from_secs(45))
            .pool_max_idle_per_host(8)
            .build()
            .map_err(|e| ChronicleError::network(format!("Failed to initialize HTTP client: {e}")))?;

        Ok(Self {
            base_url: backend_url.trim_end_matches('/').to_string(),
            bearer_token: bearer_token.to_string(),
            client,
        })
    }

    fn epoch_url(&self, stream_id: &str, epoch_id: &str, suffix: &str) -> String {
        format!(
            "{}/api/audio/v2/streams/{}/epochs/{}/{}",
            self.base_url, stream_id, epoch_id, suffix
        )
    }

    pub async fn get_coverage(
        &self,
        stream_id: &str,
        epoch_id: &str,
    ) -> Result<EpochCoverage, SegmentHttpError> {
        let url = self.epoch_url(stream_id, epoch_id, "coverage");
        let resp = self
            .client
            .get(&url)
            .header(AUTHORIZATION, format!("Bearer {}", self.bearer_token))
            .send()
            .await
            .map_err(|e| {
                SegmentHttpError::Transient(format!(
                    "Coverage request failed: {}",
                    describe_transport_error(&e.to_string())
                ))
            })?;

        parse_json_response(resp, "GET coverage").await
    }

    #[allow(clippy::too_many_arguments)]
    pub async fn put_segment(
        &self,
        stream_id: &str,
        epoch_id: &str,
        seq_start: u64,
        body: Vec<u8>,
        capture_source_id: &str,
        recording_mode: &str,
        delivery_class: &str,
    ) -> Result<SegmentIngestResponse, SegmentHttpError> {
        let sha = sha256_hex(&body);
        let url = self.epoch_url(stream_id, epoch_id, &format!("segments/{seq_start}"));
        let resp = self
            .client
            .put(&url)
            .header(AUTHORIZATION, format!("Bearer {}", self.bearer_token))
            .header(CONTENT_TYPE, OPUS_SEGMENT_CONTENT_TYPE)
            .header("X-Chronicle-Source-Id", capture_source_id)
            .header("X-Chronicle-Recording-Mode", recording_mode)
            .header("X-Chronicle-Delivery-Class", delivery_class)
            .header("X-Chronicle-Content-SHA256", sha)
            .body(body)
            .send()
            .await
            .map_err(|e| {
                SegmentHttpError::Transient(format!(
                    "Segment PUT seq={seq_start} failed: {}",
                    describe_transport_error(&e.to_string())
                ))
            })?;

        parse_json_response(resp, &format!("PUT segments/{seq_start}")).await
    }

    pub async fn seal_epoch(
        &self,
        stream_id: &str,
        epoch_id: &str,
        capture_source_id: &str,
        total_packets: u64,
        end_trim_samples: u32,
        recording_mode: &str,
        delivery_class: &str,
    ) -> Result<EpochCoverage, SegmentHttpError> {
        let url = self.epoch_url(stream_id, epoch_id, "seal");
        let payload = SealEpochRequest {
            capture_source_id,
            total_packets,
            end_trim_samples,
            recording_mode,
            delivery_class,
            memory_space_id: None,
        };
        let resp = self
            .client
            .post(&url)
            .header(AUTHORIZATION, format!("Bearer {}", self.bearer_token))
            .json(&payload)
            .send()
            .await
            .map_err(|e| {
                SegmentHttpError::Transient(format!(
                    "Epoch seal failed: {}",
                    describe_transport_error(&e.to_string())
                ))
            })?;

        parse_json_response(resp, "POST seal").await
    }
}

async fn parse_json_response<T: for<'de> Deserialize<'de>>(
    resp: reqwest::Response,
    label: &str,
) -> Result<T, SegmentHttpError> {
    let status = resp.status();
    let body_text = resp.text().await.unwrap_or_default();

    if status.is_success() {
        return serde_json::from_str(&body_text).map_err(|e| {
            SegmentHttpError::Transient(format!(
                "{label} returned invalid JSON ({status}): {e}"
            ))
        });
    }

    let snippet = body_text.trim();
    let detail = if snippet.is_empty() {
        format!("{label} failed with HTTP {status}")
    } else {
        let truncated: String = snippet.chars().take(240).collect();
        format!("{label} failed with HTTP {status}: {truncated}")
    };

    match status {
        StatusCode::UNAUTHORIZED | StatusCode::FORBIDDEN => {
            Err(SegmentHttpError::Unauthorized(detail))
        }
        StatusCode::CONFLICT => Err(SegmentHttpError::Conflict(detail)),
        StatusCode::TOO_MANY_REQUESTS | StatusCode::REQUEST_TIMEOUT => {
            Err(SegmentHttpError::Transient(detail))
        }
        s if s.is_server_error() => Err(SegmentHttpError::Transient(detail)),
        s => Err(SegmentHttpError::ClientError(s.as_u16(), detail)),
    }
}
