import Foundation
import os
import SwiftUI
import UIKit

enum ActiveCaptureSource: String, CaseIterable, Identifiable {
    case wearable = "Wearable"
    case phoneMic = "Phone Mic"

    var id: String { rawValue }
}

/// Plane 1: User-owned recording intent, independent of transient BLE or network drops.
enum CaptureIntent: Equatable {
    case idle
    case capturing(ActiveCaptureSource)
    case stopping
}

struct PartialSyncSnapshot: Equatable {
    let syncedBytes: UInt64
    let totalBytes: UInt64
    let remainingClips: UInt32
}

@MainActor
final class AppModel: ObservableObject {
    @Published var backendUrl: String
    @Published var isAuthenticated: Bool
    @Published var requiresReauth: Bool = false
    @Published var userEmail: String
    @Published var isApiKeyAuth: Bool
    @Published var autoReconnectWearable: Bool {
        didSet {
            store.autoReconnectWearable = autoReconnectWearable
            wearableManager.autoConnectLastOnLaunch = autoReconnectWearable
        }
    }
    @Published var reconnectSetting: ReconnectSetting {
        didSet {
            store.reconnectSetting = reconnectSetting.rawValue
        }
    }
    @Published var autoStartWearableRelay: Bool {
        didSet {
            store.autoStartWearableRelay = autoStartWearableRelay
        }
    }
    @Published var autoSyncUnsentAudio: Bool {
        didSet {
            store.autoSyncUnsentAudio = autoSyncUnsentAudio
            if autoSyncUnsentAudio {
                Task { await maybeAutoSyncUnsentAudio() }
            }
        }
    }
    @Published var keepWearableLightOff: Bool {
        didSet {
            store.keepWearableLightOff = keepWearableLightOff
            wearableManager.setKeepLightOffOnConnect(keepWearableLightOff, applyImmediately: true)
        }
    }
    @Published var preferredLedBrightness: Int {
        didSet {
            store.preferredLedBrightness = preferredLedBrightness
        }
    }
    @Published var notifyOnUnexpectedDrop: Bool {
        didSet {
            store.notifyOnUnexpectedDrop = notifyOnUnexpectedDrop
        }
    }

    @Published var serverHealth: HealthStatus?
    @Published var serverReachable: Bool?
    @Published var serverStatusDetail: String = "Not checked"
    @Published var selectedSource: ActiveCaptureSource = .wearable
    @Published var wearableState: WearableConnectionState = .disconnected
    @Published var discoveredWearables: [DiscoveredWearable] = []

    /// Plane 1: Explicit capture intent (`idle` / `capturing` / `stopping`).
    @Published var captureIntent: CaptureIntent = .idle {
        didSet {
            syncWearableRecoveryPolicy()
        }
    }
    /// Plane 3: Server uplink state reported by the Rust core.
    @Published var relayState: RelayState = .stopped
    @Published var relayStats = RelayStats(
        packetsSent: 0,
        bytesSent: 0,
        frameDurationMs: 0,
        droppedQueuePackets: 0,
        spooledPackets: 0,
        framingErrors: 0
    )
    @Published var liveTranscript: String = ""
    @Published var lastError: String?

    @Published var unsentSummary = UnsentAudioSummary(clipCount: 0, totalDurationSecs: 0, totalBytes: 0)
    @Published var isSyncingUnsent = false
    @Published var syncProgress: SyncProgress?
    @Published var lastPartialSync: PartialSyncSnapshot?
    @Published var syncFeedback: String?
    @Published var syncFeedbackIsError = false
    @Published var diagnosticEvents: [String] = []
    @Published var gattSnapshot: [GattCharSnapshot] = []
    @Published var gattAuditState = GattAuditState()
    @Published var savedWearableProfiles: [SavedWearableProfile] = []
    @Published var latestProbeReport: SavedWearableProfile?

    private let store = ChronicleStore.shared
    private let spoolDirectoryUrl: URL
    private let wearableManager: WearableManager
    private let networkMonitor = NetworkMonitor()
    private let dropNotifier = DropNotifier()
    private var phoneMic: PhoneMicCapture?
    private var activeSession: AudioRelaySession?
    private var activeSessionToken: UUID?
    private var streamingSource: ActiveCaptureSource?
    private var userManuallyStoppedWearable = false
    private var resumePhoneMicAfterInterruption = false
    private var isStartingStream = false
    private var lastLoggedHealthKey: String?
    private var lastAutoSyncAttemptAt: Date?
    private var isFindModeActive = false
    private let findAudioTapLock = OSAllocatedUnfairLock<((Data, UInt64) -> Void)?>(initialState: nil)
    private let bleAudioPacketCountLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    private static let diagnosticTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private var tailscaleRecoveryTask: Task<Void, Never>?
    private var stopBackgroundTaskId: UIBackgroundTaskIdentifier = .invalid

