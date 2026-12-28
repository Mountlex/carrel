import Foundation
// Convex 0.8 exposes pre-concurrency reference types. Keep all client access in this MainActor service.
@preconcurrency import ConvexMobile
import Combine

/// Custom AuthProvider that uses pre-obtained Convex Auth JWT tokens
/// This allows us to use tokens obtained from the web OAuth flow
actor ConvexAuthTokenProvider: AuthProvider {
    private var currentToken: String?

    func setToken(_ token: String?) {
        currentToken = token
    }

    func login(onIdToken: @Sendable @escaping (String?) -> Void) async throws -> String {
        guard let token = currentToken else { throw ConvexAuthError.noToken }
        return token
    }

    func loginFromCache(onIdToken: @Sendable @escaping (String?) -> Void) async throws -> String {
        try await login(onIdToken: onIdToken)
    }

    func logout() async throws {
        currentToken = nil
    }

    nonisolated func extractIdToken(from authResult: String) -> String { authResult }
}

enum ConvexAuthError: Error {
    case noToken
}

nonisolated extension Publisher {
    /// The SDK reports values and errors from its own thread. Move them to the main
    /// thread before any closure that belongs to the main actor can run.
    func deliveredOnMain() -> AnyPublisher<Output, Error> {
        receive(on: DispatchQueue.main)
            .mapError { @Sendable error in error as Error }
            .eraseToAnyPublisher()
    }
}

/// Lets everyone who asks for the same thing at the same time share one request.
@MainActor
final class SharedReads {
    private struct Read {
        let task: Any
        let cancel: () -> Void
    }
    private var reads: [String: Read] = [:]

    func value<T: Sendable>(for key: String, read: @escaping @MainActor () async throws -> T) async throws -> T {
        let task: Task<T, Error>
        if let running = reads[key]?.task as? Task<T, Error> {
            task = running
        } else {
            task = Task { try await read() }
            reads[key] = Read(task: task, cancel: { task.cancel() })
        }
        defer { if reads[key]?.task as? Task<T, Error> == task { reads[key] = nil } }
        let value = try await task.value
        // The answer may already have arrived when the reader, or the whole session, was cancelled.
        if task.isCancelled { throw CancellationError() }
        try Task.checkCancellation()
        return value
    }

    /// Stop everything started for the previous account. Later readers must not receive its answers.
    func reset() {
        for read in reads.values { read.cancel() }
        reads = [:]
    }
}

/// Main service for interacting with Convex backend using the official Swift SDK.
/// Provides real-time subscriptions and direct mutation/action calls.
@MainActor
final class ConvexService: ObservableObject {
    static let shared = ConvexService()

    /// The underlying Convex SDK client with auth support
    let client: ConvexClientWithAuth<String>

    /// The auth provider for managing tokens
    private let authProvider = ConvexAuthTokenProvider()

    /// Current authentication token
    @Published private(set) var authToken: String?

    /// Whether the user is currently authenticated
    @Published private(set) var isAuthenticated = false

    private let reads = SharedReads()
    private var authGeneration = 0
    private var authOperation: Task<Bool, Never>?
    private var authStateCancellable: AnyCancellable?
    private var webSocketCancellable: AnyCancellable?

    /// Convex deployment URL from Info.plist (with fallback)
    private static var deploymentURL: String {
        Bundle.main.object(forInfoDictionaryKey: "ConvexDeploymentURL") as? String
            ?? "https://kindhearted-bloodhound-95.convex.cloud"
    }

    private init() {
        // Initialize with the Convex deployment URL and our custom auth provider
        client = ConvexClientWithAuth(
            deploymentUrl: Self.deploymentURL,
            authProvider: authProvider
        )

        // Observe auth state changes from the client
        authStateCancellable = client.authState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                #if DEBUG
                print("ConvexService: Auth state changed")
                #endif
                switch state {
                case .authenticated(let token):
                    self?.isAuthenticated = token == self?.authToken && self?.authToken != nil
                case .unauthenticated, .loading:
                    if case .unauthenticated = state {
                        self?.isAuthenticated = false
                    }
                @unknown default:
                    break
                }
            }

