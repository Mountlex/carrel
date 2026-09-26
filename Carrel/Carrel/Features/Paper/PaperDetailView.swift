import SwiftUI
import Combine

struct PaperDetailView: View {
    @State private var viewModel: PaperViewModel
    @State private var showingShareSheet = false
    @State private var showingEditSheet = false
    @State private var shareFileURL: URL?
    @State private var isPreparingShare = false
    @State private var showingBuildDetails = false
    @State private var findRequest = 0
    @State private var toastMessage: ToastMessage?
    @State private var shareError: String?
    @State private var isPaperCached = false
    @State private var displayedPDFURL: URL?
    @State private var subscriptionRetry = 0
    @State private var hasStartedInitialBuild = false
    @ObservedObject private var convexService = ConvexService.shared
    private let buildOnOpen: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(paper: Paper, buildOnOpen: Bool = false) {
        _viewModel = State(initialValue: PaperViewModel(paper: paper))
        self.buildOnOpen = buildOnOpen
    }

    private struct SubscriptionRequest: Equatable {
        let retry: Int
        let isConnected: Bool
        let isAuthenticated: Bool
    }

    private func copyShareLink() {
        guard let slug = viewModel.paper.shareSlug else { return }
        UIPasteboard.general.string = "https://carrelapp.com/share/\(slug)"
        toastMessage = ToastMessage(text: "Link copied!", type: .success)
        HapticManager.success()
    }

