import AVFoundation
import Foundation
import os

enum PhoneMicError: LocalizedError {
    case permissionDenied
    case formatUnavailable
    case encoderUnavailable
    case encodingFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Microphone permission denied. Enable it in iOS Settings."
        case .formatUnavailable:
            return "Unable to configure 16 kHz mono audio format."
        case .encoderUnavailable:
            return "Apple Opus encoder unavailable on this device."
        case .encodingFailed(let detail):
            return "Opus encoding failed: \(detail)"
        }
    }
}

/// Captures microphone audio via AVAudioEngine (.record, no VoiceProcessingIO) and encodes
/// raw 20 ms 16 kHz mono Opus packets using Apple's built-in AVAudioConverter.
final class PhoneMicCapture {
    static let sampleRate: Double = 16_000.0
    static let frameSamples: AVAudioFrameCount = 320 // 20 ms @ 16 kHz

    private let engine = AVAudioEngine()
    private let pcmFormat: AVAudioFormat
    private let opusFormat: AVAudioFormat
    private let opusConverter: AVAudioConverter
    private var resampler: AVAudioConverter?
    private var currentInputFormat: AVAudioFormat?
    private var pendingSamples: [Int16] = []
    private var isRunning = false
    private var isPausedForInterruption = false
    private var interruptionObserverRegistered = false
    private let frameHandlerLock = OSAllocatedUnfairLock<((Data, UInt64, Int64) -> Void)?>(initialState: nil)

    var onError: ((String) -> Void)?
    var onInterruptionBegan: (() -> Void)?
    var onInterruptionEnded: ((Bool) -> Void)?

    func setOpusFrameHandler(_ handler: ((Data, UInt64, Int64) -> Void)?) {
        frameHandlerLock.withLock { $0 = handler }
    }

    init(bitRate: Int = 24_000) throws {
        guard let pcm = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Self.sampleRate,
            channels: 1,
            interleaved: true
        ) else {
            throw PhoneMicError.formatUnavailable
        }

