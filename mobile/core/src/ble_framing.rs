use serde::{Deserialize, Serialize};

use crate::error::ChronicleError;

pub const WEARABLE_SERVICE_UUID: &str = "19b10000-e8f2-537e-4f6c-d104768a1214";
pub const AUDIO_DATA_CHAR_UUID: &str = "19b10001-e8f2-537e-4f6c-d104768a1214";
pub const AUDIO_CODEC_CHAR_UUID: &str = "19b10002-e8f2-537e-4f6c-d104768a1214";
pub const NEO_CONTROL_CHAR_UUID: &str = "19b10003-e8f2-537e-4f6c-d104768a1214";
/// Omi device settings service (firmware 3.0.15+): LED dimming (0..100), mic gain (0..8), charging status.
pub const OMI_SETTINGS_SERVICE_UUID: &str = "19b10010-e8f2-537e-4f6c-d104768a1214";
pub const OMI_LED_DIM_RATIO_CHAR_UUID: &str = "19b10011-e8f2-537e-4f6c-d104768a1214";
pub const OMI_MIC_GAIN_CHAR_UUID: &str = "19b10012-e8f2-537e-4f6c-d104768a1214";
pub const OMI_CHARGING_STATUS_CHAR_UUID: &str = "19b10013-e8f2-537e-4f6c-d104768a1214";
/// Omi feature flags bitmask service (`u32` little-endian).
pub const OMI_FEATURES_SERVICE_UUID: &str = "19b10020-e8f2-537e-4f6c-d104768a1214";
pub const OMI_FEATURES_CHAR_UUID: &str = "19b10021-e8f2-537e-4f6c-d104768a1214";
/// Omi haptic actuator service (`1`=short, `2`=medium, `3`=long).
pub const OMI_HAPTIC_SERVICE_UUID: &str = "cab1ab95-2ea5-4f4d-bb56-874b72cfc984";
pub const OMI_HAPTIC_CHAR_UUID: &str = "cab1ab96-2ea5-4f4d-bb56-874b72cfc984";
/// Neo 1 system-states service/characteristic. Firmware runs a 30-second BLE liveness watchdog
/// (`system states CCC timeout`) that soft-resets the BLE link unless the central subscribes
/// to notifications on `6553aabc-99fa-405d-9e90-e9fa061d873e` after connecting.
pub const NEO_SYSTEM_STATES_SERVICE_UUID: &str = "6553aab8-99fa-405d-9e90-e9fa061d873e";
pub const NEO_SYSTEM_STATES_CHAR_UUID: &str = "6553aabc-99fa-405d-9e90-e9fa061d873e";
/// Neo 1 device control service (`6553aac8`) verified from Zephyr firmware `0.5.7+6` logs:
/// - `6553aac9` `[write]`: System Reset (1-byte reset command)
/// - `6553aac0` `[read, write]`: IMU Status (`0x00` disabled, `0x01` enabled)
/// - `6553aaca` `[read, write]`: App liveness watchdog heartbeat countdown (`0x0a`..`0x00`, resets to `0x0a` on write)
/// - `6553aacb` `[read, write]`: App liveness watchdog toggle (ASCII `"on"` / `"off"`)
pub const NEO_SETTINGS_SERVICE_UUID: &str = "6553aac8-99fa-405d-9e90-e9fa061d873e";
pub const NEO_WATCHDOG_TOGGLE_CHAR_UUID: &str = "6553aacb-99fa-405d-9e90-e9fa061d873e";
pub const NEO_WATCHDOG_HEARTBEAT_CHAR_UUID: &str = "6553aaca-99fa-405d-9e90-e9fa061d873e";
pub const NEO_IMU_STATUS_CHAR_UUID: &str = "6553aac0-99fa-405d-9e90-e9fa061d873e";
pub const NEO_SYSTEM_RESET_CHAR_UUID: &str = "6553aac9-99fa-405d-9e90-e9fa061d873e";
/// Neo 1 Zephyr debug log services (used only by Test Wearable Beta diagnostics).
pub const NEO_LOG_SERVICE_UUID: &str = "6553aae8-99fa-405d-9e90-e9fa061d873e";
pub const NEO_LOG_CHAR_UUID: &str = "6553aae9-99fa-405d-9e90-e9fa061d873e";
pub const NUS_SERVICE_UUID: &str = "6e400001-b5a3-f393-e0a9-e50e24dcca9e";
pub const NUS_RX_CHAR_UUID: &str = "6e400002-b5a3-f393-e0a9-e50e24dcca9e";
pub const NUS_TX_CHAR_UUID: &str = "6e400003-b5a3-f393-e0a9-e50e24dcca9e";
pub const BATTERY_SERVICE_UUID: &str = "0000180f-0000-1000-8000-00805f9b34fb";
pub const BATTERY_LEVEL_CHAR_UUID: &str = "00002a19-0000-1000-8000-00805f9b34fb";
pub const DEVICE_INFO_SERVICE_UUID: &str = "0000180a-0000-1000-8000-00805f9b34fb";
pub const MANUFACTURER_CHAR_UUID: &str = "00002a29-0000-1000-8000-00805f9b34fb";
pub const MODEL_CHAR_UUID: &str = "00002a24-0000-1000-8000-00805f9b34fb";
pub const FIRMWARE_CHAR_UUID: &str = "00002a26-0000-1000-8000-00805f9b34fb";

