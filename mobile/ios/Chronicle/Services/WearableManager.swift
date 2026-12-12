import CoreBluetooth
import Foundation

struct DiscoveredWearable: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int
    let advertisedServices: [String]
}

struct ConnectedWearableInfo: Equatable {
    let id: UUID
    let name: String
    var manufacturer: String?
    var model: String?
    var firmware: String?
    var batteryPercent: Int?
    var codecLabel: String?
    var kind: CaptureSourceKind
    var hasNeoControl: Bool
    var hasHaptic: Bool = false
    var isCharging: Bool? = nil
    var neoIsAwake: Bool? = nil
    var hasLedToggle: Bool = false
    var hasLedBrightness: Bool = false
    var ledEnabled: Bool? = nil
    var ledBrightnessPercent: Int? = nil
    var hasMicGain: Bool = false
    var micGainLevel: Int? = nil
    var omiFeaturesMask: UInt32? = nil
    var hasNeoSettingsService: Bool = false
    var hasNeoImu: Bool = false
    var neoImuEnabled: Bool? = nil
    var hasNeoWatchdog: Bool = false
    var neoWatchdogEnabled: Bool? = nil
    var hasFirmwareLogs: Bool = false
}

struct GattCharSnapshot: Identifiable, Equatable {
    let id: String
    let serviceUuid: String
    let charUuid: String
    let properties: String
    var hexValue: String
    var asciiValue: String?
}

struct GattAuditState: Equatable {
    var isRunning: Bool = false
    var phase: String = ""
    var discoveredServices: Int = 0
    var completedServices: Int = 0
    var totalReads: Int = 0
    var completedReads: Int = 0
    var startedAt: Date? = nil
    var finishedDurationSeconds: Double? = nil
    var timedOut: Bool = false
    var timeoutSeconds: Double = 10.0
}

enum WearableConnectionState: Equatable {
    case bluetoothUnavailable(String)
    case disconnected
    case scanning
    case connecting(String)
    case reconnecting(String)
    case connected(ConnectedWearableInfo)
}

enum WearableDisconnectOrigin: Equatable {
    case userRequested
    case unexpectedLinkLoss
    case bluetoothPoweredOff
    case unsupportedCodec
}

/// CoreBluetooth Central managing Omi (3.0.15, codec 21, 20 ms) and Neo 1 (0.5.7+6, codec 20, 10 ms).
///
/// Uses iOS-native pending `central.connect(peripheral, options: nil)` immediately on unexpected
/// disconnects so `bluetoothd` holds the reconnect request across app suspension and termination,
/// waking Chronicle as soon as the wearable returns in range.
final class WearableManager: NSObject {
    private let uuids = bleConstants()

    private lazy var wearableServiceUUID = CBUUID(string: uuids.wearableServiceUuid)
    private lazy var audioDataCharUUID = CBUUID(string: uuids.audioDataCharUuid)
    private lazy var audioCodecCharUUID = CBUUID(string: uuids.audioCodecCharUuid)
    private lazy var neoControlCharUUID = CBUUID(string: uuids.neoControlCharUuid)
    private lazy var omiSettingsServiceUUID = CBUUID(string: uuids.omiSettingsServiceUuid)
    private lazy var omiLedDimRatioCharUUID = CBUUID(string: uuids.omiLedDimRatioCharUuid)
    private lazy var omiMicGainCharUUID = CBUUID(string: uuids.omiMicGainCharUuid)
    private lazy var omiChargingStatusCharUUID = CBUUID(string: uuids.omiChargingStatusCharUuid)
    private lazy var omiFeaturesServiceUUID = CBUUID(string: uuids.omiFeaturesServiceUuid)
    private lazy var omiFeaturesCharUUID = CBUUID(string: uuids.omiFeaturesCharUuid)
    private lazy var omiHapticServiceUUID = CBUUID(string: uuids.omiHapticServiceUuid)
    private lazy var omiHapticCharUUID = CBUUID(string: uuids.omiHapticCharUuid)
    private lazy var neoSystemStatesServiceUUID = CBUUID(string: uuids.neoSystemStatesServiceUuid)
    private lazy var neoSystemStatesCharUUID = CBUUID(string: uuids.neoSystemStatesCharUuid)
    private lazy var neoSettingsServiceUUID = CBUUID(string: uuids.neoSettingsServiceUuid)
    private lazy var neoWatchdogToggleCharUUID = CBUUID(string: uuids.neoWatchdogToggleCharUuid)
    private lazy var neoWatchdogHeartbeatCharUUID = CBUUID(string: uuids.neoWatchdogHeartbeatCharUuid)
    private lazy var neoImuStatusCharUUID = CBUUID(string: uuids.neoImuStatusCharUuid)
    private lazy var neoSystemResetCharUUID = CBUUID(string: uuids.neoSystemResetCharUuid)
    private lazy var neoLogServiceUUID = CBUUID(string: uuids.neoLogServiceUuid)
    private lazy var neoLogCharUUID = CBUUID(string: uuids.neoLogCharUuid)
    private lazy var nusServiceUUID = CBUUID(string: uuids.nusServiceUuid)
    private lazy var nusRxCharUUID = CBUUID(string: uuids.nusRxCharUuid)
    private lazy var nusTxCharUUID = CBUUID(string: uuids.nusTxCharUuid)
    private lazy var batteryServiceUUID = CBUUID(string: uuids.batteryServiceUuid)
    private lazy var batteryLevelCharUUID = CBUUID(string: uuids.batteryLevelCharUuid)
    private lazy var deviceInfoServiceUUID = CBUUID(string: uuids.deviceInfoServiceUuid)
    private lazy var manufacturerCharUUID = CBUUID(string: uuids.manufacturerCharUuid)
    private lazy var modelCharUUID = CBUUID(string: uuids.modelCharUuid)
    private lazy var firmwareCharUUID = CBUUID(string: uuids.firmwareCharUuid)

    private let bleQueue = DispatchQueue(label: "com.simpleoss.chronicle.ble", qos: .userInitiated)
    private var central: CBCentralManager?
    private var peripheralsById: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var audioDataChar: CBCharacteristic?
    private var neoControlChar: CBCharacteristic?
    private var omiLedDimRatioChar: CBCharacteristic?
    private var omiMicGainChar: CBCharacteristic?
    private var omiChargingStatusChar: CBCharacteristic?
    private var omiFeaturesChar: CBCharacteristic?
    private var omiHapticChar: CBCharacteristic?
    private var neoWatchdogToggleChar: CBCharacteristic?
    private var neoWatchdogHeartbeatChar: CBCharacteristic?
    private var neoImuStatusChar: CBCharacteristic?
    private var neoSystemResetChar: CBCharacteristic?
    private var neoLogChar: CBCharacteristic?
    private var nusTxChar: CBCharacteristic?
    private var allCharacteristicsByUuid: [CBUUID: CBCharacteristic] = [:]
    private var connectedInfo: ConnectedWearableInfo?

    private var userInitiatedDisconnect = false
    private var shouldAudioNotify = false
    private var isReconnectPending = false
    private var hasEmittedWearableReadyForCurrentConnection = false
    private var hasInitializedNeoWakeForCurrentConnection = false
    private var pendingRecoveryDeviceId: UUID?
    private var pendingRecoveryDeviceName: String?
    private var lastConnectFailAt: CFAbsoluteTime = 0
    private var isFindScanning = false
    private var lastDiscoveredEmitAt: CFAbsoluteTime = 0
    private var scanStopWorkItem: DispatchWorkItem?
    private var failRetryWorkItem: DispatchWorkItem?
    private var rssiPollTimer: DispatchSourceTimer?

    // Test Wearable (Beta) diagnostic state
    private var isFullGattAuditActive = false
    private var isGeneralizedProbeMode = false
    private var probeRestoreFwLogsOffAfterSample = false
    private var probeLogSampleWorkItem: DispatchWorkItem?
    private var auditState = GattAuditState()
    private var auditPendingReadKeys: Set<String> = []
    private var auditTimeoutWorkItem: DispatchWorkItem?
    private var isFirmwareLogCaptureEnabled = false
    private var firmwareLogLinesCaptured = 0
    private let maxFirmwareLogLinesPerSession = 250
    private var gattSnapshotsByKey: [String: GattCharSnapshot] = [:]
    private var gattRawValuesByUuid: [String: Data] = [:]
    private var pendingProbeLabelsByUuid: [CBUUID: String] = [:]

    /// Whether to auto-connect to the last known wearable on cold app launch.
    var autoConnectLastOnLaunch: Bool = true
    /// Whether an unexpected mid-session BLE drop must automatically recover in the background.
    /// Always enabled while Chronicle has an active wearable capture intent.
    var autoRecoverUnexpectedDrop: Bool = false
    /// Whether to keep the wearable indicator LED off when connected (Omi: dim_ratio=0 even while recording;
    /// Neo 1: keep asleep with light off whenever idle and sleep automatically when recording stops).
    var keepLightOffOnConnect: Bool = false

