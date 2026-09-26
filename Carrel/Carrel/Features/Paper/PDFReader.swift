import SwiftUI
import PDFKit

/// Keeps a readable document while a newer PDF is downloading or unavailable.
@Observable
@MainActor
final class PDFReaderState {
    private(set) var document: PDFDocument?
    private(set) var loadedURL: URL?
    private(set) var isLoading = false
    private(set) var error: String?
    private(set) var isOffline = false

    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var downloadIdentity: PDFDownloadIdentity?
    @ObservationIgnored private var loadedRevision: Date?
    @ObservationIgnored private let fetchPDF: @MainActor (URL) async throws -> Data
    @ObservationIgnored private let cachedPDF: @MainActor (URL) async -> Data?
    @ObservationIgnored private let lastDownloadedPDF: @MainActor (PDFDownloadIdentity) async -> DownloadedPDF?
    @ObservationIgnored private let rememberDownload: @MainActor (PDFDownloadIdentity, URL, Date?) async -> Bool

    init(
        fetchPDF: (@MainActor (URL) async throws -> Data)? = nil,
        cachedPDF: (@MainActor (URL) async -> Data?)? = nil,
        lastDownloadedPDF: (@MainActor (PDFDownloadIdentity) async -> DownloadedPDF?)? = nil,
        rememberDownload: (@MainActor (PDFDownloadIdentity, URL, Date?) async -> Bool)? = nil
    ) {
        self.fetchPDF = fetchPDF ?? { try await PDFCache.shared.fetchPDF(from: $0) }
        self.cachedPDF = cachedPDF ?? { await PDFCache.shared.getCachedPDF(for: $0) }
        self.lastDownloadedPDF = lastDownloadedPDF ?? { await PDFCache.shared.lastDownloadedPDF(for: $0) }
        self.rememberDownload = rememberDownload ?? { await PDFCache.shared.rememberDownload(for: $0, url: $1, revision: $2) }
    }

    func load(url: URL, isConnected: Bool, identity: PDFDownloadIdentity? = nil, revision: Date? = nil) async {
        guard !Task.isCancelled else { return }
        generation += 1
        let requestGeneration = generation
        if downloadIdentity != identity {
            document = nil
            loadedURL = nil
            loadedRevision = nil
            downloadIdentity = identity
        }
        error = nil
        isOffline = !isConnected

        if document != nil, let loadedRevision,
           revision.map({ $0 < loadedRevision }) ?? true {
            isLoading = false
            return
        }

        // A connectivity change does not make the PDF being read out of date.
        if loadedURL == url, document != nil {
            isLoading = false
            if let revision, loadedRevision.map({ $0 < revision }) ?? true {
                loadedRevision = revision
                if let identity {
                    let accepted = await rememberDownload(identity, url, revision)
                    if !accepted {
                        let latest = await lastDownloadedPDF(identity)
                        guard !Task.isCancelled, generation == requestGeneration else { return }
                        _ = showPreferredDownload(latest, over: revision)
                    }
                }
            }
            return
        }

        isLoading = true
        defer {
            if generation == requestGeneration { isLoading = false }
        }
        do {
            let latestDownload: DownloadedPDF?
            if let identity {
                latestDownload = await lastDownloadedPDF(identity)
            } else {
                latestDownload = nil
            }
            try Task.checkCancellation()
            guard generation == requestGeneration else { return }
            // The gallery can remain suspended while this paper rebuilds in the
            // reader. Its saved metadata must not reopen an older cached URL.
            if showPreferredDownload(latestDownload, over: revision) { return }

            // Open a saved copy immediately, including an older version when a
            // rebuild has changed the URL since the last successful download.
            if document == nil {
                let saved: DownloadedPDF?
                if let data = await cachedPDF(url) {
                    saved = DownloadedPDF(url: url, data: data, revision: revision)
                } else {
                    saved = latestDownload
                }
                try Task.checkCancellation()
                guard generation == requestGeneration else { return }
                if let saved, let readable = PDFDocument(data: saved.data), readable.pageCount > 0 {
                    document = readable
                    loadedURL = saved.url
                    loadedRevision = saved.revision
                    if saved.url == url {
                        if let identity {
                            let accepted = await rememberDownload(identity, url, revision)
                            if !accepted {
                                let latest = await lastDownloadedPDF(identity)
                                try Task.checkCancellation()
                                guard generation == requestGeneration else { return }
                                _ = showPreferredDownload(latest, over: revision)
                            }
                        }
                        return
                    }
                }
            }
            let data: Data
            if isConnected {
                data = try await fetchPDF(url)
            } else if let cached = await cachedPDF(url) {
                data = cached
            } else {
                throw URLError(.notConnectedToInternet)
            }
            try Task.checkCancellation()
            guard generation == requestGeneration else { return }
            guard let replacement = PDFDocument(data: data), replacement.pageCount > 0 else {
                throw PDFCacheError.invalidPDF
            }
            if let identity {
                let accepted = await rememberDownload(identity, url, revision)
                if !accepted {
                    let latest = await lastDownloadedPDF(identity)
                    try Task.checkCancellation()
                    guard generation == requestGeneration else { return }
                    if showPreferredDownload(latest, over: revision) { return }
                }
            }
            try Task.checkCancellation()
            guard generation == requestGeneration else { return }
            document = replacement
            loadedURL = url
            loadedRevision = revision
        } catch {
            guard !Task.isCancelled, generation == requestGeneration else { return }
            self.error = isConnected
                ? error.localizedDescription
                : "This PDF hasn’t been downloaded yet. Connect to the internet to open it."
        }
    }

