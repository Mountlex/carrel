import Foundation
import PDFKit
import UIKit
import Testing
@testable import Carrel

@MainActor
struct OfflinePDFVersionTests {
    private let originalURL = URL(string: "https://example.com/original.pdf")!
    private let updatedURL = URL(string: "https://example.com/updated.pdf")!
    private let identity = PDFDownloadIdentity(accountID: "account-a", paperID: "paper")

    @Test func reopeningAfterRebuildFindsThePreviousDownloadAcrossAppRestart() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = PDFCache(directory: directory)
        try await original.cachePDF(pdfData(), for: originalURL)
        await original.rememberDownload(for: identity, url: originalURL)

        let restarted = PDFCache(directory: directory)
        let reader = makeReader(cache: restarted)
        await reader.load(url: updatedURL, isConnected: false, identity: identity)

        #expect(reader.document?.pageCount == 1)
        #expect(reader.loadedURL == originalURL)
        #expect(reader.isOffline)
        #expect(reader.error != nil) // Explain that the readable version is older.
    }

    @Test func failedReplacementKeepsThePersistedVersionUntilSuccessfulRetry() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        try await cache.cachePDF(pdfData(), for: originalURL)
        await cache.rememberDownload(for: identity, url: originalURL)
        let attempt = DownloadAttempt()
        let replacement = pdfData(pageCount: 2)
        let reader = makeReader(cache: cache, fetch: { url in
            if attempt.shouldFail { throw URLError(.networkConnectionLost) }
            try await cache.cachePDF(replacement, for: url)
            return replacement
        })

        await reader.load(url: updatedURL, isConnected: true, identity: identity)
        #expect(reader.loadedURL == originalURL)
        #expect(await cache.lastDownloadedPDF(for: identity)?.url == originalURL)
        attempt.shouldFail = false
        await reader.load(url: updatedURL, isConnected: true, identity: identity)
        #expect(reader.loadedURL == updatedURL)
        #expect(reader.document?.pageCount == 2)
        #expect(reader.error == nil)
        let restarted = PDFCache(directory: directory)
        #expect(await restarted.lastDownloadedPDF(for: identity)?.url == updatedURL)
    }

    @Test func savedVersionIsReadableWhileItsReplacementDownloads() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        try await cache.cachePDF(pdfData(), for: originalURL)
        await cache.rememberDownload(for: identity, url: originalURL)
        var pending: CheckedContinuation<Data, Error>?
        let reader = makeReader(cache: cache, fetch: { _ in
            try await withCheckedThrowingContinuation { pending = $0 }
        })
        let load = Task { await reader.load(url: updatedURL, isConnected: true, identity: identity) }
        while pending == nil { await Task.yield() }
        #expect(reader.document?.pageCount == 1)
        #expect(reader.loadedURL == originalURL)
        #expect(reader.isLoading)
        pending?.resume(throwing: URLError(.timedOut))
        await load.value
        #expect(reader.document?.pageCount == 1)
    }

    @Test func downloadedVersionsAndMountedDocumentsStayAccountScoped() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        try await cache.cachePDF(pdfData(), for: originalURL)
        await cache.rememberDownload(for: identity, url: originalURL)
        let other = PDFDownloadIdentity(accountID: "account-b", paperID: identity.paperID)
        #expect(await cache.lastDownloadedPDF(for: other) == nil)
        let reader = makeReader(cache: cache)
        await reader.load(url: updatedURL, isConnected: false, identity: identity)
        #expect(reader.document != nil)
        await reader.load(url: updatedURL, isConnected: false, identity: other)
        #expect(reader.document == nil)
        #expect(reader.loadedURL == nil)
    }

    @Test func removingDownloadsClearsReferencesAndRejectsLateRemembering() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        try await cache.cachePDF(pdfData(), for: originalURL)
        await cache.rememberDownload(for: identity, url: originalURL)
        await cache.clearCache()
        await cache.rememberDownload(for: identity, url: originalURL)
        #expect(await cache.lastDownloadedPDF(for: identity) == nil)
        #expect(await cache.cacheSize() == 0)
        let restarted = PDFCache(directory: directory)
        #expect(await restarted.lastDownloadedPDF(for: identity) == nil)
    }

    @Test func migrationDoesNotReplaceANewerDownloadWithOlderLibraryMetadata() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        let data = pdfData()
        try await cache.cachePDF(data, for: originalURL)
        try await cache.cachePDF(data, for: updatedURL)
        await cache.rememberDownload(for: identity, url: updatedURL)
        await cache.rememberDownload(for: identity, url: originalURL, onlyIfMissing: true)
        #expect(await cache.lastDownloadedPDF(for: identity)?.url == updatedURL)
        #expect(await cache.cacheSize() == Int64(data.count * 2))
    }

    @Test(arguments: [false, true])
    func staleGalleryMetadataKeepsTheNewerDownloadAfterRestart(isConnected: Bool) async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        let oldRevision = Date(timeIntervalSince1970: 100)
        let newRevision = Date(timeIntervalSince1970: 200)
        try await cache.cachePDF(pdfData(), for: originalURL)
        try await cache.cachePDF(pdfData(pageCount: 2), for: updatedURL)
        await cache.rememberDownload(for: identity, url: updatedURL, revision: newRevision)

        let restarted = PDFCache(directory: directory)
        await restarted.rememberDownload(for: identity, url: originalURL, revision: oldRevision, onlyIfMissing: true)
        let reader = makeReader(cache: restarted, fetch: { _ in
            Issue.record("Stale paper metadata attempted to download an older PDF")
            throw URLError(.badURL)
        })
        await reader.load(url: originalURL, isConnected: isConnected, identity: identity, revision: oldRevision)
        let document = try #require(reader.document)
        #expect(document.pageCount == 2)
        #expect(reader.loadedURL == updatedURL)
        #expect(reader.error == nil)

        // Reconnection and repeated stale metadata must also preserve the mounted PDF.
        await reader.load(url: originalURL, isConnected: !isConnected, identity: identity, revision: oldRevision)
        #expect(reader.document === document)
        #expect(await restarted.lastDownloadedPDF(for: identity)?.url == updatedURL)
        #expect(await restarted.lastDownloadedPDF(for: identity)?.revision == newRevision)
    }

    @Test func knownDownloadRevisionCannotRegressAndSameURLMetadataAdvancesIt() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        let oldRevision = Date(timeIntervalSince1970: 100)
        let newRevision = Date(timeIntervalSince1970: 200)
        try await cache.cachePDF(pdfData(), for: originalURL)
        try await cache.cachePDF(pdfData(pageCount: 2), for: updatedURL)
        await cache.rememberDownload(for: identity, url: updatedURL, revision: oldRevision)
        let reader = makeReader(cache: cache)
        await reader.load(url: updatedURL, isConnected: false, identity: identity, revision: oldRevision)
        let document = try #require(reader.document)
        await reader.load(url: updatedURL, isConnected: false, identity: identity, revision: newRevision)
        #expect(reader.document === document)
        #expect(await cache.lastDownloadedPDF(for: identity)?.revision == newRevision)

        #expect(await cache.rememberDownload(for: identity, url: originalURL, revision: oldRevision) == false)
        #expect(await cache.rememberDownload(for: identity, url: originalURL) == false)
        await cache.rememberDownload(for: identity, url: updatedURL, revision: oldRevision)
        let restarted = PDFCache(directory: directory)
        #expect(await restarted.lastDownloadedPDF(for: identity)?.url == updatedURL)
        #expect(await restarted.lastDownloadedPDF(for: identity)?.revision == newRevision)
    }

    @Test func legacyURLReferencesRemainReadableAndGainRevisionMetadata() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        try await cache.cachePDF(pdfData(), for: originalURL)
        try JSONEncoder().encode([identity.storageKey: originalURL])
            .write(to: directory.appendingPathComponent("downloads.json"), options: .atomic)

        let restarted = PDFCache(directory: directory)
        #expect(await restarted.lastDownloadedPDF(for: identity)?.url == originalURL)
        #expect(await restarted.lastDownloadedPDF(for: identity)?.revision == nil)
        let revision = Date(timeIntervalSince1970: 200)
        await restarted.rememberDownload(for: identity, url: originalURL, revision: revision, onlyIfMissing: true)
        let migrated = PDFCache(directory: directory)
        #expect(await migrated.lastDownloadedPDF(for: identity)?.revision == revision)
    }

    @Test func lateOlderDownloadCannotReplaceANewerSavedRevision() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        let oldRevision = Date(timeIntervalSince1970: 100)
        let newRevision = Date(timeIntervalSince1970: 200)
        var pending: CheckedContinuation<Data, Error>?
        let reader = makeReader(cache: cache, fetch: { url in
            let data = try await withCheckedThrowingContinuation { pending = $0 }
            try await cache.cachePDF(data, for: url)
            return data
        })
        let load = Task {
            await reader.load(url: originalURL, isConnected: true, identity: identity, revision: oldRevision)
        }
        while pending == nil { await Task.yield() }
        try await cache.cachePDF(pdfData(pageCount: 2), for: updatedURL)
        await cache.rememberDownload(for: identity, url: updatedURL, revision: newRevision)
        pending?.resume(returning: pdfData())
        await load.value

        #expect(reader.loadedURL == updatedURL)
        #expect(reader.document?.pageCount == 2)
        #expect(await cache.lastDownloadedPDF(for: identity)?.url == updatedURL)
        #expect(await cache.lastDownloadedPDF(for: identity)?.revision == newRevision)
    }

    @Test func removedOrCorruptFilesAreNotAdvertisedAsAvailable() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        try await cache.cachePDF(pdfData(), for: originalURL)
        await cache.rememberDownload(for: identity, url: originalURL)
        let file = try #require(FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "pdf" })
        try Data("broken".utf8).write(to: file)
        #expect(await cache.hasDownloadedVersion(for: identity) == false)
        #expect(await cache.lastDownloadedPDF(for: identity) == nil)
        let restarted = PDFCache(directory: directory)
        #expect(await restarted.lastDownloadedPDF(for: identity) == nil)
    }

    // MARK: - Keep Offline

    @Test func aPaperKeptOfflineSurvivesWhenTheSystemClearsCaches() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        try await cache.cachePDF(pdfData(), for: originalURL)
        try await cache.cachePDF(pdfData(), for: updatedURL)
        let revision = Date(timeIntervalSince1970: 100)
        try await cache.keepOffline(identity, url: originalURL, revision: revision)
        // iOS deletes the contents of Caches, which does not include the offline folder.
        for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where file.lastPathComponent != "Offline" { try FileManager.default.removeItem(at: file) }

        let restarted = PDFCache(directory: directory)
        #expect(await restarted.isKeptOffline(identity))
        #expect(await restarted.isCached(url: updatedURL) == false)
        let reader = makeReader(cache: restarted)
        await reader.load(url: originalURL, isConnected: false, identity: identity, revision: revision)
        #expect(reader.document != nil)
        #expect(reader.error == nil)
    }

    @Test func aKeptPaperIsReplacedOnlyAfterTheNewPDFIsStored() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = StubbedSession()
        let cache = PDFCache(directory: directory, session: session.urlSession)
        let oldRevision = Date(timeIntervalSince1970: 100)
        let newRevision = Date(timeIntervalSince1970: 200)
        try await cache.cachePDF(pdfData(), for: originalURL)
        try await cache.keepOffline(identity, url: originalURL, revision: oldRevision)
        #expect(try await cache.updateKeptOffline(identity, url: originalURL, revision: oldRevision) == false)

        StubProtocol.responses[updatedURL] = (404, Data())
        await #expect(throws: PDFCacheError.self) {
            _ = try await cache.updateKeptOffline(identity, url: updatedURL, revision: newRevision)
        }
        #expect(await cache.lastDownloadedPDF(for: identity)?.url == originalURL)

        StubProtocol.responses[updatedURL] = (200, pdfData(pageCount: 2))
        #expect(try await cache.updateKeptOffline(identity, url: updatedURL, revision: newRevision))
        #expect(await cache.lastDownloadedPDF(for: identity)?.url == updatedURL)
        #expect(await cache.isCached(url: originalURL) == false)
        #expect(try offlineFiles(in: directory).count == 1)
    }

    @Test func papersThatAreNotKeptAreNeverDownloadedInTheBackground() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        #expect(try await cache.updateKeptOffline(identity, url: updatedURL, revision: nil) == false)
        #expect(await cache.cacheSize() == 0)
    }

    @Test func aKeptPaperBecomesAnOrdinaryDownloadAgain() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        let data = pdfData()
        try await cache.cachePDF(data, for: originalURL)
        try await cache.keepOffline(identity, url: originalURL, revision: nil)
        #expect(await cache.cacheSize() == Int64(data.count), "The PDF must not be stored twice")
        await cache.stopKeepingOffline(identity)
        #expect(await cache.isKeptOffline(identity) == false)
        #expect(await cache.lastDownloadedPDF(for: identity)?.data == data)
        #expect(try offlineFiles(in: directory).isEmpty)
    }

    @Test func deletingAPaperRemovesItsFilesButNotThoseOfOthers() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        let other = PDFDownloadIdentity(accountID: "account-a", paperID: "other")
        try await cache.cachePDF(pdfData(), for: originalURL)
        try await cache.cachePDF(pdfData(), for: updatedURL)
        try await cache.keepOffline(identity, url: originalURL, revision: nil)
        await cache.rememberDownload(for: other, url: updatedURL)
        await cache.removeDownloads(for: identity, currentURL: originalURL)
        #expect(await cache.isCached(url: originalURL) == false)
        #expect(await cache.lastDownloadedPDF(for: other)?.url == updatedURL)
        let restarted = PDFCache(directory: directory)
        #expect(await restarted.isKeptOffline(identity) == false)
    }

    @Test func aSharedPDFLeavesOfflineStorageWhenOnlyAnOrdinaryDownloadNeedsIt() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        let other = PDFDownloadIdentity(accountID: "account-a", paperID: "other")
        try await cache.cachePDF(pdfData(), for: originalURL)
        await cache.rememberDownload(for: other, url: originalURL)
        try await cache.keepOffline(identity, url: originalURL, revision: nil)
        await cache.removeDownloads(for: identity, currentURL: originalURL)
        #expect(try offlineFiles(in: directory).isEmpty)
        #expect(await cache.lastDownloadedPDF(for: other)?.url == originalURL)
    }

    @Test func thePDFIsNotLostWhenTheCacheFolderIsMissing() async throws {
        let directory = temporaryDirectory()
        let offline = temporaryDirectory()
        defer { for folder in [directory, offline] { try? FileManager.default.removeItem(at: folder) } }
        let cache = PDFCache(directory: directory, offlineDirectory: offline)
        try await cache.cachePDF(pdfData(), for: originalURL)
        try await cache.keepOffline(identity, url: originalURL, revision: nil)
        try FileManager.default.removeItem(at: directory)
        await cache.stopKeepingOffline(identity)
        #expect(await cache.lastDownloadedPDF(for: identity)?.url == originalURL)
        try await cache.cachePDF(pdfData(), for: updatedURL)
        #expect(await cache.isCached(url: updatedURL))
    }

    @Test func aFailedIndexUpdateKeepsThePreviousPDF() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        let oldRevision = Date(timeIntervalSince1970: 100)
        try await cache.cachePDF(pdfData(), for: originalURL)
        try await cache.keepOffline(identity, url: originalURL, revision: oldRevision)
        try await cache.cachePDF(pdfData(pageCount: 2), for: updatedURL)
        // Writing the index fails, as it would on a full disk.
        let index = directory.appendingPathComponent("Offline/offline.json")
        let saved = try Data(contentsOf: index)
        try FileManager.default.removeItem(at: index)
        try FileManager.default.createDirectory(at: index.appendingPathComponent("blocked"), withIntermediateDirectories: true)
        await #expect(throws: (any Error).self) {
            _ = try await cache.updateKeptOffline(identity, url: updatedURL, revision: Date(timeIntervalSince1970: 200))
        }
        #expect(await cache.isCached(url: originalURL))
        #expect(await cache.isCached(url: updatedURL))
        #expect(try offlineFiles(in: directory).count == 1)

        try FileManager.default.removeItem(at: index)
        try saved.write(to: index)
        #expect(await PDFCache(directory: directory).isKeptOffline(identity))
    }

    @Test func removingDownloadsAlsoRemovesPapersKeptOffline() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PDFCache(directory: directory)
        try await cache.cachePDF(pdfData(), for: originalURL)
        try await cache.keepOffline(identity, url: originalURL, revision: nil)
        await cache.clearCache()
        #expect(await cache.cacheSize() == 0)
        let restarted = PDFCache(directory: directory)
        #expect(await restarted.isKeptOffline(identity) == false)
        #expect(await restarted.lastDownloadedPDF(for: identity) == nil)
    }

    private func offlineFiles(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory.appendingPathComponent("Offline"), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "pdf" }
    }

    private func makeReader(cache: PDFCache, fetch: (@MainActor (URL) async throws -> Data)? = nil) -> PDFReaderState {
        PDFReaderState(
            fetchPDF: fetch ?? { _ in throw URLError(.notConnectedToInternet) },
            cachedPDF: { await cache.getCachedPDF(for: $0) },
            lastDownloadedPDF: { await cache.lastDownloadedPDF(for: $0) },
            rememberDownload: { await cache.rememberDownload(for: $0, url: $1, revision: $2) }
        )
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    private func pdfData(pageCount: Int = 1) -> Data {
        UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
            for page in 1...pageCount {
                context.beginPage()
                ("Offline paper, page \(page)" as NSString).draw(at: CGPoint(x: 20, y: 20), withAttributes: nil)
            }
        }
    }
}

@MainActor
private final class DownloadAttempt {
    var shouldFail = true
}

@MainActor
private struct StubbedSession {
    let urlSession: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        urlSession = URLSession(configuration: configuration)
    }
}

nonisolated private final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var responses: [URL: (status: Int, data: Data)] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, let stub = Self.responses[url],
              let response = HTTPURLResponse(url: url, statusCode: stub.status, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
