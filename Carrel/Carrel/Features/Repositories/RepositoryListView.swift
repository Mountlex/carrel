import SwiftUI

struct RepositoryListView: View {
    @State private var viewModel = RepositoryViewModel()
    @State private var repositoryToDelete: Repository?
    @State private var selectedRepository: Repository?
    @State private var repositoryForSettings: Repository?
    /// A repository that was just added and opens as soon as the list contains it
    @State private var addedRepositoryID: String?
    @Environment(AppNavigationCoordinator.self) private var appNavigation
    @State private var retryRequest = 0
    @State private var preferencesReloadRequest = 0
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        repositoryListContent(viewModel: viewModel)
            .background { GlassBackdrop() }
            .navigationTitle("Repositories")
            .navigationDestination(item: $selectedRepository) { repository in
                AddPaperFromRepoView(repository: repository)
            }
            .sheet(item: $repositoryForSettings) { repository in
                RepositorySettingsView(
                    repository: repository,
                    viewModel: viewModel,
                    backgroundRefreshDefault: viewModel.backgroundRefreshDefault,
                    isBackgroundRefreshAllowed: viewModel.isBackgroundRefreshAllowed
                )
                .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large])
                .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: Binding(
                get: { appNavigation.isAddingRepository }, set: { appNavigation.isAddingRepository = $0 }
            )) {
                let isListKnown = viewModel.subscriptionState == .live || !viewModel.repositories.isEmpty
                AddRepositorySheet(existing: isListKnown ? viewModel.repositories : nil) { repositoryID in
                    appNavigation.isAddingRepository = false
                    addedRepositoryID = repositoryID
                    openAddedRepository()
                }
            }
            .onChange(of: viewModel.repositories) { _, _ in openAddedRepository() }
            .task(id: preferencesReloadRequest) {
                await viewModel.loadPreferences()
            }
            .onReceive(NotificationCenter.default.publisher(for: .accountPreferencesChanged)) { _ in
                preferencesReloadRequest += 1
            }
            .onChange(of: viewModel.subscriptionState) { _, state in
                if state == .live && !viewModel.hasLoadedPreferences { preferencesReloadRequest += 1 }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if !viewModel.repositories.isEmpty
                    && (viewModel.subscriptionState.needsRecovery || !NetworkMonitor.shared.isConnected) {
                    ConnectionStatusView(state: viewModel.subscriptionState, hasContent: true, retry: retry)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Add Repository", systemImage: "plus") { appNavigation.addRepository() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task {
                            await viewModel.checkAllRepositories()
                        }
                    } label: {
                        if viewModel.isCheckingAll {
                            ProgressView()
                                .scaleEffect(0.8)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                    }
                    .disabled(viewModel.isCheckingAll)
                    .help("Check all repositories for updates")
                    .accessibilityLabel("Check repositories")
                    .accessibilityHint("Check all repositories for updates")
                }
            }
            .task(id: retryRequest) { await viewModel.runSubscription() }
            .confirmationDialog(
                "Delete Repository?",
                isPresented: .init(
                    get: { repositoryToDelete != nil },
                    set: { if !$0 { repositoryToDelete = nil } }
                ),
                presenting: repositoryToDelete
            ) { repo in
                Button("Delete", role: .destructive) {
                    Task {
                        await viewModel.deleteRepository(repo)
                    }
                }
                Button("Cancel", role: .cancel) {
                    repositoryToDelete = nil
                }
            } message: { repo in
                Text("This will also delete all \(repo.paperCount) tracked papers from \"\(repo.name)\". This action cannot be undone.")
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
    }

    @ViewBuilder
    private func repositoryListContent(viewModel: RepositoryViewModel) -> some View {
        if viewModel.repositories.isEmpty && viewModel.isLoading {
            ProgressView("Loading repositories…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if viewModel.repositories.isEmpty && viewModel.subscriptionState.needsRecovery {
            ConnectionStatusView(state: viewModel.subscriptionState, retry: retry)
        } else if viewModel.repositories.isEmpty {
            emptyState
        } else {
            VStack(spacing: 8) {
                if viewModel.hasLoadedPreferences && !viewModel.isBackgroundRefreshAllowed {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "clock.badge.xmark")
                            .foregroundStyle(.orange)
                        Text("Background refresh is paused in Settings.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                }

                List {
                    ForEach(viewModel.repositories) { repository in
                        let isRepoEnabled = repository.backgroundRefreshEnabled == true
                            || (repository.backgroundRefreshEnabled == nil && viewModel.backgroundRefreshDefault)
                        let isBackgroundRefreshActive = viewModel.hasLoadedPreferences && viewModel.isBackgroundRefreshAllowed && isRepoEnabled
                        RepositoryCard(
                            repository: repository,
                            isRefreshing: viewModel.refreshingRepoId == repository.id,
                            showsBackgroundRefreshBadge: isBackgroundRefreshActive,
                            onOpenSettings: {
                                let latest = viewModel.repositories.first(where: { $0.id == repository.id })
                                    ?? repository
                                repositoryForSettings = latest
                            },
                            onOpen: {
                                selectedRepository = viewModel.repositories.first(where: { $0.id == repository.id })
                                    ?? repository
                            }
                        )
                        .padding(.horizontal, 16)
                        .accessibilityIdentifier("repository_card_\(repository.id)")
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                        .swipeActions(edge: .leading, allowsFullSwipe: false) {
                            Button {
                                Task {
                                    await viewModel.refreshRepository(repository)
                                }
                            } label: {
                                Label("Check for Updates", systemImage: "arrow.clockwise")
                            }
                            .tint(GlassTheme.warning)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                repositoryToDelete = repository
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .tint(GlassTheme.error)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .refreshable {
                    await viewModel.checkAllRepositories()
                }
            }
        }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Repositories", systemImage: "folder")
        } description: {
            Text("Add a GitHub, GitLab, or Overleaf project to start tracking papers.")
        } actions: {
            Button("Add Repository") { appNavigation.addRepository() }
                .buttonStyle(.borderedProminent)
                .foregroundStyle(GlassTheme.onAccent)
        }
    }

    private func openAddedRepository() {
        guard let repository = viewModel.repositories.first(where: { $0.id == addedRepositoryID }) else { return }
        addedRepositoryID = nil
        selectedRepository = repository
    }

    private func retry() {
        retryRequest += 1
        preferencesReloadRequest += 1
    }
}

#Preview {
    NavigationStack {
        RepositoryListView()
    }
    .environment(AppNavigationCoordinator.shared)
}

private struct RepositorySettingsView: View {
    let repository: Repository
    let viewModel: RepositoryViewModel
    let backgroundRefreshDefault: Bool
    let isBackgroundRefreshAllowed: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var backgroundRefreshSelection: RepoBackgroundRefreshSelection
    @State private var isUpdatingBackground = false
    @State private var isAutoBuildEnabled: Bool
    @State private var isUpdatingAutoBuild = false

    init(
        repository: Repository,
        viewModel: RepositoryViewModel,
        backgroundRefreshDefault: Bool,
        isBackgroundRefreshAllowed: Bool
    ) {
        self.repository = repository
        self.viewModel = viewModel
        self.backgroundRefreshDefault = backgroundRefreshDefault
        self.isBackgroundRefreshAllowed = isBackgroundRefreshAllowed
        self._backgroundRefreshSelection = State(
            initialValue: RepoBackgroundRefreshSelection.from(mode: repository.backgroundRefreshEnabled)
        )
        self._isAutoBuildEnabled = State(initialValue: repository.autoBuildEnabled)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                GlassBackdrop()
                ScrollView {
                    VStack(spacing: 20) {
                        if repository.syncStatus == .error {
                            GlassSection(title: "Last Check Failed") {
                                Label(
                                    repository.lastSyncError ?? "The repository could not be checked. Try again later.",
                                    systemImage: "exclamationmark.triangle"
                                )
                                .font(.subheadline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }

                        GlassSection(title: "Background Refresh") {
                            VStack(alignment: .leading, spacing: 12) {
                                Picker("Background refresh", selection: Binding(
                                    get: { backgroundRefreshSelection },
                                    set: { newValue in
                                        updateBackgroundRefresh(newValue)
                                    }
                                )) {
                                    ForEach(RepoBackgroundRefreshSelection.allCases) { option in
                                        Text(option.displayName)
                                            .tag(option)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .disabled(isUpdatingBackground)

                                Text("Default uses your global setting: \(backgroundRefreshDefault ? "On" : "Off").")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)

                                Text("Checks this repository for updates about every 15 minutes while background refresh is allowed.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)

                                if !isBackgroundRefreshAllowed {
                                    Text("Background refresh is paused globally, so this repo will not refresh until it's allowed.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }

                        GlassSection(title: "Automatic Builds") {
                            VStack(alignment: .leading, spacing: 12) {
                                Toggle("Build new PDFs automatically", isOn: Binding(
                                    get: { isAutoBuildEnabled },
                                    set: { updateAutoBuild($0) }
                                ))
                                .disabled(isUpdatingAutoBuild)
                                .accessibilityIdentifier("repository_auto_build")

                                Text("When a check finds changes, Carrel builds the PDF and notifies you once it is ready. Otherwise, the PDF is built when you open the notification or update the paper.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
                    .padding(.bottom, 20)
                }
            }
            .navigationTitle(repository.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
        }
    }

    private func updateAutoBuild(_ enabled: Bool) {
        guard !isUpdatingAutoBuild, enabled != isAutoBuildEnabled else { return }
        isAutoBuildEnabled = enabled
        isUpdatingAutoBuild = true
        Task {
            if await !viewModel.setAutoBuild(repositoryId: repository.id, enabled: enabled) {
                isAutoBuildEnabled = !enabled
            }
            isUpdatingAutoBuild = false
        }
    }

    private func updateBackgroundRefresh(_ newValue: RepoBackgroundRefreshSelection) {
        guard !isUpdatingBackground else { return }
        guard newValue != backgroundRefreshSelection else { return }
        let previous = backgroundRefreshSelection
        let requestedSelection = newValue
        backgroundRefreshSelection = newValue
        isUpdatingBackground = true

        let requestedMode: Bool?
        switch requestedSelection {
        case .inherit:
            requestedMode = nil
        case .off:
            requestedMode = false
        case .on:
            requestedMode = true
        }
        Task { @MainActor [requestedMode] in
            let success = await viewModel.setBackgroundRefresh(repositoryId: repository.id, enabled: requestedMode)
            if !success {
                backgroundRefreshSelection = previous
            }
            isUpdatingBackground = false
        }
    }
}

private enum RepoBackgroundRefreshSelection: String, CaseIterable, Identifiable {
    case inherit
    case off
    case on

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .inherit:
            return "Default"
        case .off:
            return "Off"
        case .on:
            return "On"
        }
    }

    static func from(mode: Bool?) -> RepoBackgroundRefreshSelection {
        guard let mode else { return .inherit }
        return mode ? .on : .off
    }
}
