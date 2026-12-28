import SwiftUI
import UniformTypeIdentifiers

/// The paper being read. The request belongs to this paper: another one can be opened on top of it.
struct OpenedPaper: Identifiable {
    let paper: Paper
    /// Raised every time the paper should be built without a tap, for example from a notification
    var buildRequest = 0
    var id: String { paper.id }
}

struct GalleryView: View {
    @Environment(AuthManager.self) private var authManager
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var paperToDelete: Paper?
    @Environment(AppNavigationCoordinator.self) private var appNavigation
    @State private var viewModel = GalleryViewModel()
    @State private var openedPaper: OpenedPaper?
    @State private var openingPaperId: String?
    @State private var openPaperTask: Task<Void, Never>?
    @State private var paperOpenGeneration = 0
    @State private var pendingPaperLookupID: String?
    @State private var pendingPaperLookupTask: Task<Void, Never>?
    @State private var pendingPaperLookupGeneration = 0
    @State private var searchText = ""
    @AppStorage("paper_sort_order") private var sortOrder: PaperSortOrder = .recent
    @State private var isChoosingPDF = false
    @State private var retryRequest = 0
    @State private var paperUpdateTask: Task<Void, Never>?
    private let searchBarTopInset: CGFloat = 8

    private var columns: [GridItem] {
        dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.adaptive(minimum: 160, maximum: 240), spacing: 16)]
    }

    private var isOffline: Bool { !NetworkMonitor.shared.isConnected }

    /// Papers matching the search text, in the chosen order
    private var visiblePapers: [Paper] {
        sortOrder.sorted(viewModel.papers.filter { $0.matches(searchText) })
    }

    private var operationStatus: (icon: String, text: String)? {
        if viewModel.isRefreshingAll, let progress = viewModel.refreshProgress {
            return ("play.fill", "Updating PDFs \(progress.current)/\(progress.total)")
        }
        if viewModel.isSyncing {
            return ("arrow.triangle.2.circlepath", "Checking repositories")
        }
        return nil
    }

    var body: some View {
        galleryContent(viewModel: viewModel)
            .background { GlassBackdrop() }
            .navigationTitle("Papers")
            .searchable(text: $searchText, prompt: "Search titles and authors")
            .safeAreaInset(edge: .top) {
                VStack(spacing: 8) {
                    if !viewModel.papers.isEmpty && (viewModel.subscriptionState.needsRecovery || isOffline) {
                        ConnectionStatusView(state: viewModel.subscriptionState, hasContent: true) { retryRequest += 1 }
                    }
                    if let operationStatus {
                        GalleryOperationChip(icon: operationStatus.icon, text: operationStatus.text)
                            .padding(.horizontal, 16)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                    Color.clear.frame(height: searchBarTopInset)
                }
                .animation(reduceMotion ? nil : GlassTheme.quickMotion, value: operationStatus?.text)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu("Add", systemImage: "plus") {
                        Button("Add PDF…", systemImage: "doc.badge.plus") { isChoosingPDF = true }
                        Button("Add Repository…", systemImage: "folder.badge.plus") { appNavigation.addRepository() }
                    }
                    .accessibilityIdentifier("gallery_add")
                }
                ToolbarItem(placement: .topBarLeading) {
                    Menu("Sort", systemImage: "arrow.up.arrow.down") {
                        Picker("Sort", selection: $sortOrder) {
                            ForEach(PaperSortOrder.allCases) { Text($0.displayName).tag($0) }
                        }
                    }
                    .accessibilityIdentifier("gallery_sort")
                }
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 4) {
                        Button {
                            HapticManager.impact(.light)
                            let accountID = authManager.userID
                            paperUpdateTask = Task {
                                await viewModel.refreshAllPapers(shouldContinue: {
                                    authManager.isAuthenticated && authManager.userID == accountID
                                })
                            }
                        } label: {
                            Group {
                                if viewModel.isRefreshingAll {
                                    ProgressView()
                                        .scaleEffect(0.8)
                                } else {
                                    Image(systemName: "play.fill")
                                }
                            }
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                        }
                        .disabled(viewModel.isRefreshingAll)
                        .help("Update PDFs with changes available")
                        .accessibilityLabel("Update PDFs")
                        .accessibilityHint("Update papers with changes available")
                        .accessibilityIdentifier("gallery_run_papers")

                        Button {
                            HapticManager.impact(.light)
                            Task {
                                await viewModel.checkAllRepositories()
                            }
                        } label: {
                            Group {
                                if viewModel.isSyncing {
                                    ProgressView()
                                        .scaleEffect(0.8)
                                } else {
                                    Image(systemName: "arrow.triangle.2.circlepath")
                                }
                            }
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                        }
                        .disabled(viewModel.isSyncing)
                        .help("Check repositories for updates")
                        .accessibilityLabel("Check repositories")
                        .accessibilityHint("Check all repositories for updates")
                        .accessibilityIdentifier("gallery_refresh_repositories")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                }
            }
            .task(id: "\(authManager.userID ?? "")-\(retryRequest)") {
                viewModel.onSessionEnded = { _ = await authManager.refreshTokenSilently() }
                await viewModel.loadCachedLibrary(userID: authManager.userID)
                await viewModel.runSubscription()
            }
            .onDisappear {
                viewModel.stopChecking()
                cancelPaperOpening()
                if !authManager.isAuthenticated { paperUpdateTask?.cancel() }
            }
            .onChange(of: authManager.userID) { _, _ in
                cancelPaperOpening()
                openedPaper = nil
                paperUpdateTask?.cancel()
            }
            .confirmationDialog("Delete paper?", isPresented: Binding(
                get: { paperToDelete != nil }, set: { if !$0 { paperToDelete = nil } }
            ), presenting: paperToDelete) { paper in
                Button("Delete Paper", role: .destructive) {
                    Task { await viewModel.deletePaper(paper) }
                }
            } message: { paper in
                Text("Remove \(paper.title ?? "this paper") from Carrel? Your original repository file is kept. This cannot be undone.")
            }
            .paperReaderPresentation(item: $openedPaper, onDismiss: {
                viewModel.refreshCacheState()
            }) { opened in
                NavigationStack {
                    PaperDetailView(paper: opened.paper, buildRequest: opened.buildRequest)
                }
            }
            .overlay(alignment: .top) {
                ToastContainer(message: $viewModel.toastMessage)
                    .padding(.top, 8)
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
            .fileImporter(isPresented: $isChoosingPDF, allowedContentTypes: [.pdf]) { result in
                switch result {
                case .success(let url): Task { await appNavigation.importPDF(from: url) }
                case .failure(let error): appNavigation.importError = error.localizedDescription
                }
            }
            .onChange(of: appNavigation.importedPDF?.id) { _, importID in
                // The form to add the PDF cannot appear on top of an open paper.
                if importID != nil { openedPaper = nil }
            }
            .onAppear {
                handlePendingPaperNavigation()
            }
            .onChange(of: appNavigation.pendingPaperID) { _, pendingID in
                if pendingPaperLookupID != pendingID { cancelPendingPaperLookup() }
                handlePendingPaperNavigation()
            }
            .onChange(of: viewModel.papers) { _, _ in
                handlePendingPaperNavigation()
            }
            .onChange(of: viewModel.isLoading) { _, isLoading in
                guard !isLoading else { return }
                handlePendingPaperNavigation()
            }
            .onChange(of: openingPaperId) { _, openingID in
                if openingID == nil { handlePendingPaperNavigation() }
            }
    }

    @ViewBuilder
    private func galleryContent(viewModel: GalleryViewModel) -> some View {
        if viewModel.isLoading && viewModel.papers.isEmpty {
            loadingSkeleton
        } else if viewModel.papers.isEmpty && viewModel.subscriptionState.needsRecovery {
            ConnectionStatusView(state: viewModel.subscriptionState) { retryRequest += 1 }
        } else if viewModel.papers.isEmpty {
            emptyState
        } else if visiblePapers.isEmpty && !searchText.isEmpty {
            ContentUnavailableView.search(text: searchText)
        } else {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 16) {
                    ForEach(visiblePapers) { paper in
                        let isDeletingPaper = viewModel.deletingPaperIds.contains(paper.id)
                        let isOpening = openingPaperId == paper.id

                        Button { openPaper(paper) } label: {
                        PaperCard(
                            paper: paper,
                            isSyncing: viewModel.isPaperBuilding(paper),
                            isOffline: isOffline || authManager.isUsingCachedSession,
                            isCached: viewModel.isPaperCached(paper.id),
                            isPreviousVersionCached: viewModel.isPreviousVersionCached(paper.id),
                            isKeptOffline: viewModel.keptOfflinePaperIDs.contains(paper.id)
                        )
                        .scaleEffect(isOpening ? 0.97 : 1.0)
                        .opacity(isOpening ? 0.68 : 1.0)
                        .animation(reduceMotion ? nil : GlassTheme.quickMotion, value: openingPaperId)
                        .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("gallery_paper_card_\(paper.id)")
                        .accessibilityAddTraits(.isButton)
                        .contextMenu {
                            if paper.canBuild {
                                Button {
                                    Task {
                                        await viewModel.buildPaper(paper)
                                    }
                                } label: {
                                    Label("Update PDF", systemImage: "arrow.clockwise")
                                }
                                .disabled(viewModel.isPaperBuilding(paper))

                                Button {
                                    Task {
                                        await viewModel.buildPaper(paper, force: true)
                                    }
                                } label: {
                                    Label("Rebuild PDF", systemImage: "hammer")
                                }
                                .disabled(viewModel.isPaperBuilding(paper))
                            }

                            if viewModel.keptOfflinePaperIDs.contains(paper.id) {
                                Button("Stop Keeping Offline", systemImage: "arrow.down.circle.fill") {
                                    Task { await viewModel.setKeptOffline(paper, false) }
                                }
                            } else {
                                Button("Keep Offline", systemImage: "arrow.down.circle") {
                                    Task { await viewModel.setKeptOffline(paper, true) }
                                }
                                .disabled(paper.pdfUrl == nil || viewModel.savingOfflinePaperIDs.contains(paper.id))
                            }

                            Divider()

                            Button(role: .destructive) {
                                paperToDelete = paper
                            } label: {
                                if isDeletingPaper {
                                    Label("Deleting...", systemImage: "hourglass")
                                } else {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                            .disabled(isDeletingPaper)
                        }
                    }
                }
                .padding(16)
            }
            .refreshable {
                await viewModel.checkAllRepositories()
            }
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Papers", systemImage: "doc.text")
        } description: {
            Text("Add a repository to follow its papers, or add a PDF.")
        } actions: {
            Button("Add Repository") { appNavigation.addRepository() }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(GlassTheme.onAccent)
            Button("Add PDF") { isChoosingPDF = true }
                .frame(minHeight: 44)
        }
    }

    private var loadingSkeleton: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(0..<6, id: \.self) { _ in
                    PaperCardSkeleton()
                }
            }
            .padding(16)
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading papers")
    }

    @discardableResult
    private func openPaper(_ paper: Paper, buildOnOpen: Bool = false) -> Bool {
        guard openingPaperId == nil, authManager.isAuthenticated,
              let accountID = authManager.userID, appNavigation.selectedTab == .papers else { return false }
        paperOpenGeneration += 1
        let generation = paperOpenGeneration

        HapticManager.impact(.light)
        withAnimation(reduceMotion ? nil : GlassTheme.quickMotion) {
            openingPaperId = paper.id
        }

        openPaperTask = Task { @MainActor in
            defer {
                if paperOpenGeneration == generation {
                    openingPaperId = nil
                    openPaperTask = nil
                }
            }
            do { try await Task.sleep(for: .milliseconds(130)) } catch { return }
            guard !Task.isCancelled, paperOpenGeneration == generation,
                  authManager.isAuthenticated, authManager.userID == accountID,
                  appNavigation.selectedTab == .papers else { return }
            openedPaper = OpenedPaper(paper: paper, buildRequest: buildOnOpen ? 1 : 0)
            withAnimation(reduceMotion ? nil : GlassTheme.quickMotion) {
                openingPaperId = nil
            }
        }
        return true
    }

    private func handlePendingPaperNavigation() {
        guard appNavigation.selectedTab == .papers, authManager.isAuthenticated,
              let accountID = authManager.userID else { return }
        guard let pendingPaperID = appNavigation.pendingPaperID else {
            cancelPendingPaperLookup()
            return
        }

        if openedPaper?.id == pendingPaperID {
            if appNavigation.pendingPaperBuildOnOpen { openedPaper?.buildRequest += 1 }
            appNavigation.consumePendingPaper(id: pendingPaperID)
            return
        }

        if let paper = viewModel.papers.first(where: { $0.id == pendingPaperID }) {
            cancelPendingPaperLookup()
            if openPaper(paper, buildOnOpen: appNavigation.pendingPaperBuildOnOpen) {
                appNavigation.consumePendingPaper(id: pendingPaperID)
            }
            return
        }

        guard !viewModel.isLoading, pendingPaperLookupID != pendingPaperID else { return }
        cancelPendingPaperLookup()
        pendingPaperLookupID = pendingPaperID
        let generation = pendingPaperLookupGeneration

        pendingPaperLookupTask = Task { @MainActor in
            defer {
                if pendingPaperLookupGeneration == generation {
                    pendingPaperLookupID = nil
                    pendingPaperLookupTask = nil
                }
            }

            do {
                var paper = try await ConvexService.shared.getPaper(id: pendingPaperID)
                var isDeleted = false
                if paper == nil {
                    // Nothing is returned for a deleted paper, but also for an ended session.
                    isDeleted = try await ConvexService.shared.hasValidSession()
                    if !isDeleted, await authManager.refreshTokenSilently() {
                        paper = try await ConvexService.shared.getPaper(id: pendingPaperID)
                        isDeleted = paper == nil
                    }
                }
                guard !Task.isCancelled, pendingPaperLookupGeneration == generation,
                      authManager.isAuthenticated, authManager.userID == accountID,
                      appNavigation.selectedTab == .papers,
                      appNavigation.pendingPaperID == pendingPaperID else { return }
                guard let paper else {
                    appNavigation.consumePendingPaper(id: pendingPaperID)
                    if isDeleted {
                        viewModel.toastMessage = ToastMessage(text: "This paper is no longer in your library", type: .info)
                    }
                    return
                }
                if openPaper(paper, buildOnOpen: appNavigation.pendingPaperBuildOnOpen) {
                    appNavigation.consumePendingPaper(id: pendingPaperID)
                }
            } catch {
                guard !Task.isCancelled, pendingPaperLookupGeneration == generation,
                      authManager.isAuthenticated, authManager.userID == accountID,
                      appNavigation.selectedTab == .papers,
                      appNavigation.pendingPaperID == pendingPaperID else { return }
                appNavigation.consumePendingPaper(id: pendingPaperID)
                viewModel.toastMessage = ToastMessage(
                    text: NetworkMonitor.shared.isConnected
                        ? "Couldn’t open this paper. Please try again from your library or the notification."
                        : "Connect to the internet to open this paper.",
                    type: .error
                )
                #if DEBUG
                print("GalleryView: Failed to resolve notification paper \(pendingPaperID): \(error)")
                #endif
            }
        }
    }

    private func cancelPendingPaperLookup() {
        pendingPaperLookupGeneration += 1
        pendingPaperLookupTask?.cancel()
        pendingPaperLookupTask = nil
        pendingPaperLookupID = nil
    }

    private func cancelPaperOpening() {
        paperOpenGeneration += 1
        openPaperTask?.cancel()
        openPaperTask = nil
        openingPaperId = nil
        cancelPendingPaperLookup()
    }
}

