import Foundation
import Testing
@testable import Carrel

@MainActor
struct ConfigurePaperTests {
    @Test func addingSnapshotsTheFormAndDoesNotCreateThePaperTwice() async throws {
        let fixture = PaperCreationFixture()
        fixture.holdRequest = true
        let model = fixture.makeModel()
        model.title = "  My Paper  "
        model.compiler = .xelatex

        let adding = Task { await model.addPaper() }
        try await fixture.waitUntilStarted()
        #expect(model.isAdding)
        #expect(!model.canAddPaper)
        #expect(await model.addPaper() == nil)
        #expect(fixture.requests.count == 1)
        #expect(fixture.requests[0].title == "My Paper")
        #expect(fixture.requests[0].compiler == "xelatex")

        fixture.finish()
        #expect(await adding.value == "created-paper")
        #expect(!model.canAddPaper)
        #expect(await model.addPaper() == nil)
        #expect(fixture.requests.count == 1)
    }

    @Test func failedCreationKeepsTheEnteredDetailsForRetry() async {
        let fixture = PaperCreationFixture()
        fixture.error = URLError(.notConnectedToInternet)
        let model = fixture.makeModel()
        model.title = "Typed title"
        model.compiler = .lualatex

        #expect(await model.addPaper() == nil)
        #expect(model.error != nil)
        #expect(model.canAddPaper)
        #expect(!model.isAdding)
        #expect(model.title == "Typed title")
        #expect(model.compiler == .lualatex)

        fixture.error = nil
        #expect(await model.addPaper() == "created-paper")
        #expect(fixture.requests.count == 2)
        #expect(fixture.requests[0] == fixture.requests[1])
        #expect(model.error == nil)
    }

    @Test(arguments: [false, true])
    func leavingTheFormIgnoresLateCreationSuccessAndFailure(fails: Bool) async throws {
        let fixture = PaperCreationFixture()
        fixture.holdRequest = true
        let model = fixture.makeModel()
        let adding = Task { await model.addPaper() }
        try await fixture.waitUntilStarted()

        model.leave()
        fixture.finish(error: fails ? URLError(.timedOut) : nil)

        // No ID escapes to dismiss a different screen or start a build afterward.
        #expect(await adding.value == nil)
        #expect(model.createdPaperID == nil)
        #expect(model.error == nil)
        #expect(!model.isAdding)
        #expect(await model.addPaper() == nil)
        #expect(fixture.requests.count == 1)
    }

    @Test func changingAccountsSuppressesTheOldAccountsNavigationHandoff() async throws {
        let fixture = PaperCreationFixture()
        fixture.holdRequest = true
        let model = fixture.makeModel()
        let adding = Task { await model.addPaper(shouldContinue: { fixture.sameAccount }) }
        try await fixture.waitUntilStarted()

        fixture.sameAccount = false
        fixture.finish()

        #expect(await adding.value == nil)
        #expect(model.createdPaperID == nil)
        #expect(model.error == nil)
    }

    @Test func canceledCreationTaskDoesNotOpenOrBuildTheLatePaper() async throws {
        let fixture = PaperCreationFixture()
        fixture.holdRequest = true
        let model = fixture.makeModel()
        let adding = Task { await model.addPaper() }
        try await fixture.waitUntilStarted()

        adding.cancel()
        fixture.finish()

        #expect(await adding.value == nil)
        #expect(model.createdPaperID == nil)
        #expect(model.error == nil)
        #expect(!model.isAdding)
    }

    @Test func anEmptyTitleDoesNotSubmitAndPDFsDoNotCarryACompiler() async {
        let fixture = PaperCreationFixture()
        let model = fixture.makeModel(filePath: "papers/published.PDF")
        model.title = " \n "
        #expect(await model.addPaper() == nil)
        #expect(fixture.requests.isEmpty)

        model.title = "Published paper"
        #expect(await model.addPaper() == "created-paper")
        #expect(fixture.requests.first?.pdfSourceType == "committed")
        #expect(fixture.requests.first?.compiler == nil)
    }
}

@MainActor
private final class PaperCreationFixture {
    var requests: [NewPaperRequest] = []
    var holdRequest = false
    var error: Error?
    var sameAccount = true
    private var continuation: CheckedContinuation<String, Error>?

    func makeModel(filePath: String = "papers/main.tex") -> ConfigurePaperViewModel {
        ConfigurePaperViewModel(repositoryID: "repository", filePath: filePath, createPaper: { request in
            self.requests.append(request)
            if self.holdRequest {
                return try await withCheckedThrowingContinuation { self.continuation = $0 }
            }
            if let error = self.error { throw error }
            return "created-paper"
        })
    }

    func waitUntilStarted() async throws {
        for _ in 0..<1_000 {
            if continuation != nil { return }
            await Task.yield()
        }
        try #require(continuation != nil, "The creation request did not start")
    }

    func finish(error: Error? = nil) {
        if let error { continuation?.resume(throwing: error) }
        else { continuation?.resume(returning: "created-paper") }
        continuation = nil
    }
}
