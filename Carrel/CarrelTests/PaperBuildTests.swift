import Foundation
import Testing
@testable import Carrel

@MainActor
struct PaperBuildTests {
    @Test func decodesEveryBackendCompletionWithoutTreatingDiscardedPDFsAsSuccess() throws {
        let cases: [(String, PaperBuildOutcome)] = [
            (#"{"updated":true,"commitHash":"abc"}"#, .updated),
            (#"{"updated":false}"#, .unchanged),
            (#"{"updated":false,"skipped":true,"reason":"Paper is already building"}"#, .alreadyRunning),
            (#"{"updated":false,"superseded":true}"#, .superseded),
            (#"{"updated":true,"superseded":true}"#, .superseded),
            (#"{"updated":false,"fileNotFound":true,"filePath":"paper.tex"}"#, .missingSource(filePath: "paper.tex")),
            (#"{"updated":false,"failed":true,"reason":"Build failed"}"#, .failed(message: "Build failed")),
        ]
        for (payload, expected) in cases {
            #expect(try result(payload).outcome == expected)
        }
    }

    @Test func duplicateEntryPointsShareOneBuildAndFinishingOnePaperKeepsAnotherBusy() async throws {
        let operation = SuspendedBuildOperation()
        let coordinator = PaperBuildCoordinator(operation: operation.run)
        let first = Task { try await coordinator.build(paperID: "first") }
        await operation.waitUntilStarted("first")
        #expect(try await coordinator.build(paperID: "first", force: true) == .alreadyRunning)
        let second = Task { try await coordinator.build(paperID: "second") }
        await operation.waitUntilStarted("second")

        operation.complete("first", with: try result(#"{"updated":true}"#))
        #expect(try await first.value == .updated)
        #expect(!coordinator.isBuilding(paperID: "first"))
        #expect(coordinator.isBuilding(paperID: "second"))
        #expect(operation.started == ["first", "second"])

        operation.fail("second")
        do {
            _ = try await second.value
            Issue.record("The failing build returned success")
        } catch { }
        #expect(coordinator.buildingPaperIDs.isEmpty)
    }

    @Test func cancelledCallerDoesNotClearOrRepeatASubmittedBuild() async throws {
        let operation = SuspendedBuildOperation()
        let coordinator = PaperBuildCoordinator(operation: operation.run)
        let caller = Task { try await coordinator.build(paperID: "paper") }
        await operation.waitUntilStarted("paper")
        caller.cancel()

        #expect(coordinator.isBuilding(paperID: "paper"))
        #expect(try await coordinator.build(paperID: "paper") == .alreadyRunning)
        #expect(operation.started == ["paper"])
        operation.complete("paper", with: try result(#"{"updated":true}"#))
        do {
            _ = try await caller.value
            Issue.record("A cancelled caller should not present a completion result")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(coordinator.buildingPaperIDs.isEmpty)
    }

    @Test func knownServerBuildDoesNotSubmitAnotherRequest() async throws {
        var requestCount = 0
        let coordinator = PaperBuildCoordinator { _, _ in
            requestCount += 1
            return try result(#"{"updated":true}"#)
        }
        #expect(try await coordinator.build(paperID: "paper", isAlreadyBuilding: true) == .alreadyRunning)
        #expect(requestCount == 0)
    }

    @Test func aNotificationAsksTheServerDespiteASavedBuildingState() async throws {
        var requestCount = 0
        let coordinator = PaperBuildCoordinator { _, _ in
            requestCount += 1
            return try result(#"{"updated":true}"#)
        }
        let reader = PaperViewModel(paper: try paper(id: "paper", buildStatus: "building"), buildCoordinator: coordinator)
        await reader.build()
        #expect(requestCount == 0)
        await reader.build(asksServer: true)
        #expect(requestCount == 1)
        #expect(reader.buildNotice == "Paper updated")
    }

    @Test func cancelledTaskDoesNotSubmitANewBuild() async {
        var requestCount = 0
        let coordinator = PaperBuildCoordinator { _, _ in
            requestCount += 1
            return try result(#"{"updated":true}"#)
        }
        let caller = Task { try await coordinator.build(paperID: "paper") }
        caller.cancel()
        do {
            _ = try await caller.value
            Issue.record("A cancelled task submitted a build")
        } catch {
            #expect(error is CancellationError)
        }
        #expect(requestCount == 0)
        #expect(coordinator.buildingPaperIDs.isEmpty)
    }

    @Test func batchReportsUpdatedUnchangedSkippedMissingAndFailedSeparately() async throws {
        var requestedIDs: [String] = []
        let coordinator = PaperBuildCoordinator { id, _ in
            requestedIDs.append(id)
            switch id {
            case "updated": return try result(#"{"updated":true}"#)
            case "unchanged": return try result(#"{"updated":false}"#)
            case "skipped": return try result(#"{"updated":false,"skipped":true}"#)
            case "superseded": return try result(#"{"updated":true,"superseded":true}"#)
            case "missing": return try result(#"{"updated":false,"fileNotFound":true}"#)
            default: throw URLError(.cannotConnectToHost)
            }
        }
        let viewModel = GalleryViewModel(buildCoordinator: coordinator)
        let papers = try ["updated", "unchanged", "skipped", "superseded", "missing", "failed"]
            .map { try paper(id: $0) }
        viewModel.handleSubscriptionData(papers + [try paper(id: "running", buildStatus: "building")])

        await viewModel.refreshAllPapers()

        #expect(viewModel.toastMessage?.text == "1 updated, 1 unchanged, 2 already running, 1 replaced by a newer build, 1 missing source, 1 failed")
        #expect(viewModel.toastMessage?.type == .error)
        #expect(!requestedIDs.contains("running"))
        #expect(!viewModel.isRefreshingAll)
        #expect(viewModel.refreshProgress == nil)
    }

    @Test func galleryAndReaderObserveTheSameBuildWithoutWaitingForSubscriptions() async throws {
        let operation = SuspendedBuildOperation()
        let coordinator = PaperBuildCoordinator(operation: operation.run)
        let paper = try paper(id: "paper")
        let gallery = GalleryViewModel(buildCoordinator: coordinator)
        let reader = PaperViewModel(paper: paper, buildCoordinator: coordinator)
        let galleryTask = Task { await gallery.buildPaper(paper) }
        await operation.waitUntilStarted("paper")

        #expect(reader.isBuilding)
        #expect(gallery.isPaperBuilding(paper))
        reader.handleSubscriptionData(paper)
        #expect(reader.isBuilding, "An initial idle subscription value must not clear an in-flight action")
        await reader.build(force: true)
        #expect(reader.buildNotice == "This paper is already building")
        #expect(operation.started.count == 1)

        operation.complete("paper", with: try result(#"{"updated":false}"#))
        await galleryTask.value
        #expect(!reader.isBuilding)
        #expect(!gallery.isPaperBuilding(paper))
        #expect(gallery.toastMessage?.text == "Already up to date")
    }

    @Test func cancellingBatchStopsBeforeNextPaperAndSuppressesCompletionToast() async throws {
        let operation = SuspendedBuildOperation()
        let coordinator = PaperBuildCoordinator(operation: operation.run)
        let gallery = GalleryViewModel(buildCoordinator: coordinator)
        gallery.handleSubscriptionData([try paper(id: "first"), try paper(id: "second")])
        let batch = Task { await gallery.refreshAllPapers() }
        await operation.waitUntilStarted("first")
        // A repeated tap must not start another batch or reset the running progress.
        await gallery.refreshAllPapers()
        batch.cancel()
        operation.complete("first", with: try result(#"{"updated":true}"#))
        await batch.value

        #expect(operation.started == ["first"])
        #expect(!gallery.isRefreshingAll)
        #expect(gallery.refreshProgress == nil)
        #expect(gallery.toastMessage == nil)
    }

    @Test func accountChangeStopsBatchWithoutPublishingAnotherAccountsResult() async throws {
        let operation = SuspendedBuildOperation()
        let coordinator = PaperBuildCoordinator(operation: operation.run)
        let gallery = GalleryViewModel(buildCoordinator: coordinator)
        gallery.handleSubscriptionData([try paper(id: "first"), try paper(id: "second")])
        var currentAccount = "first-account"
        let batch = Task {
            await gallery.refreshAllPapers(shouldContinue: { currentAccount == "first-account" })
        }
        await operation.waitUntilStarted("first")
        currentAccount = "second-account"
        operation.complete("first", with: try result(#"{"updated":true}"#))
        await batch.value

        #expect(operation.started == ["first"])
        #expect(!gallery.isRefreshingAll)
        #expect(gallery.refreshProgress == nil)
        #expect(gallery.toastMessage == nil)
    }

    private func result(_ json: String) throws -> PaperBuildResult {
        try JSONDecoder().decode(PaperBuildResult.self, from: Data(json.utf8))
    }

    private func paper(id: String, buildStatus: String = "idle") throws -> Paper {
        let data = try JSONSerialization.data(withJSONObject: [
            "_id": id, "isUpToDate": false, "buildStatus": buildStatus, "repositoryId": "repository", "trackedFileId": "file",
        ])
        return try JSONDecoder().decode(Paper.self, from: data)
    }
}

@MainActor
private final class SuspendedBuildOperation {
    private(set) var started: [String] = []
    private var pending: [String: CheckedContinuation<PaperBuildResult, Error>] = [:]

    func run(id: String, force: Bool) async throws -> PaperBuildResult {
        started.append(id)
        return try await withCheckedThrowingContinuation { pending[id] = $0 }
    }

    func waitUntilStarted(_ id: String) async {
        while pending[id] == nil { await Task.yield() }
    }

    func complete(_ id: String, with result: PaperBuildResult) {
        pending.removeValue(forKey: id)?.resume(returning: result)
    }

    func fail(_ id: String) {
        pending.removeValue(forKey: id)?.resume(throwing: URLError(.cannotConnectToHost))
    }
}