private struct GalleryOperationChip: View {
    let icon: String
    let text: String

    var body: some View {
        let shape = Capsule()

        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
            Text(text)
                .font(.caption.weight(.medium))
                .monospacedDigit()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .glassEffect(.regular.tint(GlassTheme.overlayTint), in: shape)
        .overlay {
            shape
                .strokeBorder(GlassTheme.overlayStroke.opacity(0.8), lineWidth: 0.8)
        }
        .foregroundStyle(.secondary)
    }
}

private struct PaperCardSkeleton: View {
    @State private var pulse = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(.quaternary.opacity(0.8))
                .frame(height: 200)
                .clipShape(
                    UnevenRoundedRectangle(
                        topLeadingRadius: GlassTheme.cardCornerRadius,
                        topTrailingRadius: GlassTheme.cardCornerRadius
                    )
                )

            VStack(alignment: .leading, spacing: 8) {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(.quaternary)
                    .frame(height: 14)
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(.quaternary.opacity(0.8))
                    .frame(width: 96, height: 10)
            }
            .padding(12)
        }
        .opacity(pulse ? 0.55 : 0.85)
        .modifier(GlassCardSurface())
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.9).repeatForever(autoreverses: true), value: pulse)
        .task {
            pulse = !reduceMotion
        }
        .accessibilityHidden(true)
    }
}

#Preview {
    NavigationStack {
        GalleryView()
    }
}
