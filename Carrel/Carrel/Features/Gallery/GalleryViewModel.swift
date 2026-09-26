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

    init(buildCoordinator: PaperBuildCoordinator = .shared) {
        self.buildCoordinator = buildCoordinator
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
    private var cacheRefreshTask: Task<Void, Never>?
    private var cacheRefreshGeneration = 0
    private var accountID: String?

    func loadCachedLibrary(userID: String?) async {
        if accountID != userID {
            cacheRefreshGeneration += 1
            cacheRefreshTask?.cancel()
            papers = []
            cachedPaperIDs = []
            previousVersionPaperIDs = []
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
            .mapError { $0 as Error }
            .eraseToAnyPublisher()
    }

    func handleSubscriptionData(_ data: [Paper]) {
        #if DEBUG
        print("GalleryViewModel: Received \(data.count) papers")
        #endif
        papers = data
        persistLibrary()
        refreshCachedPaperIDs(for: data)
    }

    // MARK: - Check All Repositories

    /// Check all repositories for updates (equivalent to web app's "Check All")
    func checkAllRepositories() async {
        guard !isSyncing else { return }

        isSyncing = true
        defer { isSyncing = false }

        do {
            let result = try await ConvexService.shared.checkAllRepositories()

            if result.failed > 0 {
                toastMessage = ToastMessage(text: "\(result.failed) repos failed", type: .error)
            } else if result.checked == 0 {
                toastMessage = ToastMessage(text: "All repos recently checked", type: .info)
            } else if result.updated > 0 {
                toastMessage = ToastMessage(text: "\(result.updated) repos updated", type: .success)
            } else {
                toastMessage = ToastMessage(text: "All repos up to date", type: .info)
            }
        } catch {
            toastMessage = ToastMessage(text: "Failed to check repos", type: .error)
        }
    }

    // MARK: - Refresh All Papers

    /// Refresh all papers that need sync (equivalent to web app's "Refresh All")
    func refreshAllPapers(shouldContinue: @MainActor () -> Bool = { true }) async {
        guard !isRefreshingAll, !Task.isCancelled, shouldContinue() else { return }
        let outdated = papers.filter { $0.isUpToDate == false }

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
                summary.record(.failed(message: error.localizedDescription))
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
            self.error = error.localizedDescription
        }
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
                await PDFCache.shared.forgetDownload(for: PDFDownloadIdentity(accountID: accountID, paperID: paper.id))
            }
            persistLibrary()
            cachedPaperIDs.remove(paper.id)
            previousVersionPaperIDs.remove(paper.id)
            toastMessage = ToastMessage(text: "Paper deleted", type: .success)
        } catch {
            self.error = error.localizedDescription
            toastMessage = ToastMessage(text: "Failed to delete paper", type: .error)
        }
    }

    func isPaperCached(_ paperId: String) -> Bool {
        cachedPaperIDs.contains(paperId)
    }

    func isPreviousVersionCached(_ paperID: String) -> Bool {
        previousVersionPaperIDs.contains(paperID)
    }

    private func refreshCachedPaperIDs(for papers: [Paper]) {
        cacheRefreshGeneration += 1
        let generation = cacheRefreshGeneration
        let downloadAccountID = accountID
        cacheRefreshTask?.cancel()

        cacheRefreshTask = Task { [weak self] in
            var nextCachedIDs = Set<String>()
            var previousVersionIDs = Set<String>()

            for paper in papers {
                guard !Task.isCancelled else { return }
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
        }
    }

    func clearError() {
        error = nil
    }

    func clearToast() {
        toastMessage = nil
    }
}
