import Foundation
import Synchronization
import Testing
import UIKit
@testable import Carrel

/// The stubbed network is shared, so these tests run one after the other.
@MainActor
@Suite(.serialized)
struct BackgroundRefreshTests {
    // MARK: - Library and kept papers

    @Test func updatesTheLibraryAndThePaperOfTheNotificationFirst() async throws {
        let fixture = try await Fixture(paperIDs: ["a", "b", "c"], kept: ["a", "c"])
        defer { fixture.cleanUp() }
        #expect(await fixture.refresh().run(firstPaperID: "c"))

        #expect(await fixture.library.load(accountID: "account").map(\.id) == ["a", "b", "c"])
        // Paper b is not kept offline, so its PDF is not downloaded.
        #expect(BackgroundStub.requestedFiles == ["c-new.pdf", "a-new.pdf"])
        #expect(BackgroundStub.allowedLowDataMode == false)
        #expect(await fixture.cache.lastDownloadedPDF(for: fixture.identity("a"))?.url == fixture.newURL("a"))
    }

    @Test func aRejectedOrUnreachableSessionChangesNothing() async throws {
        let fixture = try await Fixture(paperIDs: ["a"], kept: ["a"])
        defer { fixture.cleanUp() }
        var refresh = fixture.refresh()
        refresh.fetchPapers = { _ in throw URLError(.badServerResponse) }
        #expect(await refresh.run() == false)
        refresh.session = { nil }
        #expect(await refresh.run() == false)
        #expect(await fixture.library.load(accountID: "account").isEmpty)
        #expect(await fixture.cache.lastDownloadedPDF(for: fixture.identity("a"))?.url == fixture.oldURL("a"))
    }

    @Test func nothingIsSavedForAnAccountThatSignedOutMeanwhile() async throws {
        let fixture = try await Fixture(paperIDs: ["a"], kept: ["a"])
        defer { fixture.cleanUp() }
        var refresh = fixture.refresh()
        refresh.isCurrent = { _ in false }
        #expect(await refresh.run() == false)
        #expect(await fixture.library.load(accountID: "account").isEmpty)
        #expect(BackgroundStub.requestedFiles.isEmpty)
    }

    @Test func aSlowDownloadStopsInTimeAndKeepsThePreviousPDF() async throws {
        let fixture = try await Fixture(paperIDs: ["a"], kept: ["a"], answers: false)
        defer { fixture.cleanUp() }
        var refresh = fixture.refresh()
        refresh.deadline = .milliseconds(300)
        let start = ContinuousClock.now
        #expect(await refresh.run(), "The library itself was saved")
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(await fixture.cache.lastDownloadedPDF(for: fixture.identity("a"))?.url == fixture.oldURL("a"))
    }

    @Test func aSessionThatNeverAnswersDoesNotHoldUpTheRefresh() async throws {
        let fixture = try await Fixture(paperIDs: ["a"], kept: [])
        defer { fixture.cleanUp() }
        let (renewals, renewal) = AsyncStream.makeStream(of: Void.self)
        let shared = Task { for await _ in renewals {} }
        var refresh = fixture.refresh()
        refresh.deadline = .milliseconds(200)
        // Waiting for another task does not end when the waiting one is cancelled.
        refresh.session = { await shared.value; return nil }
        let start = ContinuousClock.now
        #expect(await refresh.run() == false)
        #expect(ContinuousClock.now - start < .seconds(5))
        renewal.finish()
    }

    @Test func aNewerLibraryReceivedMeanwhileIsKept() async throws {
        let fixture = try await Fixture(paperIDs: ["a"], kept: [])
        defer { fixture.cleanUp() }
        let library = fixture.library
        _ = await library.activate(accountID: "account")
        var refresh = fixture.refresh()
        let outdated = try await refresh.fetchPapers("token")
        refresh.fetchPapers = { _ in
            // Carrel was opened and saved what the live connection sent, here an empty library.
            try await library.save([], accountID: "account")
            return outdated
        }
        #expect(await refresh.run() == false)
        #expect(await library.load(accountID: "account").isEmpty)
    }

    @Test func aLibraryClearedWhileSavingStaysEmpty() async throws {
        let fixture = try await Fixture(paperIDs: ["a"], kept: [])
        defer { fixture.cleanUp() }
        let library = fixture.library
        let papers = try await fixture.refresh().fetchPapers("token")
        let changes = await library.changes
        // Signing out ends right before the list is saved.
        await library.clear(accountID: "account")
        #expect(try await library.save(papers, accountID: "account", ifUnchangedSince: changes) == false)
        _ = await library.activate(accountID: "other")
        #expect(try await library.save(papers, accountID: "account", ifUnchangedSince: library.changes) == false)
        #expect(await library.load(accountID: "account").isEmpty)
    }

    // MARK: - Session

    @Test func renewingInTheBackgroundLeavesTheAppAlone() async throws {
        let keychain = KeychainManager(service: "com.carrel.tests.\(UUID().uuidString)")
        try await keychain.saveSession(accessToken: token(expiresIn: -60), refreshToken: "refresh")
        let renewed = token(expiresIn: 900)
        var requests = 0
        let manager = AuthManager(keychain: keychain, refreshRequest: { _ in
            requests += 1
            return TokenResponse(accessToken: renewed, refreshToken: "next")
        })
        // Both share one renewal, because the first refresh token can be used only once.
        async let first = manager.backgroundSession()
        async let second = manager.backgroundSession()
        #expect(await [first?.token, second?.token] == [renewed, renewed])
        #expect(requests == 1)
        #expect(await keychain.loadConvexAuthToken() == renewed)
        #expect(await keychain.loadRefreshToken() == "next")
        #expect(!manager.isAuthenticated, "The live connection was started")
        await keychain.clearAllTokens()
    }

