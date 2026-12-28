import BackgroundTasks
import Foundation

/// Updates the saved library and the papers kept offline while Carrel is not on screen.
/// iOS allows about 30 seconds for this.
@MainActor
struct BackgroundLibraryRefresh {
    nonisolated static let taskIdentifier = "app.carrel.Carrel.refresh"

    var session: @MainActor () async -> AuthManager.BackgroundSession? = { await AuthManager.shared.backgroundSession() }
    var isCurrent: @MainActor (AuthManager.BackgroundSession) -> Bool = { AuthManager.shared.isCurrent($0) }
    var fetchPapers: @MainActor (String) async throws -> [Paper] = { try await Self.papers(token: $0) }
    var library: LibraryStore = .shared
    var cache: PDFCache = .shared
    var deadline: Duration = .seconds(25)

    static let live = BackgroundLibraryRefresh()

    /// Ask iOS for a later refresh. Notifications can be turned off or arrive while the device is offline.
    static func schedule() async {
        guard await PDFCache.shared.hasPapersKeptOffline else { return }
        let request = BGAppRefreshTaskRequest(identifier: taskIdentifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    /// - Parameter firstPaperID: the paper to update first, in case the time runs out
    /// - Returns: whether the library was updated
    @discardableResult
    func run(firstPaperID: String? = nil) async -> Bool {
        let (results, result) = AsyncStream.makeStream(of: Bool.self)
        let work = Task {
            result.yield(await update(firstPaperID: firstPaperID))
            result.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: deadline)
            work.cancel()
            // Cancelled downloads end at once and tell whether the library was saved. Renewing
            // the session cannot be cancelled, because the app may be waiting for it too.
            try? await Task.sleep(for: .seconds(1))
            result.finish()
        }
        defer {
            work.cancel()
            timer.cancel()
        }
        for await didSave in results { return didSave }
        return false
    }

    private func update(firstPaperID: String?) async -> Bool {
        guard let session = await session() else { return false }
        let changes = await library.changes
        guard let papers = try? await fetchPapers(session.token), !Task.isCancelled, isCurrent(session) else { return false }
        // If Carrel was opened meanwhile, the library it received is newer.
        guard (try? await library.save(papers, accountID: session.accountID, ifUnchangedSince: changes)) == true else { return false }

        let ordered = papers.filter { $0.id == firstPaperID } + papers.filter { $0.id != firstPaperID }
        for paper in ordered {
            guard !Task.isCancelled, isCurrent(session) else { break }
            guard let url = paper.pdfUrl.flatMap({ URL(string: $0) }) else { continue }
            let identity = PDFDownloadIdentity(accountID: session.accountID, paperID: paper.id)
            // A failed download keeps the previous PDF. The next refresh tries again.
            _ = try? await cache.updateKeptOffline(identity, url: url, revision: paper.updatedAt, inBackground: true)
        }
        return true
    }

    /// Read over HTTP: the live connection takes time to return, and it answers an ended session with an empty library.
    private static func papers(token: String) async throws -> [Paper] {
        var request = URLRequest(url: AuthManager.convexHTTPURL.appendingPathComponent("api/mobile/papers"), timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.allowsConstrainedNetworkAccess = false
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode([Paper].self, from: data)
    }
}
