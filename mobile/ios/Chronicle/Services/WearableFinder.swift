import AVFoundation
import Foundation
import os
import SwiftUI
import UIKit

enum ProximityZone: String, Equatable {
    case searching = "Searching"
    case far = "Far"
    case nearby = "Nearby"
    case close = "Close"
    case rightHere = "Right Here"

    var color: Color {
        switch self {
        case .searching: return ChronicleTheme.muted
        case .far: return ChronicleTheme.muted
        case .nearby: return ChronicleTheme.warning
        case .close: return ChronicleTheme.accent
        case .rightHere: return ChronicleTheme.success
        }
    }

    var hapticInterval: TimeInterval? {
        switch self {
        case .searching: return nil
        case .far: return 1.40
        case .nearby: return 0.85
        case .close: return 0.45
        case .rightHere: return 0.22
        }
    }

    var ringProgress: Double {
        switch self {
        case .searching: return 0.08
        case .far: return 0.25
        case .nearby: return 0.52
        case .close: return 0.78
        case .rightHere: return 1.0
        }
    }

    static func from(emaRssi: Double) -> ProximityZone {
        if emaRssi > -52.0 {
            return .rightHere
        } else if emaRssi >= -65.0 {
            return .close
        } else if emaRssi >= -80.0 {
            return .nearby
        } else {
            return .far
        }
    }
}

enum ProximityTrend: Equatable {
    case unknown
    case gettingCloser
    case steady
    case movingAway

    var label: String {
        switch self {
        case .unknown: return ""
        case .gettingCloser: return "Getting closer"
        case .steady: return "Holding steady"
        case .movingAway: return "Moving away"
        }
    }

    var symbolName: String? {
        switch self {
        case .unknown: return nil
        case .gettingCloser: return "arrow.up.right"
        case .steady: return "equal"
        case .movingAway: return "arrow.down.right"
        }
    }
}

struct SonarSnapshot: Equatable {
    var packetRateHz: Double = 0
    var opusFrameMs: Int?
    var quietFloorDb: Double?
    var chirpPeakSnrDb: Double?
    var displayedSnrDb: Double?
    var broadbandDb: Double?
    var decodeErrors: Int = 0
    var totalPackets: Int = 0
}

// MARK: - Native Opus BLE Sonar Processor (runs off-main on a dedicated serial queue)

private final class AcousticSonarProcessor {
    private static let pcmSampleRate: Double = 16_000.0
    private static let chirpFreqHz: Double = 2_800.0

    private let queue = DispatchQueue(label: "com.simpleoss.chronicle.sonar", qos: .userInitiated)
    private let onSnapshot: (SonarSnapshot) -> Void

    // BLE 3-byte header fragment reassembler ([seq_u16le, frag_idx])
    private var assemblingSeq: UInt16 = 0
    private var nextFragIdx: UInt8 = 0
    private var assemblingBytes = Data()
    private var isAssembling = false

    // Stateful Apple AVAudioConverter (kAudioFormatOpus -> 16 kHz Float32 mono PCM)
    private var pcmFormat: AVAudioFormat?
    private var opusFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var configuredFramesPerPacket: Int = 0

    // Cached Hann window per decoded frame size
    private var cachedWindowSize: Int = 0
    private var cachedHannWindow: [Double] = []
    private let goertzelCoeff: Double = 2.0 * cos(2.0 * Double.pi * AcousticSonarProcessor.chirpFreqHz / AcousticSonarProcessor.pcmSampleRate)

    // Chirp timing & rolling quiet-floor estimation
    private var lastChirpSentUs: UInt64 = 0
    private var activeWindowPeakToneDb: Double?
    private var activeWindowFinalized = true
    private var quietFloorSamples: [Double] = []
    private var quietFloorDb: Double?
    private var lastChirpPeakSnrDb: Double?
    private var displayedSnrDb: Double?
    private var lastBroadbandDb: Double?
    private var detectedOpusFrameMs: Int?

