import SwiftUI

struct FindWearableSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @StateObject private var finder = WearableFinder()
    @State private var showDebug = false
    @State private var showPauseRelayAlert = false
    @State private var ringPulse = false
    @State private var chirpRipple = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    deviceBar

                    if model.isStreaming {
                        activeRelayBanner
                    }

                    if let err = finder.statusError {
                        Label(err, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(ChronicleTheme.danger)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(ChronicleTheme.card, in: RoundedRectangle(cornerRadius: 12))
                    }

                    proximityRing
                        .padding(.top, 4)

                    fusionHintCard

                    bottomControls

                    debugDisclosure
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .background(ChronicleTheme.canvas.ignoresSafeArea())
            .navigationTitle("Find Wearable")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        finder.stopAll()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        finder.restartScan()
                    } label: {
                        Label("Scan", systemImage: "dot.radiowaves.left.and.right")
                            .font(.subheadline)
                    }
                }
            }
            .onAppear {
                finder.start(with: model)
                withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) {
                    ringPulse = true
                }
            }
            .onDisappear {
                finder.stopAll()
            }
            .onChange(of: model.wearableState) { _, newState in
                finder.handleWearableStateChanged(newState)
            }
            .onChange(of: finder.chirpPulseCount) { _, _ in
                chirpRipple = false
                withAnimation(.easeOut(duration: 0.55)) {
                    chirpRipple = true
                }
            }
            .alert("Pause Active Relay?", isPresented: $showPauseRelayAlert) {
                Button("Pause Relay & Start Sonar", role: .destructive) {
                    model.stopStreaming(reason: .userRequested)
                    finder.startSonar()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Find Mode plays audible sonar chirps and listens locally on your wearable. Pausing the active Chronicle relay ensures chirps are never recorded or uploaded.")
            }
        }
        .tint(ChronicleTheme.accent)
    }

    // MARK: - Header Device Picker Pill

    private var deviceBar: some View {
        HStack(spacing: 10) {
            Menu {
                if let connected = model.connectedWearable {
                    Button {
                        finder.selectTarget(id: connected.id, name: connected.name)
                    } label: {
                        Label(
                            "\(connected.name) (Connected)",
                            systemImage: finder.targetDeviceId == connected.id ? "checkmark" : "antenna.radiowaves.left.and.right"
                        )
                    }
                }

                ForEach(model.discoveredWearables.filter { $0.id != model.connectedWearable?.id }) { device in
                    Button {
                        finder.selectTarget(id: device.id, name: device.name)
                    } label: {
                        Label(
                            "\(device.name) (\(device.rssi) dBm)",
                            systemImage: finder.targetDeviceId == device.id ? "checkmark" : "wave.3.right"
                        )
                    }
                }

                if let lastId = model.lastWearableId,
                   lastId != model.connectedWearable?.id,
                   !model.discoveredWearables.contains(where: { $0.id == lastId }) {
                    Button {
                        finder.selectTarget(id: lastId, name: model.lastWearableName ?? "Saved Wearable")
                    } label: {
                        Label(
                            "\(model.lastWearableName ?? "Saved Wearable") (Last used)",
                            systemImage: finder.targetDeviceId == lastId ? "checkmark" : "clock"
                        )
                    }
                }

                Divider()

                Button {
                    finder.restartScan()
                } label: {
                    Label("Scan Nearby Wearables", systemImage: "arrow.clockwise")
                }
            } label: {
                HStack(spacing: 8) {
                    Circle()
                        .fill(finder.isConnectedToTarget ? ChronicleTheme.success : ChronicleTheme.warning)
                        .frame(width: 8, height: 8)

                    Text(finder.targetDeviceName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let battery = finder.connectedBatteryPercent {
                        Label("\(battery)%", systemImage: "battery.75")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(ChronicleTheme.muted)
                    }

                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2)
                        .foregroundStyle(ChronicleTheme.muted)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(ChronicleTheme.card, in: Capsule())
            }

            Spacer()

            if !finder.isConnectedToTarget, let targetId = finder.targetDeviceId {
                Button("Connect") {
                    model.connectWearable(targetId)
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
            }
        }
    }

    private var activeRelayBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "record.circle")
                .foregroundStyle(ChronicleTheme.warning)
            Text("Audio relay is running. BLE RSSI works passively; Sonar will ask to pause the relay first.")
                .font(.caption)
                .foregroundStyle(ChronicleTheme.muted)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(ChronicleTheme.card, in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Pulsing Proximity Ring

    private var proximityRing: some View {
        let color = finder.zone.color
        return ZStack {
            // Outer breathing halo
            Circle()
                .stroke(color.opacity(ringPulse ? 0.16 : 0.34), lineWidth: 16)
                .frame(width: 224, height: 224)
                .scaleEffect(ringPulse ? 1.07 : 0.98)

            // Sonar chirp ripple ring
            if finder.isSonarActive {
                Circle()
                    .stroke(ChronicleTheme.accent.opacity(chirpRipple ? 0.0 : 0.55), lineWidth: 3)
                    .frame(width: 210, height: 210)
                    .scaleEffect(chirpRipple ? 1.24 : 0.92)
            }

            // Track ring
            Circle()
                .stroke(ChronicleTheme.cardElevated, lineWidth: 12)
                .frame(width: 204, height: 204)

            // Progress ring
            Circle()
                .trim(from: 0, to: finder.zone.ringProgress)
                .stroke(color, style: StrokeStyle(lineWidth: 12, lineCap: .round))
                .frame(width: 204, height: 204)
                .rotationEffect(.degrees(-90))
                .animation(.easeInOut(duration: 0.3), value: finder.zone)

            // Inner card
            Circle()
                .fill(ChronicleTheme.card)
                .frame(width: 174, height: 174)
                .shadow(color: .black.opacity(0.06), radius: 8, y: 3)

            VStack(spacing: 6) {
                Text(finder.zone.rawValue)
                    .font(.title2.weight(.bold))
                    .foregroundStyle(color)

                if let ema = finder.emaRssi {
                    Text(String(format: "%.0f dBm", ema))
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(.primary)
                } else {
                    Text("-- dBm")
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(ChronicleTheme.muted)
                }

                if finder.trend != .unknown {
                    HStack(spacing: 4) {
                        if let sym = finder.trend.symbolName {
                            Image(systemName: sym)
                        }
                        Text(finder.trend.label)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(
                        finder.trend == .gettingCloser
                            ? ChronicleTheme.success
                            : (finder.trend == .movingAway ? ChronicleTheme.danger : ChronicleTheme.muted)
                    )
                }

                if finder.isSonarActive {
                    sonarPill
                        .padding(.top, 2)
                }
            }
            .padding(.horizontal, 12)
        }
        .frame(height: 252)
    }

    private var sonarPill: some View {
        let text: String
        let bgColor: Color
        if let snr = finder.sonar.displayedSnrDb {
            let sign = snr >= 0 ? "+" : ""
            text = String(format: "Chirp %@%.0f dB", sign, snr)
            bgColor = snr >= 6.0 ? ChronicleTheme.success : ChronicleTheme.warning
        } else {
            text = "Chirp …"
            bgColor = ChronicleTheme.muted
        }

        return HStack(spacing: 4) {
            Image(systemName: "waveform")
            Text(text)
        }
        .font(.caption2.weight(.semibold).monospacedDigit())
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(bgColor, in: Capsule())
    }

    // MARK: - BLE + Sonar Fusion Hint

    private var fusionHintCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: finder.isMuffledWarning ? "exclamationmark.bubble.fill" : "sparkles")
                .foregroundStyle(finder.isMuffledWarning ? ChronicleTheme.warning : ChronicleTheme.accent)
                .padding(.top, 1)

            Text(finder.fusionHint)
                .font(.footnote)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            finder.isMuffledWarning ? ChronicleTheme.warning.opacity(0.14) : ChronicleTheme.card,
            in: RoundedRectangle(cornerRadius: 14)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(finder.isMuffledWarning ? ChronicleTheme.warning.opacity(0.55) : .clear, lineWidth: 1)
        )
    }

    // MARK: - Bottom Pill Controls

    private var bottomControls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Button {
                    if finder.isSonarActive {
                        finder.stopSonar()
                    } else if model.isStreaming {
                        showPauseRelayAlert = true
                    } else {
                        finder.startSonar()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: finder.isSonarActive ? "waveform.circle.fill" : "waveform")
                        Text(finder.isSonarActive ? "Stop Sonar" : "Sonar")
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .tint(finder.isSonarActive ? ChronicleTheme.danger : ChronicleTheme.accent)
                .buttonBorderShape(.capsule)
                .disabled(finder.targetDeviceId == nil && !finder.isSonarActive)

                if finder.canBuzzOmi {
                    Button {
                        finder.toggleBuzz()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: finder.isBuzzing ? "iphone.radiowaves.left.and.right" : "bell.and.waves.left.and.right")
                            Text(finder.isBuzzing ? "Stop Buzz" : "Buzz")
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(finder.isBuzzing ? ChronicleTheme.danger : ChronicleTheme.cardElevated)
                    .foregroundStyle(finder.isBuzzing ? .white : .primary)
                    .buttonBorderShape(.capsule)
                } else if finder.canBlinkNeoLed {
                    Button {
                        finder.toggleBlinkLed()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: finder.isBlinkingLed ? "lightbulb.fill" : "lightbulb")
                            Text(finder.isBlinkingLed ? "Stop LED" : "Blink LED")
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(finder.isBlinkingLed ? ChronicleTheme.warning : ChronicleTheme.cardElevated)
                    .foregroundStyle(finder.isBlinkingLed ? .white : .primary)
                    .buttonBorderShape(.capsule)
                    .disabled(finder.isSonarActive)
                }
            }

            if finder.canBlinkNeoLed && finder.isSonarActive {
                Text("Blink LED is disabled while Sonar is active because sleeping Neo 1 pauses mic audio.")
                    .font(.caption2)
                    .foregroundStyle(ChronicleTheme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - Collapsed Debug Disclosure

    private var debugDisclosure: some View {
        DisclosureGroup("Debug", isExpanded: $showDebug) {
            VStack(spacing: 8) {
                debugRow("Raw RSSI", finder.rawRssi.map { "\($0) dBm" } ?? "—")
                debugRow("EMA RSSI", finder.emaRssi.map { String(format: "%.1f dBm", $0) } ?? "—")
                debugRow("Packet rate", String(format: "%.1f pkt/s", finder.sonar.packetRateHz))
                debugRow("Opus frame", finder.sonar.opusFrameMs.map { "\($0) ms" } ?? "—")
                debugRow("Quiet floor (2.8 kHz)", finder.sonar.quietFloorDb.map { String(format: "%.1f dBFS", $0) } ?? "—")
                debugRow("Chirp peak SNR", finder.sonar.chirpPeakSnrDb.map { String(format: "%+.1f dB", $0) } ?? "—")
                debugRow("Broadband ambient", finder.sonar.broadbandDb.map { String(format: "%.1f dBFS", $0) } ?? "—")
                debugRow("Decoded / errors", "\(finder.sonar.totalPackets) / \(finder.sonar.decodeErrors)")
            }
            .padding(.top, 8)
        }
        .font(.subheadline.weight(.medium))
        .padding(14)
        .background(ChronicleTheme.card, in: RoundedRectangle(cornerRadius: 14))
    }

    private func debugRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .font(.caption)
                .foregroundStyle(ChronicleTheme.muted)
            Spacer()
            Text(value)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.primary)
        }
    }
}
