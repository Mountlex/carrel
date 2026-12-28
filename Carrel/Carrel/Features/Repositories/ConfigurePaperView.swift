import SwiftUI

struct ConfigurePaperSheet: View {
    let repository: Repository
    let filePath: String
    let onCreated: (String) -> Void

    @State private var viewModel: ConfigurePaperViewModel
    @FocusState private var focusedField: Field?

    @Environment(\.dismiss) private var dismiss
    @Environment(AuthManager.self) private var authManager

    init(repository: Repository, filePath: String, onCreated: @escaping (String) -> Void) {
        self.repository = repository
        self.filePath = filePath
        self.onCreated = onCreated
        self._viewModel = State(initialValue: ConfigurePaperViewModel(repositoryID: repository.id, filePath: filePath))
    }

    private var isTexFile: Bool {
        filePath.lowercased().hasSuffix(".tex")
    }

    private enum Field {
        case title
    }

    var body: some View {
        NavigationStack {
            ZStack {
                GlassBackdrop()
                ScrollView {
                    VStack(spacing: 20) {
                        GlassSection {
                            HStack(spacing: 12) {
                                Image(systemName: isTexFile ? "doc.text.fill" : "doc.fill")
                                    .font(.title2)
                                    .foregroundStyle(isTexFile ? .green : .red)
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(filePath.split(separator: "/").last.map(String.init) ?? filePath)
                                        .font(.headline)

                                    Text(filePath)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }

                        GlassSection(title: "Paper Details") {
                            VStack(spacing: 12) {
                                TextField("Title", text: $viewModel.title)
                                    .textFieldStyle(.roundedBorder)
                                    .focused($focusedField, equals: .title)
                                    .textInputAutocapitalization(.words)
                                    .autocorrectionDisabled(true)
                                    .submitLabel(.done)
                                    .onSubmit {
                                        focusedField = nil
                                    }

                                if isTexFile {
                                    LabeledContent("Compiler") {
                                        Picker("Compiler", selection: $viewModel.compiler) {
                                            ForEach(Compiler.allCases) { compiler in
                                                Text(compiler.displayName).tag(compiler)
                                            }
                                        }
                                        .pickerStyle(.menu)
                                        .labelsHidden()
                                    }
                                }
                            }
                            .disabled(viewModel.isAdding || viewModel.createdPaperID != nil)
                        }

                        if let error = viewModel.error {
                            GlassSection {
                                Text(error)
                                    .font(.subheadline)
                                    .foregroundStyle(GlassTheme.error)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    .padding(.bottom, 96)
                }
                .scrollDismissesKeyboard(.interactively)
            }
            .navigationTitle("Add Paper")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .disabled(viewModel.isAdding)
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        focusedField = nil
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                addButtonBar
            }
        }
        .interactiveDismissDisabled(viewModel.isAdding)
        .onDisappear { viewModel.leave() }
        .onChange(of: viewModel.error) { _, error in
            if let error { UIAccessibility.post(notification: .announcement, argument: error) }
        }
        .task {
            // Give the sheet a short moment to settle before focusing for smoother animation.
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            if !Task.isCancelled, !viewModel.isAdding {
                focusedField = .title
            }
        }
    }

    private var addButtonBar: some View {
        HStack {
            Button {
                focusedField = nil
                let accountID = authManager.userID
                Task {
                    guard let paperID = await viewModel.addPaper(shouldContinue: {
                        authManager.isAuthenticated && authManager.userID == accountID
                    }) else {
                        if viewModel.error != nil { HapticManager.buildError() }
                        return
                    }
                    HapticManager.success()
                    onCreated(paperID)
                }
            } label: {
                HStack {
                    Spacer()
                    if viewModel.isAdding {
                        ProgressView()
                            .scaleEffect(0.8)
                            .padding(.trailing, 8)
                    }
                    Text(viewModel.isAdding ? "Adding Paper…" : (viewModel.error == nil ? "Add Paper" : "Try Again"))
                        .fontWeight(.semibold)
                    Spacer()
                }
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.glass)
            .disabled(!viewModel.canAddPaper)
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 12)
        .background(.clear)
    }

}

#Preview {
    ConfigurePaperSheet(repository: .preview, filePath: "src/main.tex", onCreated: { _ in })
        .environment(AuthManager())
}