    // Telemetry / rate calculation
    private var packetTimestampsUs: [UInt64] = []
    private var totalPackets = 0
    private var decodeErrors = 0
    private var lastSnapshotEmitAt: CFAbsoluteTime = 0

    init(onSnapshot: @escaping (SonarSnapshot) -> Void) {
        self.onSnapshot = onSnapshot
        self.pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.pcmSampleRate,
            channels: 1,
            interleaved: false
        )
    }

    func reset() {
        queue.async { [weak self] in
            guard let self else { return }
            self.isAssembling = false
            self.assemblingBytes.removeAll(keepingCapacity: true)
            self.converter = nil
            self.opusFormat = nil
            self.configuredFramesPerPacket = 0
            self.lastChirpSentUs = 0
            self.activeWindowPeakToneDb = nil
            self.activeWindowFinalized = true
            self.quietFloorSamples.removeAll(keepingCapacity: true)
            self.quietFloorDb = nil
            self.lastChirpPeakSnrDb = nil
            self.displayedSnrDb = nil
            self.lastBroadbandDb = nil
            self.detectedOpusFrameMs = nil
            self.packetTimestampsUs.removeAll(keepingCapacity: true)
            self.totalPackets = 0
            self.decodeErrors = 0
            self.emitSnapshot(force: true)
        }
    }

    func markChirpEmitted(atMonotonicUs hostUs: UInt64) {
        queue.async { [weak self] in
            guard let self else { return }
            // Finalize any previous window before opening the new chirp window.
            self.finalizeActiveWindowIfNeeded()
            self.lastChirpSentUs = hostUs
            self.activeWindowPeakToneDb = nil
            self.activeWindowFinalized = false
        }
    }

    func ingestBleNotification(_ data: Data, hostUs: UInt64) {
        queue.async { [weak self] in
            self?.processBleNotification(data, hostUs: hostUs)
        }
    }

    private func processBleNotification(_ data: Data, hostUs: UInt64) {
        guard data.count > 3 else { return }

        let seq = UInt16(data[data.startIndex]) | (UInt16(data[data.startIndex + 1]) << 8)
        let fragIdx = data[data.startIndex + 2]
        let payload = data.subdata(in: (data.startIndex + 3)..<data.endIndex)

        if fragIdx == 0 {
            if isAssembling && !assemblingBytes.isEmpty {
                let completed = assemblingBytes
                handleCompleteOpusPacket(completed, arrivalUs: hostUs)
            }
            assemblingSeq = seq
            nextFragIdx = 1
            assemblingBytes = payload
            isAssembling = true
            return
        }

        if isAssembling && assemblingSeq == seq && nextFragIdx == fragIdx {
            assemblingBytes.append(payload)
            nextFragIdx = nextFragIdx &+ 1
        } else {
            isAssembling = false
            assemblingBytes.removeAll(keepingCapacity: true)
        }
    }

    private func handleCompleteOpusPacket(_ packet: Data, arrivalUs: UInt64) {
        guard !packet.isEmpty else { return }

        totalPackets += 1
        packetTimestampsUs.append(arrivalUs)
        let cutoffUs = arrivalUs > 1_000_000 ? (arrivalUs - 1_000_000) : 0
        while let first = packetTimestampsUs.first, first < cutoffUs {
            packetTimestampsUs.removeFirst()
        }

        guard let durationUs = parseOpusPacketDurationUs(packet), durationUs >= 2_500 else {
            decodeErrors += 1
            emitSnapshot(force: false)
            return
        }

        let framesPerPacket = Int((UInt64(durationUs) * UInt64(Self.pcmSampleRate)) / 1_000_000)
        guard framesPerPacket > 0 else { return }
        detectedOpusFrameMs = Int(durationUs / 1_000)

        guard let samples = decodeOpusPacket(packet, framesPerPacket: framesPerPacket), !samples.isEmpty else {
            decodeErrors += 1
            emitSnapshot(force: false)
            return
        }

        let (toneDb, broadbandDb) = computeGoertzelAndBroadbandDb(samples)
        lastBroadbandDb = broadbandDb

        if lastChirpSentUs > 0 && arrivalUs >= lastChirpSentUs {
            let dtMs = Double(arrivalUs - lastChirpSentUs) / 1000.0
            if dtMs >= 30.0 && dtMs <= 400.0 {
                if let prev = activeWindowPeakToneDb {
                    activeWindowPeakToneDb = max(prev, toneDb)
                } else {
                    activeWindowPeakToneDb = toneDb
                }
            } else if dtMs > 400.0 && dtMs < 880.0 {
                finalizeActiveWindowIfNeeded()
                recordQuietFloorSample(toneDb)
            }
        } else {
            // Seed quiet-gap floor before the first chirp fires.
            recordQuietFloorSample(toneDb)
        }

        emitSnapshot(force: false)
    }

    private func finalizeActiveWindowIfNeeded() {
        guard !activeWindowFinalized else { return }
        activeWindowFinalized = true
        guard let peakDb = activeWindowPeakToneDb, let floorDb = quietFloorDb else {
            return
        }
        let snr = peakDb - floorDb
        lastChirpPeakSnrDb = snr
        if let prev = displayedSnrDb {
            // Fast attack when moving closer, smooth decay when backing away.
            displayedSnrDb = snr > prev ? (0.70 * snr + 0.30 * prev) : (0.45 * snr + 0.55 * prev)
        } else {
            displayedSnrDb = snr
        }
        emitSnapshot(force: true)
    }

    private func recordQuietFloorSample(_ toneDb: Double) {
        quietFloorSamples.append(toneDb)
        if quietFloorSamples.count > 25 {
            quietFloorSamples.removeFirst(quietFloorSamples.count - 25)
        }
        let sorted = quietFloorSamples.sorted()
        quietFloorDb = sorted[sorted.count / 2]
    }

    /// RFC 6716 Section 3.1 Opus TOC duration parser (supports Neo 1 10 ms `0xb0`, Omi 20 ms `0xb8`, Elato 60 ms `0x58`).
    private func parseOpusPacketDurationUs(_ packet: Data) -> UInt32? {
        guard let toc = packet.first else { return nil }
        let config = (toc >> 3) & 0x1F
        let frameCode = toc & 0x03

        let singleFrameUs: UInt32
        if config <= 11 {
            switch config % 4 {
            case 0: singleFrameUs = 10_000
            case 1: singleFrameUs = 20_000
            case 2: singleFrameUs = 40_000
            default: singleFrameUs = 60_000
            }
        } else if config <= 15 {
            singleFrameUs = ((config - 12) % 2 == 0) ? 10_000 : 20_000
        } else {
            switch (config - 16) % 4 {
            case 0: singleFrameUs = 2_500
            case 1: singleFrameUs = 5_000
            case 2: singleFrameUs = 10_000
            default: singleFrameUs = 20_000
            }
        }

        let frameCount: UInt32
        switch frameCode {
        case 0:
            frameCount = 1
        case 1, 2:
            frameCount = 2
        case 3:
            guard packet.count >= 2 else { return nil }
            frameCount = UInt32(packet[packet.startIndex + 1] & 0x3F)
        default:
            return nil
        }

        guard frameCount > 0 else { return nil }
        return singleFrameUs * frameCount
    }

    private func ensureConverter(framesPerPacket: Int) -> (AVAudioConverter, AVAudioFormat, AVAudioFormat)? {
        guard let pcmFormat else { return nil }
        if configuredFramesPerPacket == framesPerPacket,
           let converter,
           let opusFormat {
            return (converter, opusFormat, pcmFormat)
        }

        var desc = AudioStreamBasicDescription(
            mSampleRate: Self.pcmSampleRate,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(framesPerPacket),
            mBytesPerFrame: 0,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        guard let opusFmt = AVAudioFormat(streamDescription: &desc),
              let conv = AVAudioConverter(from: opusFmt, to: pcmFormat) else {
            return nil
        }
        conv.primeMethod = .none

        self.opusFormat = opusFmt
        self.converter = conv
        self.configuredFramesPerPacket = framesPerPacket
        return (conv, opusFmt, pcmFormat)
    }

    private func decodeOpusPacket(_ packet: Data, framesPerPacket: Int) -> [Float]? {
        guard let (converter, opusFormat, pcmFormat) = ensureConverter(framesPerPacket: framesPerPacket) else {
            return nil
        }

        let compressed = AVAudioCompressedBuffer(
            format: opusFormat,
            packetCapacity: 1,
            maximumPacketSize: max(packet.count, 1)
        )
        compressed.packetCount = 1
        compressed.byteLength = UInt32(packet.count)
        packet.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                compressed.data.copyMemory(from: base, byteCount: packet.count)
            }
        }
        compressed.packetDescriptions?.pointee = AudioStreamPacketDescription(
            mStartOffset: 0,
            mVariableFramesInPacket: 0,
            mDataByteSize: UInt32(packet.count)
        )

        guard let pcmOut = AVAudioPCMBuffer(
            pcmFormat: pcmFormat,
            frameCapacity: AVAudioFrameCount(framesPerPacket)
        ) else {
            return nil
        }

        var supplied = false
        var decodeError: NSError?
        let status = converter.convert(to: pcmOut, error: &decodeError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return compressed
        }

        guard decodeError == nil,
              (status == .haveData || status == .inputRanDry),
              pcmOut.frameLength > 0,
              let channelData = pcmOut.floatChannelData?[0] else {
            return nil
        }

        let count = Int(pcmOut.frameLength)
        return Array(UnsafeBufferPointer(start: channelData, count: count))
    }

    private func hannWindow(size: Int) -> [Double] {
        if cachedWindowSize == size {
            return cachedHannWindow
        }
        let denom = Double(max(size - 1, 1))
        let win = (0..<size).map { i in
            0.5 * (1.0 - cos(2.0 * Double.pi * Double(i) / denom))
        }
        cachedWindowSize = size
        cachedHannWindow = win
        return win
    }

    private func computeGoertzelAndBroadbandDb(_ samples: [Float]) -> (Double, Double) {
        let n = samples.count
        guard n > 0 else { return (-120.0, -120.0) }
        let window = hannWindow(size: n)
        let coeff = goertzelCoeff

        var s0 = 0.0
        var s1 = 0.0
        var s2 = 0.0
        var sumSq = 0.0

        for i in 0..<n {
            let x = Double(samples[i])
            sumSq += x * x
            let xw = x * window[i]
            s0 = xw + coeff * s1 - s2
            s2 = s1
            s1 = s0
        }

        let power = max(s1 * s1 + s2 * s2 - coeff * s1 * s2, 0.0)
        // Normalize by coherent Hann window gain (0.5 * N)^2
        let normTone = max(power / (Double(n) * Double(n) * 0.25), 1e-12)
        let toneDb = 10.0 * log10(normTone)

        let rmsPower = max(sumSq / Double(n), 1e-12)
        let broadbandDb = 10.0 * log10(rmsPower)
        return (toneDb, broadbandDb)
    }

    private func emitSnapshot(force: Bool) {
        let now = CFAbsoluteTimeGetCurrent()
        if !force && (now - lastSnapshotEmitAt) < 0.12 {
            return
        }
        lastSnapshotEmitAt = now

        let snap = SonarSnapshot(
            packetRateHz: Double(packetTimestampsUs.count),
            opusFrameMs: detectedOpusFrameMs,
            quietFloorDb: quietFloorDb,
            chirpPeakSnrDb: lastChirpPeakSnrDb,
            displayedSnrDb: displayedSnrDb,
            broadbandDb: lastBroadbandDb,
            decodeErrors: decodeErrors,
            totalPackets: totalPackets
        )
        DispatchQueue.main.async { [weak self] in
            self?.onSnapshot(snap)
        }
    }
}

