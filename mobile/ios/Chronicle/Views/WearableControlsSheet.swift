import SwiftUI

struct WearableControlsSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var brightnessDraft: Double = 50
    @State private var isEditingBrightness = false
    @State private var micGainDraft: Double = 6
    @State private var isEditingMicGain = false
    @State private var showFindWearable = false
    @State private var showTestWearable = false

    var body: some View {
        NavigationStack {
            Form {
                if let info = model.connectedWearable {
                    deviceSummarySection(info)
                    indicatorLightSection(info)
                    if info.hasMicGain {
                        microphoneSection(info)
                    }
                    actionsSection(info)
                    disconnectSection
                } else {
                    disconnectedSection
                    indicatorLightPolicyOnlySection
                    toolsWhenDisconnectedSection
                }
            }
            .listSectionSpacing(12)
            .scrollContentBackground(.hidden)
            .background(ChronicleTheme.canvas)
            .navigationTitle("Wearable Controls")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                syncDraftsFromConnectedInfo()
            }
            .onChange(of: model.connectedWearable) { _, _ in
                syncDraftsFromConnectedInfo()
            }
            .sheet(isPresented: $showFindWearable) {
                FindWearableSheet()
                    .environmentObject(model)
            }
            .sheet(isPresented: $showTestWearable) {
                TestWearableSheet()
                    .environmentObject(model)
            }
        }
        .tint(ChronicleTheme.accent)
    }

    // MARK: - Sections

    private func deviceSummarySection(_ info: ConnectedWearableInfo) -> some View {
        Section {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(ChronicleTheme.accent.opacity(0.14))
                        .frame(width: 44, height: 44)
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(ChronicleTheme.accent)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(info.name)
                        .font(.headline)

                    if let subtitle = deviceModelSubtitle(info) {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(ChronicleTheme.muted)
                    }

                    HStack(spacing: 6) {
                        if let fw = info.firmware, !fw.isEmpty {
                            metaPill("FW \(fw)")
                        }
                        if let codec = info.codecLabel, !codec.isEmpty {
                            metaPill(codec)
                        }
                        if info.ledEnabled == false || info.neoIsAwake == false {
                            HStack(spacing: 3) {
                                Image(systemName: "lightbulb.slash.fill")
                                Text(info.neoIsAwake == false ? "Asleep · Light Off" : "Light Off")
                            }
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(ChronicleTheme.accent)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(ChronicleTheme.accent.opacity(0.12), in: Capsule())
                        }
                    }
                    .padding(.top, 2)
                }

                Spacer(minLength: 8)

                if let battery = info.batteryPercent {
                    VStack(alignment: .trailing, spacing: 2) {
                        Label(
                            "\(battery)%",
                            systemImage: batterySymbol(percent: battery, isCharging: info.isCharging == true)
                        )
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(batteryTint(percent: battery, isCharging: info.isCharging == true))

                        if info.isCharging == true {
                            Text("Charging")
                                .font(.caption2)
                                .foregroundStyle(ChronicleTheme.success)
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private func indicatorLightSection(_ info: ConnectedWearableInfo) -> some View {
        Section {
            Toggle(isOn: $model.keepWearableLightOff) {
                Label("Keep light off when connected", systemImage: "moon.fill")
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
                }
            }

            if info.hasLedBrightness {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Brightness")
                        Spacer()
                        Text(Int(brightnessDraft) == 0 ? "Off" : "\(Int(brightnessDraft))%")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(ChronicleTheme.muted)
                    }

                    Slider(
                        value: $brightnessDraft,
                        in: 0...100,
                        step: 5
                    ) { editing in
                        isEditingBrightness = editing
                        if !editing {
                            let target = Int(brightnessDraft.rounded())
                            if target > 0 && model.keepWearableLightOff {
                                model.keepWearableLightOff = false
                            }
                            model.setWearableLedBrightness(target)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Indicator Light")
        } footer: {
            if info.hasLedToggle {
                Text("Applies automatically on connect, reconnect, and background restore without interrupting audio recording.")
            } else if info.hasNeoControl {
                Text("Neo 1 firmware ties its white Trust Light to active recording. When enabled, Chronicle keeps Neo 1 asleep (light off) while idle and sleeps it automatically when capture stops.")
            } else {
                Text("This wearable did not report an independent LED control characteristic. Run Test Wearable (Beta) below to inspect its capabilities.")
            }
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private func microphoneSection(_ info: ConnectedWearableInfo) -> some View {
        let level = Int(micGainDraft.rounded())
        return Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Mic Gain")
                    Spacer()
                    Text(level == 6 ? "Level 6 (Default)" : "Level \(level)")
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(ChronicleTheme.muted)
                }

                Slider(
                    value: $micGainDraft,
                    in: 0...8,
                    step: 1
                ) { editing in
                    isEditingMicGain = editing
                    if !editing {
                        model.setWearableMicGain(Int(micGainDraft.rounded()))
                    }
                }
            }
            .padding(.vertical, 2)
        } header: {
            Text("Microphone")
        } footer: {
            Text("Adjusts hardware microphone gain on the wearable (0 = quietest, 6 = default, 8 = loudest).")
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private func actionsSection(_ info: ConnectedWearableInfo) -> some View {
        Section("Device Actions") {
            if info.hasHaptic {
                HStack {
                    Label("Test Haptic", systemImage: "iphone.radiowaves.left.and.right")
                    Spacer()
                    HStack(spacing: 6) {
                        hapticPill("Short", pattern: 1)
                        hapticPill("Med", pattern: 2)
                        hapticPill("Long", pattern: 3)
                    }
                }
            }

            if info.hasNeoControl {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Label("Hardware Power", systemImage: "power")
                        Spacer()
                        Button(info.neoIsAwake == false ? "Wake" : "Sleep") {
                            let nextAwake = (info.neoIsAwake == false)
                            model.setNeoAwake(nextAwake)
                        }
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .controlSize(.small)
                        .disabled(model.isStreaming && info.neoIsAwake != false)
                    }
                    if model.isStreaming {
                        Text("Sleep is disabled while audio relay is active because sleeping pauses mic capture.")
                            .font(.caption2)
                            .foregroundStyle(ChronicleTheme.muted)
                    }
                }
            }

            if info.hasNeoImu {
                Toggle(
                    isOn: Binding(
                        get: { info.neoImuEnabled ?? false },
                        set: { model.setNeoImuEnabled($0) }
                    )
                ) {
                    Label("IMU Motion Sensor", systemImage: "gyroscope")
                }
            }

            if info.hasNeoWatchdog {
                Toggle(
                    isOn: Binding(
                        get: { info.neoWatchdogEnabled ?? true },
                        set: { model.setNeoWatchdogEnabled($0) }
                    )
                ) {
                    Label("BLE Liveness Watchdog", systemImage: "heart.text.square")
                }
            }

            Button {
                showFindWearable = true
            } label: {
                HStack {
                    Label("Find Wearable (Beta)", systemImage: "dot.radiowaves.left.and.right")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(ChronicleTheme.muted)
                }
            }

            Button {
                showTestWearable = true
            } label: {
                HStack {
                    Label("Test Wearable (Beta)", systemImage: "wrench.and.screwdriver")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(ChronicleTheme.muted)
                }
            }
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var disconnectSection: some View {
        Section {
            Button("Disconnect Wearable", role: .destructive) {
                model.disconnectWearable()
                dismiss()
            }
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var disconnectedSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: "antenna.radiowaves.left.and.right.slash")
                    .font(.title3)
                    .foregroundStyle(ChronicleTheme.muted)
                VStack(alignment: .leading, spacing: 2) {
                    Text("No wearable connected")
                        .font(.subheadline.weight(.semibold))
                    Text("Connect your Neo 1 or Omi from the main screen to adjust live hardware controls.")
                        .font(.caption)
                        .foregroundStyle(ChronicleTheme.muted)
                }
            }
            .padding(.vertical, 4)
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var indicatorLightPolicyOnlySection: some View {
        Section {
            Toggle(isOn: $model.keepWearableLightOff) {
                Label("Keep light off when connected", systemImage: "moon.fill")
            }
        } header: {
            Text("Default Preference")
        } footer: {
            Text("When enabled, Chronicle automatically turns off the wearable indicator light each time it connects or reconnects.")
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var toolsWhenDisconnectedSection: some View {
        Section("Tools") {
            Button {
                showFindWearable = true
            } label: {
                HStack {
                    Label("Find Wearable (Beta)", systemImage: "dot.radiowaves.left.and.right")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(ChronicleTheme.muted)
                }
            }

            Button {
                showTestWearable = true
            } label: {
                HStack {
                    Label("Test Wearable (Beta)", systemImage: "wrench.and.screwdriver")
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(ChronicleTheme.muted)
                }
            }
        }
        .listRowBackground(ChronicleTheme.card)
    }

    // MARK: - Helpers

    private func hapticPill(_ title: String, pattern: UInt8) -> some View {
        Button(title) {
            model.triggerWearableHaptic(pattern: pattern)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.mini)
    }

    private func metaPill(_ text: String) -> some View {
        Text(text)
            .font(.caption2.monospacedDigit())
            .foregroundStyle(ChronicleTheme.muted)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(ChronicleTheme.cardElevated, in: Capsule())
    }

    private func deviceModelSubtitle(_ info: ConnectedWearableInfo) -> String? {
        let parts = [info.manufacturer, info.model]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && $0.caseInsensitiveCompare(info.name) != .orderedSame }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func batterySymbol(percent: Int, isCharging: Bool) -> String {
        if isCharging {
            return "battery.100.bolt"
        }
        switch percent {
        case 75...100: return "battery.100"
        case 50..<75: return "battery.75"
        case 25..<50: return "battery.50"
        case 10..<25: return "battery.25"
        default: return "battery.0"
        }
    }

    private func batteryTint(percent: Int, isCharging: Bool) -> Color {
        if isCharging { return ChronicleTheme.success }
        if percent <= 15 { return ChronicleTheme.danger }
        if percent <= 30 { return ChronicleTheme.warning }
        return .primary
    }

    private func syncDraftsFromConnectedInfo() {
        guard let info = model.connectedWearable else { return }
        if !isEditingBrightness, let pct = info.ledBrightnessPercent {
            brightnessDraft = Double(pct)
        }
        if !isEditingMicGain, let gain = info.micGainLevel {
            micGainDraft = Double(gain)
        }
    }
}
