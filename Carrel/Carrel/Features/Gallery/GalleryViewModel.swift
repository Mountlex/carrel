import Combine
import Foundation
import SwiftUI

@Observable
@MainActor
final class GalleryViewModel: SubscribableViewModel {
    typealias SubscriptionData = [Paper]

    private(set) var papers: [Paper] = []
    var subscriptionState: SubscriptionState = .loading
    var subscriptionGeneration = 0
    var isLoading: Bool { subscriptionState == .loading }
    var error: String?
    private let buildCoordinator: PaperBuildCoordinator
    private let hasValidSession: @MainActor () async throws -> Bool
    /// Called when the server no longer accepts this session.
    var onSessionEnded: @MainActor () async -> Void = {}

    init(
        buildCoordinator: PaperBuildCoordinator = .shared,
        hasValidSession: @escaping @MainActor () async throws -> Bool = { try await ConvexService.shared.hasValidSession() }
    ) {
        self.buildCoordinator = buildCoordinator
        self.hasValidSession = hasValidSession
        #if DEBUG
        print("GalleryViewModel: init called")
        #endif
    }

    /// Whether a "Check All Repositories" sync is in progress
    private(set) var isSyncing = false

    /// Whether a "Refresh All Papers" operation is in progress
    private(set) var isRefreshingAll = false

    /// Progress of the "Refresh All" operation (current, total)
    private(set) var refreshProgress: (current: Int, total: Int)?

    /// Current toast message to display
    var toastMessage: ToastMessage?
    private(set) var deletingPaperIds: Set<String> = []
    private(set) var cachedPaperIDs: Set<String> = []
    private(set) var previousVersionPaperIDs: Set<String> = []
    private(set) var keptOfflinePaperIDs: Set<String> = []
    /// Papers being downloaded because the user just chose to keep them offline
    private(set) var savingOfflinePaperIDs: Set<String> = []
    private var offlineUpdateTask: Task<Void, Never>?
    private var needsOfflineUpdate = false
    private var emptyLibraryCheck: Task<Void, Never>?
    private var cacheRefreshTask: Task<Void, Never>?
    private var cacheRefreshGeneration = 0
    private var accountID: String?

    func loadCachedLibrary(userID: String?) async {
        if accountID != userID {
            cacheRefreshGeneration += 1
            cacheRefreshTask?.cancel()
            emptyLibraryCheck?.cancel()
            offlineUpdateTask?.cancel()
            offlineUpdateTask = nil
            papers = []
            cachedPaperIDs = []
            previousVersionPaperIDs = []
            keptOfflinePaperIDs = []
            accountID = userID
        }
        guard let userID else { return }
        accountID = userID
        let cached = await LibraryStore.shared.activate(accountID: userID)
        guard !Task.isCancelled, accountID == userID else { return }
        // Migrate existing downloads before live metadata can replace their URLs.
        for paper in cached {
            guard !Task.isCancelled, accountID == userID else { return }
            guard let value = paper.pdfUrl, let url = URL(string: value) else { continue }
            await PDFCache.shared.rememberDownload(
                for: PDFDownloadIdentity(accountID: userID, paperID: paper.id),
                url: url, revision: paper.updatedAt, onlyIfMissing: true
            )
        }
        guard !Task.isCancelled, accountID == userID else { return }
        if papers.isEmpty { papers = cached }
        refreshCachedPaperIDs(for: papers)
    }

    func refreshCacheState() {
        refreshCachedPaperIDs(for: papers)
    }

    private func persistLibrary() {
        guard let accountID else { return }
        let snapshot = papers
        Task { try? await LibraryStore.shared.save(snapshot, accountID: accountID) }
    }

    // MARK: - SubscribableViewModel

    func createSubscriptionPublisher() -> AnyPublisher<[Paper], Error> {
        #if DEBUG
        print("GalleryViewModel: Starting papers subscription...")
        print("GalleryViewModel: ConvexService isAuthenticated = \(ConvexService.shared.isAuthenticated)")
        #endif
        return ConvexService.shared.subscribeToPapers()
    }