    @Test func aRejectedSessionIsOnlyEndedInTheForeground() async throws {
        let keychain = KeychainManager(service: "com.carrel.tests.\(UUID().uuidString)")
        try await keychain.saveSession(accessToken: token(expiresIn: -60), refreshToken: "refresh")
        var requests = 0
        let app = AppState()
        let manager = AuthManager(keychain: keychain, refreshRequest: { _ in
            requests += 1
            throw SessionError.expired
        }, isInBackground: { app.isInBackground })
        #expect(await manager.backgroundSession() == nil)
        // The token monitor can run too while iOS lets the app work in the background.
        #expect(await manager.refreshTokenSilently() == false)
        #expect(await keychain.loadRefreshToken() == "refresh")

        app.isInBackground = false
        #expect(await manager.refreshTokenSilently() == false)
        #expect(await keychain.loadRefreshToken() == nil)
        #expect(requests == 3)
    }

    @Test func aValidSessionIsUsedWithoutRenewingIt() async throws {
        let keychain = KeychainManager(service: "com.carrel.tests.\(UUID().uuidString)")
        let access = token(expiresIn: 600)
        try await keychain.saveSession(accessToken: access, refreshToken: "refresh")
        let manager = AuthManager(keychain: keychain, refreshRequest: { _ in
            Issue.record("A valid session was renewed")
            throw SessionError.connection
        })
        let session = try #require(await manager.backgroundSession())
        #expect(session.accountID == "account")
        #expect(session.token == access)
        #expect(manager.isCurrent(session))
        #expect(!manager.isAuthenticated, "Background work must not change what the app shows")
        await keychain.clearAllTokens()
    }

    @Test func withoutAConnectionTheSessionIsKeptForLater() async throws {
        let keychain = KeychainManager(service: "com.carrel.tests.\(UUID().uuidString)")
        try await keychain.saveSession(accessToken: token(expiresIn: -60), refreshToken: "refresh")
        let manager = AuthManager(keychain: keychain, refreshRequest: { _ in throw URLError(.notConnectedToInternet) })
        #expect(await manager.backgroundSession() == nil)
        #expect(await keychain.loadRefreshToken() == "refresh")
        await keychain.clearAllTokens()
    }

    private func token(expiresIn seconds: Double) -> String {
        let claims = #"{"sub":"account|mobile:session","exp":\#(Date().timeIntervalSince1970 + seconds)}"#
        return "header.\(Data(claims.utf8).base64EncodedString()).signature"
    }
}

@MainActor
private final class AppState {
    var isInBackground = true
}

@MainActor
private struct Fixture {
    let library: LibraryStore
    let cache: PDFCache
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let papers: [Paper]
    private let host = "\(UUID().uuidString.lowercased()).example.com"

    init(paperIDs: [String], kept: [String], answers: Bool = true) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [BackgroundStub.self]
        library = LibraryStore(directory: directory.appendingPathComponent("Library"))
        cache = PDFCache(directory: directory.appendingPathComponent("PDFs"), session: URLSession(configuration: configuration))
        let pdf = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 100, height: 100)).pdfData { $0.beginPage() }
        BackgroundStub.reset(answer: answers ? pdf : nil)
        let host = host
        papers = try paperIDs.map { id in
            try JSONDecoder().decode(Paper.self, from: JSONSerialization.data(withJSONObject: [
                "_id": id, "title": id, "pdfUrl": "https://\(host)/\(id)-new.pdf", "updatedAt": 200_000,
            ]))
        }
        for id in kept {
            try await cache.cachePDF(pdf, for: oldURL(id))
            try await cache.keepOffline(identity(id), url: oldURL(id), revision: Date(timeIntervalSince1970: 100))
        }
    }

    func identity(_ id: String) -> PDFDownloadIdentity { PDFDownloadIdentity(accountID: "account", paperID: id) }
    func oldURL(_ id: String) -> URL { URL(string: "https://\(host)/\(id)-old.pdf")! }
    func newURL(_ id: String) -> URL { URL(string: "https://\(host)/\(id)-new.pdf")! }
    func cleanUp() { try? FileManager.default.removeItem(at: directory) }

    func refresh() -> BackgroundLibraryRefresh {
        let papers = papers
        return BackgroundLibraryRefresh(
            session: { AuthManager.BackgroundSession(accountID: "account", token: "token", generation: 0) },
            isCurrent: { _ in true },
            fetchPapers: { _ in papers },
            library: library,
            cache: cache
        )
    }
}

/// Answers every request with the same PDF, or never answers.
nonisolated private final class BackgroundStub: URLProtocol {
    private static let requests = Mutex<[URL]>([])
    private static let usedLowDataMode = Mutex(false)
    private static let answer = Mutex<Data?>(nil)

    static var requestedFiles: [String] { requests.withLock { $0.map(\.lastPathComponent) } }
    static var allowedLowDataMode: Bool { usedLowDataMode.withLock { $0 } }

    static func reset(answer: Data?) {
        requests.withLock { $0 = [] }
        usedLowDataMode.withLock { $0 = false }
        self.answer.withLock { $0 = answer }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        Self.requests.withLock { $0.append(url) }
        if request.allowsConstrainedNetworkAccess { Self.usedLowDataMode.withLock { $0 = true } }
        guard let data = Self.answer.withLock({ $0 }),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