    private func showPreferredDownload(_ saved: DownloadedPDF?, over revision: Date?) -> Bool {
        guard let saved, let savedRevision = saved.revision,
              revision.map({ $0 <= savedRevision }) ?? true else { return false }
        if loadedURL != saved.url || document == nil {
            guard let readable = PDFDocument(data: saved.data), readable.pageCount > 0 else { return false }
            document = readable
            loadedURL = saved.url
        }
        loadedRevision = savedRevision
        return true
    }

    func cancel() {
        generation += 1
        isLoading = false
    }
}

struct PDFReaderView: View {
    let paperID: String
    let url: URL
    let revision: Date
    let findRequest: Int
    var onLoaded: ((URL) -> Void)?

    @State private var reader = PDFReaderState()
    @State private var retryAttempt = 0
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(AuthManager.self) private var authManager

    private struct LoadRequest: Equatable {
        let paperID: String
        let url: URL
        let revision: Date
        let isConnected: Bool
        let retryAttempt: Int
        let accountID: String?
    }

    var body: some View {
        VStack(spacing: 0) {
            if reader.document != nil && (reader.isLoading || reader.error != nil) {
                updateBanner
            }
            ZStack {
                // Keep the same PDFView mounted, including when connectivity changes.
                PDFViewerContainer(document: reader.document, findRequest: findRequest)
                    .opacity(reader.document == nil ? 0 : 1)
                    .accessibilityHidden(reader.document == nil)
                if reader.document == nil {
                    openingStatus
                }
            }
        }
        .background(Color(uiColor: .secondarySystemBackground))
        .task(id: LoadRequest(paperID: paperID, url: url, revision: revision, isConnected: NetworkMonitor.shared.isConnected, retryAttempt: retryAttempt, accountID: authManager.userID)) {
            let identity = authManager.userID.map { PDFDownloadIdentity(accountID: $0, paperID: paperID) }
            await reader.load(url: url, isConnected: NetworkMonitor.shared.isConnected, identity: identity, revision: revision)
        }
        .onChange(of: reader.loadedURL) { _, loadedURL in
            if let loadedURL { onLoaded?(loadedURL) }
        }
        .onDisappear { reader.cancel() }
    }