// MARK: - WearableFinder (@MainActor coordinator for Find Wearable UI)

@MainActor
final class WearableFinder: ObservableObject {
    @Published var targetDeviceId: UUID?
    @Published var targetDeviceName: String = "Wearable"
    @Published var rawRssi: Int?
    @Published var emaRssi: Double?
    @Published var zone: ProximityZone = .searching
    @Published var trend: ProximityTrend = .unknown
    @Published var lastSignalAt: Date?

    @Published var isSonarActive = false
    @Published var isBlinkingLed = false
    @Published var isBuzzing = false
    @Published var chirpPulseCount = 0
    @Published var sonar = SonarSnapshot()
    @Published var statusError: String?

    private weak var model: AppModel?
    private var isActive = false

    // BLE proximity smoothing & haptic tick state
    private let emaAlpha = 0.25
    private var emaHistory: [(time: TimeInterval, ema: Double)] = []
    private var freshnessTimer: Timer?
    private var hapticTimer: Timer?
    private var lastHapticAt: TimeInterval = 0
    private let lightImpact = UIImpactFeedbackGenerator(style: .light)
    private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    private let rigidImpact = UIImpactFeedbackGenerator(style: .rigid)

    // Acoustic Chirp Sonar playback engine
    private static let chirpSampleRate: Double = 48_000.0
    private static let chirpFrequencyHz: Double = 2_800.0
    private static let chirpDurationSec: Double = 0.150
    private static let chirpPeriodSec: TimeInterval = 0.900

    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var chirpBuffer: AVAudioPCMBuffer?
    private var chirpTimer: Timer?
    private var sonarProcessor: AcousticSonarProcessor?

