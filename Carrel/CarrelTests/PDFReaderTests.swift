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

    @Test func reopeningAPaperReturnsToTheSavedPosition() throws {
        let suite = "reading-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let identity = PDFDownloadIdentity(accountID: "account", paperID: "paper")

        let view = readerView()
        let coordinator = PDFViewerContainer.Coordinator(positions: PDFReadingPositionStore(defaults: defaults))
        coordinator.identity = identity
        coordinator.observe(view)
        coordinator.show(PDFDocument(data: pdfData()), in: view)
        view.go(to: PDFDestination(page: try #require(view.document?.page(at: 2)), at: CGPoint(x: 0, y: 500)))
        view.layoutIfNeeded()
        let position = try #require(PDFReadingPosition(in: view))
        coordinator.savePosition()

        // The app was closed in between.
        let reopened = readerView()
        let next = PDFViewerContainer.Coordinator(positions: PDFReadingPositionStore(defaults: defaults))
        next.identity = identity
        next.observe(reopened)
        next.show(PDFDocument(data: pdfData()), in: reopened)
        let restored = try #require(PDFReadingPosition(in: reopened))
        #expect(restored.pageIndex == 2)
        #expect(abs(restored.point.y - position.point.y) < 2)
    }

    @Test func earlierVersionsDoNotChangeTheSavedPosition() throws {
        let suite = "reading-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let view = readerView()
        let coordinator = PDFViewerContainer.Coordinator(positions: PDFReadingPositionStore(defaults: defaults))
        coordinator.observe(view)
        coordinator.show(PDFDocument(data: pdfData()), in: view)
        view.go(to: try #require(view.document?.page(at: 1)))
        coordinator.savePosition()
        #expect(defaults.data(forKey: "reading_positions") == nil)
    }

    @Test func readingPositionsAreLimitedAndClearedOnSignOut() throws {
        let suite = "reading-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let view = readerView()
        view.document = PDFDocument(data: pdfData())
        let position = try #require(PDFReadingPosition(in: view))
        let store = PDFReadingPositionStore(defaults: defaults, limit: 2)
        let identities = ["a", "b", "c"].map { PDFDownloadIdentity(accountID: "account", paperID: $0) }
        for identity in identities { store.save(position, for: identity) }
        #expect(store.position(for: identities[0]) == nil)
        #expect(PDFReadingPositionStore(defaults: defaults).position(for: identities[2]) == position)
        store.clear()
        #expect(PDFReadingPositionStore(defaults: defaults).position(for: identities[2]) == nil)
    }

    @Test func theControllerFollowsAndChangesThePage() throws {
        let view = readerView()
        let document = try #require(PDFDocument(data: pdfData()))
        let root = PDFOutline()
        let chapter = PDFOutline()
        chapter.label = "Introduction"
        chapter.destination = PDFDestination(page: try #require(document.page(at: 1)), at: CGPoint(x: 0, y: 700))
        let section = PDFOutline()
        section.label = "Results"
        section.destination = PDFDestination(page: try #require(document.page(at: 3)), at: CGPoint(x: 0, y: 700))
        chapter.insertChild(section, at: 0)
        root.insertChild(chapter, at: 0)
        document.outlineRoot = root
        view.document = document
        view.layoutIfNeeded()

        let controller = PDFReaderController()
        controller.attach(view)
        #expect(controller.pageCount == 4)
        #expect(controller.outline.map(\.title) == ["Introduction", "Results"])
        #expect(controller.outline.map(\.level) == [0, 1])
        #expect(controller.outline.map(\.pageIndex) == [1, 3])
        controller.goToPage(2)
        controller.updatePage()
        #expect(controller.pageIndex == 2)
        controller.goToPage(99)
        controller.updatePage()
        #expect(controller.pageIndex == 3)
        controller.go(to: controller.outline[0])
        controller.updatePage()
        #expect(controller.pageIndex == 1)
    }

    // MARK: - Going back after a jump

    @Test func backReturnsToWhereEachJumpStarted() throws {
        let view = readerView()
        view.document = PDFDocument(data: pdfData(pageCount: 12))
        view.layoutIfNeeded()
        let controller = PDFReaderController()
        controller.attach(view)
        #expect(controller.returnPageIndex == nil)

        controller.goToPage(4)
        controller.updatePage()
        controller.goToPage(10)
        controller.updatePage()
        #expect(controller.returnPageIndex == 4)
        controller.goBack()
        #expect(controller.pageIndex == 4)
        #expect(controller.returnPageIndex == 0)
        controller.goBack()
        #expect(controller.pageIndex == 0)
        #expect(controller.returnPageIndex == nil)
    }

    @Test func backShowsThePageThatWasBeingRead() throws {
        let view = readerView()
        let document = try #require(PDFDocument(data: pdfData(pageCount: 12)))
        view.document = document
        view.layoutIfNeeded()
        let controller = PDFReaderController()
        controller.attach(view)
        // The last page cannot reach the top edge, so the end of the page before it stays visible.
        controller.goToPage(11)
        controller.updatePage()
        let start = try #require(PDFReadingPosition(in: view))
        #expect(start.pageIndex == 10)
        controller.goToPage(2)
        controller.updatePage()
        #expect(controller.returnPageIndex == 11)
        controller.goBack()
        #expect(controller.pageIndex == 11)
        #expect(try !#require(PDFReadingPosition(in: view)).isElsewhere(than: start))
    }

    @Test func jumpingToTheVisiblePageOffersNoWayBack() throws {
        let view = readerView()
        view.document = PDFDocument(data: pdfData())
        view.layoutIfNeeded()
        let controller = PDFReaderController()
        controller.attach(view)
        controller.goToPage(2)
        controller.updatePage()
        controller.goBack()
        controller.goToPage(controller.pageIndex)
        #expect(controller.returnPageIndex == nil)
    }

    @Test func scrollingBackByHandForgetsTheJump() throws {
        let view = readerView()
        let document = try #require(PDFDocument(data: pdfData(pageCount: 12)))
        view.document = document
        view.layoutIfNeeded()
        let controller = PDFReaderController()
        controller.attach(view)
        controller.goToPage(8)
        controller.updatePage()
        #expect(controller.returnPageIndex == 0)
        view.go(to: try #require(document.page(at: 0)))
        controller.updatePage()
        #expect(controller.returnPageIndex == nil)
    }

    @Test func aShorterRebuildDropsPlacesThatNoLongerExist() throws {
        let view = readerView()
        view.document = PDFDocument(data: pdfData(pageCount: 12))
        view.layoutIfNeeded()
        let controller = PDFReaderController()
        controller.attach(view)
        for page in [9, 2] {
            controller.goToPage(page)
            controller.updatePage()
        }
        #expect(controller.returnPageIndex == 9)
        // The reader shows the new document at the position that was being read.
        let position = try #require(PDFReadingPosition(in: view))
        view.document = PDFDocument(data: pdfData(pageCount: 4))
        view.layoutIfNeeded()
        position.restore(in: view)
        controller.attach(view)
        #expect(controller.returnPageIndex == 0)
    }

    @Test func textStaysInPlaceWhenTheBarsAboveItDisappear() throws {
        let (window, screen) = try readerWindow()
        defer { window.isHidden = true }
        let view = ReaderPDFView(frame: CGRect(x: 0, y: 170, width: 390, height: 600))
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        screen.view.addSubview(view)
        let document = try #require(PDFDocument(data: pdfData(pageCount: 6)))
        view.document = document
        view.layoutIfNeeded()
        let page = try #require(document.page(at: 3))
        view.go(to: page)
        view.layoutIfNeeded()
        let mark = CGPoint(x: 100, y: 400)
        let height = { view.convert(view.convert(mark, from: page), to: screen.view).y }

        let before = height()
        // Like the reader, the document never reaches under the status bar.
        view.frame = CGRect(x: 0, y: 70, width: 390, height: 700)
        view.layoutIfNeeded()
        #expect(abs(height() - before) < 1.5)
        view.frame = CGRect(x: 0, y: 170, width: 390, height: 600)
        view.layoutIfNeeded()
        #expect(abs(height() - before) < 1.5)
    }

    @Test(arguments: [true, false]) func nothingIsShownBeyondTheEndsWhenTheBarsChangeAtOnce(isAtStart: Bool) throws {
        let (window, screen) = try readerWindow()
        defer { window.isHidden = true }
        let view = ReaderPDFView(frame: CGRect(x: 0, y: 170, width: 390, height: 600))
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        screen.view.addSubview(view)
        view.document = PDFDocument(data: pdfData(pageCount: 6))
        view.layoutIfNeeded()
        let scrollView = try #require(view.subviews.compactMap { $0 as? UIScrollView }.first)
        let limits = {
            let inset = scrollView.adjustedContentInset
            return (top: -inset.top, bottom: scrollView.contentSize.height + inset.bottom - scrollView.bounds.height)
        }
        scrollView.contentOffset.y = isAtStart ? limits().top + 30 : limits().bottom - 5
        // With Reduce Motion there is no animation, so this is the only layout.
        for frame in [CGRect(x: 0, y: 70, width: 390, height: 730), CGRect(x: 0, y: 170, width: 390, height: 600)] {
            view.frame = frame
            view.layoutIfNeeded()
            #expect(scrollView.contentOffset.y >= limits().top - 1)
            #expect(scrollView.contentOffset.y <= limits().bottom + 1)
        }
    }

    private func readerWindow() throws -> (UIWindow, UIViewController) {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        let screen = UIViewController()
        window.rootViewController = screen
        window.isHidden = false
        return (window, screen)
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
