import Foundation
import Testing
@testable import Carrel

@MainActor
struct LibraryTests {
    // MARK: - Ended session

    @Test func anEndedSessionKeepsTheSavedPapers() async throws {
        let model = GalleryViewModel(hasValidSession: { false })
        var didEnd = false
        model.onSessionEnded = { didEnd = true }
        let papers = [try paper("a")]
        model.handleSubscriptionData(papers)
        model.handleSubscriptionData([])
        try await waitUntil { didEnd }
        #expect(model.papers == papers)
    }

    @Test func anEmptyLibraryIsShownOnceTheSessionIsConfirmed() async throws {
        var pending: CheckedContinuation<Bool, Never>?
        let model = GalleryViewModel(hasValidSession: { await withCheckedContinuation { pending = $0 } })
        model.onSessionEnded = { Issue.record("An empty library ended the session") }
        let papers = [try paper("a")]
        model.handleSubscriptionData(papers)
        model.handleSubscriptionData([])
        try await waitUntil { pending != nil }
        #expect(model.papers == papers)
        pending?.resume(returning: true)
        try await waitUntil { model.papers.isEmpty }
    }

    @Test func aCheckThatOutlivesTheGalleryCannotEmptyTheLibrary() async throws {
        var pending: CheckedContinuation<Bool, Never>?
        let model = GalleryViewModel(hasValidSession: { await withCheckedContinuation { pending = $0 } })
        model.onSessionEnded = { Issue.record("A stopped check ended the session") }
        let papers = [try paper("a")]
        model.handleSubscriptionData(papers)
        model.handleSubscriptionData([])
        try await waitUntil { pending != nil }
        model.stopChecking()
        pending?.resume(returning: true)
        for _ in 0..<20 { await Task.yield() }
        #expect(model.papers == papers)
    }

    @Test func anUnreachableServerLeavesTheQuestionOpenUntilItAnswers() async {
        var answers: [Result<Bool, Error>] = [.failure(URLError(.timedOut)), .success(false)]
        var outcomes: [Bool] = []
        await whenSessionIsKnown(check: { try answers.removeFirst().get() }, retryDelay: .milliseconds(1)) { outcomes.append($0) }
        #expect(answers.isEmpty)
        #expect(outcomes == [false])
    }

    // MARK: - Sorting and search

    @Test func papersCanBeSorted() throws {
        let papers = [
            try paper("upload", title: "Graph Theory 10", createdAt: 300, updatedAt: 900),
            try paper("old", title: "graph theory 2", repository: "zeta", createdAt: 1, updatedAt: 800, committedAt: 100),
            try paper("new", title: "Algebra", repository: "Alpha", createdAt: 2, updatedAt: 700, committedAt: 500),
        ]
        #expect(PaperSortOrder.recent.sorted(papers).map(\.id) == ["new", "upload", "old"])
        #expect(PaperSortOrder.oldest.sorted(papers).map(\.id) == ["old", "upload", "new"])
        #expect(PaperSortOrder.title.sorted(papers).map(\.id) == ["new", "old", "upload"])
        #expect(PaperSortOrder.repository.sorted(papers).map(\.id) == ["new", "old", "upload"])
    }