    // Neo 1 LED blink / Omi buzz loops
    private var ledBlinkTimer: Timer?
    private var ledAwakeState = true
    private var buzzTimer: Timer?

    init() {
        self.sonarProcessor = AcousticSonarProcessor { [weak self] snapshot in
            Task { @MainActor [weak self] in
                self?.sonar = snapshot
            }
        }
    }

    var isConnectedToTarget: Bool {
        guard let connected = model?.connectedWearable else { return false }
        return targetDeviceId == nil || connected.id == targetDeviceId
    }

    var connectedBatteryPercent: Int? {
        guard isConnectedToTarget else { return nil }
        return model?.connectedWearable?.batteryPercent
    }

    var canBlinkNeoLed: Bool {
        isConnectedToTarget && (model?.connectedWearable?.hasNeoControl == true)
    }

    var canBuzzOmi: Bool {
        isConnectedToTarget && (model?.connectedWearable?.hasHaptic == true)
    }

    var isMuffledWarning: Bool {
        guard isSonarActive,
              let ema = emaRssi,
              ema > -55.0,
              sonar.packetRateHz > 2.0,
              let snr = sonar.displayedSnrDb,
              snr < 6.0 else {
            return false
        }
        return true
    }

    var fusionHint: String {
        if isMuffledWarning {
            return "BLE is very close, but sound is muffled — check cushions, pockets, or bags."
        }
        if isSonarActive {
            if !isConnectedToTarget {
                return "Connecting to wearable mic for Sonar — keep moving toward stronger BLE."
            }
            if sonar.packetRateHz < 2.0 {
                return "Waiting for wearable mic audio — ensure the wearable is awake and in range."
            }
            if let snr = sonar.displayedSnrDb {
                if snr >= 14.0 {
                    return "Strong chirp echo — your wearable has a clear line of sight right near you."
                } else if snr >= 6.0 {
                    return "Chirp heard — sweep the iPhone around to maximize the +dB peak."
                } else {
                    return "Weak chirp echo — keep sweeping or walk closer so the mic picks up the tone."
                }
            }
            return "Listening for 2.8 kHz chirp echoes from the wearable mic…"
        }

        switch zone {
        case .searching:
            return "Scanning for your wearable's Bluetooth signal…"
        case .far:
            return "Weak signal — walk slowly around the room and watch for dBm to rise."
        case .nearby:
            return "Wearable is nearby — sweep slowly or connect and turn on Sonar."
        case .close:
            return "Getting close — turn on Sonar or LED/Buzz to pinpoint the exact spot."
        case .rightHere:
            return "Right here — turn on Sonar or Blink LED to spot it immediately."
        }
    }

