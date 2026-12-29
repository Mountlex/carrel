import PDFKit
import SwiftUI

nonisolated struct PDFOutlineItem: Identifiable, Equatable {
    let id: Int
    let title: String
    let level: Int
    let pageIndex: Int
}

/// The place that was being read before a jump, for example to the bibliography.
struct PDFReturnPoint {
    let position: PDFReadingPosition
    /// The page shown by the page button, which can differ from the page at the top edge
    let pageIndex: Int

    init?(in view: PDFView) {
        guard let position = PDFReadingPosition(in: view), let document = view.document,
              let page = view.currentPage else { return nil }
        let index = document.index(for: page)
        guard index != NSNotFound else { return nil }
        self.position = position
        pageIndex = index
    }

    func restore(in view: PDFView) {
        position.restore(in: view)
        // PDFKit takes the page of a destination for the current one, here the page at the top edge.
        // Name the page that was being read instead, at the same place.
        guard let page = view.document?.page(at: pageIndex), page != view.currentPage else { return }
        view.go(to: PDFDestination(page: page, at: view.convert(view.bounds.origin, to: page)))
    }
}

/// Page and table-of-contents state of the visible PDF.
@Observable
@MainActor
final class PDFReaderController {
    private static let returnPointLimit = 20

    private(set) var pageIndex = 0
    private(set) var pageCount = 0
    private(set) var outline: [PDFOutlineItem] = []
    /// Newest last. PDFKit's own history also contains the jump that restores the saved position.
    private var returnPoints: [PDFReturnPoint] = []
    /// The page that Back leads to, or nil when there is nothing to go back to
    var returnPageIndex: Int? { returnPoints.last?.pageIndex }
    @ObservationIgnored private weak var view: PDFView?
    @ObservationIgnored private var destinations: [PDFDestination] = []

    func attach(_ view: PDFView) {
        self.view = view
        pageCount = view.document?.pageCount ?? 0
        // A rebuilt paper can be shorter.
        returnPoints.removeAll { $0.pageIndex >= pageCount }
        outline = []
        destinations = []
        if let root = view.document?.outlineRoot { collectOutline(root, level: 0) }
        updatePage()
    }

    func updatePage() {
        guard let view, let document = view.document, let page = view.currentPage else { return }
        let index = document.index(for: page)
        guard index != NSNotFound, index != pageIndex else { return }
        pageIndex = index
        // The reader found the way back without the button.
        if index == returnPageIndex { returnPoints.removeLast() }
    }

    func goToPage(_ index: Int) {
        guard pageCount > 0, let page = view?.document?.page(at: min(max(index, 0), pageCount - 1)) else { return }
        jump { $0.go(to: page) }
    }

    func go(to item: PDFOutlineItem) {
        guard destinations.indices.contains(item.id) else { return }
        jump { $0.go(to: destinations[item.id]) }
    }

    /// Return to where the last jump started, with the same zoom.
    func goBack() {
        guard let view, let last = returnPoints.popLast() else { return }
        last.restore(in: view)
        updatePage()
    }

    /// Remember where a jump started. Links in the document report theirs after PDFKit followed them.
    func didJump(from start: PDFReturnPoint) {
        returnPoints.append(start)
        if returnPoints.count > Self.returnPointLimit { returnPoints.removeFirst() }
    }

    private func jump(_ move: (PDFView) -> Void) {
        guard let view else { return }
        let start = PDFReturnPoint(in: view)
        move(view)
        if let start, let end = PDFReadingPosition(in: view), end.isElsewhere(than: start.position) { didJump(from: start) }
    }

    private func collectOutline(_ parent: PDFOutline, level: Int) {
        guard let document = view?.document else { return }
        for index in 0..<parent.numberOfChildren {
            guard let child = parent.child(at: index) else { continue }
            let destination = child.destination ?? (child.action as? PDFActionGoTo)?.destination
            if let destination, let page = destination.page, let title = child.label, !title.isEmpty {
                let pageIndex = document.index(for: page)
                if pageIndex != NSNotFound {
                    outline.append(PDFOutlineItem(id: destinations.count, title: title, level: level, pageIndex: pageIndex))
                    destinations.append(destination)
                }
            }
            collectOutline(child, level: level + 1)
        }
    }
}

/// Jump to a page or a section.
struct PDFNavigatorSheet: View {
    let controller: PDFReaderController
    @State private var pageText = ""
    @Environment(\.dismiss) private var dismiss

    private var requestedPage: Int? {
        Int(pageText.trimmingCharacters(in: .whitespaces)).flatMap { (1...max(controller.pageCount, 1)).contains($0) ? $0 : nil }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        TextField("Page number", text: $pageText)
                            // On iPad, the number pad swallows the first tap on Go. This one also has a return key.
                            .keyboardType(.numbersAndPunctuation)
                            .submitLabel(.go)
                            .onSubmit(goToRequestedPage)
                        Button("Go", action: goToRequestedPage)
                            .buttonStyle(.borderless)
                            .disabled(requestedPage == nil)
                    }
                    .frame(minHeight: 44)
                } header: {
                    Text("Go to Page")
                } footer: {
                    Text("Page \(controller.pageIndex + 1) of \(controller.pageCount)")
                }

                if !controller.outline.isEmpty {
                    Section("Contents") {
                        ForEach(controller.outline) { item in
                            Button {
                                controller.go(to: item)
                                dismiss()
                            } label: {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(item.title)
                                        .foregroundStyle(.primary)
                                        .padding(.leading, CGFloat(min(item.level, 4)) * 16)
                                    Spacer()
                                    Text("\(item.pageIndex + 1)")
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(item.title), page \(item.pageIndex + 1)")
                            .accessibilityAddTraits(.isButton)
                        }
                    }
                }
            }
            .navigationTitle("Navigate")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func goToRequestedPage() {
        guard let requestedPage else { return }
        controller.goToPage(requestedPage - 1)
        dismiss()
    }
}