    var onStateChanged: ((WearableConnectionState) -> Void)?
    var onDiscoveredChanged: (([DiscoveredWearable]) -> Void)?
    var onAdvertisementRssi: ((DiscoveredWearable) -> Void)?
    var onRssiUpdated: ((Int) -> Void)?
    var onAudioNotification: ((Data, UInt64, Int64) -> Void)?
    var onError: ((String) -> Void)?
    var onUnexpectedDisconnect: ((String, WearableDisconnectOrigin) -> Void)?
    var onWearableReady: ((ConnectedWearableInfo, Bool) -> Void)?
    var onDiagnosticEvent: ((String) -> Void)?
    var onGattSnapshotUpdated: (([GattCharSnapshot]) -> Void)?
    var onGattAuditStateChanged: ((GattAuditState) -> Void)?
    var onWearableProbeCompleted: ((SavedWearableProfile) -> Void)?

    private var discovered: [UUID: DiscoveredWearable] = [:]

    override init() {
        super.init()
    }

    /// Starts the CoreBluetooth central AFTER callbacks are bound, so early `willRestoreState`
    /// and `.poweredOn` events are never lost.
    func start() {
        bleQueue.async { [weak self] in
            guard let self, self.central == nil else { return }
            self.central = CBCentralManager(
                delegate: self,
                queue: self.bleQueue,
                options: [
                    CBCentralManagerOptionRestoreIdentifierKey: "com.simpleoss.chronicle.ble",
                    CBCentralManagerOptionShowPowerAlertKey: true,
                ]
            )
        }
    }

    func setAutoRecoverUnexpectedDrop(_ enabled: Bool) {
        bleQueue.async { [weak self] in
            self?.autoRecoverUnexpectedDrop = enabled
        }
    }

