import PhotosUI
import SwiftUI
import UIKit

struct ShareMemorySheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var images: [UIImage] = []
    @State private var note: String = ""
    @State private var uploading = false
    @State private var errorMessage: String?
    @State private var savedMemoryId: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Photos (up to 8)") {
                    PhotosPicker(
                        selection: $pickerItems,
                        maxSelectionCount: 8,
                        matching: .images
                    ) {
                        Label(
                            images.isEmpty ? "Choose Photos" : "Change Photos (\(images.count) selected)",
                            systemImage: "photo.on.rectangle.angled"
                        )
                    }

                    if !images.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(Array(images.enumerated()), id: \.offset) { _, img in
                                    Image(uiImage: img)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: 88, height: 88)
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
                .listRowBackground(ChronicleTheme.card)

                Section("Note (optional)") {
                    TextField("What should Chronicle remember?", text: $note, axis: .vertical)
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

                if let savedMemoryId {
                    Section {
                        Label("Saved to Chronicle (\(savedMemoryId.prefix(8))…)", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(ChronicleTheme.success)
                    }
                    .listRowBackground(ChronicleTheme.card)
                }
            }
            .scrollContentBackground(.hidden)
            .background(ChronicleTheme.canvas)
            .navigationTitle("Save to Memory")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    HStack(spacing: 7) {
                        ChronicleMark(style: .adaptive)
                            .frame(width: 19, height: 19)
                        Text("Save to Memory")
                            .font(.headline)
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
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
                    .disabled(uploading || images.isEmpty)
                }
            }
            .onChange(of: pickerItems) { _, newItems in
                Task { await loadImages(from: newItems) }
            }
        }
        .tint(ChronicleTheme.accent)
    }

    private func loadImages(from items: [PhotosPickerItem]) async {
        var loaded: [UIImage] = []
        for item in items {
            if let data = try? await item.loadTransferable(type: Data.self),
               let img = UIImage(data: data) {
                loaded.append(img)
            }
        }
        images = loaded
        errorMessage = nil
    }

    private func upload() async {
        uploading = true
        errorMessage = nil
        defer { uploading = false }

        do {
            let result = try await model.uploadPhotos(images: images, note: note)
            savedMemoryId = result.memoryId
            try? await Task.sleep(nanoseconds: 700_000_000)
            dismiss()
        } catch {
            errorMessage = describeTransportError(raw: error.localizedDescription)
        }
    }
}
