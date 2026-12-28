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
                ? error.userMessage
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
    /// Off for earlier versions, which must not replace the paper's download or reading position.
    var isCurrentVersion = true
    /// A tap on the page hides everything except the document. The parent hides its own bars.
    @Binding var isFullScreen: Bool
    var onLoaded: ((URL) -> Void)?

    @State private var reader = PDFReaderState()
    @State private var controller = PDFReaderController()
    @State private var isShowingNavigator = false
    @State private var retryAttempt = 0
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverEnabled
    @Environment(\.accessibilitySwitchControlEnabled) private var isSwitchControlEnabled
    @Environment(AuthManager.self) private var authManager

    private struct LoadRequest: Equatable {
        let paperID: String
        let url: URL
        let revision: Date
        let isConnected: Bool
        let retryAttempt: Int
        let accountID: String?
    }

    private var identity: PDFDownloadIdentity? {
        guard isCurrentVersion else { return nil }
        return authManager.userID.map { PDFDownloadIdentity(accountID: $0, paperID: paperID) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if reader.document != nil && (reader.isLoading || reader.error != nil) {
                updateBanner
            }
            ZStack {
                // Keep the same PDFView mounted, including when connectivity changes.
                PDFViewerContainer(
                    document: reader.document, findRequest: findRequest, controller: controller,
                    identity: identity, onTap: toggleFullScreen
                )
                    .opacity(reader.document == nil ? 0 : 1)
                    .accessibilityHidden(reader.document == nil)
                if reader.document == nil {
                    openingStatus
                }
            }
            .ignoresSafeArea(edges: isFullScreen ? .bottom : [])
            .overlay(alignment: .bottomTrailing) {
                if reader.document != nil, controller.pageCount > 1, !isFullScreen { pageButton }
            }
            .overlay(alignment: .bottomLeading) {
                // Stays in full screen: a citation is most likely tapped there.
                if reader.document != nil, let page = controller.returnPageIndex { backButton(page: page) }
            }
        }
        // Without a tap on the page there would be no way to bring the controls back.
        .onChange(of: needsVisibleControls) { _, isNeeded in
            if isNeeded { isFullScreen = false }
        }
        .sheet(isPresented: $isShowingNavigator) { PDFNavigatorSheet(controller: controller) }
        .background(Color(uiColor: .secondarySystemBackground))
        .task(id: LoadRequest(paperID: paperID, url: url, revision: revision, isConnected: NetworkMonitor.shared.isConnected, retryAttempt: retryAttempt, accountID: authManager.userID)) {
            await reader.load(url: url, isConnected: NetworkMonitor.shared.isConnected, identity: identity, revision: revision)
        }
        .onChange(of: reader.loadedURL) { _, loadedURL in
            if let loadedURL { onLoaded?(loadedURL) }
        }
        .onDisappear { reader.cancel() }
    }

    private var needsVisibleControls: Bool { isVoiceOverEnabled || isSwitchControlEnabled }

    private func toggleFullScreen() {
        guard isFullScreen || !needsVisibleControls else { return }
        withAnimation(reduceMotion ? nil : GlassTheme.quickMotion) { isFullScreen.toggle() }
    }

    private func backButton(page: Int) -> some View {
        Button {
            controller.goBack()
        } label: {
            Label("Page \(page + 1)", systemImage: "arrow.uturn.backward")
                .font(.footnote.weight(.medium))
                .monospacedDigit()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
        }
        .buttonStyle(.capsuleLiquidGlass)
        .keyboardShortcut("[", modifiers: .command)
        .padding(12)
        .accessibilityLabel("Back to page \(page + 1)")
        .accessibilityHint("Return to where you were reading")
        .accessibilityIdentifier("reader_back_button")
    }

    private var pageButton: some View {
        Button {
            isShowingNavigator = true
        } label: {
            Text("\(controller.pageIndex + 1) / \(controller.pageCount)")
                .font(.footnote.weight(.medium))
                .monospacedDigit()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
        }
        .buttonStyle(.capsuleLiquidGlass)
        .padding(12)
        .accessibilityLabel("Page \(controller.pageIndex + 1) of \(controller.pageCount)")
        .accessibilityHint("Go to a page or section")
        .accessibilityIdentifier("reader_page_button")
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
struct PDFReadingPosition: Codable, Equatable {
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

    /// Whether the view has jumped, as opposed to settling by a few points.
    func isElsewhere(than other: PDFReadingPosition) -> Bool {
        pageIndex != other.pageIndex || abs(point.y - other.point.y) > 24 || abs(point.x - other.point.x) > 24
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

/// Keeps the text where it is on the screen when bars above the document appear or disappear.
final class ReaderPDFView: PDFView {
    private var topEdge: CGFloat?
    private var layoutWidth: CGFloat = 0

    override func layoutSubviews() {
        let scrollView = Self.scrollView(in: self)
        let offset = scrollView?.contentOffset
        // The first page stays attached to the top edge instead.
        let isAtStart = scrollView.map { $0.contentOffset.y <= 1 - $0.adjustedContentInset.top } ?? true
        super.layoutSubviews()

        // Measured inside the screen's own view: a sheet moves and scales everything around it.
        guard let screen = Self.screen(of: self) else { return }
        let newEdge = convert(bounds.origin, to: screen).y
        defer { (topEdge, layoutWidth) = (newEdge, bounds.width) }
        // A new width, for example after a rotation, also changes the scale. PDFKit keeps the position then.
        guard let topEdge, layoutWidth == bounds.width, newEdge != topEdge,
              let scrollView, let offset, document != nil, !isAtStart else { return }
        let insets = scrollView.adjustedContentInset
        let end = scrollView.contentSize.height + insets.bottom - scrollView.bounds.height
        scrollView.contentOffset.y = max(min(offset.y + newEdge - topEdge, end), -insets.top)
    }

    fileprivate static func scrollView(in view: UIView) -> UIScrollView? {
        for subview in view.subviews {
            if let match = subview as? UIScrollView ?? scrollView(in: subview) { return match }
        }
        return nil
    }

    private static func screen(of view: UIView) -> UIView? {
        var responder: UIResponder? = view
        while let next = responder?.next {
            if let controller = next as? UIViewController { return controller.view }
            responder = next
        }
        return nil
    }
}

struct PDFViewerContainer: UIViewRepresentable {
    let document: PDFDocument?
    let findRequest: Int
    var controller: PDFReaderController?
    /// The reading position is remembered for this paper. Nil leaves saved positions alone.
    var identity: PDFDownloadIdentity?
    /// Called for a tap that has no meaning in the document itself
    var onTap: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PDFView {
        let view = ReaderPDFView()
        view.isFindInteractionEnabled = true
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        context.coordinator.observe(view)
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {
        context.coordinator.controller = controller
        context.coordinator.identity = identity
        context.coordinator.onTap = onTap
        context.coordinator.show(document, in: view)
        if document != nil, findRequest != context.coordinator.lastFindRequest {
            context.coordinator.lastFindRequest = findRequest
            view.findInteraction.presentFindNavigator(showingReplace: false)
        }
    }

    static func dismantleUIView(_ view: PDFView, coordinator: Coordinator) {
        coordinator.savePosition()
    }

    class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var lastFindRequest = 0
        var onTap: (() -> Void)?
        var controller: PDFReaderController?
        var identity: PDFDownloadIdentity?
        private let positions: PDFReadingPositionStore
        private weak var view: PDFView?
        private var isShowingDocument = false
        private var touchStart: PDFReturnPoint?
        private var touchHasOwnMeaning = false
        /// A tapped link that PDFKit has not followed yet
        private var pendingLink: (start: PDFReturnPoint, tappedAt: ContinuousClock.Instant)?

        init(positions: PDFReadingPositionStore = .shared) {
            self.positions = positions
        }

        func observe(_ view: PDFView) {
            self.view = view
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(pageChanged), name: .PDFViewPageChanged, object: view)
            center.addObserver(self, selector: #selector(historyChanged), name: .PDFViewChangedHistory, object: view)
            center.addObserver(self, selector: #selector(savePosition), name: UIApplication.willResignActiveNotification, object: nil)
            let tap = UITapGestureRecognizer(target: self, action: #selector(tapped))
            tap.delegate = self
            tap.cancelsTouchesInView = false
            view.addGestureRecognizer(tap)
        }

        // MARK: Taps

        /// PDFKit only announces links inside the document after it followed them.
        /// Note the position when the finger goes down: a tap cannot scroll, so any later difference is a jump.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let view else { return false }
            pendingLink = nil
            // This touch only stops the scrolling.
            if let scrollView = ReaderPDFView.scrollView(in: view), scrollView.isDecelerating || scrollView.isDragging { return false }
            touchStart = PDFReturnPoint(in: view)
            touchHasOwnMeaning = view.currentSelection != nil || view.findInteraction.isFindNavigatorVisible
                || view.areaOfInterest(for: touch.location(in: view)).contains(.linkArea)
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }

        /// Wait for a double tap, which zooms.
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer, shouldRequireFailureOf other: UIGestureRecognizer
        ) -> Bool {
            (other as? UITapGestureRecognizer).map { $0.numberOfTapsRequired > 1 } ?? false
        }

        @objc private func tapped() {
            guard let start = touchStart else { return }
            touchStart = nil
            // Also reported at the end of a long press, which selects text.
            if view?.currentSelection != nil { return }
            if hasMoved(from: start) {
                controller?.didJump(from: start)
            } else if touchHasOwnMeaning {
                pendingLink = (start, .now)
            } else {
                onTap?()
            }
        }

        @objc private func historyChanged() {
            guard let link = pendingLink else { return }
            pendingLink = nil
            // Links to a website do not change the history. A later jump must not count as one of them.
            guard .now - link.tappedAt < .seconds(1), hasMoved(from: link.start) else { return }
            controller?.didJump(from: link.start)
        }

        private func hasMoved(from start: PDFReturnPoint) -> Bool {
            guard let view, let position = PDFReadingPosition(in: view) else { return false }
            return position.isElsewhere(than: start.position)
        }

        @objc private func pageChanged() {
            // PDFKit can report this during a SwiftUI update, which must not change observed state.
            Task { controller?.updatePage() }
            savePosition()
        }

        @objc func savePosition() {
            guard !isShowingDocument, let identity, let view, !view.bounds.isEmpty, let position = PDFReadingPosition(in: view) else { return }
            positions.save(position, for: identity)
        }

        func show(_ document: PDFDocument?, in view: PDFView) {
            guard view.document !== document else { return }
            // Showing the document reports its first page. That must not replace the saved position.
            isShowingDocument = true
            defer { isShowingDocument = false }
            let position = PDFReadingPosition(in: view) ?? identity.flatMap { positions.position(for: $0) }
            view.document = document
            view.layoutIfNeeded()
            position?.restore(in: view)
            guard document != nil else { return }
            Task { controller?.attach(view) }
        }
    }
}