    func startScan(durationSeconds: TimeInterval = 10) {
        bleQueue.async { [weak self] in
            guard let self, let central = self.central else { return }
            guard central.state == .poweredOn else {
                self.emitState(.bluetoothUnavailable(self.stateMessage(for: central.state)))
                return
            }
            self.isFindScanning = false
            self.cancelFailRetry()
            self.discovered.removeAll()
            self.emitDiscovered(force: true)
            self.emitState(.scanning)

            // Broad scan (nil service filter) because some firmwares advertise name only without the 128-bit UUID.
            central.scanForPeripherals(
                withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
            )

            self.scanStopWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.stopScan()
            }
            self.scanStopWorkItem = item
            self.bleQueue.asyncAfter(deadline: .now() + durationSeconds, execute: item)
        }
    }

    func stopScan() {
        bleQueue.async { [weak self] in
            self?.stopScanOnBleQueue()
        }
    }

    private func stopScanOnBleQueue() {
        scanStopWorkItem?.cancel()
        scanStopWorkItem = nil
        isFindScanning = false
        if let central, central.isScanning {
            central.stopScan()
        }
        if activePeripheral == nil, central?.state == .poweredOn {
            if let recName = pendingRecoveryDeviceName {
                emitState(.reconnecting(recName))
            } else {
                emitState(.disconnected)
            }
        }
    }

    /// Continuous scan with duplicate advertisements enabled for live disconnected RSSI tracking in Find Mode.
    func startFindScan() {
        bleQueue.async { [weak self] in
            guard let self, let central = self.central else { return }
            guard central.state == .poweredOn else {
                self.emitState(.bluetoothUnavailable(self.stateMessage(for: central.state)))
                return
            }
            self.scanStopWorkItem?.cancel()
            self.scanStopWorkItem = nil
            self.isFindScanning = true
            central.scanForPeripherals(
                withServices: nil,
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
            )
        }
    }

    func stopFindScan() {
        bleQueue.async { [weak self] in
            guard let self, self.isFindScanning else { return }
            self.stopScanOnBleQueue()
        }
    }

    /// Poll `readRSSI()` on the currently connected peripheral at ~300 ms intervals for Find Mode.
    func startRssiPolling(interval: TimeInterval = 0.30) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.rssiPollTimer?.cancel()
            let timer = DispatchSource.makeTimerSource(queue: self.bleQueue)
            timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(30))
            timer.setEventHandler { [weak self] in
                guard let self,
                      let peripheral = self.activePeripheral,
                      peripheral.state == .connected else {
                    return
                }
                peripheral.readRSSI()
            }
            self.rssiPollTimer = timer
            timer.resume()
        }
    }

    func stopRssiPolling() {
        bleQueue.async { [weak self] in
            self?.rssiPollTimer?.cancel()
            self?.rssiPollTimer = nil
        }
    }

    /// Trigger Omi stock haptic pattern (`1`=20 ms, `2`=50 ms, `3`=500 ms) when supported.
    func triggerHaptic(pattern: UInt8) {
        bleQueue.async { [weak self] in
            guard let self,
                  let peripheral = self.activePeripheral,
                  peripheral.state == .connected,
                  let ch = self.omiHapticChar else {
                return
            }
            let writeType: CBCharacteristicWriteType = ch.properties.contains(.write) ? .withResponse : .withoutResponse
            peripheral.writeValue(Data([pattern]), for: ch, type: writeType)
            appendAppLog(level: "info", tag: "ble", message: "Triggered wearable haptic pattern=\(pattern)")
        }
    }

    /// Toggle Neo 1 wake/sleep state via `19b10003` (`0x01` awake/LED on, `0x00` sleep/LED off).
    func setNeoAwake(_ awake: Bool) {
        bleQueue.async { [weak self] in
            guard let self,
                  let peripheral = self.activePeripheral,
                  peripheral.state == .connected,
                  let ctrl = self.neoControlChar else {
                return
            }
            peripheral.writeValue(Data([awake ? 0x01 : 0x00]), for: ctrl, type: .withResponse)
            self.connectedInfo?.neoIsAwake = awake
            self.publishConnectedUpdate()
            appendAppLog(level: "info", tag: "ble", message: "Set Neo 1 wake state awake=\(awake)")
        }
    }

    /// Toggle Neo 1 IMU sensor (`6553aac0`: `0x00` off, `0x01` on).
    func setNeoImuEnabled(_ enabled: Bool) {
        bleQueue.async { [weak self] in
            guard let self,
                  let peripheral = self.activePeripheral,
                  peripheral.state == .connected,
                  let ch = self.neoImuStatusChar else {
                return
            }
            self.writeCharacteristic(Data([enabled ? 0x01 : 0x00]), to: ch, on: peripheral)
            self.connectedInfo?.neoImuEnabled = enabled
            self.publishConnectedUpdate()
            appendAppLog(level: "info", tag: "ble", message: "Set Neo 1 IMU enabled=\(enabled)")
            if ch.properties.contains(.read) {
                self.bleQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self, self.activePeripheral === peripheral, peripheral.state == .connected else { return }
                    peripheral.readValue(for: ch)
                }
            }
        }
    }

    /// Toggle Neo 1 app liveness watchdog (`6553aacb`: ASCII `"on"` / `"off"`).
    func setNeoWatchdogEnabled(_ enabled: Bool) {
        bleQueue.async { [weak self] in
            guard let self,
                  let peripheral = self.activePeripheral,
                  peripheral.state == .connected,
                  let ch = self.neoWatchdogToggleChar else {
                return
            }
            let text = enabled ? "on" : "off"
            self.writeCharacteristic(Data(text.utf8), to: ch, on: peripheral)
            self.connectedInfo?.neoWatchdogEnabled = enabled
            self.publishConnectedUpdate()
            appendAppLog(level: "info", tag: "ble", message: "Set Neo 1 BLE liveness watchdog=\(text)")
            if ch.properties.contains(.read) {
                self.bleQueue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
                    guard let self, self.activePeripheral === peripheral, peripheral.state == .connected else { return }
                    peripheral.readValue(for: ch)
                }
            }
        }
    }

    /// Update the persisted "keep light off when connected" policy, optionally applying immediately.
    func setKeepLightOffOnConnect(_ enabled: Bool, applyImmediately: Bool = true) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.keepLightOffOnConnect = enabled
            guard enabled, applyImmediately,
                  let peripheral = self.activePeripheral,
                  peripheral.state == .connected else {
                return
            }
            self.applyLightOffOnBleQueue(on: peripheral, reason: "policy_enabled")
        }
    }

    /// Turn the connected wearable's indicator LED on or off (Omi `19b10011` PWM dim ratio).
    func setLedEnabled(_ enabled: Bool, preferredBrightness: Int = 50) {
        bleQueue.async { [weak self] in
            guard let self,
                  let peripheral = self.activePeripheral,
                  peripheral.state == .connected,
                  let dimChar = self.omiLedDimRatioChar else {
                return
            }
            let target = enabled ? UInt8(min(max(preferredBrightness, 10), 100)) : 0
            self.writeCharacteristic(Data([target]), to: dimChar, on: peripheral)
            self.connectedInfo?.ledBrightnessPercent = Int(target)
            self.connectedInfo?.ledEnabled = target > 0
            self.publishConnectedUpdate()
            appendAppLog(level: "info", tag: "ble", message: "Set Omi LED dim_ratio=\(target)%")
            if dimChar.properties.contains(.read) {
                self.bleQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self, self.activePeripheral === peripheral, peripheral.state == .connected else { return }
                    peripheral.readValue(for: dimChar)
                }
            }
        }
    }

    /// Set Omi LED brightness (`0...100`, where `0` turns the LED off completely).
    func setLedBrightness(_ percent: Int) {
        bleQueue.async { [weak self] in
            guard let self,
                  let peripheral = self.activePeripheral,
                  peripheral.state == .connected,
                  let dimChar = self.omiLedDimRatioChar else {
                return
            }
            let clamped = UInt8(min(max(percent, 0), 100))
            self.writeCharacteristic(Data([clamped]), to: dimChar, on: peripheral)
            self.connectedInfo?.ledBrightnessPercent = Int(clamped)
            self.connectedInfo?.ledEnabled = clamped > 0
            self.publishConnectedUpdate()
            appendAppLog(level: "info", tag: "ble", message: "Set Omi LED brightness=\(clamped)%")
            if dimChar.properties.contains(.read) {
                self.bleQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self, self.activePeripheral === peripheral, peripheral.state == .connected else { return }
                    peripheral.readValue(for: dimChar)
                }
            }
        }
    }

    /// Set Omi microphone hardware gain (`0...8`, firmware default is `6`).
    func setMicGain(_ level: Int) {
        bleQueue.async { [weak self] in
            guard let self,
                  let peripheral = self.activePeripheral,
                  peripheral.state == .connected,
                  let gainChar = self.omiMicGainChar else {
                return
            }
            let clamped = UInt8(min(max(level, 0), 8))
            self.writeCharacteristic(Data([clamped]), to: gainChar, on: peripheral)
            self.connectedInfo?.micGainLevel = Int(clamped)
            self.publishConnectedUpdate()
            appendAppLog(level: "info", tag: "ble", message: "Set Omi mic gain=\(clamped)")
            if gainChar.properties.contains(.read) {
                self.bleQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    guard let self, self.activePeripheral === peripheral, peripheral.state == .connected else { return }
                    peripheral.readValue(for: gainChar)
                }
            }
        }
    }

    // MARK: - Test Wearable (Beta) Diagnostics

    /// Discover ALL GATT services & characteristics on the connected wearable and read every
    /// readable characteristic (excluding raw audio stream `19b10001`), logging the complete table.
    func runFullGattSnapshot() {
        bleQueue.async { [weak self] in
            self?.startGattAuditOnBleQueue(generalizedProbe: false)
        }
    }

    /// Experimental generalized wearable fingerprint probe: runs a full GATT discovery + read pass,
    /// extracts hardware MAC / Device Info / capabilities, samples firmware logs briefly if available,
    /// persists a local `SavedWearableProfile`, and logs structured JSON for server-side comparison.
    func runGeneralizedWearableProbe() {
        bleQueue.async { [weak self] in
            self?.startGattAuditOnBleQueue(generalizedProbe: true)
        }
    }

    private func startGattAuditOnBleQueue(generalizedProbe: Bool) {
        guard let peripheral = activePeripheral,
              peripheral.state == .connected else {
            emitDiagnostic("No wearable connected.")
            return
        }
        auditTimeoutWorkItem?.cancel()
        probeLogSampleWorkItem?.cancel()
        isFullGattAuditActive = true
        isGeneralizedProbeMode = generalizedProbe
        probeRestoreFwLogsOffAfterSample = false
        auditPendingReadKeys.removeAll()
        gattSnapshotsByKey.removeAll()
        gattRawValuesByUuid.removeAll()
        emitGattSnapshots()

        let timeoutSecs = generalizedProbe ? 12.0 : 10.0
        auditState = GattAuditState(
            isRunning: true,
            phase: generalizedProbe ? "Probing GATT services…" : "Discovering GATT services…",
            discoveredServices: 0,
            completedServices: 0,
            totalReads: 0,
            completedReads: 0,
            startedAt: Date(),
            finishedDurationSeconds: nil,
            timedOut: false,
            timeoutSeconds: timeoutSecs
        )
        emitGattAuditState()

        let timeoutWork = DispatchWorkItem { [weak self] in
            self?.finishFullGattAudit(timedOut: true)
        }
        auditTimeoutWorkItem = timeoutWork
        bleQueue.asyncAfter(deadline: .now() + timeoutSecs, execute: timeoutWork)

        let name = connectedInfo?.name ?? peripheral.name ?? "Wearable"
        let modeLabel = generalizedProbe ? "generalized wearable probe" : "full GATT snapshot"
        emitDiagnostic("Starting \(modeLabel) on \(name) (max \(Int(timeoutSecs))s)…")
        peripheral.discoverServices(nil)
    }

    /// Enable or disable live Zephyr firmware log capture (`6e400003` NUS TX or `6553aae9`).
    func setFirmwareLogCaptureEnabled(_ enabled: Bool) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            self.isFirmwareLogCaptureEnabled = enabled
            if enabled {
                self.firmwareLogLinesCaptured = 0
            }
            guard let peripheral = self.activePeripheral,
                  peripheral.state == .connected else {
                return
            }
            // Prefer NUS TX (`6e400003`) to avoid duplicate lines if both NUS TX and `6553aae9` exist.
            if let ch = self.nusTxChar ?? self.neoLogChar {
                if ch.properties.contains(.notify) {
                    peripheral.setNotifyValue(enabled, for: ch)
                    self.emitDiagnostic("Firmware log capture \(enabled ? "enabled" : "disabled") on \(ch.uuid.uuidString.lowercased())")
                }
            } else if enabled {
                self.emitDiagnostic("No firmware log characteristic discovered on this wearable.")
            }
        }
    }

    /// Write a diagnostic probe payload to a specific GATT characteristic UUID and optionally read back.
    func probeCharacteristicWrite(uuidString: String, payload: Data, label: String, readBackAfterMs: Int = 300) {
        bleQueue.async { [weak self] in
            guard let self,
                  let peripheral = self.activePeripheral,
                  peripheral.state == .connected else {
                self?.emitDiagnostic("[\(label)] Failed: wearable not connected")
                return
            }
            let targetUuid = CBUUID(string: uuidString)
            guard let ch = self.findCharacteristic(uuid: targetUuid, on: peripheral) else {
                self.emitDiagnostic("[\(label)] Characteristic \(uuidString) not found (run Full GATT Snapshot first)")
                return
            }
            self.pendingProbeLabelsByUuid[targetUuid] = label
            let hex = Self.hexString(payload)
            let ascii = Self.printableAscii(payload).map { " ascii=\"\($0)\"" } ?? ""
            self.emitDiagnostic("[\(label)] WRITE \(targetUuid.uuidString.lowercased()) hex=\(hex)\(ascii)")
            self.writeCharacteristic(payload, to: ch, on: peripheral)

            if readBackAfterMs >= 0, ch.properties.contains(.read) {
                self.bleQueue.asyncAfter(deadline: .now() + .milliseconds(readBackAfterMs)) { [weak self] in
                    guard let self, self.activePeripheral === peripheral, peripheral.state == .connected else { return }
                    self.pendingProbeLabelsByUuid[targetUuid] = "\(label) readback"
                    peripheral.readValue(for: ch)
                }
            }
        }
    }

    /// Read a specific GATT characteristic UUID and log its raw hex + printable ASCII.
    func probeCharacteristicRead(uuidString: String, label: String) {
        bleQueue.async { [weak self] in
            guard let self,
                  let peripheral = self.activePeripheral,
                  peripheral.state == .connected else {
                self?.emitDiagnostic("[\(label)] Failed: wearable not connected")
                return
            }
            let targetUuid = CBUUID(string: uuidString)
            guard let ch = self.findCharacteristic(uuid: targetUuid, on: peripheral) else {
                self.emitDiagnostic("[\(label)] Characteristic \(uuidString) not found")
                return
            }
            guard ch.properties.contains(.read) else {
                self.emitDiagnostic("[\(label)] Characteristic \(targetUuid.uuidString.lowercased()) is not readable")
                return
            }
            self.pendingProbeLabelsByUuid[targetUuid] = label
            peripheral.readValue(for: ch)
        }
    }

    func connect(deviceId: UUID) {
        bleQueue.async { [weak self] in
            self?.connectOnBleQueue(deviceId: deviceId, isReconnect: false)
        }
    }

    private func connectOnBleQueue(deviceId: UUID, isReconnect: Bool) {
        guard let central else { return }
        guard central.state == .poweredOn else {
            if isReconnect {
                pendingRecoveryDeviceId = deviceId
            }
            emitState(.bluetoothUnavailable(stateMessage(for: central.state)))
            return
        }
        stopScanOnBleQueue()
        cancelFailRetry()
        userInitiatedDisconnect = false
        isReconnectPending = isReconnect

        let peripheral: CBPeripheral?
        if let cached = peripheralsById[deviceId] {
            peripheral = cached
        } else {
            peripheral = central.retrievePeripherals(withIdentifiers: [deviceId]).first
        }

        guard let target = peripheral else {
            pendingRecoveryDeviceId = nil
            pendingRecoveryDeviceName = nil
            emitError("Wearable not found. Scan again while it is awake.")
            emitState(.disconnected)
            return
        }

        peripheralsById[target.identifier] = target
        activePeripheral = target
        target.delegate = self
        resetDiscoveredCharacteristics()

        let displayName = target.name ?? discovered[deviceId]?.name ?? ChronicleStore.shared.lastWearableName ?? "Wearable"
        pendingRecoveryDeviceId = isReconnect ? deviceId : nil
        pendingRecoveryDeviceName = isReconnect ? displayName : nil

        appendAppLog(level: "info", tag: "ble", message: "Connecting to wearable \(displayName) (reconnect=\(isReconnect))")
        emitState(isReconnect ? .reconnecting(displayName) : .connecting(displayName))
        central.connect(target, options: nil)
    }

    func reconnectLastKnownIfAvailable() {
        bleQueue.async { [weak self] in
            guard let self,
                  let central = self.central,
                  self.autoConnectLastOnLaunch,
                  self.activePeripheral == nil,
                  central.state == .poweredOn,
                  let lastId = ChronicleStore.shared.lastWearableId else {
                return
            }
            self.connectOnBleQueue(deviceId: lastId, isReconnect: false)
        }
    }

    func disconnect(sleepNeo: Bool = true) {
        bleQueue.async { [weak self] in
            self?.disconnectOnBleQueue(sleepNeo: sleepNeo)
        }
    }

    private func disconnectOnBleQueue(sleepNeo: Bool) {
        userInitiatedDisconnect = true
        shouldAudioNotify = false
        isReconnectPending = false
        pendingRecoveryDeviceId = nil
        pendingRecoveryDeviceName = nil
        cancelFailRetry()
        guard let peripheral = activePeripheral, let central else {
            emitState(.disconnected)
            return
        }

        if let audioChar = audioDataChar, audioChar.isNotifying {
            peripheral.setNotifyValue(false, for: audioChar)
        }
        if sleepNeo, let ctrl = neoControlChar, peripheral.state == .connected {
            peripheral.writeValue(Data([0x00]), for: ctrl, type: .withResponse)
        }
        central.cancelPeripheralConnection(peripheral)
        if peripheral.state != .connected {
            activePeripheral = nil
            connectedInfo = nil
            emitState(.disconnected)
        }
    }

    func setAudioStreamingEnabled(_ enabled: Bool) {
        bleQueue.async { [weak self] in
            guard let self else { return }
            let changed = self.shouldAudioNotify != enabled
            self.shouldAudioNotify = enabled
            guard let peripheral = self.activePeripheral,
                  peripheral.state == .connected else {
                return
            }
            if changed {
                appendAppLog(level: "info", tag: "ble", message: "Wearable audio streaming \(enabled ? "enabled" : "disabled")")
            }
            if enabled, let ctrl = self.neoControlChar {
                peripheral.writeValue(Data([0x01]), for: ctrl, type: .withResponse)
                self.connectedInfo?.neoIsAwake = true
                self.publishConnectedUpdate()
            } else if !enabled, self.keepLightOffOnConnect, let ctrl = self.neoControlChar {
                peripheral.writeValue(Data([0x00]), for: ctrl, type: .withResponse)
                self.connectedInfo?.neoIsAwake = false
                self.publishConnectedUpdate()
                appendAppLog(level: "info", tag: "ble", message: "Slept Neo 1 on idle (light off)")
            }
            if let audioChar = self.audioDataChar {
                peripheral.setNotifyValue(enabled, for: audioChar)
            }
        }
    }

    // MARK: - Helpers

    private func shouldRecoverDrop() -> Bool {
        !userInitiatedDisconnect && (autoRecoverUnexpectedDrop || autoConnectLastOnLaunch)
    }

    private func queueImmediateBackgroundSafeReconnect(for peripheral: CBPeripheral, name: String) {
        guard let central, central.state == .poweredOn else {
            pendingRecoveryDeviceId = peripheral.identifier
            pendingRecoveryDeviceName = name
            return
        }
        peripheralsById[peripheral.identifier] = peripheral
        activePeripheral = peripheral
        peripheral.delegate = self
        isReconnectPending = true
        pendingRecoveryDeviceId = peripheral.identifier
        pendingRecoveryDeviceName = name
        appendAppLog(
            level: "info",
            tag: "ble",
            message: "Queued immediate CoreBluetooth pending reconnect for \(name)"
        )
        emitState(.reconnecting(name))
        // iOS CoreBluetooth pending connect has no timeout and wakes Chronicle even when suspended.
        central.connect(peripheral, options: nil)
    }

    private func cancelFailRetry() {
        failRetryWorkItem?.cancel()
        failRetryWorkItem = nil
    }

    private func resetDiscoveredCharacteristics() {
        auditTimeoutWorkItem?.cancel()
        auditTimeoutWorkItem = nil
        probeLogSampleWorkItem?.cancel()
        probeLogSampleWorkItem = nil
        audioDataChar = nil
        neoControlChar = nil
        omiLedDimRatioChar = nil
        omiMicGainChar = nil
        omiChargingStatusChar = nil
        omiFeaturesChar = nil
        omiHapticChar = nil
        neoWatchdogToggleChar = nil
        neoWatchdogHeartbeatChar = nil
        neoImuStatusChar = nil
        neoSystemResetChar = nil
        neoLogChar = nil
        nusTxChar = nil
        allCharacteristicsByUuid.removeAll()
        gattSnapshotsByKey.removeAll()
        gattRawValuesByUuid.removeAll()
        auditPendingReadKeys.removeAll()
        pendingProbeLabelsByUuid.removeAll()
        hasEmittedWearableReadyForCurrentConnection = false
        hasInitializedNeoWakeForCurrentConnection = false
        isGeneralizedProbeMode = false
        probeRestoreFwLogsOffAfterSample = false
        if isFullGattAuditActive {
            isFullGattAuditActive = false
            auditState.isRunning = false
            auditState.phase = "Disconnected"
            emitGattAuditState()
        }
        isFirmwareLogCaptureEnabled = false
        firmwareLogLinesCaptured = 0
    }

    private func discoverKnownServices(on peripheral: CBPeripheral) {
        peripheral.discoverServices([
            wearableServiceUUID,
            omiSettingsServiceUUID,
            omiFeaturesServiceUUID,
            omiHapticServiceUUID,
            neoSystemStatesServiceUUID,
            neoSettingsServiceUUID,
            neoLogServiceUUID,
            nusServiceUUID,
            batteryServiceUUID,
            deviceInfoServiceUUID,
        ])
    }

    private func writeCharacteristic(_ data: Data, to characteristic: CBCharacteristic, on peripheral: CBPeripheral) {
        let writeType: CBCharacteristicWriteType = characteristic.properties.contains(.write)
            ? .withResponse
            : .withoutResponse
        peripheral.writeValue(data, for: characteristic, type: writeType)
    }

    private func applyLightOffOnBleQueue(on peripheral: CBPeripheral, reason: String) {
        if let dimChar = omiLedDimRatioChar {
            writeCharacteristic(Data([0x00]), to: dimChar, on: peripheral)
            connectedInfo?.ledBrightnessPercent = 0
            connectedInfo?.ledEnabled = false
            publishConnectedUpdate()
            appendAppLog(level: "info", tag: "ble", message: "Auto-applied Omi LED off (dim_ratio=0, reason=\(reason))")
        } else if let ctrl = neoControlChar, !shouldAudioNotify {
            // Neo 1 firmware 0.5.7+6 couples its white Trust Light to wake state (`19b10003`);
            // keep it asleep (light off) whenever idle without interrupting active streaming.
            peripheral.writeValue(Data([0x00]), for: ctrl, type: .withResponse)
            connectedInfo?.neoIsAwake = false
            publishConnectedUpdate()
            appendAppLog(level: "info", tag: "ble", message: "Auto-slept Neo 1 while idle (light off, reason=\(reason))")
        }
    }

    private func emitGattAuditState() {
        let state = auditState
        DispatchQueue.main.async { [weak self] in
            self?.onGattAuditStateChanged?(state)
        }
    }

    private func maybeFinishFullGattAudit() {
        guard isFullGattAuditActive else { return }
        if auditState.discoveredServices > 0,
           auditState.completedServices >= auditState.discoveredServices,
           auditPendingReadKeys.isEmpty {
            finishFullGattAudit(timedOut: false)
        }
    }

    private func finishFullGattAudit(timedOut: Bool) {
        guard isFullGattAuditActive else { return }
        let wasProbe = isGeneralizedProbeMode
        isFullGattAuditActive = false
        auditTimeoutWorkItem?.cancel()
        auditTimeoutWorkItem = nil

        if wasProbe, !timedOut,
           let peripheral = activePeripheral,
           peripheral.state == .connected,
           let logChar = (nusTxChar ?? neoLogChar),
           logChar.properties.contains(.notify),
           !isFirmwareLogCaptureEnabled {
            // Briefly sample live firmware logs for 1.8s without leaving log capture on afterwards.
            isFirmwareLogCaptureEnabled = true
            firmwareLogLinesCaptured = 0
            probeRestoreFwLogsOffAfterSample = true
            peripheral.setNotifyValue(true, for: logChar)
            auditState.phase = "Sampling firmware logs (1.8s)…"
            emitGattAuditState()

            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if self.probeRestoreFwLogsOffAfterSample {
                    self.probeRestoreFwLogsOffAfterSample = false
                    self.isFirmwareLogCaptureEnabled = false
                    if self.activePeripheral === peripheral, peripheral.state == .connected {
                        peripheral.setNotifyValue(false, for: logChar)
                    }
                }
                self.finalizeAuditOrProbe(timedOut: false, emitProfile: true)
            }
            probeLogSampleWorkItem = work
            bleQueue.asyncAfter(deadline: .now() + 1.8, execute: work)
            return
        }

        finalizeAuditOrProbe(timedOut: timedOut, emitProfile: wasProbe)
    }

    private func finalizeAuditOrProbe(timedOut: Bool, emitProfile: Bool) {
        isGeneralizedProbeMode = false
        let elapsed = auditState.startedAt.map { Date().timeIntervalSince($0) } ?? 0
        auditState.isRunning = false
        auditState.timedOut = timedOut
        auditState.finishedDurationSeconds = elapsed

        if emitProfile, let peripheral = activePeripheral {
            let profile = buildWearableProfile(for: peripheral)
            let macLabel = profile.hardwareMac ?? "n/a"
            auditState.phase = String(
                format: "Probe saved · MAC %@ · %d chars (%.1fs)",
                macLabel,
                profile.characteristicCount,
                elapsed
            )
            logWearableProbeProfile(profile)
            DispatchQueue.main.async { [weak self] in
                self?.onWearableProbeCompleted?(profile)
            }
        } else if timedOut {
            auditState.phase = String(
                format: "Timed out after %.1fs (%d/%d read)",
                elapsed,
                auditState.completedReads,
                auditState.totalReads
            )
            emitDiagnostic("Full GATT snapshot timed out after \(String(format: "%.1f", elapsed))s (\(auditState.completedReads)/\(auditState.totalReads) read)")
        } else {
            auditState.phase = String(
                format: "Done · %d/%d read in %.1fs",
                auditState.completedReads,
                auditState.totalReads,
                elapsed
            )
            emitDiagnostic("Full GATT snapshot complete (\(auditState.completedReads)/\(auditState.totalReads) read across \(auditState.discoveredServices) services in \(String(format: "%.1f", elapsed))s)")
        }
        emitGattAuditState()
    }

    private func buildWearableProfile(for peripheral: CBPeripheral) -> SavedWearableProfile {
        let info = connectedInfo
        let snaps = gattSnapshotsByKey.values
        let serviceSet = Set(snaps.map(\.serviceUuid))
        let charSet = Set(snaps.map(\.charUuid))

        func utf8Value(_ shortHex: String) -> String? {
            for (uuid, raw) in gattRawValuesByUuid {
                if uuid == shortHex || uuid.hasPrefix("0000\(shortHex)-") {
                    let s = String(data: raw, encoding: .utf8)?
                        .trimmingCharacters(in: .controlCharacters)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if let s, !s.isEmpty { return s }
                }
            }
            return nil
        }

        let hwRev = utf8Value("2a27")
        let serial = utf8Value("2a25")
        let extractedMac = Self.extractHardwareMac(from: gattRawValuesByUuid, serialFallback: serial)

        var caps: [String] = []
        let hasUuid: (String) -> Bool = { target in
            let lower = target.lowercased()
            return charSet.contains(lower) || serviceSet.contains(lower)
        }
        if hasUuid(uuids.audioDataCharUuid) { caps.append("audio_stream") }
        if hasUuid(uuids.audioCodecCharUuid) { caps.append("audio_codec") }
        if hasUuid(uuids.neoControlCharUuid) { caps.append("neo_power_ctrl") }
        if hasUuid(uuids.neoSystemStatesCharUuid) { caps.append("neo_system_states") }
        if hasUuid(uuids.neoImuStatusCharUuid) { caps.append("neo_imu") }
        if hasUuid(uuids.neoWatchdogToggleCharUuid) { caps.append("neo_watchdog") }
        if hasUuid(uuids.neoSystemResetCharUuid) { caps.append("neo_reset") }
        if hasUuid(uuids.omiLedDimRatioCharUuid) { caps.append("omi_led_dim") }
        if hasUuid(uuids.omiMicGainCharUuid) { caps.append("omi_mic_gain") }
        if hasUuid(uuids.omiChargingStatusCharUuid) { caps.append("omi_charging") }
        if hasUuid(uuids.omiFeaturesCharUuid) { caps.append("omi_features") }
        if hasUuid(uuids.omiHapticCharUuid) { caps.append("omi_haptic") }
        if hasUuid(uuids.nusTxCharUuid) || hasUuid(uuids.neoLogCharUuid) { caps.append("fw_logs") }
        if hasUuid("8d53dc1d-1db7-4cd3-868b-8a527460aa84") { caps.append("mcumgr_smp") }
        if hasUuid("180f") || hasUuid(uuids.batteryServiceUuid) { caps.append("battery") }

        let iso = ISO8601DateFormatter().string(from: Date())
        return SavedWearableProfile(
            id: peripheral.identifier.uuidString,
            name: info?.name ?? peripheral.name ?? "Wearable",
            hardwareMac: extractedMac,
            manufacturer: info?.manufacturer ?? utf8Value("2a29"),
            model: info?.model ?? utf8Value("2a24"),
            firmware: info?.firmware ?? utf8Value("2a26"),
            hardwareRevision: hwRev,
            serialNumber: serial,
            codecLabel: info?.codecLabel,
            serviceCount: serviceSet.count,
            characteristicCount: snaps.count,
            capabilities: caps,
            probedAtIso: iso
        )
    }

    private func logWearableProbeProfile(_ profile: SavedWearableProfile) {
        if let encoded = try? JSONEncoder().encode(profile),
           let json = String(data: encoded, encoding: .utf8) {
            appendAppLog(level: "info", tag: "wearable_probe", message: "PROFILE_JSON \(json)")
        }
        let mac = profile.hardwareMac ?? "unknown"
        let caps = profile.capabilities.joined(separator: ",")
        emitDiagnostic("Probe saved: \(profile.name) mac=\(mac) svcs=\(profile.serviceCount) chars=\(profile.characteristicCount) caps=[\(caps)]")
    }

    private static func extractHardwareMac(from rawByUuid: [String: Data], serialFallback: String?) -> String? {
        // 1. Neo 1 `6553aabb` encodes 6-byte LE address (first 6 bytes; static random MSB has top bits 0b11).
        if let aabb = rawByUuid["6553aabb-99fa-405d-9e90-e9fa061d873e"], aabb.count >= 6 {
            var bytes = Array(aabb.prefix(6).reversed())
            bytes[0] |= 0xc0
            return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
        }
        // 2. Standard BLE Device Information System ID (`2a23` / `00002a23-...`): 8-byte IEEE EUI-64 with FF:FE middle.
        for (uuid, raw) in rawByUuid where (uuid == "2a23" || uuid.hasPrefix("00002a23-")) && raw.count == 8 {
            if raw[3] == 0xfe && raw[4] == 0xff {
                let macBytes = [raw[7], raw[6], raw[5], raw[2], raw[1], raw[0]]
                return macBytes.map { String(format: "%02X", $0) }.joined(separator: ":")
            }
        }
        // 3. Serial number string formatted as MAC address.
        if let serial = serialFallback {
            let clean = serial.trimmingCharacters(in: .whitespacesAndNewlines)
            if clean.count == 17, clean.filter({ $0 == ":" }).count == 5 {
                return clean.uppercased()
            }
        }
        return nil
    }

    private func findCharacteristic(uuid: CBUUID, on peripheral: CBPeripheral) -> CBCharacteristic? {
        if let cached = allCharacteristicsByUuid[uuid] {
            return cached
        }
        for service in peripheral.services ?? [] {
            for ch in service.characteristics ?? [] where ch.uuid == uuid {
                allCharacteristicsByUuid[uuid] = ch
                return ch
            }
        }
        return nil
    }

    private func emitDiagnostic(_ line: String) {
        appendAppLog(level: "info", tag: "wearable_test", message: line)
        DispatchQueue.main.async { [weak self] in
            self?.onDiagnosticEvent?(line)
        }
    }

    private func emitGattSnapshots() {
        let sorted = gattSnapshotsByKey.values.sorted {
            if $0.serviceUuid != $1.serviceUuid {
                return $0.serviceUuid < $1.serviceUuid
            }
            return $0.charUuid < $1.charUuid
        }
        DispatchQueue.main.async { [weak self] in
            self?.onGattSnapshotUpdated?(sorted)
        }
    }

    private static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func printableAscii(_ data: Data) -> String? {
        guard !data.isEmpty, let str = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = str.trimmingCharacters(in: .controlCharacters)
        guard !trimmed.isEmpty, trimmed.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value < 127 }) else {
            return nil
        }
        return trimmed
    }

    private static func formatProperties(_ props: CBCharacteristicProperties) -> String {
        var names: [String] = []
        if props.contains(.read) { names.append("read") }
        if props.contains(.write) { names.append("write") }
        if props.contains(.writeWithoutResponse) { names.append("write-nr") }
        if props.contains(.notify) { names.append("notify") }
        if props.contains(.indicate) { names.append("indicate") }
        return names.isEmpty ? "none" : names.joined(separator: ",")
    }

    private static func parseNeoLedMode(_ data: Data) -> Bool? {
        if let str = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: .controlCharacters)
            .lowercased() {
            if str == "on" || str == "1" || str == "true" { return true }
            if str == "off" || str == "0" || str == "false" { return false }
        }
        if data.count == 1 {
            if data[0] == 0x00 { return false }
            if data[0] == 0x01 { return true }
        }
        return nil
    }

    private func emitState(_ state: WearableConnectionState) {
        DispatchQueue.main.async { [weak self] in
            self?.onStateChanged?(state)
        }
    }

    private func emitDiscovered(force: Bool = false) {
        let now = CFAbsoluteTimeGetCurrent()
        if !force && isFindScanning && (now - lastDiscoveredEmitAt) < 0.25 {
            return
        }
        lastDiscoveredEmitAt = now
        let sorted = discovered.values.sorted { $0.rssi > $1.rssi }
        DispatchQueue.main.async { [weak self] in
            self?.onDiscoveredChanged?(sorted)
        }
    }

    private func emitError(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onError?(message)
        }
    }

    private func stateMessage(for state: CBManagerState) -> String {
        switch state {
        case .poweredOff: return "Bluetooth is off"
        case .unauthorized: return "Bluetooth permission denied"
        case .unsupported: return "Bluetooth LE unsupported"
        default: return "Bluetooth initializing…"
        }
    }

    private func publishConnectedUpdate() {
        guard let info = connectedInfo else { return }
        emitState(.connected(info))
    }
}

