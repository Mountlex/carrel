import SwiftUI
import Combine

struct PaperDetailView: View {
    @State private var viewModel: PaperViewModel
    @State private var showingShareSheet = false
    @State private var showingEditSheet = false
    @State private var shareFileURL: URL?
    @State private var isPreparingShare = false
    @State private var showingBuildDetails = false
    @State private var showingVersions = false
    @State private var showingPublicConfirmation = false
    @State private var isKeptOffline = false
    @State private var isChangingOfflineStorage = false
    @State private var findRequest = 0
    @State private var toastMessage: ToastMessage?
    @State private var shareError: String?
    @State private var isPaperCached = false
    @State private var displayedPDFURL: URL?
    @State private var subscriptionRetry = 0
    @State private var handledBuildRequest = 0
    @State private var isFullScreen = false
    @ObservedObject private var convexService = ConvexService.shared
    private let buildRequest: Int
    @Environment(AuthManager.self) private var authManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// - Parameter buildRequest: a number that rises whenever the PDF should be built without a tap
    init(paper: Paper, buildRequest: Int = 0) {
        _viewModel = State(initialValue: PaperViewModel(paper: paper))
        self.buildRequest = buildRequest
    }

    private struct BuildTrigger: Equatable {
        let request: Int
        let canReachServer: Bool
    }

    private struct SubscriptionRequest: Equatable {
        let retry: Int
        let isConnected: Bool
        let isAuthenticated: Bool
    }

    private var downloadIdentity: PDFDownloadIdentity? {
        authManager.userID.map { PDFDownloadIdentity(accountID: $0, paperID: viewModel.paper.id) }
    }

    private func copyShareLink(slug: String?) {
        guard let slug else { return }
        UIPasteboard.general.url = AuthManager.siteURL.appendingPathComponent("share").appendingPathComponent(slug)
        toastMessage = ToastMessage(text: "Link copied!", type: .success)
        HapticManager.success()
    }

    private func setKeptOffline(_ keep: Bool) async {
        guard let downloadIdentity, !isChangingOfflineStorage else { return }
        isChangingOfflineStorage = true
        defer { isChangingOfflineStorage = false }
        toastMessage = await PaperOfflineStorage.setKept(keep, paper: viewModel.paper, identity: downloadIdentity)
        isKeptOffline = await PDFCache.shared.isKeptOffline(downloadIdentity)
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
            shareError = error.userMessage
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if viewModel.subscriptionState.needsRecovery, !isFullScreen {
                ConnectionStatusView(state: viewModel.subscriptionState, hasContent: true) {
                    subscriptionRetry += 1
                }
            }
            // PDF Viewer
            pdfViewer
                .frame(maxHeight: .infinity)

            // Info panel with glass effect
            if !isFullScreen { infoPanel }
        }
        .navigationTitle(viewModel.paper.title ?? "Paper")
        .navigationBarTitleDisplayMode(.inline)
        .readerFullScreen(isFullScreen)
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

                    Button {
                        Task { await setKeptOffline(!isKeptOffline) }
                    } label: {
                        if isKeptOffline {
                            Label("Stop Keeping Offline", systemImage: "arrow.down.circle.fill")
                        } else {
                            Label("Keep Offline", systemImage: "arrow.down.circle")
                        }
                    }
                    .disabled(isChangingOfflineStorage || (!isKeptOffline && viewModel.paper.pdfUrl == nil))

                    Section("Public Link") {
                        if viewModel.paper.isPublic {
                            Button {
                                copyShareLink(slug: viewModel.paper.shareSlug)
                            } label: {
                                Label("Copy Link", systemImage: "link")
                            }

                            Button(role: .destructive) {
                                Task { _ = await viewModel.setPublic(false) }
                            } label: {
                                Label("Make Private", systemImage: "lock")
                            }
                            .disabled(viewModel.isTogglingPublic)
                        } else {
                            Button {
                                showingPublicConfirmation = true
                            } label: {
                                Label("Make Public…", systemImage: "globe")
                            }
                            .disabled(viewModel.isTogglingPublic)
                        }
                    }

