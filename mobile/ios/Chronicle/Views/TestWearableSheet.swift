import SwiftUI

struct TestWearableSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    private let uuids = bleConstants()

    @State private var captureFirmwareLogs = false
    @State private var showGattTable = false
    @State private var audioRateHz: Double = 0
    @State private var lastPacketCount: UInt64 = 0
    @State private var lastSampleAt: Date = Date()
    @State private var rateTask: Task<Void, Never>?

    @State private var uploadingLogs = false
    @State private var uploadFeedback: String?
    @State private var uploadIsError = false

    var body: some View {
        NavigationStack {
            Form {
                telemetrySection
                captureToolsSection

                if let profile = activeDisplayedProfile {
                    probedProfileSection(profile)
                }

                if let info = model.connectedWearable {
                    if info.kind == .neo || info.hasNeoSettingsService || info.hasNeoControl {
                        neoProbesSection
                    }
                    if info.kind == .omi || info.hasLedBrightness || info.hasMicGain || info.hasHaptic {
                        omiProbesSection
                    }
                }

                if !model.gattSnapshot.isEmpty {
                    gattSnapshotSection
                }

                if !model.savedWearableProfiles.isEmpty {
                    savedProfilesSection
                }

                consoleSection
                syncLogsSection
            }
            .listSectionSpacing(12)
            .scrollContentBackground(.hidden)
            .background(ChronicleTheme.canvas)
            .navigationTitle("Test Wearable (Beta)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                startAudioRateMonitor()
            }
            .onDisappear {
                rateTask?.cancel()
                rateTask = nil
                if captureFirmwareLogs {
                    captureFirmwareLogs = false
                    model.setWearableFirmwareLogCapture(false)
                }
            }
        }
        .tint(ChronicleTheme.accent)
    }

    // MARK: - Sections

    private var telemetrySection: some View {
        Section("Live Telemetry") {
            if let info = model.connectedWearable {
                HStack {
                    Text("Wearable")
                        .foregroundStyle(ChronicleTheme.muted)
                    Spacer()
                    Text("\(info.name)\(info.firmware.map { " (FW \($0))" } ?? "")")
                        .font(.subheadline.weight(.medium))
                }

                HStack {
                    Text("Audio Stream")
                        .foregroundStyle(ChronicleTheme.muted)
                    Spacer()
                    HStack(spacing: 6) {
                        Circle()
                            .fill(audioRateHz > 5 ? ChronicleTheme.success : ChronicleTheme.muted)
                            .frame(width: 8, height: 8)
                        Text(String(format: "%.0f pkt/s · %@", audioRateHz, model.isStreaming ? "Relay On" : "Relay Idle"))
                            .font(.caption.monospacedDigit())
                    }
                }

                HStack {
                    Text("LED State")
                        .foregroundStyle(ChronicleTheme.muted)
                    Spacer()
                    Text(ledSummary(info))
                        .font(.caption.monospacedDigit())
                }

                if let battery = info.batteryPercent {
                    HStack {
                        Text("Battery")
                            .foregroundStyle(ChronicleTheme.muted)
                        Spacer()
                        Text("\(battery)%\(info.isCharging == true ? " · Charging" : "")")
                            .font(.caption.monospacedDigit())
                    }
                }
            } else {
                Label("Connect a wearable first to run live GATT probes.", systemImage: "antenna.radiowaves.left.and.right.slash")
                    .font(.subheadline)
                    .foregroundStyle(ChronicleTheme.muted)
            }
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var captureToolsSection: some View {
        let isConnected = model.connectedWearable != nil
        let audit = model.gattAuditState
        return Section {
            Button {
                model.runGeneralizedWearableProbe()
            } label: {
                HStack {
                    Label(
                        audit.isRunning ? "Probing Wearable…" : "Run Generalized Probe (Exp)",
                        systemImage: "cpu"
                    )
                    .font(.subheadline.weight(.semibold))
                    Spacer()
                    if audit.isRunning {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .disabled(!isConnected || audit.isRunning)

            Button {
                model.runWearableGattSnapshot()
                showGattTable = true
            } label: {
                HStack {
                    Label(
                        audit.isRunning ? "Running GATT Snapshot…" : "Run Full GATT Snapshot",
                        systemImage: "list.bullet.rectangle.portrait"
                    )
                    Spacer()
                }
            }
            .disabled(!isConnected || audit.isRunning)

            if audit.isRunning, let startedAt = audit.startedAt {
                TimelineView(.periodic(from: startedAt, by: 0.1)) { context in
                    let elapsed = max(0, context.date.timeIntervalSince(startedAt))
                    VStack(alignment: .leading, spacing: 6) {
                        if audit.totalReads > 0 && audit.completedServices >= audit.discoveredServices {
                            let fraction = min(max(Double(audit.completedReads) / Double(audit.totalReads), 0), 1)
                            ProgressView(value: fraction)
                                .tint(ChronicleTheme.accent)
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .tint(ChronicleTheme.accent)
                        }

                        HStack {
                            Text(audit.phase)
                                .font(.caption2)
                                .foregroundStyle(ChronicleTheme.muted)
                                .lineLimit(1)
                            Spacer()
                            Text(String(format: "%.1fs / %.0fs max", elapsed, audit.timeoutSeconds))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(ChronicleTheme.muted)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } else if !audit.phase.isEmpty {
                Label(
                    audit.phase,
                    systemImage: audit.timedOut ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(audit.timedOut ? ChronicleTheme.warning : ChronicleTheme.success)
            }

            Toggle(
                isOn: Binding(
                    get: { captureFirmwareLogs },
                    set: { enabled in
                        captureFirmwareLogs = enabled
                        model.setWearableFirmwareLogCapture(enabled)
                    }
                )
            ) {
                Label("Capture Firmware Logs", systemImage: "terminal")
            }
            .disabled(!isConnected)
        } header: {
            Text("Inspection & Generalized Probe")
        } footer: {
            Text("Generalized Probe discovers all BLE services/characteristics, extracts hardware MAC & capabilities, samples firmware logs briefly (~2s), saves the profile locally, and logs JSON for server-side comparison.")
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var activeDisplayedProfile: SavedWearableProfile? {
        if let latest = model.latestProbeReport {
            return latest
        }
        if let connectedId = model.connectedWearable?.id.uuidString {
            return model.savedWearableProfiles.first(where: { $0.id == connectedId })
        }
        return nil
    }

    private func probedProfileSection(_ profile: SavedWearableProfile) -> some View {
        Section("Detected Hardware Profile") {
            profileRow("Name", profile.name)
            if let mac = profile.hardwareMac {
                profileRow("Hardware MAC", mac)
            }
            profileRow("iOS UUID", String(profile.id.prefix(13)) + "…")
            if let mfg = profile.manufacturer {
                profileRow("Manufacturer", mfg)
            }
            if let fw = profile.firmware {
                profileRow("Firmware", fw)
            }
            if let hw = profile.hardwareRevision {
                profileRow("HW Revision", hw)
            }
            profileRow("GATT Map", "\(profile.serviceCount) services · \(profile.characteristicCount) chars")

            if !profile.capabilities.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Capabilities")
                        .font(.caption)
                        .foregroundStyle(ChronicleTheme.muted)
                    Text(profile.capabilities.joined(separator: " · "))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(ChronicleTheme.accent)
                        .textSelection(.enabled)
                }
                .padding(.vertical, 2)
            }
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var savedProfilesSection: some View {
        Section("Saved Wearable Profiles (\(model.savedWearableProfiles.count))") {
            ForEach(model.savedWearableProfiles) { profile in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(profile.name)
                            .font(.subheadline.weight(.medium))
                        Text("\(profile.hardwareMac ?? String(profile.id.prefix(8))) · \(profile.characteristicCount) chars")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(ChronicleTheme.muted)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        model.deleteSavedWearableProfile(id: profile.id)
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
            }
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private func profileRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(ChronicleTheme.muted)
            Spacer()
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
        }
    }

    private var neoProbesSection: some View {
        Section {
            probeRow("BLE Watchdog (6553aacb)") {
                probeButton("Read") {
                    model.probeWearableRead(uuidString: uuids.neoWatchdogToggleCharUuid, label: "neo.watchdog")
                }
                probeButton("\"off\"") {
                    model.probeWearableWrite(
                        uuidString: uuids.neoWatchdogToggleCharUuid,
                        payload: Data("off".utf8),
                        label: "neo.watchdog=off"
                    )
                }
                probeButton("\"on\"") {
                    model.probeWearableWrite(
                        uuidString: uuids.neoWatchdogToggleCharUuid,
                        payload: Data("on".utf8),
                        label: "neo.watchdog=on"
                    )
                }
            }

            probeRow("Watchdog Heartbeat (6553aaca)") {
                probeButton("Read") {
                    model.probeWearableRead(uuidString: uuids.neoWatchdogHeartbeatCharUuid, label: "neo.heartbeat")
                }
                probeButton("Ping (0x01)") {
                    model.probeWearableWrite(
                        uuidString: uuids.neoWatchdogHeartbeatCharUuid,
                        payload: Data([0x01]),
                        label: "neo.heartbeat=ping"
                    )
                }
            }

            probeRow("IMU Sensor (6553aac0)") {
                probeButton("Read") {
                    model.probeWearableRead(uuidString: uuids.neoImuStatusCharUuid, label: "neo.imu")
                }
                probeButton("Off (0x00)") {
                    model.probeWearableWrite(
                        uuidString: uuids.neoImuStatusCharUuid,
                        payload: Data([0x00]),
                        label: "neo.imu=off"
                    )
                }
                probeButton("On (0x01)") {
                    model.probeWearableWrite(
                        uuidString: uuids.neoImuStatusCharUuid,
                        payload: Data([0x01]),
                        label: "neo.imu=on"
                    )
                }
            }

            probeRow("State & Power") {
                probeButton("Read aabc") {
                    model.probeWearableRead(uuidString: uuids.neoSystemStatesCharUuid, label: "neo.aabc")
                }
                probeButton("Read 19b10003") {
                    model.probeWearableRead(uuidString: uuids.neoControlCharUuid, label: "neo.ctrl")
                }
            }
        } header: {
            Text("Neo 1 Probes")
        } footer: {
            Text("Turn on Capture Firmware Logs first to see live Zephyr responses, then tap Sync Logs to Server below.")
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var omiProbesSection: some View {
        Section {
            probeRow("LED Dim (19b10011)") {
                probeButton("Read") {
                    model.probeWearableRead(uuidString: uuids.omiLedDimRatioCharUuid, label: "omi.dim")
                }
                probeButton("0%") {
                    model.probeWearableWrite(
                        uuidString: uuids.omiLedDimRatioCharUuid,
                        payload: Data([0]),
                        label: "omi.dim=0"
                    )
                }
                probeButton("50%") {
                    model.probeWearableWrite(
                        uuidString: uuids.omiLedDimRatioCharUuid,
                        payload: Data([50]),
                        label: "omi.dim=50"
                    )
                }
                probeButton("100%") {
                    model.probeWearableWrite(
                        uuidString: uuids.omiLedDimRatioCharUuid,
                        payload: Data([100]),
                        label: "omi.dim=100"
                    )
                }
            }

            probeRow("Mic Gain (19b10012)") {
                probeButton("Read") {
                    model.probeWearableRead(uuidString: uuids.omiMicGainCharUuid, label: "omi.gain")
                }
                probeButton("Lvl 6") {
                    model.probeWearableWrite(
                        uuidString: uuids.omiMicGainCharUuid,
                        payload: Data([6]),
                        label: "omi.gain=6"
                    )
                }
            }

            probeRow("Info & Haptic") {
                probeButton("Features") {
                    model.probeWearableRead(uuidString: uuids.omiFeaturesCharUuid, label: "omi.features")
                    model.probeWearableRead(uuidString: uuids.omiChargingStatusCharUuid, label: "omi.charging")
                }
                probeButton("Buzz") {
                    model.triggerWearableHaptic(pattern: 2)
                }
            }
        } header: {
            Text("Omi Probes")
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var gattSnapshotSection: some View {
        Section {
            DisclosureGroup("Discovered Characteristics (\(model.gattSnapshot.count))", isExpanded: $showGattTable) {
                ForEach(model.gattSnapshot) { item in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.charUuid)
                            .font(.system(.caption2, design: .monospaced).weight(.semibold))
                        Text("svc: \(item.serviceUuid) · [\(item.properties)]")
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(ChronicleTheme.muted)
                        HStack(spacing: 6) {
                            Text("hex: \(item.hexValue)")
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(.primary)
                            if let ascii = item.asciiValue {
                                Text("\"\(ascii)\"")
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(ChronicleTheme.accent)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var consoleSection: some View {
        Section {
            if model.diagnosticEvents.isEmpty {
                Text("Probe output and firmware logs will appear here and are also saved into Chronicle's diagnostic log buffer.")
                    .font(.caption)
                    .foregroundStyle(ChronicleTheme.muted)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(model.diagnosticEvents.suffix(80).enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption2, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .frame(maxHeight: 220)
            }
        } header: {
            HStack {
                Text("Live Output")
                Spacer()
                if !model.diagnosticEvents.isEmpty {
                    Button("Clear") {
                        model.clearWearableDiagnosticEvents()
                    }
                    .font(.caption)
                    .textCase(nil)
                }
            }
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var syncLogsSection: some View {
        let canUpload = !uploadingLogs && model.isAuthenticated && !model.backendUrl.isEmpty
        return Section {
            Button {
                Task { await uploadLogs() }
            } label: {
                HStack {
                    Spacer()
                    if uploadingLogs {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: "arrow.up.doc.fill")
                    }
                    Text(uploadingLogs ? "Syncing Logs…" : "Sync Logs to Server")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                }
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .disabled(!canUpload)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            .listRowSeparator(.hidden)

            if let uploadFeedback {
                Label(
                    uploadFeedback,
                    systemImage: uploadIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(uploadIsError ? ChronicleTheme.danger : ChronicleTheme.success)
                .listRowBackground(ChronicleTheme.card)
            }
        }
    }

    // MARK: - Helpers

    private func probeRow<Content: View>(_ title: String, @ViewBuilder buttons: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(ChronicleTheme.muted)
            HStack(spacing: 6) {
                buttons()
            }
        }
        .padding(.vertical, 2)
    }

    private func probeButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.mini)
    }

    private func ledSummary(_ info: ConnectedWearableInfo) -> String {
        if let pct = info.ledBrightnessPercent {
            return pct == 0 ? "Off (0%)" : "On (\(pct)%)"
        }
        if info.hasNeoControl {
            return info.neoIsAwake == false ? "Off (Asleep)" : "On (Awake)"
        }
        return info.hasLedToggle ? "Unknown" : "Not detected"
    }

    private func startAudioRateMonitor() {
        lastPacketCount = model.currentBleAudioPacketCount()
        lastSampleAt = Date()
        rateTask?.cancel()
        rateTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                let now = Date()
                let count = model.currentBleAudioPacketCount()
                let elapsed = max(now.timeIntervalSince(lastSampleAt), 0.1)
                let delta = count >= lastPacketCount ? (count - lastPacketCount) : 0
                audioRateHz = Double(delta) / elapsed
                lastPacketCount = count
                lastSampleAt = now
            }
        }
    }

    private func uploadLogs() async {
        uploadingLogs = true
        uploadFeedback = nil
        defer { uploadingLogs = false }
        do {
            let result = try await model.uploadLogsToServer()
            uploadFeedback = "Synced logs (id: \(result.uploadId))"
            uploadIsError = false
        } catch {
            uploadFeedback = describeTransportError(raw: error.localizedDescription)
            uploadIsError = true
        }
    }
}
