import Combine
import Foundation
import Testing
@testable import Carrel

@MainActor
struct PaperDetailSubscriptionTests {
    @Test func silentFirstSubscriptionShowsRecoveryWithoutDiscardingReadablePaper() async throws {
        let saved = try paper(url: "https://example.com/saved.pdf")
        var requests = 0
        let model = PaperViewModel(paper: saved, subscribe: { _ in
            requests += 1
            return Empty<Paper?, Error>(completeImmediately: false).eraseToAnyPublisher()
        })
        await model.runSubscription(
            isReady: { true },
            wait: { _ in throw CancellationError() },
            initialValueDeadline: .milliseconds(20)
        )

        #expect(requests == 1)
        #expect(model.subscriptionState.needsRecovery)
        #expect(model.paper == saved)
        #expect(model.error == nil, "Connection failures must not present a modal action error")
    }

    @Test func failedDetailSubscriptionRecoversAndCancellationRejectsLateUpdates() async throws {
        let saved = try paper(url: "https://example.com/saved.pdf")
        let updated = try paper(url: "https://example.com/updated.pdf")
        let live = CurrentValueSubject<Paper?, Error>(updated)
        var requests = 0
        let model = PaperViewModel(paper: saved, subscribe: { _ in
            requests += 1
            if requests == 1 {
                return Fail(error: URLError(.networkConnectionLost) as Error).eraseToAnyPublisher()
            }
            return live.eraseToAnyPublisher()
        })
        let subscription = Task {
            await model.runSubscription(isReady: { true }, wait: { _ in await Task.yield() })
        }
        defer { subscription.cancel() }
        try await waitUntil { model.subscriptionState == .live }
        #expect(requests == 2)
        #expect(model.paper == updated)
        #expect(model.error == nil)

        subscription.cancel()
        await subscription.value
        live.send(saved)
        for _ in 0..<10 { await Task.yield() }
        #expect(model.paper == updated)
    }

    @Test func offlineDetailKeepsThePaperAndDoesNotStartANetworkSubscription() async throws {
        let saved = try paper(url: "https://example.com/saved.pdf")
        var requests = 0
        let model = PaperViewModel(paper: saved, subscribe: { _ in
            requests += 1
            return Empty<Paper?, Error>().eraseToAnyPublisher()
        })
        await model.runSubscription(isReady: { false }, wait: { _ in throw CancellationError() })
        #expect(model.subscriptionState == .waitingForConnection)
        #expect(model.paper == saved)
        #expect(model.error == nil)
        #expect(requests == 0)
    }

    @Test func dismissingAnInitialBuildSuppressesItsLateError() async throws {
        let saved = try paper(url: "https://example.com/saved.pdf")
        var pendingBuild: CheckedContinuation<PaperBuildResult, Error>?
        let coordinator = PaperBuildCoordinator { _, _ in
            try await withCheckedThrowingContinuation { pendingBuild = $0 }
        }
        let model = PaperViewModel(paper: saved, buildCoordinator: coordinator)
        let build = Task { await model.build() }
        try await waitUntil { pendingBuild != nil }
        build.cancel()
        pendingBuild?.resume(throwing: URLError(.networkConnectionLost))
        await build.value

        #expect(model.error == nil)
        #expect(model.buildNotice == nil)
        #expect(!model.isBuilding)
    }

    @Test func aDeletedPaperIsReportedAndKeepsTheDocument() async throws {
        let saved = try paper(url: "https://example.com/saved.pdf")
        let model = PaperViewModel(paper: saved, hasValidSession: { true })
        model.onSessionEnded = { Issue.record("A deleted paper ended the session") }
        model.handleSubscriptionData(nil)
        try await waitUntil { model.isRemoved }
        #expect(model.paper == saved)
    }

    @Test func anEndedSessionIsNotMistakenForADeletedPaper() async throws {
        let saved = try paper(url: "https://example.com/saved.pdf")
        let model = PaperViewModel(paper: saved, hasValidSession: { false })
        var didEnd = false
        model.onSessionEnded = { didEnd = true }
        model.handleSubscriptionData(nil)
        try await waitUntil { didEnd }
        #expect(!model.isRemoved)
        #expect(model.paper == saved)
    }

    @Test func aPaperThatReturnsWhileTheSessionIsCheckedIsNotReportedAsDeleted() async throws {
        let saved = try paper(url: "https://example.com/saved.pdf")
        var pending: CheckedContinuation<Bool, Never>?
        let model = PaperViewModel(paper: saved, hasValidSession: { await withCheckedContinuation { pending = $0 } })
        model.handleSubscriptionData(nil)
        try await waitUntil { pending != nil }
        model.handleSubscriptionData(saved)
        pending?.resume(returning: true)
        for _ in 0..<20 { await Task.yield() }
        #expect(!model.isRemoved)
    }

    @Test(arguments: [true, false])
    func changingPublicAccessAsksForTheWantedStateOnce(isPublic: Bool) async throws {
        var requests: [Bool] = []
        let model = PaperViewModel(paper: try paper(url: "https://example.com/saved.pdf"), setPublicAccess: { _, wanted in
            requests.append(wanted)
            return TogglePublicResult(isPublic: wanted, shareSlug: "slug")
        })
        #expect(await model.setPublic(isPublic)?.isPublic == isPublic)
        #expect(requests == [isPublic])
        #expect(!model.isTogglingPublic)
    }

    private func paper(url: String) throws -> Paper {
        let json = try JSONSerialization.data(withJSONObject: [
            "_id": "paper", "title": "Saved paper", "pdfUrl": url, "isUpToDate": true,
        ])
        return try JSONDecoder().decode(Paper.self, from: json)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            await Task.yield()
        }
        try #require(condition(), "The detail operation did not reach the expected state")
    }
}