                    if viewModel.paper.canBuild {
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

                        Button {
                            showingVersions = true
                        } label: {
                            Label("Version History", systemImage: "clock.arrow.circlepath")
                        }
                    }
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
        .sheet(isPresented: $showingVersions) {
            PaperVersionsView(paper: viewModel.paper)
        }
        .confirmationDialog("Make this paper public?", isPresented: $showingPublicConfirmation, titleVisibility: .visible) {
            Button("Make Public and Copy Link") {
                Task {
                    guard let result = await viewModel.setPublic(true), result.isPublic else { return }
                    copyShareLink(slug: result.shareSlug)
                }
            }
        } message: {
            Text("Anyone with the link can read the PDF and see its title and authors. You can make it private again at any time.")
        }
        .alert("Paper Not Available", isPresented: Binding(get: { viewModel.isRemoved }, set: { _ in })) {
            Button("OK") { dismiss() }
        } message: {
            Text("This paper is no longer in your library.")
        }
        .alert("Error", isPresented: Binding(get: { viewModel.error != nil && !showingEditSheet }, set: { if !$0 { viewModel.clearError() } })) {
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
            viewModel.onSessionEnded = { _ = await authManager.refreshTokenSilently() }
            await viewModel.runSubscription()
        }
        .task(id: downloadIdentity) {
            guard let downloadIdentity else { return }
            isKeptOffline = await PDFCache.shared.isKeptOffline(downloadIdentity)
        }
        .onDisappear { viewModel.stopChecking() }
        .onChange(of: viewModel.isRemoved) { _, isRemoved in
            // The message cannot appear on top of another sheet.
            guard isRemoved else { return }
            showingEditSheet = false
            showingVersions = false
            showingBuildDetails = false
            showingShareSheet = false
            showingPublicConfirmation = false
        }
        // A notification can open Carrel before it is connected again. The request waits for that.
        .onChange(of: BuildTrigger(request: buildRequest, canReachServer: authManager.canReachServer), initial: true) { _, trigger in
            guard trigger.canReachServer, trigger.request > handledBuildRequest, viewModel.paper.canBuild else { return }
            handledBuildRequest = trigger.request
            Task { await viewModel.build(asksServer: true) }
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
                isFullScreen: $isFullScreen,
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
                if viewModel.paper.canBuild {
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
    }

    /// The status line itself, with an icon that builds the changes
    private var updateButton: some View {
        Button {
            HapticManager.impact(.light)
            Task { await viewModel.build() }
        } label: {
            HStack(spacing: 6) {
                PaperStatusIndicator(paper: viewModel.paper, showsIcon: false)
                Image(systemName: "arrow.clockwise.circle.fill")
                    .font(.title3)
                    .foregroundStyle(GlassTheme.accent)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The touch area is taller than the line, except with large text.
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 0 : -11)
        .accessibilityLabel("Update PDF")
        .accessibilityValue("Changes available")
        .accessibilityHint("Builds the PDF from the latest changes")
        .accessibilityIdentifier("reader_update_button")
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
                    if let authors = viewModel.paper.authors, !authors.isEmpty {
                        Text(authors.joined(separator: ", "))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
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
                } else if viewModel.paper.status == .pending, viewModel.paper.canBuild {
                    updateButton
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

    @State private var title: String
    @State private var authors: String

    init(viewModel: PaperViewModel) {
        self.viewModel = viewModel
        _title = State(initialValue: viewModel.paper.title ?? "")
        _authors = State(initialValue: (viewModel.paper.authors ?? []).joined(separator: ", "))
    }

    private var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var authorNames: [String] {
        authors.components(separatedBy: CharacterSet(charactersIn: ",\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Title") {
                    TextField("Title", text: $title, axis: .vertical)
                }
                Section {
                    TextField("Authors", text: $authors, axis: .vertical)
                        .textInputAutocapitalization(.words)
                        .autocorrectionDisabled()
                } header: {
                    Text("Authors")
                } footer: {
                    Text("Separate names with commas.")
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
                            if await viewModel.updateMetadata(title: trimmedTitle, authors: authorNames) {
                                dismiss()
                            }
                        }
                    }
                    .disabled(viewModel.isLoading || trimmedTitle.isEmpty)
                }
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
