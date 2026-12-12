import CoreImage
import PhotosUI
import SwiftUI
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var urlInput: String = ""
    @State private var authTab: AuthTab = .apiKey
    @State private var apiKeyInput: String = ""
    @State private var emailInput: String = ""
    @State private var passwordInput: String = ""

    @State private var showCameraScanner = false
    @State private var qrPhotoItem: PhotosPickerItem?
    @State private var busy = false
    @State private var feedbackMessage: String?
    @State private var feedbackIsError = false
    @State private var notificationDeniedHint = false

    @State private var logSummary = LogSummary(lineCount: 0, sizeBytes: 0, maxBytes: 512 * 1024)
    @State private var uploadingLogs = false
    @State private var logFeedbackMessage: String?
    @State private var logFeedbackIsError = false
    @State private var showLogViewer = false
    @State private var showFindWearable = false
    @State private var showTestWearable = false
    @State private var showWearableControls = false

    #if ENABLE_SELF_HOSTED_OTA
    @State private var checkingUpdates = false
    @State private var latestRelease: AppReleaseManifest?
    @State private var updateStatusMessage: String?
    @State private var updateStatusIsError = false
    #endif

    enum AuthTab: String, CaseIterable, Identifiable {
        case apiKey = "API Key"
        case password = "Email & Password"
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            Form {
                qrButtonsSection
                serverUrlSection
                authSection
                relayPrefsSection

                if let feedbackMessage {
                    Section {
                        Label(
                            feedbackMessage,
                            systemImage: feedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                        )
                        .foregroundStyle(feedbackIsError ? ChronicleTheme.danger : ChronicleTheme.success)
                        .font(.footnote)
                    }
                    .listRowBackground(ChronicleTheme.card)
                }

                diagnosticsSection
                appUpdateSection
            }
            .listSectionSpacing(12)
            .scrollContentBackground(.hidden)
            .background(ChronicleTheme.canvas)
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                urlInput = model.backendUrl
                emailInput = model.userEmail
                refreshLogSummary()
            }
            .sheet(isPresented: $showCameraScanner) {
                QRScannerSheet { scanned in
                    showCameraScanner = false
                    handleQrString(scanned)
                }
            }
            .sheet(isPresented: $showLogViewer, onDismiss: {
                refreshLogSummary()
            }) {
                DiagnosticLogsSheet(model: model) {
                    refreshLogSummary()
                }
            }
            .sheet(isPresented: $showFindWearable) {
                FindWearableSheet()
                    .environmentObject(model)
            }
            .sheet(isPresented: $showTestWearable) {
                TestWearableSheet()
                    .environmentObject(model)
            }
            .sheet(isPresented: $showWearableControls) {
                WearableControlsSheet()
                    .environmentObject(model)
            }
            .onChange(of: qrPhotoItem) { _, newItem in
                guard let newItem else { return }
                Task { await decodeQrFromPhoto(newItem) }
            }
        }
        .tint(ChronicleTheme.accent)
    }

    // MARK: - Sections

    private var qrButtonsSection: some View {
        Section("Chronicle Server") {
            HStack(spacing: 10) {
                Button {
                    showCameraScanner = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "qrcode.viewfinder")
                        Text("Scan QR")
                    }
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .disabled(!QRScannerSheet.isCameraAvailable)

                PhotosPicker(selection: $qrPhotoItem, matching: .images) {
                    HStack(spacing: 6) {
                        Image(systemName: "photo")
                        Text("QR Photo")
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
            }
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
            .listRowSeparator(.hidden)
        }
    }

    private var serverUrlSection: some View {
        let trimmedUrl = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return Section {
            if !QRScannerSheet.isCameraAvailable {
                Text("Camera unavailable — enter your server URL manually below or pick a QR screenshot.")
                    .font(.caption)
                    .foregroundStyle(ChronicleTheme.muted)
            }

            TextField(
                text: $urlInput,
                prompt: Text(verbatim: "https://your-host.ts.net")
            ) {
                Text("Server URL")
            }
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()

            HStack {
                Button("Save URL") {
                    Task { await saveManualUrl() }
                }
                .buttonStyle(.borderless)
                .disabled(busy || trimmedUrl.isEmpty)

                Spacer()

                Button("Test Connection") {
                    Task {
                        busy = true
                        defer { busy = false }
                        if trimmedUrl != model.backendUrl, !trimmedUrl.isEmpty {
                            try? await model.saveManualBackendUrl(urlInput)
                        } else {
                            await model.refreshServerStatus()
                        }
                        let summary: String
                        if let health = model.serverHealth {
                            summary = health.detail.isEmpty ? health.headline : "\(health.headline) — \(health.detail)"
                        } else {
                            summary = model.serverStatusDetail
                        }
                        showFeedback(summary, isError: model.serverReachable != true)
                    }
                }
                .buttonStyle(.borderless)
                .disabled(busy || (trimmedUrl.isEmpty && model.backendUrl.isEmpty))
            }
        } footer: {
            Text("Scan the 1-scan Pairing QR from your Chronicle System page to configure both URL and API key automatically, or enter the URL manually.")
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var authSection: some View {
        Section("Authentication") {
            if model.isAuthenticated {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.userEmail.isEmpty ? "Authenticated" : model.userEmail)
                            .font(.subheadline.weight(.medium))
                        Text(model.isApiKeyAuth ? "Long-lived API Key" : "Email & Password session")
                            .font(.caption)
                            .foregroundStyle(ChronicleTheme.muted)
                    }
                    Spacer()
                    Button("Sign Out", role: .destructive) {
                        model.signOut()
                        showFeedback("Signed out.", isError: false)
                    }
                }
            } else {
                Picker("Method", selection: $authTab) {
                    ForEach(AuthTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)

                if authTab == .apiKey {
                    SecureField("chrn_...", text: $apiKeyInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        Task { await verifyAndSaveApiKey() }
                    } label: {
                        if busy {
                            ProgressView()
                        } else {
                            Text("Connect with API Key")
                        }
                    }
                    .disabled(busy || apiKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } else {
                    TextField("Email", text: $emailInput)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password", text: $passwordInput)
                    Button {
                        Task { await loginPassword() }
                    } label: {
                        if busy {
                            ProgressView()
                        } else {
                            Text("Sign In")
                        }
                    }
                    .disabled(busy || emailInput.isEmpty || passwordInput.isEmpty)
                }
            }
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var relayPrefsSection: some View {
        Section("Relay & Wearable") {
            Picker("Reconnect on error", selection: $model.reconnectSetting) {
                ForEach(ReconnectSetting.allCases) { setting in
                    Text(setting.label).tag(setting)
                }
            }

            Toggle("Auto-connect wearable on launch", isOn: $model.autoReconnectWearable)

            Toggle("Auto-start relay on connect", isOn: $model.autoStartWearableRelay)

            Toggle("Auto-sync unsent audio", isOn: $model.autoSyncUnsentAudio)

            Toggle("Keep wearable light off", isOn: $model.keepWearableLightOff)

            Toggle(
                "Notify on background drop",
                isOn: Binding(
                    get: { model.notifyOnUnexpectedDrop },
                    set: { newValue in
                        notificationDeniedHint = false
                        Task {
                            let allowed = await model.setNotifyOnUnexpectedDrop(newValue)
                            if newValue && !allowed {
                                notificationDeniedHint = true
                            }
                        }
                    }
                )
            )

            if notificationDeniedHint {
                Text("Notifications are disabled for Chronicle. Enable them in iOS Settings to receive background drop alerts.")
                    .font(.caption)
                    .foregroundStyle(ChronicleTheme.muted)
            }

            if model.connectedWearable != nil {
                Button {
                    showWearableControls = true
                } label: {
                    HStack {
                        Label("Wearable Controls", systemImage: "slider.horizontal.3")
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(ChronicleTheme.muted)
                    }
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

    private var diagnosticsSection: some View {
        let canUpload = !uploadingLogs && model.isAuthenticated && !model.backendUrl.isEmpty
        return Section("Diagnostics & Logs") {
            HStack {
                Text("Local log buffer")
                    .foregroundStyle(ChronicleTheme.muted)
                Spacer()
                Text("\(logSummary.lineCount) \(logSummary.lineCount == 1 ? "line" : "lines") · \(formatLogBytes(logSummary.sizeBytes)) / \(formatLogBytes(logSummary.maxBytes))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(ChronicleTheme.muted)
            }

            Button {
                Task { await uploadLogs() }
            } label: {
                HStack {
                    Label("Sync Logs to Server", systemImage: "arrow.up.doc")
                    Spacer()
                    if uploadingLogs {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .disabled(!canUpload)

            Button {
                showLogViewer = true
            } label: {
                Label("View Logs", systemImage: "doc.text.magnifyingglass")
            }

            if let logFeedbackMessage {
                Label(
                    logFeedbackMessage,
                    systemImage: logFeedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(logFeedbackIsError ? ChronicleTheme.danger : ChronicleTheme.success)
            }
        }
        .listRowBackground(ChronicleTheme.card)
    }

    private var appUpdateSection: some View {
        #if ENABLE_SELF_HOSTED_OTA
        let canCheck = !checkingUpdates && AppUpdateChecker.latestJsonURL(forBackendURL: model.backendUrl) != nil
        let sectionTitle = "App & Updates"
        #else
        let sectionTitle = "App"
        #endif
        return Section(sectionTitle) {
            HStack(spacing: 10) {
                ChronicleMark(style: .adaptive)
                    .frame(width: 20, height: 20)
                Text("Chronicle")
                    .foregroundStyle(.primary)
                Spacer()
                Text(AppUpdateChecker.currentDisplayVersion)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(ChronicleTheme.muted)
            }

            #if ENABLE_SELF_HOSTED_OTA
            Button {
                Task { await checkForUpdates() }
            } label: {
                HStack {
                    Label("Check for Updates", systemImage: "arrow.down.app")
                    Spacer()
                    if checkingUpdates {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
            }
            .disabled(!canCheck)

            if let release = latestRelease, AppUpdateChecker.isUpdateAvailable(remote: release) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Chronicle \(release.version) (\(release.build)) is available.")
                        .font(.footnote.weight(.medium))
                    if let notes = release.notes, !notes.isEmpty {
                        Text(notes)
                            .font(.caption)
                            .foregroundStyle(ChronicleTheme.muted)
                    }
                    Button {
                        installUpdate(release)
                    } label: {
                        Label("Install Update", systemImage: "arrow.down.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .padding(.top, 2)
                }
                .padding(.vertical, 4)
            }

            if let updateStatusMessage {
                Label(
                    updateStatusMessage,
                    systemImage: updateStatusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                )
                .font(.caption)
                .foregroundStyle(updateStatusIsError ? ChronicleTheme.danger : ChronicleTheme.success)
            }
            #endif
        }
        .listRowBackground(ChronicleTheme.card)
    }

    // MARK: - Actions

    #if ENABLE_SELF_HOSTED_OTA
    private func checkForUpdates() async {
        checkingUpdates = true
        updateStatusMessage = nil
        updateStatusIsError = false
        defer { checkingUpdates = false }
        do {
            let release = try await AppUpdateChecker.fetchLatest(fromBackendURL: model.backendUrl)
            latestRelease = release
            if AppUpdateChecker.isUpdateAvailable(remote: release) {
                updateStatusMessage = nil
            } else {
                updateStatusMessage = "Up to date (\(AppUpdateChecker.currentDisplayVersion))."
                updateStatusIsError = false
            }
        } catch {
            latestRelease = nil
            updateStatusMessage = describeTransportError(raw: error.localizedDescription)
            updateStatusIsError = true
        }
    }

    private func installUpdate(_ release: AppReleaseManifest) {
        guard let url = AppUpdateChecker.installURL(forManifestURL: release.manifestUrl) else {
            updateStatusMessage = AppUpdateError.invalidInstallURL.localizedDescription
            updateStatusIsError = true
            return
        }
        UIApplication.shared.open(url) { opened in
            if !opened {
                updateStatusMessage = "iOS could not open the OTA install prompt."
                updateStatusIsError = true
            }
        }
    }
    #endif

    private func refreshLogSummary() {
        logSummary = model.currentLogSummary()
    }

    private func uploadLogs() async {
        uploadingLogs = true
        logFeedbackMessage = nil
        defer {
            uploadingLogs = false
            refreshLogSummary()
        }
        do {
            let result = try await model.uploadLogsToServer()
            logFeedbackMessage = "Logs uploaded (id: \(result.uploadId))"
            logFeedbackIsError = false
        } catch {
            logFeedbackMessage = describeTransportError(raw: error.localizedDescription)
            logFeedbackIsError = true
        }
    }

    private func handleQrString(_ raw: String) {
        Task {
            busy = true
            defer { busy = false }
            do {
                let payload = try await model.applyPairingPayload(raw)
                urlInput = payload.backendUrl
                if payload.pairingCode != nil || payload.apiKey != nil {
                    showFeedback("Paired and signed in as \(model.userEmail).", isError: false)
                } else {
                    showFeedback("Server URL set to \(payload.backendUrl). Sign in below.", isError: false)
                }
            } catch {
                showFeedback(describeTransportError(raw: error.localizedDescription), isError: true)
            }
        }
    }

    private func decodeQrFromPhoto(_ item: PhotosPickerItem) async {
        defer { qrPhotoItem = nil }
        guard let data = try? await item.loadTransferable(type: Data.self),
              let ciImage = CIImage(data: data),
              let detector = CIDetector(
                ofType: CIDetectorTypeQRCode,
                context: nil,
                options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
              ) else {
            showFeedback("Could not read selected image.", isError: true)
            return
        }
        let features = detector.features(in: ciImage).compactMap { $0 as? CIQRCodeFeature }
        guard let payload = features.first?.messageString, !payload.isEmpty else {
            showFeedback("No QR code found in the selected photo.", isError: true)
            return
        }
        handleQrString(payload)
    }

    private func saveManualUrl() async {
        busy = true
        defer { busy = false }
        do {
            try await model.saveManualBackendUrl(urlInput)
            urlInput = model.backendUrl
            showFeedback("Saved server URL: \(model.backendUrl)", isError: false)
        } catch {
            showFeedback(describeTransportError(raw: error.localizedDescription), isError: true)
        }
    }

    private func verifyAndSaveApiKey() async {
        busy = true
        defer { busy = false }
        do {
            if model.backendUrl.isEmpty && !urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try await model.saveManualBackendUrl(urlInput)
            }
            try await model.saveAndVerifyApiKey(apiKeyInput)
            apiKeyInput = ""
            showFeedback("Connected as \(model.userEmail).", isError: false)
        } catch {
            showFeedback(describeTransportError(raw: error.localizedDescription), isError: true)
        }
    }

    private func loginPassword() async {
        busy = true
        defer { busy = false }
        do {
            if model.backendUrl.isEmpty && !urlInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                try await model.saveManualBackendUrl(urlInput)
            }
            try await model.signIn(email: emailInput, password: passwordInput)
            passwordInput = ""
            showFeedback("Signed in as \(model.userEmail).", isError: false)
        } catch {
            showFeedback(describeTransportError(raw: error.localizedDescription), isError: true)
        }
    }

    private func showFeedback(_ text: String, isError: Bool) {
        feedbackMessage = text
        feedbackIsError = isError
    }

    private func formatLogBytes(_ bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB]
        formatter.countStyle = .binary
        return formatter.string(fromByteCount: Int64(bytes))
    }
}

private struct DiagnosticLogsSheet: View {
    let model: AppModel
    let onLogsCleared: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var logText: String = ""
    @State private var copied = false

    var body: some View {
        NavigationStack {
            Group {
                if logText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "doc.text")
                            .font(.largeTitle)
                            .foregroundStyle(ChronicleTheme.muted)
                        Text("No diagnostic logs yet.")
                            .font(.subheadline)
                            .foregroundStyle(ChronicleTheme.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        Text(logText)
                            .font(.system(.caption2, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding()
                    }
                }
            }
            .background(ChronicleTheme.canvas)
            .navigationTitle("Diagnostic Logs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button(copied ? "Copied" : "Copy") {
                        UIPasteboard.general.string = logText
                        copied = true
                    }
                    .disabled(logText.isEmpty)

                    Button("Clear", role: .destructive) {
                        model.clearDiagnosticLogs()
                        logText = ""
                        copied = false
                        onLogsCleared()
                    }
                    .disabled(logText.isEmpty)
                }
            }
            .onAppear {
                logText = model.recentDiagnosticLogs(maxLines: 300)
            }
        }
        .tint(ChronicleTheme.accent)
    }
}