    // MARK: - Lifecycle

    func start(with model: AppModel) {
        guard !isActive else { return }
        self.model = model
        self.isActive = true
        self.statusError = nil

        model.setFindModeActive(true)

        if let connected = model.connectedWearable {
            targetDeviceId = connected.id
            targetDeviceName = connected.name
        } else if let lastId = model.lastWearableId {
            targetDeviceId = lastId
            targetDeviceName = model.lastWearableName ?? "Saved Wearable"
        } else if let first = model.discoveredWearables.first {
            targetDeviceId = first.id
            targetDeviceName = first.name
        }

        model.setWearableRssiHandler { [weak self] rssi in
            Task { @MainActor [weak self] in
                self?.handleRssiSample(rssi)
            }
        }
        model.setWearableAdvertisementHandler { [weak self] device in
            Task { @MainActor [weak self] in
                self?.handleAdvertisement(device)
            }
        }

        syncRssiSource()
        startFreshnessAndHapticTimers()
    }

    func stopAll() {
        guard isActive else { return }
        isActive = false

        stopSonar()
        stopBlinkLed(restoreAwake: true)
        stopBuzz()

        freshnessTimer?.invalidate()
        freshnessTimer = nil
        hapticTimer?.invalidate()
        hapticTimer = nil

        model?.stopWearableRssiPolling()
        model?.stopFindScan()
        model?.setWearableRssiHandler(nil)
        model?.setWearableAdvertisementHandler(nil)
        model?.setFindAudioTap(nil)
        model?.setWearableAudioNotificationsForFindMode(false)
        model?.setFindModeActive(false)
    }

