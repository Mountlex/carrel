import SwiftUI

/// What the long-press menu of a paper offers.
nonisolated struct PaperMenuOptions: Equatable, Sendable {
    var canBuild = false
    var isBuilding = false
    var isKeptOffline = false
    var canKeepOffline = false
    var isDeleting = false
}

enum PaperMenuAction {
    case build(force: Bool)
    case keepOffline(Bool)
    case delete
}

/// A paper in the gallery with its long-press menu.
///
/// iOS drops a touch on an open menu when the menu is rebuilt under the finger. The library changes often,
/// for example with every step of a build, so this view is only updated when the menu itself changes.
/// `PaperCard` belongs into a view of its own that follows the library, and the actions look up the paper.
struct GalleryPaperItem<Card: View>: View, Equatable {
    let paperID: String
    let options: PaperMenuOptions
    let isOpening: Bool
    let open: () -> Void
    let perform: (PaperMenuAction) -> Void
    @ViewBuilder let card: () -> Card
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.paperID == rhs.paperID && lhs.options == rhs.options && lhs.isOpening == rhs.isOpening
    }

    var body: some View {
        Button(action: open) {
            card()
                .scaleEffect(isOpening ? 0.97 : 1.0)
                .opacity(isOpening ? 0.68 : 1.0)
                .animation(reduceMotion ? nil : GlassTheme.quickMotion, value: isOpening)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("gallery_paper_card_\(paperID)")
        .accessibilityAddTraits(.isButton)
        .contextMenu {
            if options.canBuild {
                Button("Update PDF", systemImage: "arrow.clockwise") { perform(.build(force: false)) }
                    .disabled(options.isBuilding)
                Button("Rebuild PDF", systemImage: "hammer") { perform(.build(force: true)) }
                    .disabled(options.isBuilding)
            }

            if options.isKeptOffline {
                Button("Stop Keeping Offline", systemImage: "arrow.down.circle.fill") { perform(.keepOffline(false)) }
            } else {
                Button("Keep Offline", systemImage: "arrow.down.circle") { perform(.keepOffline(true)) }
                    .disabled(!options.canKeepOffline)
            }

            Divider()

            Button(options.isDeleting ? "Deleting..." : "Delete",
                   systemImage: options.isDeleting ? "hourglass" : "trash", role: .destructive) { perform(.delete) }
                .disabled(options.isDeleting)
        }
    }
}

/// The card of a paper, kept up to date with the library.
struct GalleryPaperCard: View {
    /// Shown until the library has a newer state
    let paper: Paper
    let viewModel: GalleryViewModel
    @Environment(AuthManager.self) private var authManager

    var body: some View {
        let paper = viewModel.paper(id: paper.id) ?? paper
        PaperCard(
            paper: paper,
            isSyncing: viewModel.isPaperBuilding(paper),
            isOffline: !NetworkMonitor.shared.isConnected || authManager.isUsingCachedSession,
            isCached: viewModel.isPaperCached(paper.id),
            isPreviousVersionCached: viewModel.isPreviousVersionCached(paper.id),
            isKeptOffline: viewModel.keptOfflinePaperIDs.contains(paper.id)
        )
    }
}
