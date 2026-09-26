import Foundation
import PDFKit
import SwiftUI
import Testing
import UIKit
@testable import Carrel

@MainActor
struct NativePresentationTests {
    @Test func nativeReaderUsesDevicePresentationAndSupportsSearchAndSharing() async throws {
        let data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
            context.beginPage()
            ("Reliable local reading" as NSString).draw(at: CGPoint(x: 40, y: 40), withAttributes: nil)
        }
        let document = try #require(PDFDocument(data: data))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("share-test-\(UUID().uuidString).pdf")
        try data.write(to: file)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        let state = NativePresentationState()
        let host = UIHostingController(rootView: NativePresentationLauncher(document: document, file: file, state: state))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer {
            host.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
            try? FileManager.default.removeItem(at: file)
        }
        host.view.layoutIfNeeded()
        state.reader = NativeReaderItem()
        try await waitUntil { findPDFView(in: window)?.document === document }
        let reader = try #require(findPDFView(in: window))
        let readerPresentation = try #require(host.presentedViewController)
        try await waitUntil { readerPresentation.view.window != nil && readerPresentation.transitionCoordinator == nil }
        if UIDevice.current.userInterfaceIdiom == .pad {
            assertFullScreen(readerPresentation, in: window)
        }
        #expect(reader.document === document)
        // Check the installed interaction and its actual search results: the
        // PDFKit enabled getter reports false on some simulator runtimes.
        #expect(reader.interactions.contains { $0 === reader.findInteraction })
        #expect(reader.bounds.width > 0 && reader.bounds.height > 0)
        #expect(reader.traitCollection.userInterfaceIdiom == UIDevice.current.userInterfaceIdiom)
        #expect(document.findString("reliable", withOptions: .caseInsensitive).count == 1)
        try capture(window, named: "native-reader")

        reader.findInteraction.searchText = "reliable"
        state.findRequest += 1
        try await waitUntil { reader.findInteraction.isFindNavigatorVisible }
        try await waitUntil { reader.findInteraction.activeFindSession?.resultCount == 1 }
        try capture(window, named: "native-find")
        window.endEditing(true)
        reader.findInteraction.dismissFindNavigator()

        state.isSharing = true
        try await waitUntil { findActivityController(in: host)?.viewIfLoaded?.window != nil }
        let activity = try #require(findActivityController(in: host))
        #expect(activity.viewIfLoaded?.window != nil)
        #expect(FileManager.default.fileExists(atPath: file.path))
        try capture(window, named: "native-share")
        state.isSharing = false
        try await waitUntil { readerPresentation.presentedViewController == nil }
        state.reader = nil
        try await waitUntil { host.presentedViewController == nil }
    }

    private func assertFullScreen(_ controller: UIViewController, in window: UIWindow) {
        let frame = controller.view.convert(controller.view.bounds, to: window)
        #expect(abs(frame.minX - window.bounds.minX) < 1)
        #expect(abs(frame.minY - window.bounds.minY) < 1)
        #expect(abs(frame.width - window.bounds.width) < 1)
        #expect(abs(frame.height - window.bounds.height) < 1)
    }

    private func capture(_ window: UIWindow, named name: String) throws {
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let png = try #require(image.pngData())
        Attachment.record(png, named: "\(UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")-\(name).png")
    }

    private func waitUntil(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(condition(), "The native reader or share sheet did not finish presenting", sourceLocation: sourceLocation)
    }

    private func findPDFView(in view: UIView) -> PDFView? {
        if let reader = view as? PDFView { return reader }
        for child in view.subviews {
            if let reader = findPDFView(in: child) { return reader }
        }
        return nil
    }

    private func findActivityController(in controller: UIViewController) -> UIActivityViewController? {
        if let activity = controller as? UIActivityViewController { return activity }
        if let presented = controller.presentedViewController,
           let activity = findActivityController(in: presented) { return activity }
        for child in controller.children {
            if let activity = findActivityController(in: child) { return activity }
        }
        return nil
    }
}

@MainActor
@Observable
private final class NativePresentationState {
    var reader: NativeReaderItem?
    var isSharing = false
    var findRequest = 0
}

private struct NativeReaderItem: Identifiable {
    let id = UUID()
}

private struct NativePresentationLauncher: View {
    let document: PDFDocument
    let file: URL
    @Bindable var state: NativePresentationState

    var body: some View {
        Color(uiColor: .systemBackground)
            .paperReaderPresentation(item: $state.reader) { _ in
                NativePresentationContent(document: document, file: file, state: state)
            }
    }
}

private struct NativePresentationContent: View {
    let document: PDFDocument
    let file: URL
    @Bindable var state: NativePresentationState

    var body: some View {
        NavigationStack {
            PDFViewerContainer(document: document, findRequest: state.findRequest)
                .navigationTitle("Local reading sample")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { state.reader = nil }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button("Find in PDF", systemImage: "magnifyingglass") { state.findRequest += 1 }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button("Share PDF", systemImage: "square.and.arrow.up") { state.isSharing = true }
                    }
                }
                .sheet(isPresented: $state.isSharing) { ShareSheet(items: [file]) }
        }
    }
}