    func handleWearableStateChanged(_ state: WearableConnectionState) {
        guard isActive else { return }
        if case .connected(let info) = state {
            if targetDeviceId == nil || targetDeviceId == info.id {
                targetDeviceId = info.id
                targetDeviceName = info.name
            }
            // If Sonar was armed while connecting, activate BLE audio notifications now.
            if isSonarActive {
                model?.setWearableAudioNotificationsForFindMode(true)
            }
        } else {
            if isBlinkingLed {
                stopBlinkLed(restoreAwake: false)
            }
            if isBuzzing {
                stopBuzz()
            }
        }
        syncRssiSource()
    }

    func selectTarget(id: UUID, name: String) {
        guard targetDeviceId != id else { return }
        targetDeviceId = id
        targetDeviceName = name
        resetRssiState()
        syncRssiSource()
    }

    func restartScan() {
        statusError = nil
        resetRssiState()
        model?.startFindScan()
    }

    // MARK: - Acoustic Chirp Sonar

    func startSonar() {
        guard let model else { return }
        statusError = nil

        // Never allow Find Mode sonar audio while an upload relay session is active.
        guard !model.isStreaming else {
            statusError = "Pause the active audio relay before enabling Sonar."
            return
        }

        // Neo 1 sleep (`0x00`) stops audio streaming; stop LED blinking and wake Neo first.
        if isBlinkingLed {
            stopBlinkLed(restoreAwake: true)
        }

        do {
            try startChirpAudioEngine()
        } catch {
            statusError = "Could not start speaker chirp: \(error.localizedDescription)"
            return
        }

        sonarProcessor?.reset()
        model.setFindAudioTap { [weak self] data, hostUs in
            self?.sonarProcessor?.ingestBleNotification(data, hostUs: hostUs)
        }

        if let targetId = targetDeviceId, model.connectedWearable?.id != targetId {
            model.connectWearable(targetId)
        }
        model.setWearableAudioNotificationsForFindMode(true)
        isSonarActive = true

        // Wait ~350 ms before first chirp so quiet-gap floor seeds from initial mic frames.
        chirpTimer?.invalidate()
        let firstFire = Date().addingTimeInterval(0.35)
        let timer = Timer(fire: firstFire, interval: Self.chirpPeriodSec, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.emitChirp()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        chirpTimer = timer
    }

    func stopSonar() {
        chirpTimer?.invalidate()
        chirpTimer = nil

        if isSonarActive {
            isSonarActive = false
            model?.setFindAudioTap(nil)
            model?.setWearableAudioNotificationsForFindMode(false)
        }

        stopChirpAudioEngine()
        sonarProcessor?.reset()
    }

    private func startChirpAudioEngine() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.chirpSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw NSError(domain: "WearableFinder", code: 1, userInfo: [NSLocalizedDescriptionKey: "Playback audio format unavailable."])
        }

