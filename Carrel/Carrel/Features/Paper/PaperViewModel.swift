import Foundation
import SwiftUI
import Combine

@Observable
@MainActor
final class PaperViewModel: SubscribableViewModel {
    typealias SubscriptionData = Paper?
    var paper: Paper
    var subscriptionState: SubscriptionState = .loading
    var subscriptionGeneration = 0
    private(set) var isLoading = false
    private(set) var error: String?
    var isBuilding: Bool {
        paper.buildStatus == "building" || buildCoordinator.isBuilding(paperID: paper.id)
    }
    private(set) var buildNotice: String?
    private(set) var isTogglingPublic = false
    /// The paper was deleted elsewhere, for example on the website.
    private(set) var isRemoved = false
    /// Called when the server no longer accepts this session.
    var onSessionEnded: @MainActor () async -> Void = {}
    private var missingPaperCheck: Task<Void, Never>?
    private let buildCoordinator: PaperBuildCoordinator
    private let subscribe: @MainActor (String) -> AnyPublisher<Paper?, Error>
    private let hasValidSession: @MainActor () async throws -> Bool
    private let setPublicAccess: @MainActor (String, Bool) async throws -> TogglePublicResult

    init(
        paper: Paper,
        buildCoordinator: PaperBuildCoordinator = .shared,
        subscribe: @escaping @MainActor (String) -> AnyPublisher<Paper?, Error> = { ConvexService.shared.subscribeToPaper(id: $0) },
        hasValidSession: @escaping @MainActor () async throws -> Bool = { try await ConvexService.shared.hasValidSession() },
        setPublicAccess: @escaping @MainActor (String, Bool) async throws -> TogglePublicResult = {
            try await ConvexService.shared.setPaperPublic(id: $0, isPublic: $1)
        }
    ) {
        self.paper = paper
        self.buildCoordinator = buildCoordinator
        self.subscribe = subscribe
        self.hasValidSession = hasValidSession
        self.setPublicAccess = setPublicAccess
    }

    func createSubscriptionPublisher() -> AnyPublisher<Paper?, Error> {
        subscribe(paper.id)
    }

    func handleSubscriptionData(_ data: Paper?) {
        missingPaperCheck?.cancel()
        if let data {
            paper = data
            return
        }
        // An ended session looks the same as a deleted paper. Keep the document open until it is clear.
        missingPaperCheck = Task {
            await whenSessionIsKnown(check: hasValidSession) { isValid in
                if isValid { isRemoved = true } else { await onSessionEnded() }
            }
        }
    }

    func stopChecking() {
        missingPaperCheck?.cancel()
    }

    /// - Parameter asksServer: the saved paper may still say "building" from an earlier visit, so let the server decide
    func build(force: Bool = false, asksServer: Bool = false) async {
        buildNotice = nil
        do {
            let outcome = try await buildCoordinator.build(
                paperID: paper.id,
                force: force,
                isAlreadyBuilding: !asksServer && paper.buildStatus == "building"
            )
            if let message = outcome.failureMessage {
                error = message
                HapticManager.buildError()
            } else {
                buildNotice = outcome.notice
                if outcome == .updated { HapticManager.buildSuccess() }
            }
        } catch {
            guard !Task.isCancelled, !(error is CancellationError) else { return }
            self.error = error.userMessage
            HapticManager.buildError()
        }
    }

    func clearBuildNotice() {
        buildNotice = nil
    }

    /// The live subscription delivers the saved change.
    func updateMetadata(title: String, authors: [String]) async -> Bool {
        isLoading = true
        defer { isLoading = false }

        do {
            try await ConvexService.shared.updatePaper(id: paper.id, title: title, authors: authors)
            return true
        } catch {
            self.error = error.userMessage
            return false
        }
    }

    /// - Returns: the confirmed state, or nil if the change failed
    func setPublic(_ isPublic: Bool) async -> TogglePublicResult? {
        guard !isTogglingPublic else { return nil }
        isTogglingPublic = true
        defer { isTogglingPublic = false }

        do {
            return try await setPublicAccess(paper.id, isPublic)
        } catch {
            self.error = error.userMessage
            return nil
        }
    }

    func clearError() {
        error = nil
    }
}