// MARK: - CBCentralManagerDelegate

extension WearableManager: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        appendAppLog(level: "info", tag: "ble", message: "Bluetooth state changed: \(central.state.rawValue)")
        switch central.state {
        case .poweredOn:
            if let info = connectedInfo, activePeripheral?.state == .connected {
                emitState(.connected(info))
            } else if let pendingId = pendingRecoveryDeviceId {
                connectOnBleQueue(deviceId: pendingId, isReconnect: true)
            } else if autoRecoverUnexpectedDrop, let lastId = ChronicleStore.shared.lastWearableId {
                connectOnBleQueue(deviceId: lastId, isReconnect: true)
            } else if autoConnectLastOnLaunch, let lastId = ChronicleStore.shared.lastWearableId {
                connectOnBleQueue(deviceId: lastId, isReconnect: false)
            } else {
                emitState(.disconnected)
            }
        case .poweredOff:
            let wasConnectedName = connectedInfo?.name
            if let peripheral = activePeripheral, shouldRecoverDrop() {
                pendingRecoveryDeviceId = peripheral.identifier
                pendingRecoveryDeviceName = wasConnectedName ?? peripheral.name ?? "Wearable"
            }
            connectedInfo = nil
            resetDiscoveredCharacteristics()
            emitState(.bluetoothUnavailable(stateMessage(for: central.state)))
            if let name = wasConnectedName {
                DispatchQueue.main.async { [weak self] in
                    self?.onUnexpectedDisconnect?(name, .bluetoothPoweredOff)
                }
            }
        default:
            emitState(.bluetoothUnavailable(stateMessage(for: central.state)))
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let peripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
              let restored = peripherals.first else {
            return
        }
        peripheralsById[restored.identifier] = restored
        activePeripheral = restored
        restored.delegate = self

        let name = restored.name ?? ChronicleStore.shared.lastWearableName ?? "Wearable"
        if restored.state == .connected {
            resetDiscoveredCharacteristics()
            isReconnectPending = true
            pendingRecoveryDeviceId = nil
            pendingRecoveryDeviceName = nil
            appendAppLog(level: "info", tag: "ble", message: "Restored connected wearable \(name)")
            connectedInfo = ConnectedWearableInfo(
                id: restored.identifier,
                name: name,
                manufacturer: nil,
                model: nil,
                firmware: nil,
                batteryPercent: nil,
                codecLabel: nil,
                kind: classifyWearableKind(name: name, manufacturer: nil, hasNeoControlChar: false),
                hasNeoControl: false,
                hasHaptic: false
            )
            publishConnectedUpdate()
            discoverKnownServices(on: restored)
        } else if restored.state == .connecting {
            isReconnectPending = true
            pendingRecoveryDeviceId = restored.identifier
            pendingRecoveryDeviceName = name
            appendAppLog(level: "info", tag: "ble", message: "Restored pending BLE connection for \(name)")
            emitState(.reconnecting(name))
        }
    }

    func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let advName = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
        let serviceUuids = (advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
            .map { $0.uuidString.lowercased() }

        guard isSupportedWearableAdvertisement(name: advName, advertisedServiceUuids: serviceUuids) else {
            return
        }

        let rssiValue = RSSI.intValue
        let item = DiscoveredWearable(
            id: peripheral.identifier,
            name: advName ?? "Chronicle Wearable",
            rssi: rssiValue == 127 ? (discovered[peripheral.identifier]?.rssi ?? -100) : rssiValue,
            advertisedServices: serviceUuids
        )
        peripheralsById[peripheral.identifier] = peripheral
        discovered[peripheral.identifier] = item
        emitDiscovered()
        if rssiValue != 127 {
            DispatchQueue.main.async { [weak self] in
                self?.onAdvertisementRssi?(item)
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        cancelFailRetry()
        pendingRecoveryDeviceId = nil
        pendingRecoveryDeviceName = nil

        let name = peripheral.name ?? ChronicleStore.shared.lastWearableName ?? "Wearable"
        appendAppLog(level: "info", tag: "ble", message: "Wearable connected: \(name)")
        ChronicleStore.shared.lastWearableId = peripheral.identifier
        ChronicleStore.shared.lastWearableName = name

        connectedInfo = ConnectedWearableInfo(
            id: peripheral.identifier,
            name: name,
            manufacturer: nil,
            model: nil,
            firmware: nil,
            batteryPercent: nil,
            codecLabel: nil,
            kind: classifyWearableKind(name: name, manufacturer: nil, hasNeoControlChar: false),
            hasNeoControl: false,
            hasHaptic: false
        )
        resetDiscoveredCharacteristics()
        publishConnectedUpdate()
        discoverKnownServices(on: peripheral)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connectedInfo = nil
        let name = peripheral.name ?? pendingRecoveryDeviceName ?? ChronicleStore.shared.lastWearableName ?? "Wearable"
        let detail = error?.localizedDescription ?? "unknown error"
        appendAppLog(level: "warn", tag: "ble", message: "Failed to connect to wearable \(name): \(detail)")

        if shouldRecoverDrop() && central.state == .poweredOn {
            let now = CFAbsoluteTimeGetCurrent()
            let rapid = (now - lastConnectFailAt) < 0.75
            lastConnectFailAt = now
            if rapid {
                // Guard against tight synchronous failure loops without abandoning pending connect.
                let work = DispatchWorkItem { [weak self] in
                    self?.queueImmediateBackgroundSafeReconnect(for: peripheral, name: name)
                }
                failRetryWorkItem = work
                bleQueue.asyncAfter(deadline: .now() + 1.0, execute: work)
            } else {
                queueImmediateBackgroundSafeReconnect(for: peripheral, name: name)
            }
            return
        }

        activePeripheral = nil
        pendingRecoveryDeviceId = nil
        pendingRecoveryDeviceName = nil
        emitError("Failed to connect to wearable: \(detail)")
        emitState(.disconnected)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        let wasUnexpected = !userInitiatedDisconnect
        let name = connectedInfo?.name ?? peripheral.name ?? ChronicleStore.shared.lastWearableName ?? "Wearable"
        let errDetail = error?.localizedDescription ?? "none"
        appendAppLog(
            level: wasUnexpected ? "warn" : "info",
            tag: "ble",
            message: "Wearable disconnected: \(name) (unexpected=\(wasUnexpected), recover=\(shouldRecoverDrop()), error=\(errDetail))"
        )

        resetDiscoveredCharacteristics()
        connectedInfo = nil

        if wasUnexpected {
            let origin: WearableDisconnectOrigin = (central.state == .poweredOff)
                ? .bluetoothPoweredOff
                : .unexpectedLinkLoss

            if shouldRecoverDrop() {
                if central.state == .poweredOn {
                    queueImmediateBackgroundSafeReconnect(for: peripheral, name: name)
                } else {
                    pendingRecoveryDeviceId = peripheral.identifier
                    pendingRecoveryDeviceName = name
                    emitState(.bluetoothUnavailable(stateMessage(for: central.state)))
                }
            } else {
                activePeripheral = nil
                pendingRecoveryDeviceId = nil
                pendingRecoveryDeviceName = nil
                emitState(.disconnected)
            }

            DispatchQueue.main.async { [weak self] in
                self?.onUnexpectedDisconnect?(name, origin)
            }
        } else {
            activePeripheral = nil
            pendingRecoveryDeviceId = nil
            pendingRecoveryDeviceName = nil
            emitState(.disconnected)
        }
    }
}

// MARK: - CBPeripheralDelegate

extension WearableManager: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            emitError("Service discovery failed: \(error.localizedDescription)")
            return
        }
        guard let services = peripheral.services else { return }

        if isFullGattAuditActive {
            auditState.discoveredServices = services.count
            auditState.completedServices = 0
            auditState.phase = "Discovering characteristics (0/\(services.count) services)…"
            emitGattAuditState()
            emitDiagnostic("Discovered \(services.count) GATT service(s)")
            if services.isEmpty {
                finishFullGattAudit(timedOut: false)
                return
            }
            for service in services {
                peripheral.discoverCharacteristics(nil, for: service)
            }
            return
        }

        for service in services {
            switch service.uuid {
            case wearableServiceUUID:
                peripheral.discoverCharacteristics(
                    [audioDataCharUUID, audioCodecCharUUID, neoControlCharUUID],
                    for: service
                )
            case omiSettingsServiceUUID:
                peripheral.discoverCharacteristics(
                    [omiLedDimRatioCharUUID, omiMicGainCharUUID, omiChargingStatusCharUUID],
                    for: service
                )
            case omiFeaturesServiceUUID:
                peripheral.discoverCharacteristics([omiFeaturesCharUUID], for: service)
            case omiHapticServiceUUID:
                peripheral.discoverCharacteristics([omiHapticCharUUID], for: service)
            case neoSystemStatesServiceUUID:
                peripheral.discoverCharacteristics([neoSystemStatesCharUUID], for: service)
            case neoSettingsServiceUUID:
                peripheral.discoverCharacteristics(
                    [neoWatchdogToggleCharUUID, neoWatchdogHeartbeatCharUUID, neoImuStatusCharUUID, neoSystemResetCharUUID],
                    for: service
                )
            case neoLogServiceUUID:
                peripheral.discoverCharacteristics([neoLogCharUUID], for: service)
            case nusServiceUUID:
                peripheral.discoverCharacteristics([nusRxCharUUID, nusTxCharUUID], for: service)
            case batteryServiceUUID:
                peripheral.discoverCharacteristics([batteryLevelCharUUID], for: service)
            case deviceInfoServiceUUID:
                peripheral.discoverCharacteristics(
                    [manufacturerCharUUID, modelCharUUID, firmwareCharUUID],
                    for: service
                )
            default:
                break
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        if let error {
            emitError("Characteristic discovery failed: \(error.localizedDescription)")
            return
        }
        guard let chars = service.characteristics else { return }

        let serviceUuidStr = service.uuid.uuidString.lowercased()
        var foundAudioChar = false
        var infoChanged = false

        for ch in chars {
            allCharacteristicsByUuid[ch.uuid] = ch

            if isFullGattAuditActive {
                let charUuidStr = ch.uuid.uuidString.lowercased()
                let props = Self.formatProperties(ch.properties)
                let key = "\(serviceUuidStr):\(charUuidStr)"
                let shouldRead = ch.properties.contains(.read) && ch.uuid != audioDataCharUUID
                gattSnapshotsByKey[key] = GattCharSnapshot(
                    id: key,
                    serviceUuid: serviceUuidStr,
                    charUuid: charUuidStr,
                    properties: props,
                    hexValue: shouldRead ? "reading…" : "—",
                    asciiValue: nil
                )
                appendAppLog(
                    level: "info",
                    tag: "wearable_test",
                    message: "GATT svc=\(serviceUuidStr) char=\(charUuidStr) props=[\(props)]"
                )
                if shouldRead {
                    auditPendingReadKeys.insert(key)
                    auditState.totalReads += 1
                    peripheral.readValue(for: ch)
                }
            }

            switch ch.uuid {
            case audioDataCharUUID:
                audioDataChar = ch
                foundAudioChar = true
            case audioCodecCharUUID:
                if !isFullGattAuditActive {
                    peripheral.readValue(for: ch)
                }
            case neoControlCharUUID:
                neoControlChar = ch
                if var info = connectedInfo {
                    info.hasNeoControl = true
                    info.kind = classifyWearableKind(
                        name: info.name,
                        manufacturer: info.manufacturer,
                        hasNeoControlChar: true
                    )
                    connectedInfo = info
                    infoChanged = true
                }
                if !hasInitializedNeoWakeForCurrentConnection {
                    hasInitializedNeoWakeForCurrentConnection = true
                    if ch.properties.contains(.notify) {
                        peripheral.setNotifyValue(true, for: ch)
                    }
                    if keepLightOffOnConnect && !shouldAudioNotify {
                        // Keep Neo 1 asleep (light off) while idle until capture starts.
                        peripheral.writeValue(Data([0x00]), for: ch, type: .withResponse)
                        connectedInfo?.neoIsAwake = false
                        appendAppLog(level: "info", tag: "ble", message: "Kept Neo 1 asleep on connect (keep light off enabled)")
                    } else {
                        // Wake Neo 1 immediately after connecting.
                        peripheral.writeValue(Data([0x01]), for: ch, type: .withResponse)
                        connectedInfo?.neoIsAwake = true
                    }
                    infoChanged = true
                }
            case neoSystemStatesCharUUID:
                // Neo 1 firmware enforces a 30-second `system states CCC timeout` watchdog that
                // soft-resets BLE unless notifications are enabled on this characteristic.
                if ch.properties.contains(.notify), !ch.isNotifying {
                    peripheral.setNotifyValue(true, for: ch)
                    appendAppLog(
                        level: "info",
                        tag: "ble",
                        message: "Subscribed to Neo 1 system states (liveness CCC)"
                    )
                }
            case omiLedDimRatioCharUUID:
                omiLedDimRatioChar = ch
                connectedInfo?.hasLedToggle = true
                connectedInfo?.hasLedBrightness = true
                infoChanged = true
                if keepLightOffOnConnect {
                    applyLightOffOnBleQueue(on: peripheral, reason: "connect_discover")
                } else if !isFullGattAuditActive, ch.properties.contains(.read) {
                    peripheral.readValue(for: ch)
                }
            case omiMicGainCharUUID:
                omiMicGainChar = ch
                connectedInfo?.hasMicGain = true
                infoChanged = true
                if !isFullGattAuditActive, ch.properties.contains(.read) {
                    peripheral.readValue(for: ch)
                }
            case omiChargingStatusCharUUID:
                omiChargingStatusChar = ch
                if !isFullGattAuditActive {
                    if ch.properties.contains(.read) {
                        peripheral.readValue(for: ch)
                    }
                    if ch.properties.contains(.notify), !ch.isNotifying {
                        peripheral.setNotifyValue(true, for: ch)
                    }
                }
            case omiFeaturesCharUUID:
                omiFeaturesChar = ch
                if !isFullGattAuditActive, ch.properties.contains(.read) {
                    peripheral.readValue(for: ch)
                }
            case omiHapticCharUUID:
                omiHapticChar = ch
                connectedInfo?.hasHaptic = true
                infoChanged = true
            case neoWatchdogToggleCharUUID:
                neoWatchdogToggleChar = ch
                connectedInfo?.hasNeoSettingsService = true
                connectedInfo?.hasNeoWatchdog = true
                infoChanged = true
                if !isFullGattAuditActive, ch.properties.contains(.read) {
                    peripheral.readValue(for: ch)
                }
            case neoWatchdogHeartbeatCharUUID:
                neoWatchdogHeartbeatChar = ch
                connectedInfo?.hasNeoSettingsService = true
                infoChanged = true
            case neoImuStatusCharUUID:
                neoImuStatusChar = ch
                connectedInfo?.hasNeoSettingsService = true
                connectedInfo?.hasNeoImu = true
                infoChanged = true
                if !isFullGattAuditActive, ch.properties.contains(.read) {
                    peripheral.readValue(for: ch)
                }
            case neoSystemResetCharUUID:
                neoSystemResetChar = ch
                connectedInfo?.hasNeoSettingsService = true
                infoChanged = true
            case nusTxCharUUID:
                nusTxChar = ch
                connectedInfo?.hasFirmwareLogs = true
                infoChanged = true
                if isFirmwareLogCaptureEnabled, ch.properties.contains(.notify), !ch.isNotifying {
                    peripheral.setNotifyValue(true, for: ch)
                }
            case neoLogCharUUID:
                neoLogChar = ch
                connectedInfo?.hasFirmwareLogs = true
                infoChanged = true
                if isFirmwareLogCaptureEnabled, nusTxChar == nil, ch.properties.contains(.notify), !ch.isNotifying {
                    peripheral.setNotifyValue(true, for: ch)
                }
            case batteryLevelCharUUID:
                if !isFullGattAuditActive {
                    peripheral.readValue(for: ch)
                    if ch.properties.contains(.notify), !ch.isNotifying {
                        peripheral.setNotifyValue(true, for: ch)
                    }
                }
            case manufacturerCharUUID, modelCharUUID, firmwareCharUUID:
                if !isFullGattAuditActive {
                    peripheral.readValue(for: ch)
                }
            default:
                break
            }
        }

        if isFullGattAuditActive {
            auditState.completedServices += 1
            if auditState.completedServices < auditState.discoveredServices {
                auditState.phase = "Discovering characteristics (\(auditState.completedServices)/\(auditState.discoveredServices) services)…"
            } else {
                auditState.phase = "Reading values (\(auditState.completedReads)/\(auditState.totalReads))…"
            }
            emitGattSnapshots()
            emitGattAuditState()
            maybeFinishFullGattAudit()
        }
        if infoChanged {
            publishConnectedUpdate()
        }

        if foundAudioChar, !hasEmittedWearableReadyForCurrentConnection {
            hasEmittedWearableReadyForCurrentConnection = true
            if shouldAudioNotify, let audioDataChar {
                peripheral.setNotifyValue(true, for: audioDataChar)
            }
            let wasReconnect = isReconnectPending
            isReconnectPending = false
            if let info = connectedInfo {
                DispatchQueue.main.async { [weak self] in
                    self?.onWearableReady?(info, wasReconnect)
                }
            }
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error {
            let uuidStr = characteristic.uuid.uuidString.lowercased()
            if let probeLabel = pendingProbeLabelsByUuid.removeValue(forKey: characteristic.uuid) {
                emitDiagnostic("[\(probeLabel)] READ \(uuidStr) error: \(error.localizedDescription)")
            } else if isFullGattAuditActive {
                if let svcUuid = characteristic.service?.uuid.uuidString.lowercased() {
                    let key = "\(svcUuid):\(uuidStr)"
                    if var snap = gattSnapshotsByKey[key] {
                        snap.hexValue = "(read error)"
                        gattSnapshotsByKey[key] = snap
                        emitGattSnapshots()
                    }
                    if auditPendingReadKeys.remove(key) != nil {
                        auditState.completedReads += 1
                        auditState.phase = "Reading values (\(auditState.completedReads)/\(auditState.totalReads))…"
                        emitGattAuditState()
                        maybeFinishFullGattAudit()
                    }
                }
                emitDiagnostic("GATT read error on \(uuidStr): \(error.localizedDescription)")
            } else {
                emitError("BLE read error: \(error.localizedDescription)")
            }
            return
        }
        guard let data = characteristic.value else { return }

        // Fast path for high-frequency audio notifications (50–100 pkt/s).
        if characteristic.uuid == audioDataCharUUID {
            guard !data.isEmpty else { return }
            let hostUs = MonotonicClock.nowMicros()
            let wallMs = MonotonicClock.unixMillisNow()
            onAudioNotification?(data, hostUs, wallMs)
            return
        }

        let uuidStr = characteristic.uuid.uuidString.lowercased()
        let hex = Self.hexString(data)
        let ascii = Self.printableAscii(data)

        // Update full GATT audit table if active.
        if isFullGattAuditActive, let svcUuid = characteristic.service?.uuid.uuidString.lowercased() {
            gattRawValuesByUuid[uuidStr] = data
            let key = "\(svcUuid):\(uuidStr)"
            if var snap = gattSnapshotsByKey[key] {
                snap.hexValue = data.isEmpty ? "(empty)" : hex
                snap.asciiValue = ascii
                gattSnapshotsByKey[key] = snap
                emitGattSnapshots()
            }
            let asciiSuffix = ascii.map { " ascii=\"\($0)\"" } ?? ""
            appendAppLog(
                level: "info",
                tag: "wearable_test",
                message: "GATT VAL \(uuidStr) len=\(data.count) hex=\(hex)\(asciiSuffix)"
            )
            if auditPendingReadKeys.remove(key) != nil {
                auditState.completedReads += 1
                auditState.phase = "Reading values (\(auditState.completedReads)/\(auditState.totalReads))…"
                emitGattAuditState()
                maybeFinishFullGattAudit()
            }
        }

        // Report targeted probe readbacks.
        if let probeLabel = pendingProbeLabelsByUuid.removeValue(forKey: characteristic.uuid) {
            let asciiSuffix = ascii.map { " ascii=\"\($0)\"" } ?? ""
            emitDiagnostic("[\(probeLabel)] READ \(uuidStr) len=\(data.count) hex=\(hex)\(asciiSuffix)")
        }

        guard !data.isEmpty else { return }

        switch characteristic.uuid {
        case audioCodecCharUUID:
            let codecId = data[0]
            do {
                let label = try validateWearableCodecId(codecId: codecId)
                connectedInfo?.codecLabel = label
                appendAppLog(level: "info", tag: "ble", message: "Wearable codec detected: \(label) (id=\(codecId))")
                publishConnectedUpdate()
            } catch {
                appendAppLog(level: "error", tag: "ble", message: "Unsupported wearable codec id=\(codecId): \(error.localizedDescription)")
                emitError(error.localizedDescription)
                disconnectOnBleQueue(sleepNeo: false)
            }

        case batteryLevelCharUUID:
            connectedInfo?.batteryPercent = Int(data[0])
            publishConnectedUpdate()

        case omiLedDimRatioCharUUID:
            let ratio = min(Int(data[0]), 100)
            connectedInfo?.ledBrightnessPercent = ratio
            connectedInfo?.ledEnabled = ratio > 0
            appendAppLog(level: "info", tag: "ble", message: "Omi LED dim_ratio=\(ratio)%")
            publishConnectedUpdate()

        case omiMicGainCharUUID:
            let gain = min(Int(data[0]), 8)
            connectedInfo?.micGainLevel = gain
            appendAppLog(level: "info", tag: "ble", message: "Omi mic_gain=\(gain)")
            publishConnectedUpdate()

        case omiChargingStatusCharUUID:
            let charging = data[0] != 0
            connectedInfo?.isCharging = charging
            publishConnectedUpdate()

        case omiFeaturesCharUUID:
            if data.count >= 4 {
                let mask = UInt32(data[0])
                    | (UInt32(data[1]) << 8)
                    | (UInt32(data[2]) << 16)
                    | (UInt32(data[3]) << 24)
                connectedInfo?.omiFeaturesMask = mask
                appendAppLog(level: "info", tag: "ble", message: "Omi features bitmask=0x\(String(mask, radix: 16))")
                publishConnectedUpdate()
            }

        case neoControlCharUUID:
            connectedInfo?.neoIsAwake = data[0] != 0
            publishConnectedUpdate()

        case neoWatchdogToggleCharUUID:
            let parsed = Self.parseNeoLedMode(data)
            if let parsed {
                connectedInfo?.neoWatchdogEnabled = parsed
            }
            let asciiSuffix = ascii.map { " ascii=\"\($0)\"" } ?? ""
            appendAppLog(level: "info", tag: "ble", message: "Neo 1 watchdog (6553aacb): hex=\(hex)\(asciiSuffix) enabled=\(String(describing: parsed))")
            publishConnectedUpdate()

        case neoImuStatusCharUUID:
            let enabled = data[0] != 0
            connectedInfo?.neoImuEnabled = enabled
            appendAppLog(level: "info", tag: "ble", message: "Neo 1 IMU status (6553aac0): enabled=\(enabled)")
            publishConnectedUpdate()

        case neoWatchdogHeartbeatCharUUID:
            appendAppLog(level: "info", tag: "ble", message: "Neo 1 watchdog heartbeat (6553aaca): countdown=\(data[0])s")

        case nusTxCharUUID, neoLogCharUUID:
            guard isFirmwareLogCaptureEnabled else { return }
            let rawText = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? "hex:\(hex)"
            guard !rawText.isEmpty else { return }
            if firmwareLogLinesCaptured < maxFirmwareLogLinesPerSession {
                firmwareLogLinesCaptured += 1
                appendAppLog(level: "info", tag: "fw_log", message: rawText)
                if firmwareLogLinesCaptured == maxFirmwareLogLinesPerSession {
                    appendAppLog(level: "warn", tag: "fw_log", message: "Firmware log capture cap reached (\(maxFirmwareLogLinesPerSession) lines)")
                }
            }
            DispatchQueue.main.async { [weak self] in
                self?.onDiagnosticEvent?("[FW] \(rawText)")
            }

        case manufacturerCharUUID:
            let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters)
            if var info = connectedInfo {
                info.manufacturer = text
                info.kind = classifyWearableKind(
                    name: info.name,
                    manufacturer: text,
                    hasNeoControlChar: info.hasNeoControl
                )
                connectedInfo = info
            }
            publishConnectedUpdate()

        case modelCharUUID:
            connectedInfo?.model = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters)
            publishConnectedUpdate()

        case firmwareCharUUID:
            connectedInfo?.firmware = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters)
            publishConnectedUpdate()

        default:
            break
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil else { return }
        let value = RSSI.intValue
        guard value != 127 else { return }
        DispatchQueue.main.async { [weak self] in
            self?.onRssiUpdated?(value)
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        if let error {
            appendAppLog(
                level: "warn",
                tag: "ble",
                message: "BLE notify state error (\(characteristic.uuid.uuidString)): \(error.localizedDescription)"
            )
        }
    }

    func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let uuidStr = characteristic.uuid.uuidString.lowercased()
        if let error {
            if let probeLabel = pendingProbeLabelsByUuid[characteristic.uuid] {
                emitDiagnostic("[\(probeLabel)] WRITE ACK error (\(uuidStr)): \(error.localizedDescription)")
            }
            appendAppLog(
                level: "warn",
                tag: "ble",
                message: "BLE write error (\(uuidStr)): \(error.localizedDescription)"
            )
        } else if let probeLabel = pendingProbeLabelsByUuid[characteristic.uuid] {
            emitDiagnostic("[\(probeLabel)] WRITE ACK ok (\(uuidStr))")
        }
    }
}
