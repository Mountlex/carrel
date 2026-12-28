import SwiftUI

/// Gives the document the whole iPad window while retaining the iPhone sheet.
private struct PaperReaderPresentation<Item: Identifiable, PresentedContent: View>: ViewModifier {
    @Binding var item: Item?
    let onDismiss: (() -> Void)?
    let presentedContent: (Item) -> PresentedContent

    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            // Unlike a sheet, an open cover keeps its state when another item replaces the first.
            content.fullScreenCover(item: $item, onDismiss: onDismiss) { presentedContent($0).id($0.id) }
        } else {
            content.sheet(item: $item, onDismiss: onDismiss, content: presentedContent)
        }
    }
}

extension View {
    /// Hides the bars around a document while it is read in full screen.
    func readerFullScreen(_ isFullScreen: Bool) -> some View {
        toolbarVisibility(isFullScreen ? .hidden : .automatic, for: .navigationBar)
            .statusBarHidden(isFullScreen)
            .persistentSystemOverlays(isFullScreen ? .hidden : .automatic)
    }

    func paperReaderPresentation<Item: Identifiable, PresentedContent: View>(
        item: Binding<Item?>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> PresentedContent
    ) -> some View {
        modifier(PaperReaderPresentation(item: item, onDismiss: onDismiss, presentedContent: content))
    }
}