        var desc = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatOpus,
            mFormatFlags: 0,
            mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(Self.frameSamples),
            mBytesPerFrame: 0,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 0,
            mReserved: 0
        )
        guard let opus = AVAudioFormat(streamDescription: &desc),
              let converter = AVAudioConverter(from: pcm, to: opus) else {
            throw PhoneMicError.encoderUnavailable
        }
        converter.bitRate = bitRate
        converter.primeMethod = .none

        self.pcmFormat = pcm
        self.opusFormat = opus
        self.opusConverter = converter
    }

    static func requestPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    deinit {
        stop()
    }

    func start() throws {
        guard !isRunning else { return }

        let session = AVAudioSession.sharedInstance()
        try configureSession(session)

        try configureInputTap(forceReinstall: true)
        self.pendingSamples.removeAll(keepingCapacity: true)

        if !interruptionObserverRegistered {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleInterruption(_:)),
                name: AVAudioSession.interruptionNotification,
                object: session
            )
            interruptionObserverRegistered = true
        }

        engine.prepare()
        try engine.start()
        isPausedForInterruption = false
        isRunning = true
    }

    func pauseForInterruption() {
        guard isRunning else { return }
        isRunning = false
        isPausedForInterruption = true
        engine.pause()
    }

    func resumeAfterInterruption() throws {
        guard isPausedForInterruption else { return }
        let session = AVAudioSession.sharedInstance()
        try configureSession(session)
        try configureInputTap(forceReinstall: false)

        engine.prepare()
        try engine.start()
        isPausedForInterruption = false
        isRunning = true
    }

    func stop() {
        guard isRunning || isPausedForInterruption || interruptionObserverRegistered else { return }
        isRunning = false
        isPausedForInterruption = false
        if interruptionObserverRegistered {
            NotificationCenter.default.removeObserver(
                self,
                name: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance()
            )
            interruptionObserverRegistered = false
        }
        frameHandlerLock.withLock { $0 = nil }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        pendingSamples.removeAll(keepingCapacity: false)
        resampler = nil
        currentInputFormat = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func configureSession(_ session: AVAudioSession) throws {
        try session.setCategory(.record, mode: .default, options: [])
        try session.setPreferredSampleRate(Self.sampleRate)
        try session.setPreferredIOBufferDuration(0.020)
        try session.setActive(true, options: [])
    }

    private func configureInputTap(forceReinstall: Bool) throws {
        let inputNode = engine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw PhoneMicError.formatUnavailable
        }

        let formatChanged = currentInputFormat != hwFormat
        guard forceReinstall || formatChanged || resampler == nil else {
            return
        }

        guard let resampleConverter = AVAudioConverter(from: hwFormat, to: pcmFormat) else {
            throw PhoneMicError.formatUnavailable
        }
        self.resampler = resampleConverter
        self.currentInputFormat = hwFormat

        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, when in
            self?.processInputBuffer(buffer, time: when)
        }
    }

    @objc private func handleInterruption(_ notification: Notification) {
        guard let info = notification.userInfo,
              let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
            return
        }

        switch type {
        case .began:
            guard isRunning else { return }
            pauseForInterruption()
            onInterruptionBegan?()

        case .ended:
            guard isPausedForInterruption else { return }
            let optionsRaw = (info[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            guard options.contains(.shouldResume) else {
                stop()
                onInterruptionEnded?(false)
                return
            }
            do {
                try resumeAfterInterruption()
                onInterruptionEnded?(true)
            } catch {
                stop()
                onError?(error.localizedDescription)
                onInterruptionEnded?(false)
            }

        @unknown default:
            break
        }
    }

    private func processInputBuffer(_ buffer: AVAudioPCMBuffer, time: AVAudioTime) {
        guard isRunning, let resampler else { return }

        let ratio = Self.sampleRate / buffer.format.sampleRate
        let expectedFrames = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32
        guard let converted = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: expectedFrames) else {
            return
        }

        var supplied = false
        var convertError: NSError?
        let status = resampler.convert(to: converted, error: &convertError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, convertError == nil,
              converted.frameLength > 0,
              let samplesPtr = converted.int16ChannelData?[0] else {
            return
        }

        let count = Int(converted.frameLength)
        pendingSamples.append(contentsOf: UnsafeBufferPointer(start: samplesPtr, count: count))

        let packetLen = Int(Self.frameSamples)
        let packetCount = pendingSamples.count / packetLen
        guard packetCount > 0 else { return }

        let baseHostUs: UInt64 = time.isHostTimeValid
            ? MonotonicClock.hostTimeToMicros(time.hostTime)
            : MonotonicClock.nowMicros()
        let baseWallMs = MonotonicClock.unixMillisNow()

        let frameHandler = frameHandlerLock.withLock { $0 }
        for idx in 0..<packetCount {
            let start = idx * packetLen
            let slice = Array(pendingSamples[start..<(start + packetLen)])
            do {
                let opusData = try encode20msPacket(samples: slice)
                let frameHostUs = baseHostUs + UInt64(idx) * 20_000
                let frameWallMs = baseWallMs + Int64(idx) * 20
                frameHandler?(opusData, frameHostUs, frameWallMs)
            } catch {
                onError?(error.localizedDescription)
                return
            }
        }
        pendingSamples.removeFirst(packetCount * packetLen)
    }

    private func encode20msPacket(samples: [Int16]) throws -> Data {
        guard samples.count == Int(Self.frameSamples),
              let input = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: Self.frameSamples),
              let dst = input.int16ChannelData?[0] else {
            throw PhoneMicError.formatUnavailable
        }
        input.frameLength = Self.frameSamples
        samples.withUnsafeBufferPointer { src in
            guard let base = src.baseAddress else { return }
            dst.update(from: base, count: src.count)
        }

        let maxSize = max(1, opusConverter.maximumOutputPacketSize)
        let compressed = AVAudioCompressedBuffer(
            format: opusFormat,
            packetCapacity: 1,
            maximumPacketSize: maxSize
        )

        var supplied = false
        var encodeError: NSError?
        let status = opusConverter.convert(to: compressed, error: &encodeError) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return input
        }
        if status == .error || encodeError != nil {
            throw PhoneMicError.encodingFailed(encodeError?.localizedDescription ?? "status_error")
        }
        guard compressed.packetCount == 1, compressed.byteLength > 0 else {
            throw PhoneMicError.encodingFailed("empty_opus_packet")
        }
        return Data(bytes: compressed.data, count: Int(compressed.byteLength))
    }
}
