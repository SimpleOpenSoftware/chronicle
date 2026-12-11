# Chronicle Mobile (Rust Core + Native Shells)

Minimal, reliable native mobile audio relay, wearable controller, and quick-capture client built directly against Chronicle's two-track Audio V2 contract ([`audio.proto`](../contracts/audio/v2/proto/backend/audio_contract/v2/audio.proto)).

## Architecture

- **`mobile/core/` (`chronicle-mobile-core`)**: Shared Rust crate exported via **UniFFI** to Swift (iOS) and Kotlin (Android). Owns:
  - **Two-track Audio V2 capture & sync**:
    - **Track A — Durable local spool & parallel HTTP segment sync** (`spool.rs`, `segment_sync.rs`): Writes captured Opus packets to an on-disk spool (up to `MAX_SPOOL_BYTES`), automatically rotates segments mid-recording with epoch continuation, and uploads unsent audio in parallel via resumable HTTP (`/api/audio/segments`) once online.
    - **Track B — Lean live WebSocket uplink** (`audio_session.rs`): Streams real-time audio over `/ws/audio` (subprotocol `chronicle.audio.v2`: `ClientHello` → `StartCapture` → binary `MediaEnvelope` + `Heartbeat` → `StopCapture`), listens for live `TranscriptUpdate` events, enforces strict monotonic clocks, and handles configurable reconnect policies (`Until stopped`, bounded retries, or off).
  - **BLE wearable framing, Opus repacking, and GATT UUID registry** (`ble_framing.rs`):
    - **Omi (`3.0.15`, codec `21` / `OPUS_FS320`, 20 ms)** and older 60 ms Omi firmware.
    - **Neo 1 (`0.5.7+6`, codec `20` / `OPUS`, 10 ms)** with zero-transcode RFC 6716 `code=1`/`code=2` repacking into canonical 20 ms packets.
    - Centralized verified GATT constants for Omi (`19b10011` LED dim ratio, `19b10012` mic gain, `19b10013` charging, `19b10021` features bitmask, `cab1ab96` haptic) and Neo 1 (`19b10003` wake/sleep, `6553aac0` IMU status, `6553aacb`/`6553aaca` app liveness watchdog & countdown, `6553aac9` system reset, `6553aabb` hardware ID / MAC derivation, `6e400003`/`6553aae9` Zephyr debug logs).
  - **Pairing & Auth** (`pairing.rs`, `api.rs`): Parses 1-scan temporary pairing-code QR bundles (`{ backendUrl, pairingCode }`), direct API-key bundles (`{ backendUrl, apiKey }`), WebUI URL bundles, or bare hostnames; exchanges pairing codes, logs in with email/password, checks `/health`, and uploads manual memories (`/api/manual-memories`).
  - **Ring-buffer diagnostic logging** (`logs.rs`): Captures structured client/wearable/transport logs on disk and uploads them to the Chronicle backend on demand.
- **`mobile/ios/`**: Thin native SwiftUI app + inline iOS Share Extension (`ChronicleShareExtension`):
  - `CoreBluetooth` wearable manager, capability-driven **Wearable Controls** sheet, RSSI **Find Wearable** radar, **Test Wearable (Beta)** diagnostic suite (live `pkt/s` telemetry, GATT snapshot, and experimental **Generalized Wearable Probe** with hardware MAC extraction and saved wearable profiles).
  - `AVAudioEngine` + Apple `AVAudioConverter` Opus phone-mic capture, `NWPathMonitor` network awareness, background-drop notifications, `AVCaptureSession` + `CIDetector` QR camera/photo scanning, shared App Group Keychain (`group.com.simpleoss.chronicle`), and in-app OTA update checks (`latest.json`).
- **`mobile/android/`** *(planned)*: Thin Jetpack Compose + `BluetoothGatt` + `AudioRecord` shell binding directly to the same `chronicle-mobile-core` Kotlin bindings (`mobile/core/scripts/build-android.sh`).

---

## Running on Your iPhone from a MacBook