    func handleSubscriptionData(_ data: [Paper]) {
        #if DEBUG
        print("GalleryViewModel: Received \(data.count) papers")
        #endif
        emptyLibraryCheck?.cancel()
        guard data.isEmpty, !papers.isEmpty else {
            showLibrary(data)
            return
        }
        // An ended session also produces an empty list. Never replace saved papers
        // until the server confirms that the account really has none left.
        emptyLibraryCheck = Task {
            await whenSessionIsKnown(check: hasValidSession) { isValid in
                if isValid { showLibrary([]) } else { await onSessionEnded() }
            }
        }
    }

    /// The gallery is no longer on screen. The check starts again with the next subscription.
    func stopChecking() {
        emptyLibraryCheck?.cancel()
    }

    private func showLibrary(_ data: [Paper]) {
        papers = data
        persistLibrary()
        refreshCachedPaperIDs(for: data)
        updateKeptOfflinePapers()
    }

    // MARK: - Check All Repositories

    /// Check all repositories for updates (equivalent to web app's "Check All")
    func checkAllRepositories() async {
        guard !isSyncing else { return }

        isSyncing = true
        defer { isSyncing = false }

        do {
            toastMessage = try await ConvexService.shared.checkAllRepositories().toast
        } catch {
            toastMessage = ToastMessage(text: error.serverMessage ?? "Couldn’t check repositories", type: .error)
        }
    }

    // MARK: - Refresh All Papers

    /// Refresh all papers that need sync (equivalent to web app's "Refresh All")
    func refreshAllPapers(shouldContinue: @MainActor () -> Bool = { true }) async {
        guard !isRefreshingAll, !Task.isCancelled, shouldContinue() else { return }
        let outdated = papers.filter { $0.isUpToDate == false && $0.canBuild }

        guard !outdated.isEmpty else {
            toastMessage = ToastMessage(text: "All papers up to date", type: .info)
            return
        }

        isRefreshingAll = true
        refreshProgress = (0, outdated.count)
        defer {
            isRefreshingAll = false
            refreshProgress = nil
        }
        var summary = PaperBuildSummary()

        for (index, paper) in outdated.enumerated() {
            guard !Task.isCancelled, shouldContinue() else { return }
            do {
                let latest = papers.first(where: { $0.id == paper.id }) ?? paper
                let outcome = try await buildCoordinator.build(
                    paperID: paper.id,
                    isAlreadyBuilding: latest.buildStatus == "building"
                )
                summary.record(outcome)
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                summary.record(.failed(message: error.userMessage))
            }
            guard !Task.isCancelled, shouldContinue() else { return }
            refreshProgress = (index + 1, outdated.count)
        }

        guard !Task.isCancelled, shouldContinue() else { return }
        toastMessage = ToastMessage(
            text: summary.message,
            type: summary.hasFailures ? .error : (summary.updated > 0 ? .success : .info)
        )
    }

    // MARK: - Paper Operations

    func buildPaper(_ paper: Paper, force: Bool = false) async {
        do {
            let latest = papers.first(where: { $0.id == paper.id }) ?? paper
            let outcome = try await buildCoordinator.build(
                paperID: paper.id,
                force: force,
                isAlreadyBuilding: latest.buildStatus == "building"
            )
            if let message = outcome.failureMessage {
                error = message
            } else if let message = outcome.notice {
                toastMessage = ToastMessage(text: message, type: outcome == .updated ? .success : .info)
            }
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            self.error = error.userMessage
        }
    }

    /// The paper as the library has it now
    func paper(id: String) -> Paper? {
        papers.first { $0.id == id }
    }

    func menuOptions(for paper: Paper) -> PaperMenuOptions {
        PaperMenuOptions(
            canBuild: paper.canBuild,
            isBuilding: isPaperBuilding(paper),
            isKeptOffline: keptOfflinePaperIDs.contains(paper.id),
            canKeepOffline: paper.pdfUrl != nil && !savingOfflinePaperIDs.contains(paper.id),
            isDeleting: deletingPaperIds.contains(paper.id)
        )
    }

    func isPaperBuilding(_ paper: Paper) -> Bool {
        paper.buildStatus == "building" || buildCoordinator.isBuilding(paperID: paper.id)
    }

