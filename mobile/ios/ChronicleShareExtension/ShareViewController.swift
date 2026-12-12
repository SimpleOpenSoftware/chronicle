import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Inline iOS Share Extension that uploads shared images directly to Chronicle's
/// `/api/manual-memories` endpoint using shared Keychain credentials—without leaving Photos or Safari.
@objc(ShareViewController)
final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()

        let rootView = ShareExtensionView(
            extensionContext: extensionContext,
            onFinish: { [weak self] in
                self?.extensionContext?.completeRequest(returningItems: nil, completionHandler: nil)
            },
            onCancel: { [weak self] in
                self?.extensionContext?.cancelRequest(
                    withError: NSError(domain: "ChronicleShare", code: 0, userInfo: nil)
                )
            }
        )

        let hosting = UIHostingController(rootView: rootView)
        addChild(hosting)
        hosting.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(hosting.view)
        NSLayoutConstraint.activate([
            hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
            hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        hosting.didMove(toParent: self)
    }
}

private struct ShareExtensionView: View {
    let extensionContext: NSExtensionContext?
    let onFinish: () -> Void
    let onCancel: () -> Void

    @State private var images: [UIImage] = []
    @State private var note: String = ""
    @State private var loadingImages = true
    @State private var uploading = false
    @State private var errorMessage: String?
    @State private var requestId = UUID().uuidString

    var body: some View {
        NavigationStack {
            Form {
                if loadingImages {
                    Section {
                        HStack {
                            ProgressView()
                            Text("Loading shared photos…")
                                .padding(.leading, 8)
                        }
                    }
                    .listRowBackground(ChronicleTheme.card)
                } else if images.isEmpty {
                    Section {
                        Label("No supported images found.", systemImage: "photo.badge.exclamationmark")
                            .foregroundStyle(ChronicleTheme.muted)
                    }
                    .listRowBackground(ChronicleTheme.card)
                } else {
                    Section("Photos (\(images.count))") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(Array(images.enumerated()), id: \.offset) { _, img in
                                    Image(uiImage: img)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 92, height: 92)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    .listRowBackground(ChronicleTheme.card)
                }

                Section("Note (optional)") {
                    TextField("Add context for Chronicle…", text: $note, axis: .vertical)
                        .lineLimit(3...6)
                }
                .listRowBackground(ChronicleTheme.card)

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(ChronicleTheme.danger)
                            .font(.footnote)
                    }
                    .listRowBackground(ChronicleTheme.card)
                }
            }
            .scrollContentBackground(.hidden)
            .background(ChronicleTheme.canvas)
            .navigationTitle("Save to Chronicle")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 7) {
                        ChronicleMark(style: .adaptive)
                            .frame(width: 19, height: 19)
                        Text("Save to Chronicle")
                            .font(.headline)
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onCancel() }
                        .disabled(uploading)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        Task { await upload() }
                    } label: {
                        if uploading {
                            ProgressView()
                        } else {
                            Text("Save")
                        }
                    }
                    .disabled(uploading || loadingImages || images.isEmpty)
                }
            }
            .task {
                await extractSharedImages()
            }
        }
        .tint(ChronicleTheme.accent)
    }

    private func extractSharedImages() async {
        defer { loadingImages = false }
        guard let items = extensionContext?.inputItems as? [NSExtensionItem] else { return }

        var loaded: [UIImage] = []
        for item in items {
            for provider in (item.attachments ?? []) {
                guard loaded.count < 8 else { break }
                if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    if let image = await loadImage(from: provider) {
                        loaded.append(image)
                    }
                }
            }
        }
        images = loaded
    }

    private func loadImage(from provider: NSItemProvider) async -> UIImage? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.image.identifier, options: nil) { item, _ in
                if let img = item as? UIImage {
                    continuation.resume(returning: img)
                } else if let url = item as? URL,
                          let data = try? Data(contentsOf: url),
                          let img = UIImage(data: data) {
                    continuation.resume(returning: img)
                } else if let data = item as? Data,
                          let img = UIImage(data: data) {
                    continuation.resume(returning: img)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func upload() async {
        let store = ChronicleStore.shared
        let backendUrl = store.backendUrl
        guard !backendUrl.isEmpty else {
            errorMessage = "Open Chronicle and configure your server URL first."
            return
        }
        guard var token = store.bearerToken, !token.isEmpty else {
            errorMessage = "Open Chronicle and sign in or pair an API key first."
            return
        }

        uploading = true
        errorMessage = nil
        defer { uploading = false }

        do {
            let attachments = try images.enumerated().map { idx, img in
                try ImagePreparer.prepareAttachment(from: img, index: idx)
            }

            do {
                _ = try await uploadManualMemory(
                    backendUrl: backendUrl,
                    bearerToken: token,
                    attachments: attachments,
                    note: note.isEmpty ? nil : note,
                    requestId: requestId,
                    sourceApplication: "ios_share_extension"
                )
                onFinish()
            } catch ChronicleError.AuthenticationFailed(_) {
                // Silent JWT refresh if the user signed in with email+password.
                if !isApiKey(token: token),
                   !store.authEmail.isEmpty,
                   let password = store.savedPassword {
                    token = try await loginWithPassword(
                        backendUrl: backendUrl,
                        email: store.authEmail,
                        password: password
                    )
                    store.bearerToken = token
                    _ = try await uploadManualMemory(
                        backendUrl: backendUrl,
                        bearerToken: token,
                        attachments: attachments,
                        note: note.isEmpty ? nil : note,
                        requestId: requestId,
                        sourceApplication: "ios_share_extension"
                    )
                    onFinish()
                } else {
                    errorMessage = "Authentication expired. Open Chronicle to re-pair."
                }
            }
        } catch {
            errorMessage = describeTransportError(raw: error.localizedDescription)
        }
    }
}