### 1. One-time MacBook prerequisites

```bash
# Xcode from the Mac App Store, then:
xcode-select --install

# Build tools
brew install xcodegen protobuf

# Rust toolchain + iOS targets
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
```

### 2. One-time iPhone prerequisites

1. Connect your iPhone to the MacBook over USB and tap **Trust**.
2. On the iPhone: **Settings → Privacy & Security → Developer Mode → On** (reboot once).
3. Ensure **Tailscale** is connected on your iPhone so your Chronicle HTTPS URL (`https://<host>.ts.net`) resolves.
4. In Xcode: **Settings → Accounts → +** and sign in with your Apple Developer account.

### 3. Build Rust XCFramework + generate Xcode project

From the repository root on your MacBook:

```bash
# 1. Cross-compile Rust core & generate Swift UniFFI bindings + XCFramework
cd mobile/core
./scripts/build-ios.sh

# 2. Generate Chronicle.xcodeproj via XcodeGen
cd ../ios
xcodegen generate
open Chronicle.xcodeproj
```

### 4. Sign & Run

1. In Xcode, select the **Chronicle** project in the navigator:
   - Under **Chronicle** target → **Signing & Capabilities**: select your **Team** (ensure `App Groups` = `group.com.simpleoss.chronicle` and `Keychain Sharing` = `$(AppIdentifierPrefix)com.simpleoss.chronicle` — or your own bundle prefix in `mobile/ios/project.yml` and `.entitlements` — show no signing errors).
   - Under **ChronicleShareExtension** target → **Signing & Capabilities**: select the same **Team**.
2. Choose your **iPhone** as the run destination and press **Cmd+R**.
3. Pair in the app (**Settings** gear icon):
   - **Fastest (1-scan)**: Open the Chronicle WebUI **System** page → generate a **1-Scan Pairing QR** → scan with **Scan QR** (or pick a screenshot via **QR Photo**).
   - **Manual / No Camera**: Enter your server URL (e.g. `https://your-host.ts.net`), tap **Save URL**, and either paste an API key (`chrn_...`) or sign in with email & password.

---

## Over-the-Air (OTA) iOS Releases over Tailscale HTTPS

With a paid Apple Developer account and registered devices, you can archive an Ad Hoc (`release-testing`) IPA on macOS and publish an `itms-services://` install page over Tailscale HTTPS:

```bash
# Bump CURRENT_PROJECT_VERSION (and MARKETING_VERSION if needed) in mobile/ios/project.yml first
cd mobile/core
./scripts/publish-ios-ota.sh \
  --team-id "<YOUR_APPLE_TEAM_ID>" \
  --base-url "https://<your-host>.ts.net:9451" \
  --ssh-host "<user>@<your-host>.ts.net" \
  --notes "Short release summary"
```

Useful flags:
- `--skip-rust` — reuse the already-built XCFramework when only Swift files changed.
- `--no-upload` — stage `Chronicle-<version>-<build>.ipa`, `manifest.plist`, `latest.json`, and `index.html` locally under `mobile/ios/build/ota/stage/`.
- `--remote-dir DIR` — override the target upload directory on the OTA host.

On the iPhone (connected to Tailscale), open the OTA URL in Safari or tap **Check for Updates** in Chronicle **Settings**. (`publish-ios-ota.sh` passes `-D ENABLE_SELF_HOSTED_OTA`; standard Xcode / TestFlight / App Store builds compile out the in-app OTA updater.)

---

## Testing & Verification on Linux / macOS

```bash
# Run all shared Rust core unit & resilience tests
# (pairing, Omi/Neo BLE framing, RFC 6716 10ms->20ms repacking, Audio V2 wire serialization, spool & reconnect logic)
cd mobile/core
cargo test --all-targets
```

## Android Binding Generation (Ready When Needed)

```bash
cargo install cargo-ndk
rustup target add aarch64-linux-android armv7-linux-androideabi x86_64-linux-android
cd mobile/core
./scripts/build-android.sh
```
