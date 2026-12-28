import SwiftUI

/// Confirms the title of a PDF and adds it to the library.
struct PaperImportSheet: View {
    @State private var viewModel: PaperImportViewModel
    @State private var addTask: Task<Void, Never>?
    let onAdded: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    init(file: ImportedPDF, userID: String, onAdded: @escaping (String) -> Void) {
        _viewModel = State(initialValue: PaperImportViewModel(file: file, userID: userID))
        self.onAdded = onAdded
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Title") {
                    TextField("Title", text: $viewModel.title, axis: .vertical)
                        .disabled(viewModel.isAdding)
                }
                Section {
                    HStack(spacing: 16) {
                        preview
                            .frame(width: 72, height: 96)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .accessibilityHidden(true)
                        Text(Int64(viewModel.file.data.count), format: .byteCount(style: .file))
                            .foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("The PDF is uploaded to your Carrel account. Only you can see it unless you make it public.")
                }
                if let error = viewModel.error {
                    Section {
                        Text(error).foregroundStyle(GlassTheme.error)
                    }
                }
            }
            .navigationTitle("Add PDF")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        addTask?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if viewModel.isAdding {
                        ProgressView().accessibilityLabel("Adding paper")
                    } else {
                        Button("Add") {
                            addTask = Task {
                                guard let paperID = await viewModel.add(), !Task.isCancelled else { return }
                                HapticManager.success()
                                onAdded(paperID)
                            }
                        }
                        .disabled(!viewModel.canAdd)
                    }
                }
            }
        }
        .interactiveDismissDisabled(viewModel.isAdding)
        .task { await viewModel.loadThumbnail() }
        .onDisappear { addTask?.cancel() }
        .onChange(of: viewModel.error) { _, error in
            if let error { UIAccessibility.post(notification: .announcement, argument: error) }
        }
    }

    @ViewBuilder
    private var preview: some View {
        if let image = viewModel.thumbnail.flatMap({ UIImage(data: $0) }) {
            Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
        } else {
            Rectangle().fill(.quaternary).overlay { Image(systemName: "doc.text").foregroundStyle(.tertiary) }
        }
    }
}
