import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: AppModel
    @State private var showSettings = false
    @State private var showWearableControls = false
    @State private var showSharePhoto = false
    @State private var showServiceDetails = false
    @State private var showDiscardUnsentConfirm = false

    var body: some View {
        NavigationStack {
            List {
                connectionSection
                sourceSection
                if model.selectedSource == .wearable {
                    wearableSection
                }
                captureButtonSection
                captureStatusSection
                if model.unsentSummary.clipCount > 0 || model.isSyncingUnsent {
                    unsentAudioSection
                }
                quickActionsSection
            }
            .listSectionSpacing(12)
            .scrollContentBackground(.hidden)
            .background(ChronicleTheme.canvas)
            .navigationTitle("Chronicle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ChronicleMark(style: model.isStreaming ? .recording() : .adaptive)
                        .frame(width: 22, height: 22)
                }
                ToolbarItem(placement: .principal) {
                    Text("Chronicle")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.primary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView()
                    .environmentObject(model)
            }
            .sheet(isPresented: $showWearableControls) {
                WearableControlsSheet()
                    .environmentObject(model)
            }
            .sheet(isPresented: $showSharePhoto) {
                ShareMemorySheet()
                    .environmentObject(model)
            }
            .confirmationDialog(
                "Discard unsent audio?",
                isPresented: $showDiscardUnsentConfirm,
                titleVisibility: .visible
            ) {
                Button(
                    "Discard \(model.unsentSummary.clipCount) \(model.unsentSummary.clipCount == 1 ? "Clip" : "Clips")",
                    role: .destructive
                ) {
                    model.discardUnsentAudio()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Locally recorded audio that has not been uploaded to your server will be permanently deleted.")
            }
            .refreshable {
                model.refreshUnsentSummary()
                await model.refreshServerStatus()
            }
            #if DEBUG
            .onAppear {
                if ProcessInfo.processInfo.arguments.contains("--open-settings") {
                    showSettings = true
                }
            }
            #endif
        }
    }

    // MARK: - Sections

    private var connectionSection: some View {
        let servicesToShow = visibleServiceItems
        return Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 12) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 10, height: 10)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(serverHeadline)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(serverDetailLine)
                            .font(.caption)
                            .foregroundStyle(ChronicleTheme.muted)
                            .lineLimit(2)
                        if let accountLine = serverAccountLine {
                            Text(accountLine)
                                .font(.caption2)
                                .foregroundStyle(ChronicleTheme.muted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 8)
                    if model.backendUrl.isEmpty || !model.isAuthenticated {
                        Button("Set Up") { showSettings = true }
                            .buttonStyle(.borderedProminent)
                            .buttonBorderShape(.capsule)
                            .controlSize(.small)
                            .fixedSize()
                    }
                }

                if !servicesToShow.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(servicesToShow, id: \.name) { item in
                                        HStack(spacing: 5) {
                                            Circle()
                                                .fill(serviceDotColor(for: item))
                                                .frame(width: 6, height: 6)
                                            Text(item.name)
                                                .font(.caption2.weight(.medium))
                                                .foregroundStyle(.primary)
                                        }
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(ChronicleTheme.cardElevated, in: Capsule())
                                    }
                                }
                            }

                            if servicesToShow.contains(where: { !$0.detail.isEmpty }) {
                                Button {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        showServiceDetails.toggle()
                                    }
                                } label: {
                                    Image(systemName: showServiceDetails ? "chevron.up" : "chevron.down")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(ChronicleTheme.muted)
                                        .frame(width: 24, height: 24)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(showServiceDetails ? "Hide service details" : "Show service details")
                            }
                        }

                        if showServiceDetails {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(servicesToShow, id: \.name) { item in
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Circle()
                                            .fill(serviceDotColor(for: item))
                                            .frame(width: 6, height: 6)
                                        Text(item.name)
                                            .font(.caption2.weight(.semibold))
                                        if !item.detail.isEmpty {
                                            Text(item.detail)
                                                .font(.caption2)
                                                .foregroundStyle(ChronicleTheme.muted)
                                                .lineLimit(2)
                                        }
                                    }
                                }
                            }
                            .padding(.top, 2)
                        }
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var sourceSection: some View {
        Section("Audio Source") {
            Picker("Source", selection: $model.selectedSource) {
                ForEach(ActiveCaptureSource.allCases) { source in
                    Text(source.rawValue).tag(source)
                }
            }
            .pickerStyle(.segmented)
            .disabled(model.isStreaming)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
        }
    }

    private var wearableSection: some View {
        Section("Wearable") {
            switch model.wearableState {
            case .bluetoothUnavailable(let msg):
                Label(msg, systemImage: "antenna.radiowaves.left.and.right.slash")
                    .foregroundStyle(ChronicleTheme.muted)

            case .connected(let info):
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label(info.name, systemImage: "dot.radiowaves.left.and.right")
                            .font(.headline)
                        Spacer()
                        if let battery = info.batteryPercent {
                            Label(
                                "\(battery)%",
                                systemImage: batteryIcon(for: battery, isCharging: info.isCharging == true)
                            )
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(
                                info.isCharging == true
                                    ? ChronicleTheme.success
                                    : (battery <= 15 ? ChronicleTheme.danger : ChronicleTheme.muted)
                            )
                        }
                    }
                    if info.firmware != nil || info.codecLabel != nil || info.ledEnabled == false || info.neoIsAwake == false {
                        HStack(spacing: 8) {
                            if let fw = info.firmware {
                                Text("FW \(fw)")
                            }
                            if let codec = info.codecLabel {
                                Text(codec)
                            }
                            if info.ledEnabled == false || info.neoIsAwake == false {
                                Label(
                                    info.neoIsAwake == false ? "Asleep" : "Light Off",
                                    systemImage: "lightbulb.slash.fill"
                                )
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(ChronicleTheme.accent)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(ChronicleTheme.accent.opacity(0.12), in: Capsule())
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(ChronicleTheme.muted)
                    }
                }

                if info.hasLedToggle {
                    Toggle(
                        isOn: Binding(
                            get: { info.ledEnabled ?? true },
                            set: { enabled in
                                if enabled && model.keepWearableLightOff {
                                    model.keepWearableLightOff = false
                                }
                                model.setWearableLedEnabled(enabled)
                            }
                        )
                    ) {
                        Label(
                            "Status Light",
                            systemImage: (info.ledEnabled == false) ? "lightbulb.slash" : "lightbulb.fill"
                        )
                        .font(.subheadline)
                    }
                }

                Button {
                    showWearableControls = true
                } label: {
                    HStack {
                        Label("Wearable Controls", systemImage: "slider.horizontal.3")
                            .foregroundStyle(.primary)
                        Spacer()
                        if let subtitle = wearableControlsSummary(info) {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(ChronicleTheme.muted)
                                .lineLimit(1)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(ChronicleTheme.muted)
                    }
                }

                Button("Disconnect Wearable", role: .destructive) {
                    model.disconnectWearable()
                }

            case .connecting(let name):
                HStack {
                    ProgressView()
                    Text("Connecting to \(name)…")
                        .padding(.leading, 8)
                }

            case .reconnecting(let name):
                HStack {
                    ProgressView()
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Reconnecting to \(name)…")
                        Text("Waiting for wearable to return in range")
                            .font(.caption)
                            .foregroundStyle(ChronicleTheme.muted)
                    }
                    .padding(.leading, 8)
                }

                Button("Cancel Reconnect", role: .destructive) {
                    model.disconnectWearable()
                }

            case .scanning:
                HStack {
                    ProgressView()
                    Text("Scanning for wearables…")
                        .padding(.leading, 8)
                    Spacer()
                    Button("Stop") { model.stopScan() }
                }
                discoveredList

            case .disconnected:
                Button {
                    model.scanWearables()
                } label: {
                    Label("Scan for Wearables", systemImage: "magnifyingglass")
                }
                discoveredList
            }
        }
        .listRowBackground(ChronicleTheme.card)
    }

    @ViewBuilder
    private var discoveredList: some View {
        ForEach(model.discoveredWearables) { device in
            Button {
                model.connectWearable(device.id)
            } label: {
                HStack {
                    VStack(alignment: .leading) {
                        Text(device.name)
                            .foregroundStyle(.primary)
                        Text("RSSI \(device.rssi) dBm")
                            .font(.caption)
                            .foregroundStyle(ChronicleTheme.muted)
                    }
                    Spacer()
                    Text("Connect")
                        .font(.subheadline.weight(.medium))
                }
            }
        }
    }

    private var captureButtonSection: some View {
        Section("Audio Relay") {
            Button {
                model.toggleStreaming()
            } label: {
                HStack(spacing: 8) {
                    Spacer()
                    if model.isStopping {
                        ProgressView()
                            .tint(.white)
                    } else {
                        Image(systemName: model.isStreaming ? "stop.circle.fill" : "record.circle.fill")
                            .font(.title3)
                    }
                    Text(
                        model.isStopping
                            ? "Stopping…"
                            : (model.isStreaming ? "Stop Relay" : "Start \(model.selectedSource.rawValue) Relay")
                    )
                        .font(.headline)
                    Spacer()
                }
                .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .tint((model.isStreaming || model.isStopping) ? ChronicleTheme.danger : ChronicleTheme.accent)
            .disabled(!canToggleStream)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            .listRowSeparator(.hidden)
        }
    }

    private var captureStatusSection: some View {
        Section {
            HStack {
                Text("Status")
                    .foregroundStyle(ChronicleTheme.muted)
                Spacer()
                HStack(spacing: 6) {
                    if let dotColor = relayStatusDotColor {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 8, height: 8)
                    }
                    Text(relayStatusText)
                        .font(.subheadline.monospacedDigit())
                        .multilineTextAlignment(.trailing)
                }
            }

            if case .catchingUp(let recovered, let total) = model.relayState, total > 0 {
                let fraction = min(max(Double(recovered) / Double(total), 0), 1)
                let pct = Int((fraction * 100).rounded())
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: fraction)
                        .tint(ChronicleTheme.accent)
                    HStack {
                        Text("Uploading buffered audio")
                            .font(.caption2)
                            .foregroundStyle(ChronicleTheme.muted)
                        Spacer()
                        Text("\(pct)% · \(recovered)/\(total) pkts")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(ChronicleTheme.muted)
                    }
                }
            }

            if case .reconnecting(_, _, let nextRetrySecs, let reconnectError, let recordingLocally, let isServerBusy) = model.relayState {
                VStack(alignment: .leading, spacing: 4) {
                    Text(reconnectingSubtitle(rawError: reconnectError, nextRetrySecs: nextRetrySecs, recordingLocally: recordingLocally, isServerBusy: isServerBusy))
                        .font(.caption)
                        .foregroundStyle(ChronicleTheme.muted)
                }

                Button {
                    model.retryReconnectNow()
                } label: {
                    Label("Retry Now", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
            }

            if model.requiresReauth {
                Button {
                    showSettings = true
                } label: {
                    Label("Sign in again in Settings to sync saved audio", systemImage: "key.fill")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
            }

            if model.relayStats.spooledPackets > 0 || isRecordingLocally {
                HStack {
                    Text("Saved locally")
                        .foregroundStyle(ChronicleTheme.muted)
                    Spacer()
                    Text("\(model.relayStats.spooledPackets) pkts")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(ChronicleTheme.warning)
                }
            }

            if model.isStreaming || model.relayStats.packetsSent > 0 {
                HStack {
                    Text("Streamed")
                        .foregroundStyle(ChronicleTheme.muted)
                    Spacer()
                    Text("\(model.relayStats.packetsSent) pkts (\(model.relayStats.frameDurationMs) ms) · \(formattedBytes(model.relayStats.bytesSent))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(ChronicleTheme.muted)
                }
            }

            if !model.liveTranscript.isEmpty {
                Text(model.liveTranscript)
                    .font(.footnote)
                    .foregroundStyle(ChronicleTheme.muted)
                    .lineLimit(2)
            }

            if let error = model.lastError, !shouldSuppressLastError(error) {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(ChronicleTheme.danger)
            }
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var unsentAudioSection: some View {
        let summary = model.unsentSummary
        let serverOnline = model.serverHealth?.reachable ?? (model.serverReachable == true)
        let canSync = !model.isSyncingUnsent
            && model.isAuthenticated
            && !model.backendUrl.isEmpty
            && serverOnline
            && summary.clipCount > 0

        return Section("Unsent Audio") {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Label(
                        "\(summary.clipCount) \(summary.clipCount == 1 ? "clip" : "clips") saved locally",
                        systemImage: "waveform"
                    )
                    .font(.subheadline.weight(.medium))
                    Spacer()
                    Text("\(formattedDuration(summary.totalDurationSecs)) · \(formattedBytes(summary.totalBytes))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(ChronicleTheme.muted)
                }

                if model.isSyncingUnsent {
                    VStack(alignment: .leading, spacing: 6) {
                        if let progress = model.syncProgress, progress.totalBytes > 0 {
                            let fraction = min(max(Double(progress.syncedBytes) / Double(progress.totalBytes), 0), 1)
                            let pct = Int((fraction * 100).rounded())
                            ProgressView(value: fraction)
                                .tint(ChronicleTheme.accent)
                            HStack(spacing: 6) {
                                Text("\(syncProgressHeadline) · \(pct)%")
                                    .font(.caption.monospacedDigit().weight(.medium))
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text("\(formattedBytes(progress.syncedBytes)) / \(formattedBytes(progress.totalBytes))")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(ChronicleTheme.muted)
                            }
                            if let subtitle = syncProgressSubtitle(progress) {
                                Text(subtitle)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(ChronicleTheme.muted)
                                    .lineLimit(2)
                            }
                        } else {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .controlSize(.small)
                                Text(syncProgressHeadline)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(ChronicleTheme.muted)
                            }
                        }
                    }
                    .padding(.top, 4)
                } else if let partial = model.lastPartialSync, partial.totalBytes > 0, partial.syncedBytes > 0 {
                    let fraction = min(max(Double(partial.syncedBytes) / Double(partial.totalBytes), 0), 1)
                    let pct = Int((fraction * 100).rounded())
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: fraction)
                            .tint(ChronicleTheme.muted)
                        Text("\(formattedBytes(partial.syncedBytes)) of \(formattedBytes(partial.totalBytes)) already on server (\(pct)%)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(ChronicleTheme.muted)
                    }
                    .padding(.top, 4)
                }
            }

            if let feedback = model.syncFeedback {
                Label(
                    feedback,
                    systemImage: model.syncFeedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(model.syncFeedbackIsError ? ChronicleTheme.danger : ChronicleTheme.success)
            }

            HStack {
                Button {
                    Task { await model.syncUnsentAudioNow(keepScreenAwake: true) }
                } label: {
                    Label("Sync Now", systemImage: "arrow.up.circle")
                }
                .buttonStyle(.borderless)
                .disabled(!canSync)

                if !serverOnline && !model.isSyncingUnsent {
                    Text("Waiting for server")
                        .font(.caption)
                        .foregroundStyle(ChronicleTheme.muted)
                }

                Spacer()

                Button("Discard", role: .destructive) {
                    showDiscardUnsentConfirm = true
                }
                .buttonStyle(.borderless)
                .disabled(model.isSyncingUnsent || summary.clipCount == 0)
            }
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var quickActionsSection: some View {
        let ready = model.isAuthenticated && !model.backendUrl.isEmpty
        return Section("Quick Actions") {
            Button {
                showSharePhoto = true
            } label: {
                HStack {
                    Label("Save Photo to Memory", systemImage: "photo.badge.plus")
                        .foregroundStyle(ready ? .primary : ChronicleTheme.muted)
                    Spacer()
                    if !ready {
                        Text("Pair first")
                            .font(.caption)
                            .foregroundStyle(ChronicleTheme.muted)
                    }
                }
            }
            .disabled(!ready)
        }
        .listRowBackground(ChronicleTheme.card)
    }

    // MARK: - Formatting helpers

    private var canToggleStream: Bool {
        if model.isStopping { return false }
        if model.isStreaming { return true }
        guard model.isAuthenticated, !model.backendUrl.isEmpty else { return false }
        if model.selectedSource == .wearable {
            return model.connectedWearable != nil
        }
        return true
    }

    private var statusColor: Color {
        if model.backendUrl.isEmpty || !model.isAuthenticated {
            return ChronicleTheme.warning
        }
        if let health = model.serverHealth {
            switch health.state {
            case .online:
                return ChronicleTheme.success
            case .degraded, .restarting:
                return ChronicleTheme.warning
            case .criticalDown, .unreachable:
                return ChronicleTheme.danger
            }
        }
        switch model.serverReachable {
        case true: return ChronicleTheme.success
        case false: return ChronicleTheme.danger
        case nil: return ChronicleTheme.muted
        }
    }

    private var serverHeadline: String {
        if model.backendUrl.isEmpty {
            return "Server not configured"
        }
        if let headline = model.serverHealth?.headline, !headline.isEmpty {
            return headline
        }
        return model.backendUrl
    }

    private var serverDetailLine: String {
        if model.backendUrl.isEmpty { return "Scan QR or enter server URL" }
        if !model.isAuthenticated { return "Sign in or pair API key" }
        if let detail = model.serverHealth?.detail, !detail.isEmpty {
            return detail
        }
        return model.serverStatusDetail
    }

    private var serverAccountLine: String? {
        guard !model.backendUrl.isEmpty else { return nil }
        let host = shortHost(for: model.backendUrl)
        guard model.isAuthenticated else { return host }
        let mode = model.isApiKeyAuth ? "API Key" : "Signed in"
        let who = model.userEmail.isEmpty ? mode : "\(model.userEmail) (\(mode))"
        return "\(host) · \(who)"
    }

    private var visibleServiceItems: [ServiceHealthItem] {
        guard let health = model.serverHealth, !health.services.isEmpty else {
            return []
        }
        let hasUnhealthy = health.services.contains(where: { !$0.healthy })
        guard health.state != .online || hasUnhealthy else {
            return []
        }
        return health.services
    }

    private func serviceDotColor(for item: ServiceHealthItem) -> Color {
        if item.healthy {
            return ChronicleTheme.success
        }
        return item.critical ? ChronicleTheme.danger : ChronicleTheme.warning
    }

    private var isRecordingLocally: Bool {
        if case .reconnecting(_, _, _, _, let recordingLocally, _) = model.relayState {
            return recordingLocally
        }
        return false
    }

    private var relayStatusDotColor: Color? {
        switch model.relayState {
        case .streaming:
            return ChronicleTheme.success
        case .catchingUp:
            return ChronicleTheme.accent
        case .reconnecting:
            return ChronicleTheme.warning
        case .failed:
            return ChronicleTheme.danger
        case .connecting, .waitingForAudio, .stopping, .stopped:
            return nil
        }
    }

    private var relayStatusText: String {
        switch model.relayState {
        case .connecting: return "Connecting…"
        case .waitingForAudio:
            if case .reconnecting(let name) = model.wearableState {
                return "Waiting for \(name) to reconnect…"
            }
            return "Waiting for wearable audio…"
        case .catchingUp(let recovered, let total):
            return "Catching up (\(recovered)/\(total) pkts)"
        case .streaming(_, let ms):
            if case .reconnecting(let name) = model.wearableState {
                return "Reconnecting \(name)…"
            }
            return "Streaming (\(ms) ms Opus)"
        case .reconnecting(let attempt, let maxAttempts, _, _, let recordingLocally, let isServerBusy):
            let prefix = isServerBusy
                ? "Server busy — recording locally"
                : (recordingLocally ? "Recording locally" : "Reconnecting")
            if let maxAttempts {
                return "\(prefix) (retry \(attempt)/\(maxAttempts))"
            }
            return "\(prefix) (retry \(attempt))"
        case .stopping: return "Stopping…"
        case .stopped: return "Idle"
        case .failed(let msg, let requiresReauth):
            if requiresReauth {
                return "Sign in required (saved locally)"
            }
            return "Failed: \(describeTransportError(raw: msg))"
        }
    }

    private func reconnectingSubtitle(
        rawError: String,
        nextRetrySecs: UInt32,
        recordingLocally: Bool,
        isServerBusy: Bool
    ) -> String {
        let friendly = rawError.isEmpty ? "" : describeTransportError(raw: rawError)
        var parts: [String] = []
        if isServerBusy {
            parts.append("Server busy")
        } else if !friendly.isEmpty {
            parts.append(friendly)
        }
        if recordingLocally {
            parts.append("Saved on phone")
        }
        parts.append("Next retry in \(nextRetrySecs)s")
        return parts.joined(separator: " · ")
    }

    private func shouldSuppressLastError(_ error: String) -> Bool {
        if case .reconnecting(_, _, _, let lastError, let recordingLocally, _) = model.relayState {
            if recordingLocally {
                return true
            }
            if !lastError.isEmpty {
                return error == lastError || error == describeTransportError(raw: lastError)
            }
        }
        if case .failed(let msg, _) = model.relayState {
            return error == msg || error == describeTransportError(raw: msg)
        }
        return false
    }

    private var syncProgressHeadline: String {
        if let progress = model.syncProgress, progress.totalClips > 0 {
            let current = progress.currentClipIndex > 0
                ? min(progress.currentClipIndex, progress.totalClips)
                : min(progress.syncedClips + 1, progress.totalClips)
            if progress.totalClips == 1 {
                return "Syncing"
            }
            return "Clip \(current)/\(progress.totalClips)"
        }
        return "Syncing unsent audio…"
    }

    private func syncProgressSubtitle(_ progress: SyncProgress) -> String? {
        var parts: [String] = []
        if !progress.currentDetail.isEmpty {
            parts.append(progress.currentDetail)
        }
        if progress.bytesPerSec > 0 {
            parts.append("\(formattedBytes(progress.bytesPerSec))/s")
            if progress.totalBytes > progress.syncedBytes {
                let remaining = progress.totalBytes - progress.syncedBytes
                let etaSecs = UInt32(min(remaining / max(progress.bytesPerSec, 1), UInt64(UInt32.max)))
                if etaSecs >= 2 {
                    parts.append("~\(formattedDuration(etaSecs)) left")
                }
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func shortHost(for rawUrl: String) -> String {
        if let components = URLComponents(string: rawUrl), let host = components.host, !host.isEmpty {
            if let port = components.port {
                return "\(host):\(port)"
            }
            return host
        }
        return rawUrl
    }

    private func wearableControlsSummary(_ info: ConnectedWearableInfo) -> String? {
        var parts: [String] = []
        if let pct = info.ledBrightnessPercent {
            parts.append(pct == 0 ? "LED Off" : "LED \(pct)%")
        } else if info.hasNeoControl {
            parts.append(info.neoIsAwake == false ? "Asleep" : "Awake")
        }
        if let gain = info.micGainLevel {
            parts.append("Gain \(gain)")
        }
        if let imu = info.neoImuEnabled {
            parts.append(imu ? "IMU On" : "IMU Off")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func batteryIcon(for pct: Int, isCharging: Bool = false) -> String {
        if isCharging {
            return "battery.100.bolt"
        }
        switch pct {
        case 75...100: return "battery.100"
        case 50..<75: return "battery.75"
        case 25..<50: return "battery.50"
        case 10..<25: return "battery.25"
        default: return "battery.0"
        }
    }

    private func formattedBytes(_ bytes: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func formattedDuration(_ totalSecs: UInt32) -> String {
        let hours = totalSecs / 3600
        let minutes = (totalSecs % 3600) / 60
        let seconds = totalSecs % 60
        if hours > 0 {
            return String(format: "%dh %02dm", hours, minutes)
        } else if minutes > 0 {
            return String(format: "%dm %02ds", minutes, seconds)
        } else {
            return "\(seconds)s"
        }
    }
}