        // Monitor WebSocket connection state (only log on state changes)
        var lastState: String?
        webSocketCancellable = client.watchWebSocketState()
            .receive(on: DispatchQueue.main)
            .sink { state in
                #if DEBUG
                let stateStr = "\(state)"
                if stateStr != lastState {
                    print("ConvexService: WebSocket state: \(state)")
                    lastState = stateStr
                }
                #endif
            }
    }

    // MARK: - Authentication

    /// Set the authentication token received from the OAuth flow
    /// - Returns: `true` if authentication succeeded, `false` if it failed
    @discardableResult
    func setAuthToken(_ token: String?) async -> Bool {
        guard let token else { await clearAuth(); return false }
        // Callers that renewed the session together also share the login.
        if token == authToken, let authOperation { return await authOperation.value }
        authGeneration += 1
        let generation = authGeneration
        authToken = token
        let previous = authOperation
        // The SDK's login/logout operations suspend. Serialize them so a late login
        // cannot reconnect the socket after sign-out has already completed.
        let operation = Task { @MainActor in
            _ = await previous?.value
            guard generation == authGeneration else { return false }
            await authProvider.setToken(token)
            let result = await client.login()
            guard generation == authGeneration else { return false }
            switch result {
            case .success:
                isAuthenticated = true
                return true
            case .failure:
                authToken = nil
                isAuthenticated = false
                return false
            }
        }
        authOperation = operation
        let result = await operation.value
        if generation == authGeneration { authOperation = nil }
        return result
    }

    func clearAuth() async {
        reads.reset()
        authGeneration += 1
        let generation = authGeneration
        authToken = nil
        isAuthenticated = false
        let previous = authOperation
        let operation = Task { @MainActor in
            _ = await previous?.value
            await client.logout()
            return false
        }
        authOperation = operation
        _ = await operation.value
        if generation == authGeneration { authOperation = nil }
    }

    static func firstValue<T: Sendable, Failure: Error>(from publisher: AnyPublisher<T, Failure>, timeout: TimeInterval = 15) async throws -> T {
        let request = QuerySubscription()
        defer { request.cancel() }
        let stream = AsyncThrowingStream<T, Error> { continuation in
            continuation.onTermination = { @Sendable _ in
                Task { @MainActor in request.cancel() }
            }
            request.cancellable = publisher
                .deliveredOnMain()
                .timeout(.milliseconds(Int(timeout * 1000)), scheduler: DispatchQueue.main, customError: { URLError(.timedOut) })
                .first()
                .sink(receiveCompletion: { completion in
                    switch completion {
                    case .finished: continuation.finish()
                    case .failure(let error): continuation.finish(throwing: error)
                    }
                }, receiveValue: { value in
                    continuation.yield(value)
                    continuation.finish()
                })
        }
        for try await value in stream { return value }
        try Task.checkCancellation()
        throw URLError(.badServerResponse)
    }

    private func query<T: Decodable & Sendable>(_ name: String, with args: [String: String] = [:]) -> AnyPublisher<T, Error> {
        client.subscribe(to: name, with: args, yielding: T.self).deliveredOnMain()
    }

    /// Run a query once. The SDK can lose the first answer of a query that is already open,
    /// so do not use this for content with a live subscription: that delivers every change itself.
    private func read<T: Decodable & Sendable>(_ name: String, with args: [String: String] = [:]) async throws -> T {
        let key = ([name] + args.sorted { $0.key < $1.key }.flatMap { [$0.key, $0.value] }).joined(separator: "\n")
        return try await reads.value(for: key) { try await Self.firstValue(from: self.query(name, with: args)) }
    }

    func deleteAccount() async throws {
        let _: DeleteAccountResult = try await client.mutation("users:deleteAccount")
    }

    // MARK: - Papers

    /// Subscribe to the list of papers (real-time updates)
    func subscribeToPapers() -> AnyPublisher<[Paper], Error> {
        #if DEBUG
        print("ConvexService: Creating subscription to papers:listMine")
        #endif
        return query("papers:listMine")
    }

    /// Fetch papers once (used for background refresh)
    func refreshPapersOnce() async throws -> [Paper] {
        try await read("papers:listMine")
    }

    /// Get a single paper by ID. Nil when it no longer exists or the session has ended.
    func getPaper(id: String) async throws -> Paper? {
        try await read("papers:get", with: ["id": id])
    }

    /// Subscribe to a single paper for real-time updates. Nil has the same meaning as in `getPaper`.
    func subscribeToPaper(id: String) -> AnyPublisher<Paper?, Error> {
        query("papers:get", with: ["id": id])
    }

    /// Build/sync a paper
    func buildPaper(id: String, force: Bool = false) async throws -> PaperBuildResult {
        // sync:buildPaper is an action that triggers paper compilation
        try await client.action("sync:buildPaper", with: ["paperId": id, "force": force])
    }

    /// Delete a paper
    func deletePaper(id: String) async throws {
        // papers:deletePaper is the mutation to remove a paper
        let _: EmptyResult? = try await client.mutation("papers:deletePaper", with: ["id": id])
    }

    /// Update paper metadata
    func updatePaper(id: String, title: String, authors: [String]) async throws {
        let args: [String: ConvexEncodable?] = [
            "id": id,
            "title": title,
            "authors": authors.map { $0 as ConvexEncodable? },
        ]
        let _: EmptyResult? = try await client.mutation("papers:update", with: args)
    }

    /// Share a paper with a public link, or make it private
    func setPaperPublic(id: String, isPublic: Bool) async throws -> TogglePublicResult {
        try await client.mutation("papers:togglePublic", with: ["id": id, "isPublic": isPublic])
    }

    /// Add a PDF that does not belong to a repository
    /// - Returns: the ID of the new paper
    func addUploadedPaper(userID: String, title: String, pdfStorageID: String, thumbnailStorageID: String?, fileSize: Int) async throws -> String {
        var args: [String: ConvexEncodable?] = [
            "userId": userID,
            "title": title,
            "pdfStorageId": pdfStorageID,
            "fileSize": Double(fileSize),
        ]
        if let thumbnailStorageID { args["thumbnailStorageId"] = thumbnailStorageID }
        return try await client.mutation("papers:uploadPdf", with: args)
    }

    /// Store a file for `addUploadedPaper`
    /// - Returns: the storage ID of the file
    func uploadFile(_ data: Data, contentType: String) async throws -> String {
        let address: String = try await client.mutation("papers:generateUploadUrl")
        guard let url = URL(string: address) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "POST"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        let (body, response) = try await URLSession.shared.upload(for: request, from: data)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200...299).contains(status) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(StoredFile.self, from: body).storageId
    }

    /// Saved earlier builds of a paper, newest first
    func listPaperVersions(paperID: String) async throws -> [PaperVersion] {
        try await read("papers:listVersions", with: ["paperId": paperID])
    }

    /// Keep or release an earlier build when old versions are cleaned up
    func setVersionPinned(id: String, pinned: Bool) async throws -> Bool {
        let result: ToggleVersionPinnedResult = try await client.mutation(
            "papers:toggleVersionPinned", with: ["versionId": id, "pinned": pinned]
        )
        return result.pinned
    }

    // MARK: - User

    /// Get the current user's profile
    func getViewer() async throws -> User? {
        try await read("users:viewer")
    }

    /// Queries answer an ended session with an empty list or nil instead of an error.
    /// Check this before treating missing content as deleted.
    func hasValidSession() async throws -> Bool {
        try await getViewer() != nil
    }

    // MARK: - Notifications

    /// Fetch notification preferences for the current user
    func getNotificationPreferences() async throws -> NotificationPreferences {
        try await read("notifications:getNotificationPreferences")
    }

    /// Update notification preferences for the current user
    func updateNotificationPreferences(_ preferences: NotificationPreferences) async throws {
        let _: EmptyResult? = try await client.mutation(
            "notifications:updateNotificationPreferences",
            with: [
                "enabled": preferences.enabled,
                "buildSuccess": preferences.buildSuccess,
                "buildFailure": preferences.buildFailure,
                "paperUpdated": preferences.paperUpdated,
                "backgroundSync": preferences.backgroundSync,
                "updateCooldownMinutes": Double(preferences.updateCooldownMinutes),
            ]
        )
    }

    /// Update background refresh default (used for repo inherit)
    func updateBackgroundRefreshDefault(_ enabled: Bool) async throws {
        let _: EmptyResult? = try await client.mutation(
            "users:updateBackgroundRefreshDefault",
            with: ["backgroundRefreshDefault": enabled]
        )
    }

    /// Register device token for push notifications
    func registerDeviceToken(
        _ token: String,
        platform: String = "ios",
        environment: String,
        deviceId: String?,
        appVersion: String?
    ) async throws {
        var args: [String: String] = [
            "token": token,
            "platform": platform,
            "environment": environment,
        ]
        if let deviceId {
            args["deviceId"] = deviceId
        }
        if let appVersion {
            args["appVersion"] = appVersion
        }
        let _: EmptyResult? = try await client.mutation(
            "notifications:registerDeviceToken",
            with: args
        )
    }

    /// Unregister device token for push notifications
    func unregisterDeviceToken(_ token: String) async throws {
        let _: EmptyResult? = try await client.mutation(
            "notifications:unregisterDeviceToken",
            with: [
                "token": token,
            ]
        )
    }

    /// Send a test push notification to the current user
    func sendTestNotification() async throws -> TestNotificationResult {
        try await client.action("notifications:sendTestNotification")
    }

    // MARK: - Sync Operations

    /// Check all repositories for updates
    func checkAllRepositories() async throws -> CheckAllResult {
        try await client.action("sync:refreshAllRepositories")
    }

    // MARK: - Repositories

    /// Subscribe to repositories list (requires userId from viewer)
    func subscribeToRepositories(userId: String) -> AnyPublisher<[Repository], Error> {
        query("repositories:list", with: ["userId": userId])
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    /// Repositories of the connected GitHub or GitLab account
    func listAccountRepositories(_ provider: RepositoryProvider) async throws -> [AccountRepository] {
        try await client.action(provider == .gitlab ? "git:listUserGitLabRepos" : "git:listUserRepos")
    }

    /// Look up a repository by its link
    func fetchRepositoryInfo(gitUrl: String) async throws -> RepositoryInfo {
        try await client.action("git:fetchRepoInfo", with: ["gitUrl": gitUrl])
    }

    /// Add a repository to the account
    /// - Returns: the ID of the new repository
    func addRepository(userID: String, gitUrl: String, name: String, defaultBranch: String) async throws -> String {
        try await client.mutation("repositories:add", with: [
            "userId": userID,
            "gitUrl": gitUrl,
            "name": name,
            "defaultBranch": defaultBranch,
        ])
    }

    /// Delete a repository (cascades to papers and tracked files)
    func deleteRepository(id: String) async throws {
        let _: EmptyResult? = try await client.mutation("repositories:remove", with: ["id": id])
    }

    /// Refresh a single repository
    func refreshRepository(id: String) async throws -> RefreshRepositoryResult {
        try await client.action("sync:refreshRepository", with: ["repositoryId": id])
    }

    /// Choose whether the server builds new PDFs of a repository by itself
    func setAutoBuild(repositoryId: String, enabled: Bool) async throws {
        let _: EmptyResult? = try await client.mutation(
            "repositories:update", with: ["id": repositoryId, "autoBuildEnabled": enabled]
        )
    }

    /// Update background refresh setting for a repository
    func setBackgroundRefresh(repositoryId: String, enabled: Bool?) async throws {
        let mode: String
        switch enabled {
        case nil:
            mode = "default"
        case true:
            mode = "on"
        case false:
            mode = "off"
        }

        do {
            let _: EmptyResult? = try await client.mutation(
                "repositories:update",
                with: [
                    "id": repositoryId,
                    "backgroundRefreshMode": mode,
                ]
            )
        } catch {
            // Backward-compatibility for deployments that only accept the legacy field.
            let legacyArgs: [String: ConvexEncodable?] = [
                "id": repositoryId,
                "backgroundRefreshEnabled": enabled,
            ]
            let _: EmptyResult? = try await client.mutation("repositories:update", with: legacyArgs)
        }
    }

    // MARK: - Repository Files

    /// List files in a repository directory
    func listRepositoryFiles(gitUrl: String, path: String?, branch: String?) async throws -> [RepositoryFile] {
        var args: [String: String] = ["gitUrl": gitUrl]
        if let path = path, !path.isEmpty {
            args["path"] = path
        }
        if let branch = branch {
            args["branch"] = branch
        }
        return try await client.action("git:listRepositoryFiles", with: args)
    }

    /// Add a tracked file and create paper
    func addTrackedFile(
        repositoryId: String,
        filePath: String,
        title: String,
        pdfSourceType: String,
        compiler: String?
    ) async throws -> AddTrackedFileResult {
        var args: [String: String] = [
            "repositoryId": repositoryId,
            "filePath": filePath,
            "title": title,
            "pdfSourceType": pdfSourceType
        ]
        if let compiler = compiler {
            args["compiler"] = compiler
        }
        return try await client.mutation("papers:addTrackedFile", with: args)
    }

    /// List tracked files for a repository
    func listTrackedFiles(repositoryId: String) async throws -> [TrackedFileInfo] {
        try await read("papers:listTrackedFiles", with: ["repositoryId": repositoryId])
    }
}

