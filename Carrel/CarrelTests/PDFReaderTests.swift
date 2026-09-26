import Foundation
import PDFKit
import UIKit
import Testing
@testable import Carrel

@MainActor
struct PDFReaderTests {
    private let originalURL = URL(string: "https://example.com/original.pdf")!
    private let updatedURL = URL(string: "https://example.com/updated.pdf")!

    @Test func reconnectKeepsTheDocumentAlreadyBeingRead() async throws {
        let data = pdfData()
        var fetchCount = 0
        let reader = PDFReaderState(fetchPDF: { _ in
            fetchCount += 1
            return data
        }, cachedPDF: { _ in nil })

        await reader.load(url: originalURL, isConnected: true)
        let document = try #require(reader.document)
        await reader.load(url: originalURL, isConnected: false)
        await reader.load(url: originalURL, isConnected: true)

        #expect(fetchCount == 1)
        #expect(reader.document === document)
        #expect(reader.error == nil)
        #expect(!reader.isLoading)
    }

    @Test func offlineOpeningRecoversWhenTheConnectionReturns() async throws {
        let data = pdfData()
        var fetchCount = 0
        let reader = PDFReaderState(fetchPDF: { _ in
            fetchCount += 1
            return data
        }, cachedPDF: { _ in nil })

        await reader.load(url: originalURL, isConnected: false)
        #expect(reader.document == nil)
        #expect(reader.isOffline)
        #expect(reader.error != nil)
        #expect(fetchCount == 0)

        await reader.load(url: originalURL, isConnected: true)
        #expect(reader.document != nil)
        #expect(reader.error == nil)
        #expect(fetchCount == 1)
    }

    @Test func offlineOpeningUsesTheDownloadedPDF() async {
        let data = pdfData()
        let reader = PDFReaderState(fetchPDF: { _ in
            Issue.record("An offline reader attempted a network request")
            throw URLError(.notConnectedToInternet)
        }, cachedPDF: { _ in data })

        await reader.load(url: originalURL, isConnected: false)
        #expect(reader.document?.pageCount == 4)
        #expect(reader.error == nil)
    }

    @Test func failedReplacementKeepsTheReadableDocumentAndCanBeRetried() async throws {
        let data = pdfData()
        let download = ImmediateDownload(data: data)
        let reader = PDFReaderState(fetchPDF: { _ in
            try download.fetch()
        }, cachedPDF: { _ in nil })
        await reader.load(url: originalURL, isConnected: true)
        let original = try #require(reader.document)

        download.error = URLError(.timedOut)
        await reader.load(url: updatedURL, isConnected: true)
        #expect(reader.document === original)
        #expect(reader.loadedURL == originalURL)
        #expect(reader.error != nil)

        download.error = nil
        await reader.load(url: updatedURL, isConnected: true)
        #expect(reader.document !== original)
        #expect(reader.loadedURL == updatedURL)
        #expect(reader.error == nil)
    }

    @Test func lateDownloadCannotReplaceANewerDocument() async throws {
        let data = pdfData()
        let pending = PendingDownload()
        let oldURL = originalURL
        let reader = PDFReaderState(fetchPDF: { url in
            if url == oldURL { return try await pending.fetch() }
            return data
        }, cachedPDF: { _ in nil })

        let firstLoad = Task { await reader.load(url: oldURL, isConnected: true) }
        await pending.waitUntilStarted()
        await reader.load(url: updatedURL, isConnected: true)
        let updated = try #require(reader.document)
        pending.finish(data)
        await firstLoad.value

        #expect(reader.document === updated)
        #expect(reader.loadedURL == updatedURL)
        #expect(reader.error == nil)
    }

    @Test func dismissedReaderIgnoresLateDownloadCompletion() async {
        let data = pdfData()
        let pending = PendingDownload()
        let reader = PDFReaderState(fetchPDF: { _ in try await pending.fetch() }, cachedPDF: { _ in nil })
        let load = Task { await reader.load(url: originalURL, isConnected: true) }
        await pending.waitUntilStarted()

        reader.cancel()
        load.cancel()
        pending.finish(data)
        await load.value

        #expect(reader.document == nil)
        #expect(reader.error == nil)
        #expect(!reader.isLoading)
    }

    @Test func replacementPreservesPageLocationAndZoom() throws {
        let view = readerView()
        let coordinator = PDFViewerContainer.Coordinator()
        let original = try #require(PDFDocument(data: pdfData()))
        coordinator.show(original, in: view)
        view.autoScales = false
        view.scaleFactor = 1.6
        view.go(to: PDFDestination(page: try #require(original.page(at: 2)), at: CGPoint(x: 30, y: 600)))
        view.layoutIfNeeded()
        let position = try #require(PDFReadingPosition(in: view))
        #expect(position.pageIndex == 2)

        // Ordinary SwiftUI updates must leave the PDFView and its location alone.
        coordinator.show(original, in: view)
        #expect(view.document === original)
        #expect(view.scaleFactor == position.scaleFactor)

        let replacement = try #require(PDFDocument(data: pdfData()))
        coordinator.show(replacement, in: view)
        let restored = try #require(PDFReadingPosition(in: view))
        #expect(restored.pageIndex == position.pageIndex)
        #expect(abs(restored.point.y - position.point.y) < 2)
        #expect(abs(restored.scaleFactor - position.scaleFactor) < 0.01)
    }

    @Test func shorterReplacementKeepsTheNearestRemainingPage() throws {
        let view = readerView()
        let coordinator = PDFViewerContainer.Coordinator()
        let original = try #require(PDFDocument(data: pdfData()))
        coordinator.show(original, in: view)
        view.autoScales = false
        view.scaleFactor = 1.6
        view.go(to: PDFDestination(page: try #require(original.page(at: 3)), at: CGPoint(x: 0, y: 500)))
        let position = try #require(PDFReadingPosition(in: view))
        #expect(position.pageIndex == 3)

        let shorter = try #require(PDFDocument(data: pdfData(pageCount: 2)))
        let destination = try #require(position.destination(in: shorter, displayBox: .cropBox))
        #expect(shorter.index(for: try #require(destination.page)) == 1)
        #expect(destination.point.y == position.point.y)

        coordinator.show(shorter, in: view)
        let restored = try #require(PDFReadingPosition(in: view))
        #expect(restored.pageIndex == 1)
        #expect(abs(restored.point.y - position.point.y) < 2)
    }

    private func readerView() -> PDFView {
        let view = PDFView(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        return view
    }

    private func pdfData(pageCount: Int = 4) -> Data {
        UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
            for page in 1...pageCount {
                context.beginPage()
                ("Carrel page \(page)" as NSString).draw(at: CGPoint(x: 20, y: 20), withAttributes: nil)
            }
        }
    }
}

@MainActor
private final class ImmediateDownload {
    let data: Data
    var error: Error?

    init(data: Data) { self.data = data }

    func fetch() throws -> Data {
        if let error { throw error }
        return data
    }
}

@MainActor
private final class PendingDownload {
    private var continuation: CheckedContinuation<Data, Error>?

    func fetch() async throws -> Data {
        try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func waitUntilStarted() async {
        while continuation == nil { await Task.yield() }
    }

    func finish(_ data: Data) {
        continuation?.resume(returning: data)
        continuation = nil
    }
}
