import Foundation
import SwiftUI
import Combine

@Observable
@MainActor
final class PaperViewModel: SubscribableViewModel {
    typealias SubscriptionData = Paper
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
    private let buildCoordinator: PaperBuildCoordinator
    private let subscribe: @MainActor (String) -> AnyPublisher<Paper, Error>

    init(
        paper: Paper,
        buildCoordinator: PaperBuildCoordinator = .shared,
        subscribe: (@MainActor (String) -> AnyPublisher<Paper, Error>)? = nil
    ) {
        self.paper = paper
        self.buildCoordinator = buildCoordinator
        self.subscribe = subscribe ?? { id in
            ConvexService.shared.subscribeToPaper(id: id).mapError { $0 as Error }.eraseToAnyPublisher()
        }
    }

    func createSubscriptionPublisher() -> AnyPublisher<Paper, Error> {
        subscribe(paper.id)
    }

    func handleSubscriptionData(_ data: Paper) {
        onPaperUpdate(data)
    }

    func refresh() async {
        isLoading = true
        defer { isLoading = false }

        do {
            paper = try await ConvexService.shared.getPaper(id: paper.id)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func build(force: Bool = false) async {
        buildNotice = nil
        do {
            let outcome = try await buildCoordinator.build(
                paperID: paper.id,
                force: force,
                isAlreadyBuilding: paper.buildStatus == "building"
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
            self.error = error.localizedDescription
            HapticManager.buildError()
        }
    }

    func onPaperUpdate(_ updatedPaper: Paper) {
        paper = updatedPaper
    }

    func clearBuildNotice() {
        buildNotice = nil
    }

    func updateMetadata(title: String?) async -> Bool {
        isLoading = true
        defer { isLoading = false }

        do {
            try await ConvexService.shared.updatePaper(id: paper.id, title: title)
            await refresh()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func togglePublic() async {
        isTogglingPublic = true
        defer { isTogglingPublic = false }

        do {
            _ = try await ConvexService.shared.togglePaperPublic(id: paper.id)
            await refresh()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func clearError() {
        error = nil
    }
}