/// Codec IDs reported by Omi / Neo GATT characteristic `19b10002`.
/// - `20` (`0x14`): OPUS (used by Neo 1 `0.5.7+6` and older Omi firmware)
/// - `21` (`0x15`): OPUS_FS320 (used by Omi `3.0.15` sending 20 ms 320-sample frames)
pub const CODEC_ID_OPUS: u8 = 20;
pub const CODEC_ID_OPUS_FS320: u8 = 21;

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct BleConstants {
    pub wearable_service_uuid: String,
    pub audio_data_char_uuid: String,
    pub audio_codec_char_uuid: String,
    pub neo_control_char_uuid: String,
    pub omi_settings_service_uuid: String,
    pub omi_led_dim_ratio_char_uuid: String,
    pub omi_mic_gain_char_uuid: String,
    pub omi_charging_status_char_uuid: String,
    pub omi_features_service_uuid: String,
    pub omi_features_char_uuid: String,
    pub omi_haptic_service_uuid: String,
    pub omi_haptic_char_uuid: String,
    pub neo_system_states_service_uuid: String,
    pub neo_system_states_char_uuid: String,
    pub neo_settings_service_uuid: String,
    pub neo_watchdog_toggle_char_uuid: String,
    pub neo_watchdog_heartbeat_char_uuid: String,
    pub neo_imu_status_char_uuid: String,
    pub neo_system_reset_char_uuid: String,
    pub neo_log_service_uuid: String,
    pub neo_log_char_uuid: String,
    pub nus_service_uuid: String,
    pub nus_rx_char_uuid: String,
    pub nus_tx_char_uuid: String,
    pub battery_service_uuid: String,
    pub battery_level_char_uuid: String,
    pub device_info_service_uuid: String,
    pub manufacturer_char_uuid: String,
    pub model_char_uuid: String,
    pub firmware_char_uuid: String,
}

