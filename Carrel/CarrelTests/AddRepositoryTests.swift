import Foundation
import Testing
@testable import Carrel

@MainActor
struct AddRepositoryTests {
    @Test func onlyConnectedAccountsAreListed() async throws {
        let model = AddRepositoryViewModel(dependencies: try dependencies(gitHub: true, gitLab: false))
        await model.load()
        #expect(model.connectedProviders == [.github])
        guard case .loaded(let repositories) = model.lists[.github] else {
            Issue.record("The GitHub repositories were not loaded")
            return
        }
        #expect(repositories.count == 2)
        model.searchText = "THESIS"
        #expect(model.matching(repositories).map(\.name) == ["thesis"])
    }

    @Test func aFailedListCanBeRetriedAndDoesNotBlockAddingALink() async throws {
        var requests = 0
        var dependencies = try dependencies(gitHub: true, gitLab: false)
        dependencies.listRepositories = { _ in
            requests += 1
            if requests == 1 { throw URLError(.timedOut) }
            return []
        }
        let model = AddRepositoryViewModel(dependencies: dependencies)
        await model.load()
        #expect(model.lists[.github] == .failed(URLError(.timedOut).localizedDescription))
        model.link = "github.com/owner/paper"
        #expect(await model.addLink(existing: []) == "added")
        await model.loadList(.github)
        #expect(model.lists[.github] == .loaded([]))
    }

    @Test func aLinkIsLookedUpBeforeItIsAdded() async throws {
        var added: [(user: String, url: String, name: String, branch: String)] = []
        var dependencies = try dependencies(gitHub: false, gitLab: false)
        dependencies.lookUp = { _ in RepositoryInfo(name: "paper", defaultBranch: "trunk") }
        dependencies.add = { user, url, info in
            added.append((user, url, info.name, info.defaultBranch))
            return "new"
        }
        let model = AddRepositoryViewModel(dependencies: dependencies)
        await model.load()
        model.link = "  gitlab.com/owner/paper/ "
        #expect(await model.addLink(existing: []) == "new")
        #expect(added.first?.user == "user")
        #expect(added.first?.url == "https://gitlab.com/owner/paper")
        #expect(added.first?.branch == "trunk")
        #expect(model.addingURL == nil)
    }

    @Test func aRepositoryIsNotAddedTwice() async throws {
        var dependencies = try dependencies(gitHub: false, gitLab: false)
        dependencies.add = { _, _, _ in Issue.record("The repository was added twice"); return "" }
        let model = AddRepositoryViewModel(dependencies: dependencies)
        await model.load()
        let existing = Repository.preview
        model.link = existing.gitUrl.uppercased() + "/"
        #expect(await model.addLink(existing: [existing]) == nil)
        #expect(model.error?.contains(existing.name) == true)
    }

    @Test func nothingIsAddedBeforeTheExistingRepositoriesAreKnown() async throws {
        var dependencies = try dependencies(gitHub: false, gitLab: false)
        dependencies.add = { _, _, _ in Issue.record("A possible duplicate was added"); return "" }
        let model = AddRepositoryViewModel(dependencies: dependencies)
        await model.load()
        model.link = "https://github.com/owner/paper"
        #expect(await model.addLink(existing: nil) == nil)
        #expect(model.error != nil)
    }

    @Test func nothingIsAddedAfterCancellingTheLookup() async throws {
        var pending: CheckedContinuation<RepositoryInfo, Never>?
        var dependencies = try dependencies(gitHub: false, gitLab: false)
        dependencies.lookUp = { _ in await withCheckedContinuation { pending = $0 } }
        dependencies.add = { _, _, _ in Issue.record("A cancelled repository was added"); return "" }
        let model = AddRepositoryViewModel(dependencies: dependencies)
        await model.load()
        model.link = "https://github.com/owner/wrong"
        let task = Task { await model.addLink(existing: []) }
        try await waitUntil { pending != nil }
        task.cancel()
        pending?.resume(returning: RepositoryInfo(name: "wrong", defaultBranch: "main"))
        #expect(await task.value == nil)
        #expect(model.error == nil)
        #expect(model.addingURL == nil)
    }

    @Test func aFailedLookupIsExplained() async throws {
        var dependencies = try dependencies(gitHub: false, gitLab: false)
        dependencies.lookUp = { _ in throw URLError(.notConnectedToInternet) }
        let model = AddRepositoryViewModel(dependencies: dependencies)
        await model.load()
        model.link = "https://github.com/owner/missing"
        #expect(await model.addLink(existing: []) == nil)
        #expect(model.error == URLError(.notConnectedToInternet).localizedDescription)
        #expect(model.addingURL == nil)
    }

    @Test(arguments: [
        "https://github.com/Owner/Paper", "https://github.com/owner/paper.git", "http://www.github.com/owner/paper/", "github.com/owner/paper",
    ])
    func equivalentLinksMatch(link: String) {
        #expect(AddRepositoryViewModel.normalized(link) == "github.com/owner/paper")
    }

    @Test func bothOverleafLinksMeanTheSameProject() {
        #expect(AddRepositoryViewModel.normalized("https://www.overleaf.com/project/64b0AF01#section")
            == AddRepositoryViewModel.normalized("https://git.overleaf.com/64b0af01"))
    }

    private func dependencies(gitHub: Bool, gitLab: Bool) throws -> AddRepositoryDependencies {
        let json: [String: Any] = ["_id": "user", "_creationTime": 1, "hasGitHubToken": gitHub, "hasGitLabToken": gitLab]
        let user = try JSONDecoder().decode(User.self, from: JSONSerialization.data(withJSONObject: json))
        return AddRepositoryDependencies(
            loadUser: { user },
            listRepositories: { _ in ["thesis", "notes"].map {
                AccountRepository(name: $0, fullName: "owner/\($0)", url: "https://github.com/owner/\($0)", description: nil, isPrivate: true, defaultBranch: "main")
            } },
            lookUp: { _ in RepositoryInfo(name: "paper", defaultBranch: "main") },
            add: { _, _, _ in "added" }
        )
    }
}