    var appVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0.0"
    }

    var buildVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "0"
    }

    init() {
        let spoolUrl = store.spoolDirectoryUrl
        let logsUrl = store.logDirectoryUrl
        try? FileManager.default.createDirectory(at: spoolUrl, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: logsUrl, withIntermediateDirectories: true)
        self.spoolDirectoryUrl = spoolUrl

        initAppLog(logDir: logsUrl.path)

        self.backendUrl = store.backendUrl
        let token = store.bearerToken
        self.isAuthenticated = token != nil && !(token?.isEmpty ?? true)
        self.userEmail = store.authEmail
        self.isApiKeyAuth = token.map { isApiKey(token: $0) } ?? false
        self.autoReconnectWearable = store.autoReconnectWearable
        self.reconnectSetting = ReconnectSetting(rawValue: store.reconnectSetting) ?? .untilStopped
        self.autoStartWearableRelay = store.autoStartWearableRelay
        self.autoSyncUnsentAudio = store.autoSyncUnsentAudio
        self.keepWearableLightOff = store.keepWearableLightOff
        self.preferredLedBrightness = store.preferredLedBrightness
        self.notifyOnUnexpectedDrop = store.notifyOnUnexpectedDrop
        self.savedWearableProfiles = store.savedWearableProfiles

        self.wearableManager = WearableManager()
        wearableManager.autoConnectLastOnLaunch = autoReconnectWearable
        wearableManager.keepLightOffOnConnect = keepWearableLightOff

        // Restore persisted wearable capture intent if iOS relaunched Chronicle in the background.
        if store.desiredCaptureSource == ActiveCaptureSource.wearable.rawValue,
           self.isAuthenticated,
           !self.backendUrl.isEmpty {
            self.captureIntent = .capturing(.wearable)
            wearableManager.setAutoRecoverUnexpectedDrop(true)
        }

        appendAppLog(
            level: "info",
            tag: "app",
            message: "Chronicle iOS launched (version=\(appVersion), build=\(buildVersion), restoredIntent=\(String(describing: store.desiredCaptureSource)))"
        )

        // Bind ALL CoreBluetooth callbacks BEFORE starting CBCentralManager so early restoration
        // and `.poweredOn` callbacks are never lost.
        bindWearableCallbacks()
        wearableManager.start()
        refreshUnsentSummary()

        networkMonitor.onNetworkRecovered = { [weak self] pathDesc in
            Task { @MainActor [weak self] in
                self?.handleNetworkRecovered(pathDescription: pathDesc)
            }
        }
        networkMonitor.onNetworkLost = { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleNetworkLost()
            }
        }
        networkMonitor.start()

        if !backendUrl.isEmpty {
            Task { await refreshServerStatus() }
        }
    }

    var isCapturing: Bool {
        if case .capturing = captureIntent {
            return true
        }
        return false
    }

    var isStopping: Bool {
        captureIntent == .stopping || relayState == .stopping
    }

    var isStreaming: Bool {
        isCapturing
    }

    var connectedWearable: ConnectedWearableInfo? {
        if case .connected(let info) = wearableState {
            return info
        }
        return nil
    }

    var lastWearableId: UUID? {
        store.lastWearableId
    }

    var lastWearableName: String? {
        store.lastWearableName
    }

    private func syncWearableRecoveryPolicy() {
        let shouldRecover: Bool
        if case .capturing(.wearable) = captureIntent {
            shouldRecover = true
        } else {
            shouldRecover = false
        }
        wearableManager.setAutoRecoverUnexpectedDrop(shouldRecover)
    }

    // MARK: - Pairing, Auth & Health

    func applyPairingPayload(_ raw: String) async throws -> PairingPayload {
        let payload = try parsePairingPayload(raw: raw)
        backendUrl = payload.backendUrl
        store.backendUrl = payload.backendUrl
        lastError = nil
        requiresReauth = false

        if let code = payload.pairingCode, !code.isEmpty {
            let exchanged = try await exchangePairingCode(
                backendUrl: payload.backendUrl,
                pairingCode: code,
                deviceName: UIDevice.current.name
            )
            store.bearerToken = exchanged.token
            store.savedPassword = nil
            store.authEmail = exchanged.email
            userEmail = exchanged.email
            isAuthenticated = true
            isApiKeyAuth = isApiKey(token: exchanged.token)
            serverReachable = true
            serverStatusDetail = "Connected"
            lastError = nil
            appendAppLog(level: "info", tag: "auth", message: "Paired device via QR code")
            await refreshServerStatus()
        } else if let key = payload.apiKey, !key.isEmpty {
            try await saveAndVerifyApiKey(key)
        } else {
            await refreshServerStatus()
        }
        return payload
    }

    func saveManualBackendUrl(_ raw: String) async throws {
        let normalized = try normalizeBackendUrl(raw: raw)
        backendUrl = normalized
        store.backendUrl = normalized
        lastError = nil
        appendAppLog(level: "info", tag: "config", message: "Updated server URL")
        await refreshServerStatus()
    }

    func saveAndVerifyApiKey(_ rawKey: String) async throws {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !backendUrl.isEmpty else {
            throw ChronicleError.InvalidUrl(message: "Enter or scan a backend URL first.")
        }
        let profile = try await verifyAuth(backendUrl: backendUrl, bearerToken: trimmed)
        store.bearerToken = trimmed
        store.savedPassword = nil
        store.authEmail = profile.email
        userEmail = profile.email
        isAuthenticated = true
        requiresReauth = false
        isApiKeyAuth = isApiKey(token: trimmed)
        serverReachable = true
        serverStatusDetail = "Connected"
        lastError = nil
        activeSession?.updateBearerToken(bearerToken: trimmed)
        appendAppLog(level: "info", tag: "auth", message: "Verified API key authentication")
        await refreshServerStatus()
    }

    func signIn(email: String, password: String) async throws {
        guard !backendUrl.isEmpty else {
            throw ChronicleError.InvalidUrl(message: "Enter or scan a backend URL first.")
        }
        let token = try await loginWithPassword(
            backendUrl: backendUrl,
            email: email,
            password: password
        )
        let profile = try await verifyAuth(backendUrl: backendUrl, bearerToken: token)
        store.bearerToken = token
        store.savedPassword = password
        store.authEmail = profile.email
        userEmail = profile.email
        isAuthenticated = true
        requiresReauth = false
        isApiKeyAuth = false
        serverReachable = true
        serverStatusDetail = "Connected"
        lastError = nil
        activeSession?.updateBearerToken(bearerToken: token)
        appendAppLog(level: "info", tag: "auth", message: "Signed in with password session")
        await refreshServerStatus()
    }

    func signOut() {
        appendAppLog(level: "info", tag: "auth", message: "User signed out")
        tailscaleRecoveryTask?.cancel()
        stopStreaming(reason: .userRequested)
        store.clearAuth()
        isAuthenticated = false
        requiresReauth = false
        userEmail = ""
        isApiKeyAuth = false
    }

    func refreshServerStatus() async {
        guard !backendUrl.isEmpty else {
            serverHealth = nil
            serverReachable = nil
            serverStatusDetail = "Not configured"
            lastLoggedHealthKey = nil
            return
        }
        do {
            let health = try await checkHealth(backendUrl: backendUrl)
            serverHealth = health
            serverReachable = health.reachable
            serverStatusDetail = health.detail.isEmpty ? health.headline : health.detail

            let healthKey = "\(health.state)|\(health.statusCode.map(String.init) ?? "none")|\(health.headline)"
            if healthKey != lastLoggedHealthKey {
                lastLoggedHealthKey = healthKey
                let level = health.state == .online ? "info" : "warn"
                let unhealthyNames = health.services.filter { !$0.healthy }.map(\.name).joined(separator: ",")
                let suffix = unhealthyNames.isEmpty ? "" : " unhealthy=[\(unhealthyNames)]"
                appendAppLog(
                    level: level,
                    tag: "health",
                    message: "Server health: \(health.headline) — \(health.detail)\(suffix)"
                )
            }

            if health.reachable, let token = store.bearerToken, !token.isEmpty {
                do {
                    let profile = try await verifyAuth(backendUrl: backendUrl, bearerToken: token)
                    userEmail = profile.email
                    isAuthenticated = true
                    requiresReauth = false
                } catch {
                    if let refreshed = await trySilentPasswordRefresh() {
                        let profile = try? await verifyAuth(backendUrl: backendUrl, bearerToken: refreshed)
                        userEmail = profile?.email ?? userEmail
                        isAuthenticated = true
                        requiresReauth = false
                        activeSession?.updateBearerToken(bearerToken: refreshed)
                    }
                }
            }

            if health.reachable {
                await maybeAutoSyncUnsentAudio()
            }
        } catch {
            let friendly = describeTransportError(raw: error.localizedDescription)
            serverHealth = HealthStatus(
                state: .unreachable,
                reachable: false,
                statusCode: nil,
                headline: "Server unreachable",
                detail: friendly,
                version: nil,
                services: []
            )
            serverReachable = false
            serverStatusDetail = friendly

            let healthKey = "unreachable|\(friendly)"
            if healthKey != lastLoggedHealthKey {
                lastLoggedHealthKey = healthKey
                appendAppLog(level: "warn", tag: "health", message: "Health check failed: \(friendly)")
            }
        }
    }

    private func ensureValidBearerTokenForHttp() async throws -> String {
        guard let token = store.bearerToken, !token.isEmpty else {
            throw ChronicleError.AuthenticationFailed(message: "Sign in or pair an API key in Settings.")
        }
        if isApiKey(token: token) {
            return token
        }
        do {
            _ = try await verifyAuth(backendUrl: backendUrl, bearerToken: token)
            return token
        } catch {
            if let refreshed = await trySilentPasswordRefresh() {
                return refreshed
            }
            throw error
        }
    }

    /// Returns the cached bearer token immediately without network I/O so local spool recording
    /// can start instantaneously even when offline (e.g., inside a lift or basement).
    private func cachedBearerTokenOrThrow() throws -> String {
        guard let token = store.bearerToken, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ChronicleError.AuthenticationFailed(message: "Sign in or pair an API key in Settings.")
        }
        return token
    }

    private func trySilentPasswordRefresh() async -> String? {
        guard !backendUrl.isEmpty,
              !store.authEmail.isEmpty,
              let password = store.savedPassword else {
            return nil
        }
        if let newToken = try? await loginWithPassword(
            backendUrl: backendUrl,
            email: store.authEmail,
            password: password
        ) {
            store.bearerToken = newToken
            return newToken
        }
        return nil
    }

    // MARK: - BLE Wearable Controls

    func scanWearables() {
        lastError = nil
        wearableManager.startScan()
    }

    func stopScan() {
        wearableManager.stopScan()
    }

    func connectWearable(_ deviceId: UUID) {
        lastError = nil
        wearableManager.connect(deviceId: deviceId)
    }

    func disconnectWearable() {
        userManuallyStoppedWearable = true
        store.desiredCaptureSource = nil
        dropNotifier.cancelPendingWearableDrop()
        if case .capturing(.wearable) = captureIntent {
            stopStreaming(reason: .userRequested)
        } else if streamingSource == .wearable {
            stopStreaming(reason: .userRequested)
        }
        wearableManager.disconnect(sleepNeo: true)
    }

    // MARK: - Find Wearable (Beta) Controls

    func setFindModeActive(_ active: Bool) {
        isFindModeActive = active
    }

    func setFindAudioTap(_ tap: ((Data, UInt64) -> Void)?) {
        findAudioTapLock.withLock { $0 = tap }
    }

    func setWearableAudioNotificationsForFindMode(_ enabled: Bool) {
        if enabled {
            // Never stream Find Mode audio while an upload relay session is active.
            guard !isCapturing, activeSession == nil else { return }
            wearableManager.setAudioStreamingEnabled(true)
        } else if !isCapturing, activeSession == nil {
            wearableManager.setAudioStreamingEnabled(false)
        }
    }

    func startFindScan() {
        wearableManager.startFindScan()
    }

    func stopFindScan() {
        wearableManager.stopFindScan()
    }

    func startWearableRssiPolling(interval: TimeInterval = 0.30) {
        wearableManager.startRssiPolling(interval: interval)
    }

    func stopWearableRssiPolling() {
        wearableManager.stopRssiPolling()
    }

    func setWearableRssiHandler(_ handler: ((Int) -> Void)?) {
        wearableManager.onRssiUpdated = handler
    }

    func setWearableAdvertisementHandler(_ handler: ((DiscoveredWearable) -> Void)?) {
        wearableManager.onAdvertisementRssi = handler
    }

    func triggerWearableHaptic(pattern: UInt8) {
        wearableManager.triggerHaptic(pattern: pattern)
    }

    func setNeoAwake(_ awake: Bool) {
        wearableManager.setNeoAwake(awake)
    }

    func setNeoImuEnabled(_ enabled: Bool) {
        wearableManager.setNeoImuEnabled(enabled)
    }

    func setNeoWatchdogEnabled(_ enabled: Bool) {
        wearableManager.setNeoWatchdogEnabled(enabled)
    }

    func setWearableLedEnabled(_ enabled: Bool) {
        wearableManager.setLedEnabled(enabled, preferredBrightness: preferredLedBrightness)
    }

    func setWearableLedBrightness(_ percent: Int) {
        let clamped = min(max(percent, 0), 100)
        if clamped >= 10 {
            preferredLedBrightness = clamped
        }
        wearableManager.setLedBrightness(clamped)
    }

    func setWearableMicGain(_ level: Int) {
        wearableManager.setMicGain(level)
    }

    // MARK: - Test Wearable (Beta) Controls

    func currentBleAudioPacketCount() -> UInt64 {
        bleAudioPacketCountLock.withLock { $0 }
    }

    func runWearableGattSnapshot() {
        wearableManager.runFullGattSnapshot()
    }

    func runGeneralizedWearableProbe() {
        wearableManager.runGeneralizedWearableProbe()
    }

    func deleteSavedWearableProfile(id: String) {
        store.removeWearableProfile(id: id)
        savedWearableProfiles = store.savedWearableProfiles
        if latestProbeReport?.id == id {
            latestProbeReport = nil
        }
    }

    func setWearableFirmwareLogCapture(_ enabled: Bool) {
        wearableManager.setFirmwareLogCaptureEnabled(enabled)
    }

    func probeWearableWrite(uuidString: String, payload: Data, label: String, readBackAfterMs: Int = 300) {
        wearableManager.probeCharacteristicWrite(
            uuidString: uuidString,
            payload: payload,
            label: label,
            readBackAfterMs: readBackAfterMs
        )
    }

    func probeWearableRead(uuidString: String, label: String) {
        wearableManager.probeCharacteristicRead(uuidString: uuidString, label: label)
    }

    func clearWearableDiagnosticEvents() {
        diagnosticEvents.removeAll()
        gattSnapshot.removeAll()
        if !gattAuditState.isRunning {
            gattAuditState = GattAuditState()
        }
    }

    // MARK: - App Lifecycle, Network Recovery & Background Tasks

    private func handleNetworkLost() {
        appendAppLog(level: "warn", tag: "network", message: "Host network path lost")
        tailscaleRecoveryTask?.cancel()
        tailscaleRecoveryTask = nil
        serverReachable = false
        serverStatusDetail = "Offline — recording locally"
    }

    private func handleNetworkRecovered(pathDescription: String) {
        appendAppLog(level: "info", tag: "network", message: "Host network path recovered (\(pathDescription))")
        refreshUnsentSummary()

        // Immediately interrupt stale dials or probe live WebSocket liveness (3s deadline).
        activeSession?.notifyNetworkChanged()

        // Tailscale's WireGuard/DERP tunnel often finishes re-handshaking 1-5s AFTER iOS reports
        // Wi-Fi/Cellular `.satisfied`. Schedule bounded settle probes so recovery & sync always fire.
        scheduleTailscaleRecoveryChecks()
    }

    private func scheduleTailscaleRecoveryChecks() {
        tailscaleRecoveryTask?.cancel()
        guard !backendUrl.isEmpty else { return }

        tailscaleRecoveryTask = Task { [weak self] in
            let delaysNs: [UInt64] = [
                0,
                2_500_000_000,
                3_500_000_000,
                8_000_000_000,
            ]
            for (idx, delay) in delaysNs.enumerated() {
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: delay)
                }
                guard let self, !Task.isCancelled else { return }

                // Re-poke active reconnecting session after Tailscale settles.
                if idx > 0, case .reconnecting = self.relayState {
                    self.activeSession?.notifyNetworkChanged()
                }

                await self.refreshServerStatus()
                guard !Task.isCancelled else { return }

                let isReconnecting: Bool
                if case .reconnecting = self.relayState {
                    isReconnecting = true
                } else {
                    isReconnecting = false
                }

                self.refreshUnsentSummary()
                if self.serverHealth?.reachable == true && self.unsentSummary.clipCount == 0 && !isReconnecting {
                    return
                }
            }
        }
    }

    func handleAppBecameActive() async {
        dropNotifier.cancelPendingWearableDrop()
        refreshUnsentSummary()
        if case .reconnecting = relayState {
            activeSession?.notifyNetworkChanged()
        }
        if !backendUrl.isEmpty {
            await refreshServerStatus()
        }
    }

    func setNotifyOnUnexpectedDrop(_ enabled: Bool) async -> Bool {
        if !enabled {
            notifyOnUnexpectedDrop = false
            dropNotifier.cancelPendingWearableDrop()
            return true
        }
        let granted = await dropNotifier.requestAuthorization()
        notifyOnUnexpectedDrop = granted
        return granted
    }

    private func beginBackgroundTask(named name: String) -> UIBackgroundTaskIdentifier {
        var taskId: UIBackgroundTaskIdentifier = .invalid
        taskId = UIApplication.shared.beginBackgroundTask(withName: name) {
            if taskId != .invalid {
                UIApplication.shared.endBackgroundTask(taskId)
                taskId = .invalid
            }
        }
        return taskId
    }

    private func endBackgroundTask(_ taskId: inout UIBackgroundTaskIdentifier) {
        guard taskId != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskId)
        taskId = .invalid
    }

    // MARK: - Unsent Audio Offline Spool & Sync

    func refreshUnsentSummary() {
        unsentSummary = getUnsentAudioSummary(spoolDir: spoolDirectoryUrl.path)
        if unsentSummary.clipCount == 0 {
            lastPartialSync = nil
        } else if let partial = lastPartialSync,
                  partial.totalBytes != unsentSummary.totalBytes || partial.remainingClips != unsentSummary.clipCount {
            // Spool contents changed (e.g., new recording added); clear stale partial progress.
            lastPartialSync = nil
        }
    }

    func syncUnsentAudioNow(keepScreenAwake: Bool = false) async {
        guard !isSyncingUnsent else { return }
        guard !backendUrl.isEmpty else {
            syncFeedback = "Configure your Chronicle server URL first."
            syncFeedbackIsError = true
            return
        }

        refreshUnsentSummary()
        guard unsentSummary.clipCount > 0 else { return }

        var bgTask = beginBackgroundTask(named: "chronicle.spool.sync")
        let previousIdleTimer = UIApplication.shared.isIdleTimerDisabled
        if keepScreenAwake {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        isSyncingUnsent = true
        syncProgress = nil
        syncFeedback = nil
        syncFeedbackIsError = false
        defer {
            if keepScreenAwake {
                UIApplication.shared.isIdleTimerDisabled = previousIdleTimer
            }
            isSyncingUnsent = false
            syncProgress = nil
            refreshUnsentSummary()
            endBackgroundTask(&bgTask)
        }

        appendAppLog(
            level: "info",
            tag: "sync",
            message: "Starting unsent audio sync (clips=\(unsentSummary.clipCount), bytes=\(unsentSummary.totalBytes))"
        )

        do {
            let token = try await ensureValidBearerTokenForHttp()
            let listener = SyncProgressBridge(model: self)
            let result = try await syncUnsentAudio(
                spoolDir: spoolDirectoryUrl.path,
                backendUrl: backendUrl,
                bearerToken: token,
                listener: listener
            )

            appendAppLog(
                level: result.failedClips == 0 ? "info" : "warn",
                tag: "sync",
                message: "Unsent audio sync completed (synced=\(result.syncedClips), failed=\(result.failedClips), remaining=\(result.remainingClips), bytes=\(result.syncedBytes)/\(result.totalBytes))"
            )

            if result.remainingClips > 0 && result.remainingSyncedBytes > 0 && result.remainingTotalBytes > 0 {
                lastPartialSync = PartialSyncSnapshot(
                    syncedBytes: result.remainingSyncedBytes,
                    totalBytes: result.remainingTotalBytes,
                    remainingClips: result.remainingClips
                )
            } else {
                lastPartialSync = nil
            }

            if result.failedClips == 0 && result.remainingClips == 0 {
                let clipWord = result.syncedClips == 1 ? "clip" : "clips"
                syncFeedback = "Synced \(result.syncedClips) \(clipWord)."
                syncFeedbackIsError = false
            } else if result.syncedClips > 0 {
                let detail = result.lastError.map { describeTransportError(raw: $0) } ?? "some clips could not upload"
                syncFeedback = "Synced \(result.syncedClips), \(result.remainingClips) remaining (\(detail))."
                syncFeedbackIsError = true
            } else {
                let detail = result.lastError.map { describeTransportError(raw: $0) } ?? "Sync failed."
                syncFeedback = detail
                syncFeedbackIsError = true
            }
        } catch {
            if let latest = syncProgress, latest.syncedBytes > 0 && latest.totalBytes > 0 {
                let updatedSummary = getUnsentAudioSummary(spoolDir: spoolDirectoryUrl.path)
                if updatedSummary.clipCount > 0 && updatedSummary.totalBytes > 0 {
                    lastPartialSync = PartialSyncSnapshot(
                        syncedBytes: min(latest.syncedBytes, updatedSummary.totalBytes),
                        totalBytes: updatedSummary.totalBytes,
                        remainingClips: updatedSummary.clipCount
                    )
                }
            }
            let friendly = describeTransportError(raw: error.localizedDescription)
            syncFeedback = friendly
            syncFeedbackIsError = true
            appendAppLog(level: "error", tag: "sync", message: "Unsent audio sync failed: \(friendly)")
        }
    }

    func maybeAutoSyncUnsentAudio() async {
        refreshUnsentSummary()
        guard autoSyncUnsentAudio,
              unsentSummary.clipCount > 0,
              serverHealth?.reachable == true,
              isAuthenticated,
              !requiresReauth,
              !backendUrl.isEmpty,
              !isSyncingUnsent else {
            return
        }
        if let lastAttempt = lastAutoSyncAttemptAt, Date().timeIntervalSince(lastAttempt) < 12 {
            return
        }
        lastAutoSyncAttemptAt = Date()
        await syncUnsentAudioNow()
    }

    func discardUnsentAudio() {
        guard !isSyncingUnsent else { return }
        do {
            let removed = try clearUnsentAudio(spoolDir: spoolDirectoryUrl.path)
            lastPartialSync = nil
            refreshUnsentSummary()
            syncFeedback = nil
            syncFeedbackIsError = false
            appendAppLog(level: "info", tag: "sync", message: "Discarded \(removed) unsent audio clips")
        } catch {
            let friendly = error.localizedDescription
            syncFeedback = friendly
            syncFeedbackIsError = true
            appendAppLog(level: "error", tag: "sync", message: "Failed to discard unsent audio: \(friendly)")
        }
    }

    // MARK: - Bounded Diagnostic Logs

    func currentLogSummary() -> LogSummary {
        getLogSummary()
    }

    func recentDiagnosticLogs(maxLines: UInt32 = 300) -> String {
        readRecentLogs(maxLines: maxLines)
    }

    func clearDiagnosticLogs() {
        clearAppLogs()
    }

    func uploadLogsToServer() async throws -> LogUploadResult {
        guard !backendUrl.isEmpty else {
            throw ChronicleError.InvalidUrl(message: "Configure your Chronicle server URL first.")
        }
        let token = try await ensureValidBearerTokenForHttp()
        appendAppLog(level: "info", tag: "logs", message: "Uploading diagnostic logs to server")
        do {
            let result = try await uploadDiagnosticLogs(
                backendUrl: backendUrl,
                bearerToken: token,
                platform: "ios",
                appVersion: appVersion,
                buildVersion: buildVersion,
                deviceId: store.phoneSourceId
            )
            appendAppLog(
                level: "info",
                tag: "logs",
                message: "Uploaded diagnostic logs (id=\(result.uploadId), bytes=\(result.sizeBytes))"
            )
            return result
        } catch {
            let friendly = describeTransportError(raw: error.localizedDescription)
            appendAppLog(level: "error", tag: "logs", message: "Diagnostic log upload failed: \(friendly)")
            throw error
        }
    }

    // MARK: - Capture & Streaming Controls (3-Plane Safe)

    func retryReconnectNow() {
        if case .reconnecting = relayState {
            appendAppLog(level: "info", tag: "relay", message: "User triggered immediate reconnect retry")
            activeSession?.retryNow()
        }
    }

    func toggleStreaming() {
        guard !isStopping else { return }
        if isCapturing {
            if streamingSource == .wearable || selectedSource == .wearable {
                userManuallyStoppedWearable = true
            }
            stopStreaming(reason: .userRequested)
        } else {
            if selectedSource == .wearable {
                userManuallyStoppedWearable = false
            }
            Task { await startStreaming(source: selectedSource) }
        }
    }

    func startStreaming(source: ActiveCaptureSource) async {
        guard !isStartingStream, !isStopping else { return }
        isStartingStream = true
        defer { isStartingStream = false }

        lastError = nil
        requiresReauth = false
        liveTranscript = ""
        relayStats = RelayStats(
            packetsSent: 0,
            bytesSent: 0,
            frameDurationMs: 0,
            droppedQueuePackets: 0,
            spooledPackets: 0,
            framingErrors: 0
        )
        resumePhoneMicAfterInterruption = false
        dropNotifier.cancelPendingWearableDrop()

        if source == .wearable {
            userManuallyStoppedWearable = false
        }

        guard !backendUrl.isEmpty else {
            lastError = "Configure your Chronicle server URL in Settings first."
            return
        }

        // Enforce mutual exclusion between wearable and phone mic.
        if activeSession != nil || phoneMic != nil {
            stopStreaming(reason: .userRequested)
        }

        // Use cached bearer token immediately with ZERO blocking network call so capture starts
        // recording into the local spool even if the phone is offline (lift / basement).
        let token: String
        do {
            token = try cachedBearerTokenOrThrow()
        } catch {
            lastError = describeTransportError(raw: error.localizedDescription)
            return
        }

        appendAppLog(level: "info", tag: "relay", message: "Starting \(source.rawValue) capture")

        switch source {
        case .phoneMic:
            await startPhoneMicStreaming(token: token)
        case .wearable:
            startWearableStreaming(token: token)
        }
    }

    func stopStreaming(reason: RelayStopReason) {
        let hadActive = activeSession != nil || phoneMic != nil || isCapturing
        resumePhoneMicAfterInterruption = false
        store.desiredCaptureSource = nil
        dropNotifier.cancelPendingWearableDrop()
        wearableManager.setAudioStreamingEnabled(false)
        phoneMic?.stop()
        phoneMic = nil

        if let session = activeSession {
            endBackgroundTask(&stopBackgroundTaskId)
            stopBackgroundTaskId = beginBackgroundTask(named: "chronicle.relay.stop")
            captureIntent = .stopping
            relayState = .stopping
            session.stop(reason: reason)
            activeSession = nil
        } else {
            captureIntent = .idle
            relayState = .stopped
        }
        streamingSource = nil

        if hadActive {
            appendAppLog(level: "info", tag: "relay", message: "Stopping audio capture (reason=\(reason))")
        }
        refreshUnsentSummary()
    }

    private func startPhoneMicStreaming(token: String) async {
        let granted = await PhoneMicCapture.requestPermission()
        guard granted else {
            lastError = PhoneMicError.permissionDenied.localizedDescription
            appendAppLog(level: "warn", tag: "mic", message: "Microphone permission denied")
            return
        }

        do {
            let mic = try PhoneMicCapture(bitRate: 24_000)
            let session = try startPhoneMicRelaySession(token: token)

            mic.setOpusFrameHandler { opusData, hostUs, wallMs in
                session.pushOpusFrame(
                    opusBytes: opusData,
                    deviceMonotonicUs: hostUs,
                    capturedAtUnixMs: wallMs
                )
            }
            mic.onError = { [weak self] msg in
                Task { @MainActor in
                    appendAppLog(level: "error", tag: "mic", message: "Phone mic error: \(msg)")
                    self?.lastError = msg
                    self?.stopStreaming(reason: .temporarilyUnavailable)
                }
            }
            mic.onInterruptionBegan = { [weak self] in
                Task { @MainActor in
                    self?.handlePhoneMicInterruptionBegan()
                }
            }
            mic.onInterruptionEnded = { [weak self] resumed in
                Task { @MainActor in
                    await self?.handlePhoneMicInterruptionEnded(resumed: resumed)
                }
            }

            self.phoneMic = mic
            self.activeSession = session
            self.streamingSource = .phoneMic
            self.captureIntent = .capturing(.phoneMic)
            try mic.start()
        } catch {
            let friendly = describeTransportError(raw: error.localizedDescription)
            appendAppLog(level: "error", tag: "mic", message: "Failed to start phone mic capture: \(friendly)")
            lastError = friendly
            stopStreaming(reason: .temporarilyUnavailable)
        }
    }

    private func startPhoneMicRelaySession(token: String) throws -> AudioRelaySession {
        let config = RelayConfig(
            backendUrl: backendUrl,
            bearerToken: token,
            sourceId: store.phoneSourceId,
            deviceKind: .iosPhone,
            displayName: UIDevice.current.name,
            inputMode: .rawOpus20ms,
            bitrateBps: 24_000,
            reconnectPolicy: reconnectSetting.policy,
            spoolDir: spoolDirectoryUrl.path
        )
        let sessionToken = UUID()
        activeSessionToken = sessionToken
        let listener = ListenerBridge(model: self, token: sessionToken)
        return try AudioRelaySession.start(config: config, listener: listener)
    }

    private func handlePhoneMicInterruptionBegan() {
        guard streamingSource == .phoneMic else { return }
        appendAppLog(level: "info", tag: "mic", message: "Phone mic audio session interrupted")
        resumePhoneMicAfterInterruption = true
        phoneMic?.setOpusFrameHandler(nil)
        if let session = activeSession {
            session.stop(reason: .temporarilyUnavailable)
            activeSession = nil
        }
        streamingSource = nil
        captureIntent = .idle
        refreshUnsentSummary()
    }

    private func handlePhoneMicInterruptionEnded(resumed: Bool) async {
        guard resumePhoneMicAfterInterruption else { return }
        resumePhoneMicAfterInterruption = false
        appendAppLog(level: "info", tag: "mic", message: "Phone mic interruption ended (resumed=\(resumed))")

        guard resumed,
              selectedSource == .phoneMic,
              isAuthenticated,
              !backendUrl.isEmpty,
              activeSession == nil,
              let mic = phoneMic else {
            phoneMic?.stop()
            phoneMic = nil
            return
        }

        do {
            let token = try cachedBearerTokenOrThrow()
            guard phoneMic === mic else { return }
            guard selectedSource == .phoneMic, activeSession == nil else {
                mic.stop()
                phoneMic = nil
                return
            }
            let session = try startPhoneMicRelaySession(token: token)
            mic.setOpusFrameHandler { opusData, hostUs, wallMs in
                session.pushOpusFrame(
                    opusBytes: opusData,
                    deviceMonotonicUs: hostUs,
                    capturedAtUnixMs: wallMs
                )
            }
            self.activeSession = session
            self.streamingSource = .phoneMic
            self.captureIntent = .capturing(.phoneMic)
        } catch {
            let friendly = describeTransportError(raw: error.localizedDescription)
            appendAppLog(level: "error", tag: "mic", message: "Failed to resume phone mic after interruption: \(friendly)")
            lastError = friendly
            stopStreaming(reason: .temporarilyUnavailable)
        }
    }

    private func startWearableStreaming(token: String) {
        guard let wearable = connectedWearable else {
            lastError = "Connect your wearable before starting relay."
            return
        }

        do {
            let sourcePrefix = wearable.kind == .neo ? "neo" : "omi"
            let config = RelayConfig(
                backendUrl: backendUrl,
                bearerToken: token,
                sourceId: "\(sourcePrefix)-\(wearable.id.uuidString.lowercased().prefix(8))",
                deviceKind: wearable.kind,
                displayName: wearable.name,
                inputMode: .bleWearable,
                bitrateBps: 32_000,
                reconnectPolicy: reconnectSetting.policy,
                spoolDir: spoolDirectoryUrl.path
            )
            let sessionToken = UUID()
            activeSessionToken = sessionToken
            let listener = ListenerBridge(model: self, token: sessionToken)
            let session = try AudioRelaySession.start(config: config, listener: listener)
            self.activeSession = session
            self.streamingSource = .wearable
            self.captureIntent = .capturing(.wearable)
            self.store.desiredCaptureSource = ActiveCaptureSource.wearable.rawValue
            wearableManager.setAudioStreamingEnabled(true)
        } catch {
            let friendly = describeTransportError(raw: error.localizedDescription)
            appendAppLog(level: "error", tag: "relay", message: "Failed to start wearable capture: \(friendly)")
            lastError = friendly
            stopStreaming(reason: .audioDisconnect)
        }
    }

    // MARK: - Manual Memory Upload

    func uploadPhotos(images: [UIImage], note: String) async throws -> ManualMemoryResult {
        guard !backendUrl.isEmpty else {
            throw ChronicleError.InvalidUrl(message: "Configure your Chronicle server URL first.")
        }
        let token = try await ensureValidBearerTokenForHttp()
        let attachments = try images.enumerated().map { idx, img in
            try ImagePreparer.prepareAttachment(from: img, index: idx)
        }
        return try await uploadManualMemory(
            backendUrl: backendUrl,
            bearerToken: token,
            attachments: attachments,
            note: note.isEmpty ? nil : note,
            requestId: UUID().uuidString,
            sourceApplication: "chronicle_ios"
        )
    }

    // MARK: - Wearable Callbacks (Plane 2 -> Plane 1/3)

    private func bindWearableCallbacks() {
        wearableManager.onStateChanged = { [weak self] state in
            self?.wearableState = state
        }
        wearableManager.onDiscoveredChanged = { [weak self] devices in
            self?.discoveredWearables = devices
        }
        wearableManager.onError = { [weak self] msg in
            self?.lastError = msg
        }
        wearableManager.onDiagnosticEvent = { [weak self] line in
            guard let self else { return }
            let stamp = Self.diagnosticTimeFormatter.string(from: Date())
            self.diagnosticEvents.append("\(stamp) \(line)")
            if self.diagnosticEvents.count > 250 {
                self.diagnosticEvents.removeFirst(self.diagnosticEvents.count - 250)
            }
        }
        wearableManager.onGattSnapshotUpdated = { [weak self] snapshots in
            self?.gattSnapshot = snapshots
        }
        wearableManager.onGattAuditStateChanged = { [weak self] state in
            self?.gattAuditState = state
        }
        wearableManager.onWearableProbeCompleted = { [weak self] profile in
            guard let self else { return }
            self.store.upsertWearableProfile(profile)
            self.savedWearableProfiles = self.store.savedWearableProfiles
            self.latestProbeReport = profile
        }
        wearableManager.onAudioNotification = { [weak self] data, hostUs, wallMs in
            guard let self else { return }
            self.bleAudioPacketCountLock.withLock { $0 &+= 1 }
            // When Find Mode has an active local audio tap, consume packets locally
            // and NEVER forward them to a Chronicle backend relay session.
            if let tap = self.findAudioTapLock.withLock({ $0 }) {
                tap(data, hostUs)
                return
            }
            // Direct non-blocking handoff on BLE queue into Rust local recorder task.
            self.activeSession?.pushBleNotification(
                notificationBytes: data,
                deviceMonotonicUs: hostUs,
                capturedAtUnixMs: wallMs
            )
        }
        wearableManager.onUnexpectedDisconnect = { [weak self] wearableName, origin in
            guard let self else { return }
            if case .capturing(.wearable) = self.captureIntent {
                // KEEP captureIntent AND activeSession ALIVE across transient BLE link loss!
                // WearableManager has already queued an iOS background-safe pending central.connect().
                appendAppLog(
                    level: "warn",
                    tag: "ble",
                    message: "Wearable \(wearableName) dropped (\(origin)) during active capture; keeping capture intent alive while BLE reconnects"
                )
                self.dropNotifier.scheduleWearableDropNotification(wearableName: wearableName)
            }
        }
        wearableManager.onWearableReady = { [weak self] _, isReconnect in
            guard let self else { return }
            self.dropNotifier.cancelPendingWearableDrop()
            if !isReconnect {
                self.userManuallyStoppedWearable = false
            }
            guard !self.isFindModeActive else { return }

            // Case 1: Active wearable capture intent (mid-session BLE recovery or background restore).
            if case .capturing(.wearable) = self.captureIntent {
                if self.activeSession != nil {
                    appendAppLog(level: "info", tag: "ble", message: "Wearable reconnected; seamlessly resuming audio stream into active capture session")
                    self.wearableManager.setAudioStreamingEnabled(true)
                } else if self.isAuthenticated, !self.backendUrl.isEmpty, !self.isStartingStream {
                    appendAppLog(level: "info", tag: "ble", message: "Wearable ready under restored capture intent; starting local-first capture session")
                    Task { await self.startStreaming(source: .wearable) }
                }
                return
            }

            // Case 2: Auto-start relay on wearable connect when user hasn't manually stopped.
            if self.autoStartWearableRelay,
               !self.userManuallyStoppedWearable,
               self.selectedSource == .wearable,
               self.isAuthenticated,
               !self.requiresReauth,
               !self.backendUrl.isEmpty,
               !self.isCapturing,
               !self.isStopping,
               !self.isStartingStream {
                Task { await self.startStreaming(source: .wearable) }
            }
        }
    }

    // MARK: - Auth Failure Recovery

    private func handleSessionAuthFailure(friendlyMessage: String) async {
        // Attempt silent JWT refresh once if signed in with email/password.
        if !isApiKeyAuth, let refreshed = await trySilentPasswordRefresh() {
            appendAppLog(level: "info", tag: "auth", message: "Silently refreshed JWT after WebSocket auth error")
            requiresReauth = false
            if case .capturing(let source) = captureIntent {
                activeSession = nil
                streamingSource = nil
                switch source {
                case .wearable:
                    if connectedWearable != nil {
                        startWearableStreaming(token: refreshed)
                    }
                case .phoneMic:
                    await startPhoneMicStreaming(token: refreshed)
                }
                return
            }
        }

        // Permanent auth failure: preserve all local spool clips safely and prompt user to sign in.
        requiresReauth = true
        lastError = friendlyMessage
        wearableManager.setAudioStreamingEnabled(false)
        phoneMic?.stop()
        phoneMic = nil
        activeSession = nil
        streamingSource = nil
        captureIntent = .idle
        store.desiredCaptureSource = nil
        resumePhoneMicAfterInterruption = false
        endBackgroundTask(&stopBackgroundTaskId)
        refreshUnsentSummary()
        dropNotifier.notifyRelayFailedIfBackgrounded(reason: "Sign in again to sync saved audio.")
    }

    // MARK: - UniFFI Listener Bridges

    private final class SyncProgressBridge: SyncProgressListener {
        weak var model: AppModel?

        init(model: AppModel) {
            self.model = model
        }

        func onProgress(progress: SyncProgress) {
            Task { @MainActor [weak model] in
                model?.syncProgress = progress
            }
        }
    }

    private final class ListenerBridge: AudioSessionListener {
        weak var model: AppModel?
        let token: UUID

        init(model: AppModel, token: UUID) {
            self.model = model
            self.token = token
        }

        func onStateChanged(state: RelayState) {
            Task { @MainActor [weak model, token] in
                guard let model, model.activeSessionToken == token else { return }
                model.relayState = state
                switch state {
                case .catchingUp(let recovered, let total):
                    appendAppLog(level: "info", tag: "relay", message: "Catching up spooled audio (\(recovered)/\(total) pkts)")
                case .streaming(_, let frameDurationMs):
                    model.lastError = nil
                    model.requiresReauth = false
                    appendAppLog(level: "info", tag: "relay", message: "Relay streaming active (\(frameDurationMs)ms Opus)")
                    model.refreshUnsentSummary()
                    if model.serverHealth?.reachable != true {
                        await model.refreshServerStatus()
                    } else {
                        await model.maybeAutoSyncUnsentAudio()
                    }
                case .reconnecting(let attempt, _, let nextRetrySecs, let lastError, let recordingLocally, let isServerBusy):
                    // Keep wearable streaming and phone mic active while Rust spools locally and reconnects.
                    let friendly = lastError.isEmpty ? "disconnected" : describeTransportError(raw: lastError)
                    appendAppLog(
                        level: "warn",
                        tag: "relay",
                        message: "Relay reconnecting (attempt=\(attempt), nextRetry=\(nextRetrySecs)s, busy=\(isServerBusy), recordingLocally=\(recordingLocally)): \(friendly)"
                    )
                    model.refreshUnsentSummary()
                case .failed(let msg, let requiresReauth):
                    let friendly = describeTransportError(raw: msg)
                    appendAppLog(level: "error", tag: "relay", message: "Relay failed (reauth=\(requiresReauth)): \(friendly)")
                    if requiresReauth {
                        await model.handleSessionAuthFailure(friendlyMessage: friendly)
                    } else {
                        model.wearableManager.setAudioStreamingEnabled(false)
                        model.phoneMic?.stop()
                        model.phoneMic = nil
                        model.activeSession = nil
                        model.streamingSource = nil
                        model.captureIntent = .idle
                        model.store.desiredCaptureSource = nil
                        model.resumePhoneMicAfterInterruption = false
                        model.endBackgroundTask(&model.stopBackgroundTaskId)
                        model.refreshUnsentSummary()
                        model.dropNotifier.notifyRelayFailedIfBackgrounded(reason: friendly)
                    }
                case .stopped:
                    appendAppLog(level: "info", tag: "relay", message: "Relay state transitioned to stopped")
                    if model.activeSession != nil {
                        model.wearableManager.setAudioStreamingEnabled(false)
                        model.phoneMic?.stop()
                        model.phoneMic = nil
                        model.activeSession = nil
                        model.streamingSource = nil
                    }
                    model.captureIntent = .idle
                    model.endBackgroundTask(&model.stopBackgroundTaskId)
                    model.refreshUnsentSummary()
                    if model.unsentSummary.clipCount > 0 {
                        Task { await model.maybeAutoSyncUnsentAudio() }
                    }
                case .connecting, .waitingForAudio, .stopping:
                    break
                }
            }
        }

        func onTranscript(update: LiveTranscript) {
            Task { @MainActor [weak model, token] in
                guard let model, model.activeSessionToken == token else { return }
                model.liveTranscript = update.text
            }
        }

        func onStats(stats: RelayStats) {
            Task { @MainActor [weak model, token] in
                guard let model, model.activeSessionToken == token else { return }
                model.relayStats = stats
            }
        }

        func onError(message: String) {
            Task { @MainActor [weak model, token] in
                guard let model, model.activeSessionToken == token else { return }
                let friendly = describeTransportError(raw: message)
                appendAppLog(level: "warn", tag: "relay", message: "Relay error: \(friendly)")
                model.lastError = friendly
            }
        }
    }
}