#[uniffi::export]
pub fn ble_constants() -> BleConstants {
    BleConstants {
        wearable_service_uuid: WEARABLE_SERVICE_UUID.into(),
        audio_data_char_uuid: AUDIO_DATA_CHAR_UUID.into(),
        audio_codec_char_uuid: AUDIO_CODEC_CHAR_UUID.into(),
        neo_control_char_uuid: NEO_CONTROL_CHAR_UUID.into(),
        omi_settings_service_uuid: OMI_SETTINGS_SERVICE_UUID.into(),
        omi_led_dim_ratio_char_uuid: OMI_LED_DIM_RATIO_CHAR_UUID.into(),
        omi_mic_gain_char_uuid: OMI_MIC_GAIN_CHAR_UUID.into(),
        omi_charging_status_char_uuid: OMI_CHARGING_STATUS_CHAR_UUID.into(),
        omi_features_service_uuid: OMI_FEATURES_SERVICE_UUID.into(),
        omi_features_char_uuid: OMI_FEATURES_CHAR_UUID.into(),
        omi_haptic_service_uuid: OMI_HAPTIC_SERVICE_UUID.into(),
        omi_haptic_char_uuid: OMI_HAPTIC_CHAR_UUID.into(),
        neo_system_states_service_uuid: NEO_SYSTEM_STATES_SERVICE_UUID.into(),
        neo_system_states_char_uuid: NEO_SYSTEM_STATES_CHAR_UUID.into(),
        neo_settings_service_uuid: NEO_SETTINGS_SERVICE_UUID.into(),
        neo_watchdog_toggle_char_uuid: NEO_WATCHDOG_TOGGLE_CHAR_UUID.into(),
        neo_watchdog_heartbeat_char_uuid: NEO_WATCHDOG_HEARTBEAT_CHAR_UUID.into(),
        neo_imu_status_char_uuid: NEO_IMU_STATUS_CHAR_UUID.into(),
        neo_system_reset_char_uuid: NEO_SYSTEM_RESET_CHAR_UUID.into(),
        neo_log_service_uuid: NEO_LOG_SERVICE_UUID.into(),
        neo_log_char_uuid: NEO_LOG_CHAR_UUID.into(),
        nus_service_uuid: NUS_SERVICE_UUID.into(),
        nus_rx_char_uuid: NUS_RX_CHAR_UUID.into(),
        nus_tx_char_uuid: NUS_TX_CHAR_UUID.into(),
        battery_service_uuid: BATTERY_SERVICE_UUID.into(),
        battery_level_char_uuid: BATTERY_LEVEL_CHAR_UUID.into(),
        device_info_service_uuid: DEVICE_INFO_SERVICE_UUID.into(),
        manufacturer_char_uuid: MANUFACTURER_CHAR_UUID.into(),
        model_char_uuid: MODEL_CHAR_UUID.into(),
        firmware_char_uuid: FIRMWARE_CHAR_UUID.into(),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
pub enum CaptureSourceKind {
    IosPhone,
    AndroidPhone,
    Omi,
    Neo,
}

/// Returns true if a BLE advertisement matches a supported Chronicle wearable (Omi / Neo / Friend / Elato).
#[uniffi::export]
pub fn is_supported_wearable_advertisement(
    name: Option<String>,
    advertised_service_uuids: Vec<String>,
) -> bool {
    let matches_service = advertised_service_uuids
        .iter()
        .any(|u| u.eq_ignore_ascii_case(WEARABLE_SERVICE_UUID));
    if matches_service {
        return true;
    }
    let Some(name) = name else {
        return false;
    };
    let lower = name.to_ascii_lowercase();
    ["omi", "neo", "sapien", "friend", "elato"]
        .iter()
        .any(|kw| lower.contains(kw))
}

/// Identify whether a connected wearable is a Neo or Omi device for Audio V2 `DeviceKind` metadata.
#[uniffi::export]
pub fn classify_wearable_kind(
    name: Option<String>,
    manufacturer: Option<String>,
    has_neo_control_char: bool,
) -> CaptureSourceKind {
    if has_neo_control_char {
        return CaptureSourceKind::Neo;
    }
    let combined = format!(
        "{} {}",
        name.unwrap_or_default(),
        manufacturer.unwrap_or_default()
    )
    .to_ascii_lowercase();
    if combined.contains("neo") || combined.contains("sapien") {
        CaptureSourceKind::Neo
    } else {
        CaptureSourceKind::Omi
    }
}

/// Validate the single-byte codec characteristic (`19b10002`) from Omi or Neo.
/// Accepts both `20` (OPUS) and `21` (OPUS_FS320 on Omi 3.0.15).
#[uniffi::export]
pub fn validate_wearable_codec_id(codec_id: u8) -> Result<String, ChronicleError> {
    match codec_id {
        CODEC_ID_OPUS => Ok("OPUS (20)".into()),
        CODEC_ID_OPUS_FS320 => Ok("OPUS_FS320 (21)".into()),
        other => Err(ChronicleError::UnsupportedCodec {
            message: format!(
                "Wearable reported unsupported codec ID {other}; Chronicle requires Opus (20 or 21)"
            ),
        }),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OpusTocInfo {
    /// Raw TOC byte
    pub raw: u8,
    /// Single-frame duration in microseconds (e.g., 10_000 for 10ms, 20_000 for 20ms, 60_000 for 60ms)
    pub frame_duration_us: u32,
    /// RFC 6716 frame count code (0 = 1 frame, 1 = 2 equal, 2 = 2 variable, 3 = arbitrary)
    pub frame_code: u8,
    pub stereo: bool,
}

/// Parse an RFC 6716 Opus Table-Of-Contents byte (Section 3.1).
pub fn parse_opus_toc(toc: u8) -> OpusTocInfo {
    let config = (toc >> 3) & 0x1f;
    let stereo = ((toc >> 2) & 0x01) != 0;
    let frame_code = toc & 0x03;

    let frame_duration_us = if config <= 11 {
        // SILK-only: NB (0..3), MB (4..7), WB (8..11) -> 10, 20, 40, 60 ms
        match config % 4 {
            0 => 10_000,
            1 => 20_000,
            2 => 40_000,
            _ => 60_000,
        }
    } else if config <= 15 {
        // Hybrid: SWB (12..13), FB (14..15) -> 10, 20 ms
        match (config - 12) % 2 {
            0 => 10_000,
            _ => 20_000,
        }
    } else {
        // CELT-only: NB (16..19), WB (20..23), SWB (24..27), FB (28..31) -> 2.5, 5, 10, 20 ms
        match (config - 16) % 4 {
            0 => 2_500,
            1 => 5_000,
            2 => 10_000,
            _ => 20_000,
        }
    };

    OpusTocInfo {
        raw: toc,
        frame_duration_us,
        frame_code,
        stereo,
    }
}

/// Compute total audio duration in milliseconds for an Opus packet if it is an exact integer number of ms.
pub fn opus_packet_duration_ms(packet: &[u8]) -> Option<u32> {
    let &toc_byte = packet.first()?;
    let toc = parse_opus_toc(toc_byte);
    let frame_count: u32 = match toc.frame_code {
        0 => 1,
        1 | 2 => 2,
        3 => {
            let &count_byte = packet.get(1)?;
            u32::from(count_byte & 0x3f)
        }
        _ => return None,
    };
    if frame_count == 0 {
        return None;
    }
    let total_us = toc.frame_duration_us.checked_mul(frame_count)?;
    if total_us % 1_000 == 0 {
        Some(total_us / 1_000)
    } else {
        None
    }
}

/// Encode an RFC 6716 Section 3.2.1 frame length (0..=1275 bytes).
fn encode_rfc6716_frame_len(len: usize, out: &mut Vec<u8>) -> Result<(), ChronicleError> {
    if len <= 251 {
        out.push(len as u8);
        Ok(())
    } else if len <= 1275 {
        let first = 252 + (len % 4);
        let second = (len - first) / 4;
        out.push(first as u8);
        out.push(second as u8);
        Ok(())
    } else {
        Err(ChronicleError::protocol(format!(
            "Opus frame length {len} exceeds RFC 6716 maximum (1275)"
        )))
    }
}

/// Zero-transcode RFC 6716 repacking of two consecutive single-frame (`code=0`) Opus packets
/// with identical config & stereo bits into a single 2-frame (`code=1` or `code=2`) packet.
///
/// Used for Neo 1 (`0.5.7+6`), which emits 10 ms single-frame Opus packets (`toc=0xb0`):
/// pairing two 10 ms frames yields a standard RFC 6716 20 ms packet that Chronicle's backend
/// decodes directly to 320 samples (640 PCM bytes) without re-encoding.
pub fn repack_two_single_frames(
    first_packet: &[u8],
    second_packet: &[u8],
) -> Result<Vec<u8>, ChronicleError> {
    if first_packet.len() < 2 || second_packet.len() < 2 {
        return Err(ChronicleError::protocol(
            "Cannot repack empty or truncated Opus frame",
        ));
    }
    let toc1 = first_packet[0];
    let toc2 = second_packet[0];
    if (toc1 & 0x03) != 0 || (toc2 & 0x03) != 0 {
        return Err(ChronicleError::protocol(
            "Expected code=0 single-frame Opus packets for repacking",
        ));
    }
    if (toc1 & 0xfc) != (toc2 & 0xfc) {
        return Err(ChronicleError::protocol(format!(
            "Opus TOC config mismatch between adjacent frames: 0x{toc1:02x} vs 0x{toc2:02x}"
        )));
    }

    let body1 = &first_packet[1..];
    let body2 = &second_packet[1..];
    let base_toc = toc1 & 0xfc;

    let mut out = Vec::with_capacity(3 + body1.len() + body2.len());
    if body1.len() == body2.len() {
        // RFC 6716 Section 3.2.3: code=1, two equal-size frames
        out.push(base_toc | 0x01);
        out.extend_from_slice(body1);
        out.extend_from_slice(body2);
    } else {
        // RFC 6716 Section 3.2.4: code=2, two different-size frames
        out.push(base_toc | 0x02);
        encode_rfc6716_frame_len(body1.len(), &mut out)?;
        out.extend_from_slice(body1);
        out.extend_from_slice(body2);
    }
    Ok(out)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CanonicalOpusPacket {
    /// Uplink frame duration in milliseconds (`20` or `60`, guaranteed accepted by Chronicle backend)
    pub frame_duration_ms: u32,
    /// Raw Opus bytes (no Ogg container, no 3-byte BLE header)
    pub opus_payload: Vec<u8>,
    /// Monotonic capture timestamp (us) of the start of this packet
    pub device_monotonic_us: u64,
    /// Wall-clock UTC capture timestamp (unix ms) of the start of this packet
    pub captured_at_unix_ms: i64,
}

#[derive(Debug, Clone)]
struct PendingBlePacket {
    seq: u16,
    next_frag_idx: u8,
    bytes: Vec<u8>,
    device_monotonic_us: u64,
    captured_at_unix_ms: i64,
}

#[derive(Debug, Clone)]
struct PendingHalfFrame {
    seq: u16,
    packet: Vec<u8>,
    device_monotonic_us: u64,
    captured_at_unix_ms: i64,
}

/// Stateful BLE wearable audio framer shared across iOS and Android.
///
/// Responsibilities:
/// 1. Strips the 3-byte `[seq_u16le, frag_idx]` Omi/Neo BLE header and reassembles fragmented packets.
/// 2. Inspects the Opus TOC byte to automatically detect 10 ms (Neo 1), 20 ms (Omi 3.0.15), or 60 ms (older Omi).
/// 3. Zero-transcode repacks consecutive 10 ms frames into canonical RFC 6716 20 ms packets.
#[derive(Debug, Default)]
pub struct BleAudioFramer {
    assembling: Option<PendingBlePacket>,
    pending_10ms: Option<PendingHalfFrame>,
    detected_uplink_ms: Option<u32>,
    pub dropped_fragments: u64,
    pub dropped_orphan_10ms: u64,
}

impl BleAudioFramer {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn detected_uplink_ms(&self) -> Option<u32> {
        self.detected_uplink_ms
    }

    /// Ingest one raw BLE notification from characteristic `19b10001`.
    /// Returns a canonical 20 ms or 60 ms Opus packet whenever one completes.
    pub fn push_notification(
        &mut self,
        data: &[u8],
        device_monotonic_us: u64,
        captured_at_unix_ms: i64,
    ) -> Result<Option<CanonicalOpusPacket>, ChronicleError> {
        if data.len() <= 3 {
            return Ok(None);
        }

        let seq = u16::from_le_bytes([data[0], data[1]]);
        let frag_idx = data[2];
        let chunk = &data[3..];

        if frag_idx == 0 {
            let completed = self.assembling.take();
            self.assembling = Some(PendingBlePacket {
                seq,
                next_frag_idx: 1,
                bytes: chunk.to_vec(),
                device_monotonic_us,
                captured_at_unix_ms,
            });
            if let Some(pkt) = completed {
                return self.handle_complete_opus_packet(pkt);
            }
            return Ok(None);
        }

        match self.assembling.as_mut() {
            Some(current) if current.seq == seq && current.next_frag_idx == frag_idx => {
                current.bytes.extend_from_slice(chunk);
                current.next_frag_idx = current.next_frag_idx.saturating_add(1);
            }
            _ => {
                // Fragment arrived out of order or after a dropped initial fragment; discard partial packet.
                self.assembling = None;
                self.dropped_fragments += 1;
            }
        }
        Ok(None)
    }

    /// Flush the last buffered BLE packet when capture stops (optional; never emits an incomplete 10 ms half-frame).
    pub fn flush(&mut self) -> Result<Option<CanonicalOpusPacket>, ChronicleError> {
        if let Some(pkt) = self.assembling.take() {
            return self.handle_complete_opus_packet(pkt);
        }
        Ok(None)
    }

    fn handle_complete_opus_packet(
        &mut self,
        pkt: PendingBlePacket,
    ) -> Result<Option<CanonicalOpusPacket>, ChronicleError> {
        if pkt.bytes.is_empty() {
            return Ok(None);
        }

        let duration_ms = opus_packet_duration_ms(&pkt.bytes).ok_or_else(|| {
            ChronicleError::protocol(format!(
                "Unable to determine Opus frame duration from TOC 0x{:02x}",
                pkt.bytes[0]
            ))
        })?;

        match duration_ms {
            10 => {
                let toc = parse_opus_toc(pkt.bytes[0]);
                if toc.frame_code != 0 {
                    return Err(ChronicleError::protocol(format!(
                        "Unsupported 10 ms Opus packet with frame code {}",
                        toc.frame_code
                    )));
                }
                if let Some(first) = self.pending_10ms.take() {
                    let is_consecutive = pkt.seq == first.seq.wrapping_add(1);
                    let same_config = (pkt.bytes[0] & 0xfc) == (first.packet[0] & 0xfc);
                    if is_consecutive && same_config {
                        let repacked = repack_two_single_frames(&first.packet, &pkt.bytes)?;
                        self.detected_uplink_ms = Some(20);
                        return Ok(Some(CanonicalOpusPacket {
                            frame_duration_ms: 20,
                            opus_payload: repacked,
                            device_monotonic_us: first.device_monotonic_us,
                            captured_at_unix_ms: first.captured_at_unix_ms,
                        }));
                    }
                    // Gap or mode switch: drop orphan half-frame and start a fresh pair with the new frame.
                    self.dropped_orphan_10ms += 1;
                }
                self.pending_10ms = Some(PendingHalfFrame {
                    seq: pkt.seq,
                    packet: pkt.bytes,
                    device_monotonic_us: pkt.device_monotonic_us,
                    captured_at_unix_ms: pkt.captured_at_unix_ms,
                });
                Ok(None)
            }
            20 | 60 => {
                self.pending_10ms = None;
                self.detected_uplink_ms = Some(duration_ms);
                Ok(Some(CanonicalOpusPacket {
                    frame_duration_ms: duration_ms,
                    opus_payload: pkt.bytes,
                    device_monotonic_us: pkt.device_monotonic_us,
                    captured_at_unix_ms: pkt.captured_at_unix_ms,
                }))
            }
            other => Err(ChronicleError::protocol(format!(
                "Unsupported wearable Opus packet duration {other} ms (expected 10, 20, or 60 ms)"
            ))),
        }
    }
}