// MARK: - Result Types

/// Empty result for mutations that don't return meaningful data
nonisolated struct EmptyResult: Codable, Sendable {}

nonisolated struct TogglePublicResult: Codable, Sendable {
    let isPublic: Bool
    let shareSlug: String?
}

nonisolated struct CheckAllResult: Codable, Sendable {
    let checked: Int?
    let updated: Int
    let failed: Int
}

extension CheckAllResult {
    var toast: ToastMessage {
        if failed > 0 {
            let subject = failed == 1 ? "1 repository" : "\(failed) repositories"
            return ToastMessage(text: "\(subject) couldn’t be checked. See Repositories for details.", type: .error)
        }
        // The server leaves the count out when the account has no repositories.
        guard let checked else { return ToastMessage(text: "No repositories to check", type: .info) }
        if checked == 0 { return ToastMessage(text: "All repositories were checked recently", type: .info) }
        if updated > 0 {
            return ToastMessage(text: updated == 1 ? "1 repository updated" : "\(updated) repositories updated", type: .success)
        }
        return ToastMessage(text: "All repositories up to date", type: .info)
    }
}

nonisolated private struct ToggleVersionPinnedResult: Decodable, Sendable {
    let pinned: Bool
}

nonisolated private struct StoredFile: Decodable {
    let storageId: String
}

nonisolated struct RefreshRepositoryResult: Codable, Sendable {
    let updated: Bool
    let dateIsFallback: Bool?
    let skipped: Bool?
    let reason: String?
    let commitHash: String?
}

nonisolated struct TestNotificationResult: Codable, Sendable {
    let delivered: Int
    let reason: String?
}

nonisolated struct AddTrackedFileResult: Codable, Sendable {
    let trackedFileId: String
    let paperId: String
}

nonisolated struct TrackedFileInfo: Codable, Identifiable, Sendable {
    let id: String
    let filePath: String

    enum CodingKeys: String, CodingKey {
        case id = "_id"
        case filePath
    }
}

@MainActor
private final class QuerySubscription {
    var cancellable: AnyCancellable?
    func cancel() {
        cancellable?.cancel()
        cancellable = nil
    }
}

nonisolated private struct DeleteAccountResult: Decodable, Sendable {
    let deleted: Bool
}
