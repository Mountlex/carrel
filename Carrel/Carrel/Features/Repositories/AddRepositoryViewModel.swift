import Foundation
import Observation

@MainActor
struct AddRepositoryDependencies {
    var loadUser: @MainActor () async throws -> User? = { try await ConvexService.shared.getViewer() }
    var listRepositories: @MainActor (RepositoryProvider) async throws -> [AccountRepository] = {
        try await ConvexService.shared.listAccountRepositories($0)
    }
    var lookUp: @MainActor (_ gitUrl: String) async throws -> RepositoryInfo = {
        try await ConvexService.shared.fetchRepositoryInfo(gitUrl: $0)
    }
    var add: @MainActor (_ userID: String, _ gitUrl: String, _ info: RepositoryInfo) async throws -> String = {
        try await ConvexService.shared.addRepository(userID: $0, gitUrl: $1, name: $2.name, defaultBranch: $2.defaultBranch)
    }
}

@Observable
@MainActor
final class AddRepositoryViewModel {
    enum AccountList: Equatable {
        case loading
        case loaded([AccountRepository])
        case failed(String)
    }

    var link = ""
    var searchText = ""
    private(set) var user: User?
    private(set) var userLoadError: String?
    private(set) var lists: [RepositoryProvider: AccountList] = [:]
    /// The link of the repository being added
    private(set) var addingURL: String?
    private(set) var error: String?
    private let dependencies: AddRepositoryDependencies

    init(dependencies: AddRepositoryDependencies = AddRepositoryDependencies()) {
        self.dependencies = dependencies
    }

    /// Accounts whose repositories can be listed
    var connectedProviders: [RepositoryProvider] {
        [(user?.hasGitHubToken, RepositoryProvider.github), (user?.hasGitLabToken, .gitlab)]
            .compactMap { isConnected, provider in isConnected == true ? provider : nil }
    }

    var trimmedLink: String { link.trimmingCharacters(in: .whitespacesAndNewlines) }

    func load() async {
        userLoadError = nil
        do {
            user = try await dependencies.loadUser()
            guard user != nil else { throw SessionError.expired }
        } catch {
            guard !Task.isCancelled else { return }
            userLoadError = error.userMessage
            return
        }
        await withTaskGroup(of: Void.self) { group in
            for provider in connectedProviders { group.addTask { await self.loadList(provider) } }
        }
    }

    func loadList(_ provider: RepositoryProvider) async {
        lists[provider] = .loading
        do {
            lists[provider] = .loaded(try await dependencies.listRepositories(provider))
        } catch {
            lists[provider] = .failed(error.userMessage)
        }
    }

    func matching(_ repositories: [AccountRepository]) -> [AccountRepository] {
        let query = searchText.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return repositories }
        return repositories.filter {
            $0.fullName.localizedStandardContains(query) || $0.description?.localizedStandardContains(query) == true
        }
    }

    /// - Returns: the ID of the added repository, or nil if it could not be added
    func add(_ repository: AccountRepository) async -> String? {
        await add(url: repository.url) { RepositoryInfo(name: repository.name, defaultBranch: repository.defaultBranch) }
    }

    /// - Parameter existing: the repositories already in the account, or nil while they are loading
    func addLink(existing: [Repository]?) async -> String? {
        guard let existing else {
            error = "Your repositories are still loading. Try again in a moment."
            return nil
        }
        var url = trimmedLink.contains("://") ? trimmedLink : "https://\(trimmedLink)"
        while url.hasSuffix("/") { url.removeLast() }
        if let match = existing.first(where: { Self.normalized($0.gitUrl) == Self.normalized(url) }) {
            error = "“\(match.name)” is already in your repositories."
            return nil
        }
        return await add(url: url) { try await self.dependencies.lookUp(url) }
    }

    private func add(url: String, info: () async throws -> RepositoryInfo) async -> String? {
        guard addingURL == nil else { return nil }
        guard let user else {
            error = userLoadError ?? "Your account is still loading. Try again in a moment."
            return nil
        }
        addingURL = url
        error = nil
        defer { addingURL = nil }
        do {
            let info = try await info()
            // The request itself cannot be stopped, but nothing may be added after Cancel.
            try Task.checkCancellation()
            return try await dependencies.add(user.id, url, info)
        } catch {
            guard !Task.isCancelled else { return nil }
            self.error = error.userMessage
            return nil
        }
    }

    func clearError() {
        error = nil
    }

    /// The same repository can be written with or without ".git", a trailing slash, or "www".
    /// Overleaf uses different links for the website and for Git.
    nonisolated static func normalized(_ gitUrl: String) -> String {
        var value = gitUrl.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let scheme = value.range(of: "://") { value = String(value[scheme.upperBound...]) }
        if value.hasPrefix("www.") { value.removeFirst(4) }
        while value.hasSuffix("/") { value.removeLast() }
        if value.hasSuffix(".git") { value.removeLast(4) }
        if value.hasPrefix("overleaf.com/project/") {
            value = "git.overleaf.com/" + value.dropFirst("overleaf.com/project/".count).prefix { $0.isHexDigit }
        }
        return value
    }
}