    @ViewBuilder
    private var openingStatus: some View {
        if let error = reader.error {
            ContentUnavailableView {
                Label(reader.isOffline ? "Not Available Offline" : "Unable to Open PDF",
                      systemImage: reader.isOffline ? "wifi.slash" : "doc.badge.exclamationmark")
            } description: {
                Text(error)
            } actions: {
                Button("Try Again") { retryAttempt += 1 }
                    .buttonStyle(.bordered)
            }
        } else {
            ProgressView("Opening PDF…")
                .padding()
        }
    }

    private var updateBanner: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        return layout {
            if reader.isLoading {
                ProgressView()
                    .accessibilityHidden(true)
                Text("Opening updated PDF… You can keep reading.")
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(reader.isOffline ? "Updated PDF unavailable offline" : "Couldn’t open the updated PDF")
                        .fontWeight(.medium)
                    Text("You’re reading the previous PDF.")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Retry") { retryAttempt += 1 }
                    .frame(minHeight: 44)
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
    }
}

/// Page-relative coordinates keep the reading location meaningful across rebuilt PDFs.
struct PDFReadingPosition {
    let pageIndex: Int
    let point: CGPoint
    let scaleFactor: CGFloat
    private let usesAutomaticScale: Bool
    private let pageBounds: CGRect

    init?(in view: PDFView) {
        let anchor = CGPoint(x: view.bounds.midX, y: view.bounds.minY)
        guard let document = view.document,
              let page = view.page(for: anchor, nearest: true) else { return nil }
        let index = document.index(for: page)
        guard index != NSNotFound else { return nil }
        pageIndex = index
        // currentDestination is based on the middle of the viewport; go(to:) puts
        // its point at the top. Capture the top explicitly to avoid a scroll jump.
        point = view.convert(view.bounds.origin, to: page)
        scaleFactor = view.scaleFactor
        usesAutomaticScale = view.autoScales && abs(view.scaleFactor - view.scaleFactorForSizeToFit) < 0.01
        pageBounds = page.bounds(for: view.displayBox)
    }

    func destination(in document: PDFDocument, displayBox: PDFDisplayBox) -> PDFDestination? {
        guard document.pageCount > 0,
              let page = document.page(at: min(pageIndex, document.pageCount - 1)) else { return nil }
        let bounds = page.bounds(for: displayBox)
        let pageHasSameBounds = bounds == pageBounds
        let location = CGPoint(
            x: point.x.isFinite ? (pageHasSameBounds ? point.x : min(max(point.x, bounds.minX), bounds.maxX)) : bounds.minX,
            y: point.y.isFinite ? (pageHasSameBounds ? point.y : min(max(point.y, bounds.minY), bounds.maxY)) : bounds.maxY
        )
        return PDFDestination(page: page, at: location)
    }

    func restore(in view: PDFView) {
        guard let document = view.document,
              let destination = destination(in: document, displayBox: view.displayBox) else { return }
        view.autoScales = usesAutomaticScale
        if !usesAutomaticScale {
            view.scaleFactor = max(view.minScaleFactor, min(scaleFactor, view.maxScaleFactor))
        }
        view.go(to: destination)
    }
}

struct PDFViewerContainer: UIViewRepresentable {
    let document: PDFDocument?
    let findRequest: Int

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.isFindInteractionEnabled = true
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        context.coordinator.show(document, in: view)
        if document != nil, findRequest != context.coordinator.lastFindRequest {
            context.coordinator.lastFindRequest = findRequest
            view.findInteraction.presentFindNavigator(showingReplace: false)
        }
    }

    class Coordinator {
        var lastFindRequest = 0

        func show(_ document: PDFDocument?, in view: PDFView) {
            guard view.document !== document else { return }
            let position = PDFReadingPosition(in: view)
            view.document = document
            view.layoutIfNeeded()
            position?.restore(in: view)
        }
    }
}