    func deletePaper(_ paper: Paper) async {
        guard !deletingPaperIds.contains(paper.id) else { return }
        deletingPaperIds.insert(paper.id)
        defer { deletingPaperIds.remove(paper.id) }

        do {
            try await ConvexService.shared.deletePaper(id: paper.id)
            papers.removeAll { $0.id == paper.id }
            if let accountID {
                await PDFCache.shared.removeDownloads(
                    for: PDFDownloadIdentity(accountID: accountID, paperID: paper.id),
                    currentURL: paper.pdfUrl.flatMap { URL(string: $0) }
                )
            }
            persistLibrary()
            cachedPaperIDs.remove(paper.id)
            previousVersionPaperIDs.remove(paper.id)
            keptOfflinePaperIDs.remove(paper.id)
            toastMessage = ToastMessage(text: "Paper deleted", type: .success)
        } catch {
            self.error = "Couldn’t delete this paper. \(error.userMessage)"
        }
    }

    func isPaperCached(_ paperId: String) -> Bool {
        cachedPaperIDs.contains(paperId)
    }

    func isPreviousVersionCached(_ paperID: String) -> Bool {
        previousVersionPaperIDs.contains(paperID)
    }

    // MARK: - Keep Offline

    func setKeptOffline(_ paper: Paper, _ keep: Bool) async {
        guard let accountID, !savingOfflinePaperIDs.contains(paper.id) else { return }
        let identity = PDFDownloadIdentity(accountID: accountID, paperID: paper.id)
        savingOfflinePaperIDs.insert(paper.id)
        defer { savingOfflinePaperIDs.remove(paper.id) }
        toastMessage = await PaperOfflineStorage.setKept(keep, paper: paper, identity: identity)
        guard self.accountID == accountID else { return }
        refreshCacheState()
    }

    /// Papers kept offline follow new builds, except in Low Data Mode.
    private func updateKeptOfflinePapers() {
        guard let accountID, NetworkMonitor.shared.isConnected, !NetworkMonitor.shared.isConstrained else { return }
        // Build progress changes the library often. Let a running download finish, then look again.
        needsOfflineUpdate = true
        guard offlineUpdateTask == nil else { return }
        offlineUpdateTask = Task {
            while needsOfflineUpdate, !Task.isCancelled, self.accountID == accountID {
                needsOfflineUpdate = false
                var hasNewPDF = false
                for paper in papers {
                    guard !Task.isCancelled else { return }
                    guard let url = paper.pdfUrl.flatMap({ URL(string: $0) }) else { continue }
                    let identity = PDFDownloadIdentity(accountID: accountID, paperID: paper.id)
                    // A failed update keeps the previous PDF and is retried with the next library change.
                    if (try? await PDFCache.shared.updateKeptOffline(identity, url: url, revision: paper.updatedAt)) == true {
                        hasNewPDF = true
                    }
                }
                if hasNewPDF, !Task.isCancelled { refreshCacheState() }
            }
            if self.accountID == accountID { offlineUpdateTask = nil }
        }
    }

    private func refreshCachedPaperIDs(for papers: [Paper]) {
        cacheRefreshGeneration += 1
        let generation = cacheRefreshGeneration
        let downloadAccountID = accountID
        cacheRefreshTask?.cancel()

        cacheRefreshTask = Task { [weak self] in
            var nextCachedIDs = Set<String>()
            var previousVersionIDs = Set<String>()
            var keptOfflineIDs = Set<String>()

            for paper in papers {
                guard !Task.isCancelled else { return }
                if let downloadAccountID,
                   await PDFCache.shared.isKeptOffline(PDFDownloadIdentity(accountID: downloadAccountID, paperID: paper.id)) {
                    keptOfflineIDs.insert(paper.id)
                }
                guard let pdfUrlString = paper.pdfUrl, let pdfUrl = URL(string: pdfUrlString) else { continue }
                if await PDFCache.shared.isCached(url: pdfUrl) {
                    nextCachedIDs.insert(paper.id)
                } else if let downloadAccountID,
                          await PDFCache.shared.hasDownloadedVersion(for: PDFDownloadIdentity(accountID: downloadAccountID, paperID: paper.id)) {
                    previousVersionIDs.insert(paper.id)
                }
            }

            guard !Task.isCancelled else { return }
            guard let self else { return }
            guard generation == self.cacheRefreshGeneration else { return }
            self.cachedPaperIDs = nextCachedIDs
            self.previousVersionPaperIDs = previousVersionIDs
            self.keptOfflinePaperIDs = keptOfflineIDs
        }
    }

    func clearError() {
        error = nil
    }
}