    @Test func searchFindsTitlesAndAuthors() throws {
        let paper = try paper("a", title: "Online Scheduling", authors: ["Zoë Müller", "Sam Lee"])
        for query in ["", "sched", "muller", "online lee", "  SAM  "] { #expect(paper.matches(query), "\(query)") }
        for query in ["offline", "online garcia"] { #expect(!paper.matches(query), "\(query)") }
    }

    @Test func onlyRepositoryPapersCanBeBuilt() throws {
        #expect(try !paper("upload").canBuild)
        #expect(try paper("tracked", repository: "repo").canBuild)
    }

    // MARK: - Server results

    @Test func checkingRepositoriesReportsWhatHappened() throws {
        func text(_ json: String) throws -> String {
            try JSONDecoder().decode(CheckAllResult.self, from: Data(json.utf8)).toast.text
        }
        #expect(try text(#"{"updated":0,"failed":0}"#) == "No repositories to check")
        #expect(try text(#"{"checked":0,"updated":0,"failed":0}"#) == "All repositories were checked recently")
        #expect(try text(#"{"checked":3,"updated":0,"failed":0}"#) == "All repositories up to date")
        #expect(try text(#"{"checked":3,"updated":1,"failed":0}"#) == "1 repository updated")
        #expect(try text(#"{"checked":3,"updated":1,"failed":2}"#).hasPrefix("2 repositories couldn’t be checked"))
    }

    @Test func versionsDecodeWithAndWithoutOptionalFields() throws {
        let json = #"""
        [{"_id":"v2","_creationTime":1,"commitHash":"abcdef1","commitMessage":"Fix proof","versionCreatedAt":1750000000000.5,
          "pageCount":12,"pinned":true,"pdfUrl":"https://example.com/v2.pdf"},
         {"_id":"v1","_creationTime":1,"commitHash":"1234567","versionCreatedAt":1740000000000,"pdfUrl":null}]
        """#
        let versions = try JSONDecoder().decode([PaperVersion].self, from: Data(json.utf8))
        #expect(versions.map(\.isPinned) == [true, false])
        #expect(versions[0].pageCount == 12)
        #expect(versions[1].pdfURL == nil)
    }

    @Test func versionsAreNamedByTheirChangeOrOtherwiseTheirDate() throws {
        let json = #"""
        [{"_id":"v2","commitHash":"abcdef123","commitMessage":"Fix proof\n\nLong text","versionCreatedAt":1750000000000,"pageCount":12},
         {"_id":"v1","commitHash":"1234567890","versionCreatedAt":1740000000000,"pageCount":1}]
        """#
        let versions = try JSONDecoder().decode([PaperVersion].self, from: Data(json.utf8))
        let dates = versions.map { $0.createdAt.formatted(date: .abbreviated, time: .shortened) }
        #expect(versions[0].title == "Fix proof")
        #expect(versions[0].details == "\(dates[0]) · Commit abcdef1 · 12 pages")
        #expect(versions[1].title == dates[1])
        #expect(versions[1].details == "Commit 1234567 · 1 page")
    }

    @Test func automaticBuildsAreOffUnlessTheServerSaysOtherwise() throws {
        #expect(!Repository.preview.autoBuildEnabled)
        var fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(Repository.preview)) as? [String: Any])
        for (value, expected) in [(true, true), (false, false)] {
            fields["autoBuildEnabled"] = value
            fields["lastSyncedAt"] = nil
            fields["lastCommitTime"] = nil
            let repository = try JSONDecoder().decode(Repository.self, from: JSONSerialization.data(withJSONObject: fields))
            #expect(repository.autoBuildEnabled == expected)
            #expect(repository.with(backgroundRefreshEnabled: false).autoBuildEnabled == expected)
        }
    }

    private func paper(
        _ id: String, title: String = "Paper", authors: [String]? = nil, repository: String? = nil,
        createdAt: Double = 1, updatedAt: Double = 1, committedAt: Double? = nil
    ) throws -> Paper {
        var fields: [String: Any] = ["_id": id, "title": title, "createdAt": createdAt, "updatedAt": updatedAt]
        fields["authors"] = authors
        fields["lastAffectedCommitTime"] = committedAt
        if let repository {
            fields["repositoryId"] = repository
            fields["repositoryName"] = repository
            fields["trackedFileId"] = "file"
        }
        return try JSONDecoder().decode(Paper.self, from: JSONSerialization.data(withJSONObject: fields))
    }
}

@MainActor
func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<1_000 {
        if condition() { return }
        await Task.yield()
    }
    try #require(condition(), "The expected state was not reached")
}