        let frameCount = AVAudioFrameCount(Self.chirpSampleRate * Self.chirpDurationSec)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw NSError(domain: "WearableFinder", code: 2, userInfo: [NSLocalizedDescriptionKey: "Chirp buffer allocation failed."])
        }
        buffer.frameLength = frameCount

        if let samples = buffer.floatChannelData?[0] {
            let n = Int(frameCount)
            let denom = Double(max(n - 1, 1))
            let omega = 2.0 * Double.pi * Self.chirpFrequencyHz / Self.chirpSampleRate
            for i in 0..<n {
                let hann = 0.5 * (1.0 - cos(2.0 * Double.pi * Double(i) / denom))
                samples[i] = Float(0.85 * hann * sin(omega * Double(i)))
            }
        }

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()
        player.play()

        self.audioEngine = engine
        self.playerNode = player
        self.chirpBuffer = buffer
    }

    private func emitChirp() {
        guard isSonarActive,
              let engine = audioEngine,
              let player = playerNode,
              let buffer = chirpBuffer else {
            return
        }
        if !engine.isRunning {
            try? engine.start()
            player.play()
        }
        let sentUs = MonotonicClock.nowMicros()
        sonarProcessor?.markChirpEmitted(atMonotonicUs: sentUs)
        player.scheduleBuffer(buffer, at: nil, options: .interrupts, completionHandler: nil)
        chirpPulseCount += 1
    }

    private func stopChirpAudioEngine() {
        playerNode?.stop()
        audioEngine?.stop()
        playerNode = nil
        audioEngine = nil
        chirpBuffer = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - Neo 1 Blink LED & Omi Haptic Buzz

    func toggleBlinkLed() {
        if isBlinkingLed {
            stopBlinkLed(restoreAwake: true)
            return
        }
        guard canBlinkNeoLed, !isSonarActive else { return }
        isBlinkingLed = true
        ledAwakeState = false
        model?.setNeoAwake(false)

        ledBlinkTimer?.invalidate()
        let timer = Timer(timeInterval: 0.80, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isBlinkingLed else { return }
                self.ledAwakeState.toggle()
                self.model?.setNeoAwake(self.ledAwakeState)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        ledBlinkTimer = timer
    }

    func stopBlinkLed(restoreAwake: Bool) {
        ledBlinkTimer?.invalidate()
        ledBlinkTimer = nil
        let wasBlinking = isBlinkingLed
        isBlinkingLed = false
        if wasBlinking && restoreAwake && canBlinkNeoLed {
            model?.setNeoAwake(true)
        }
    }

    func toggleBuzz() {
        if isBuzzing {
            stopBuzz()
            return
        }
        guard canBuzzOmi else { return }
        isBuzzing = true
        model?.triggerWearableHaptic(pattern: 3)

        buzzTimer?.invalidate()
        let timer = Timer(timeInterval: 0.90, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isBuzzing else { return }
                self.model?.triggerWearableHaptic(pattern: 3)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        buzzTimer = timer
    }

    func stopBuzz() {
        buzzTimer?.invalidate()
        buzzTimer = nil
        isBuzzing = false
    }

    // MARK: - Internal BLE RSSI Tracking & Haptics

    private func syncRssiSource() {
        guard let model else { return }
        if isConnectedToTarget {
            model.stopFindScan()
            model.startWearableRssiPolling(interval: 0.30)
        } else {
            model.stopWearableRssiPolling()
            model.startFindScan()
        }
    }

    private func resetRssiState() {
        rawRssi = nil
        emaRssi = nil
        zone = .searching
        trend = .unknown
        lastSignalAt = nil
        emaHistory.removeAll()
    }

    private func handleAdvertisement(_ device: DiscoveredWearable) {
        if targetDeviceId == nil {
            targetDeviceId = device.id
            targetDeviceName = device.name
        }
        guard targetDeviceId == device.id else { return }
        targetDeviceName = device.name
        // Prefer connected readRSSI() when already connected to this target.
        if !isConnectedToTarget {
            handleRssiSample(device.rssi)
        }
    }

    private func handleRssiSample(_ rssi: Int) {
        guard rssi != 127, rssi <= 0 else { return }
        rawRssi = rssi
        lastSignalAt = Date()

        let updatedEma: Double
        if let prev = emaRssi {
            updatedEma = emaAlpha * Double(rssi) + (1.0 - emaAlpha) * prev
        } else {
            updatedEma = Double(rssi)
        }
        emaRssi = updatedEma
        zone = ProximityZone.from(emaRssi: updatedEma)

        let now = ProcessInfo.processInfo.systemUptime
        emaHistory.append((time: now, ema: updatedEma))
        while let first = emaHistory.first, (now - first.time) > 3.2 {
            emaHistory.removeFirst()
        }

        // Compare against the sample ~2 s ago (require >= 1.0 s of history).
        let targetTime = now - 2.0
        if let baseline = emaHistory.first(where: { $0.time >= targetTime }),
           (now - baseline.time) >= 1.0 {
            let delta = updatedEma - baseline.ema
            if delta >= 2.5 {
                trend = .gettingCloser
            } else if delta <= -2.5 {
                trend = .movingAway
            } else {
                trend = .steady
            }
        } else {
            trend = .unknown
        }
    }

    private func startFreshnessAndHapticTimers() {
        freshnessTimer?.invalidate()
        freshnessTimer = Timer.scheduledTimer(withTimeInterval: 0.50, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isActive else { return }
                if let last = self.lastSignalAt, Date().timeIntervalSince(last) > 4.0 {
                    self.zone = .searching
                    self.trend = .unknown
                }
            }
        }

        hapticTimer?.invalidate()
        hapticTimer = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.maybeFireProximityHaptic()
            }
        }
    }

    private func maybeFireProximityHaptic() {
        guard isActive,
              let interval = zone.hapticInterval,
              let last = lastSignalAt,
              Date().timeIntervalSince(last) <= 3.0 else {
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard (now - lastHapticAt) >= interval else { return }
        lastHapticAt = now

        switch zone {
        case .searching:
            break
        case .far, .nearby:
            lightImpact.impactOccurred(intensity: 0.55)
        case .close:
            mediumImpact.impactOccurred(intensity: 0.75)
        case .rightHere:
            rigidImpact.impactOccurred(intensity: 0.95)
        }
    }
}