    private func prepareShareFile() async {
        guard let pdfUrl = displayedPDFURL ?? viewModel.paper.pdfUrl.flatMap({ URL(string: $0) }) else { return }

        isPreparingShare = true
        defer { isPreparingShare = false }

        do {
            // Download the PDF
            let data = try await PDFCache.shared.fetchPDF(from: pdfUrl)

            // Create filename from paper title
            let title = viewModel.paper.title ?? "Paper"
            let sanitizedTitle = title
                .replacingOccurrences(of: "/", with: "-")
                .replacingOccurrences(of: ":", with: "-")
            let filename = "\(sanitizedTitle).pdf"

            // Save to temp directory
            let tempDir = FileManager.default.temporaryDirectory
            let fileURL = tempDir.appendingPathComponent(filename)
            try data.write(to: fileURL)

            shareFileURL = fileURL
            showingShareSheet = true
        } catch {
            #if DEBUG
            print("Failed to prepare share file: \(error)")
            #endif
            shareError = error.localizedDescription
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.subscriptionState.needsRecovery {
                ConnectionStatusView(state: viewModel.subscriptionState, hasContent: true) {
                    subscriptionRetry += 1
                }
            }
            // PDF Viewer
            pdfViewer
                .frame(maxHeight: .infinity)

            // Info panel with glass effect
            infoPanel
        }
        .navigationTitle(viewModel.paper.title ?? "Paper")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Done") {
                    dismiss()
                }
                .accessibilityLabel("Done")
                .accessibilityHint("Close paper details")
            }

            ToolbarItem(placement: .primaryAction) {
                Button("Find in PDF", systemImage: "magnifyingglass") { findRequest += 1 }
                    .disabled(viewModel.paper.pdfUrl == nil)
                    .keyboardShortcut("f", modifiers: .command)
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        Task {
                            await prepareShareFile()
                        }
                    } label: {
                        if isPreparingShare {
                            Label("Preparing...", systemImage: "ellipsis")
                        } else {
                            Label("Share PDF", systemImage: "square.and.arrow.up")
                        }
                    }
                    .disabled(viewModel.paper.pdfUrl == nil || isPreparingShare)

                    Button {
                        showingEditSheet = true
                    } label: {
                        Label("Edit Details", systemImage: "pencil")
                    }

                    Divider()

                    if viewModel.paper.isPublic {
                        Section("Public Link") {
                            Button {
                                copyShareLink()
                            } label: {
                                Label("Copy Link", systemImage: "link")
                            }

                            Button(role: .destructive) {
                                Task {
                                    await viewModel.togglePublic()
                                }
                            } label: {
                                Label("Make Private", systemImage: "lock")
                            }
                        }
                    }

                    Divider()

                    Button {
                        HapticManager.impact(.light)
                        Task {
                            await viewModel.build()
                        }
                    } label: {
                        Label("Update PDF", systemImage: "arrow.clockwise")
                    }
                    .disabled(viewModel.isBuilding)

                    Button {
                        HapticManager.impact(.medium)
                        Task {
                            await viewModel.build(force: true)
                        }
                    } label: {
                        Label("Rebuild PDF", systemImage: "hammer")
                    }
                    .disabled(viewModel.isBuilding)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("More options")
            }
        }
        .sheet(isPresented: $showingShareSheet, onDismiss: {
            // Clean up temp file after sharing
            if let fileURL = shareFileURL {
                try? FileManager.default.removeItem(at: fileURL)
                shareFileURL = nil
            }
        }) {
            if let fileURL = shareFileURL {
                ShareSheet(items: [fileURL])
            }
        }
        .sheet(isPresented: $showingBuildDetails) {
            NavigationStack {
                ScrollView {
                    Text(viewModel.paper.lastSyncError ?? "No build details are available.")
                        .font(.callout.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .navigationTitle("Build Details")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showingBuildDetails = false } } }
            }
        }
        .sheet(isPresented: $showingEditSheet) {
            EditPaperSheet(viewModel: viewModel)
        }
        .alert("Error", isPresented: Binding(get: { viewModel.error != nil }, set: { if !$0 { viewModel.clearError() } })) {
            Button("OK") {
                viewModel.clearError()
            }
        } message: {
            Text(viewModel.error ?? "Unknown error")
        }
        .alert("Share Failed", isPresented: Binding(get: { shareError != nil }, set: { if !$0 { shareError = nil } })) {
            Button("OK") {
                shareError = nil
            }
        } message: {
            Text(shareError ?? "Failed to prepare PDF for sharing")
        }
        .overlay(alignment: .top) {
            ToastContainer(message: $toastMessage)
                .padding(.top, 8)
        }
        .task(id: SubscriptionRequest(
            retry: subscriptionRetry,
            isConnected: NetworkMonitor.shared.isConnected,
            isAuthenticated: convexService.isAuthenticated
        )) {
            await viewModel.runSubscription()
        }
        .task {
            guard buildOnOpen, !hasStartedInitialBuild, !Task.isCancelled else { return }
            hasStartedInitialBuild = true
            await viewModel.build()
        }
        .task(id: viewModel.paper.pdfUrl) {
            await refreshPaperCacheState()
        }
        .onChange(of: viewModel.buildNotice) { _, notice in
            guard let notice else { return }
            toastMessage = ToastMessage(text: notice, type: .info)
            viewModel.clearBuildNotice()
        }
    }

    @ViewBuilder
    private var pdfViewer: some View {
        if let pdfUrl = viewModel.paper.pdfUrl, let url = URL(string: pdfUrl) {
            PDFReaderView(
                paperID: viewModel.paper.id,
                url: url,
                revision: viewModel.paper.updatedAt,
                findRequest: findRequest,
                onLoaded: { loadedURL in
                    displayedPDFURL = loadedURL
                    isPaperCached = loadedURL.absoluteString == viewModel.paper.pdfUrl
                }
            )
        } else {
            ContentUnavailableView {
                Label("No PDF", systemImage: "doc.text.fill")
            } description: {
                Text("This paper doesn't have a PDF yet.")
            } actions: {
                Button("Build PDF") {
                    HapticManager.impact(.light)
                    Task {
                        await viewModel.build()
                    }
                }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(GlassTheme.onAccent)
                .disabled(viewModel.isBuilding)
            }
        }
    }

    private var infoPanel: some View {
        return VStack(alignment: .leading, spacing: 8) {
            let headerLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
            headerLayout {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(viewModel.paper.title ?? "Untitled")
                            .font(.headline)
                            .fixedSize(horizontal: false, vertical: true)

                        if viewModel.paper.isPublic {
                            Image(systemName: "globe")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Public paper")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if viewModel.isBuilding || viewModel.paper.buildStatus == "building" {
                    HStack(spacing: 8) {
                        ProgressView()
                            .scaleEffect(0.7)
                        Text(viewModel.paper.compilationProgress ?? "Building...")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    // Use the rich status indicator for detail view
                    PaperStatusIndicator(
                        paper: viewModel.paper,
                        showsDownloadedIndicator: viewModel.paper.status == .synced && isPaperCached
                    )
                }
            }

            if viewModel.paper.lastSyncError?.isEmpty == false {
                Button("View Build Details", systemImage: "exclamationmark.bubble") { showingBuildDetails = true }
                    .font(.subheadline)
                    .frame(minHeight: 44)
            }

            // Last commit info
            if viewModel.paper.lastAffectedCommitTime != nil || viewModel.paper.lastAffectedCommitAuthor != nil {
                let commitLayout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                    : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
                commitLayout {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)

                        if let commitTime = viewModel.paper.lastAffectedCommitTime {
                            Text(commitTime.relativeFormatted)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    if let author = viewModel.paper.lastAffectedCommitAuthor {
                        Text("by \(author)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(GlassTheme.cardStroke.opacity(0.92))
                .frame(height: 0.8)
            .allowsHitTesting(false)
        }
        .animation(reduceMotion ? nil : GlassTheme.quickMotion, value: viewModel.paper.status)
        .animation(reduceMotion ? nil : GlassTheme.quickMotion, value: isPaperCached)
    }

    private func refreshPaperCacheState() async {
        if let displayedPDFURL {
            isPaperCached = displayedPDFURL.absoluteString == viewModel.paper.pdfUrl
            return
        }
        guard let pdfUrlString = viewModel.paper.pdfUrl, let pdfUrl = URL(string: pdfUrlString) else {
            isPaperCached = false
            return
        }
        let isCached = await PDFCache.shared.isCached(url: pdfUrl)
        guard !Task.isCancelled, viewModel.paper.pdfUrl == pdfUrlString else { return }
        isPaperCached = isCached
    }
}

struct EditPaperSheet: View {
    @Bindable var viewModel: PaperViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var title: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Paper Details") {
                    TextField("Title", text: $title)
                }
            }
            .navigationTitle("Edit Paper")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        dismiss()
                    }
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            let saved = await viewModel.updateMetadata(
                                title: title.isEmpty ? nil : title
                            )
                            if saved {
                                dismiss()
                            }
                        }
                    }
                    .disabled(viewModel.isLoading)
                }
            }
            .onAppear {
                title = viewModel.paper.title ?? ""
            }
            .alert("Error", isPresented: Binding(
                get: { viewModel.error != nil },
                set: { if !$0 { viewModel.clearError() } }
            )) {
                Button("OK") {
                    viewModel.clearError()
                }
            } message: {
                Text(viewModel.error ?? "Unknown error")
            }
        }
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
