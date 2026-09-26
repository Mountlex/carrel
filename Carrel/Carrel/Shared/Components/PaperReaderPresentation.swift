import SwiftUI

/// Gives the document the whole iPad window while retaining the iPhone sheet.
private struct PaperReaderPresentation<Item: Identifiable, PresentedContent: View>: ViewModifier {
    @Binding var item: Item?
    let onDismiss: (() -> Void)?
    let presentedContent: (Item) -> PresentedContent

    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            content.fullScreenCover(item: $item, onDismiss: onDismiss, content: presentedContent)
        } else {
            content.sheet(item: $item, onDismiss: onDismiss, content: presentedContent)
        }
    }
}

extension View {
    func paperReaderPresentation<Item: Identifiable, PresentedContent: View>(
        item: Binding<Item?>,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> PresentedContent
    ) -> some View {
        modifier(PaperReaderPresentation(item: item, onDismiss: onDismiss, presentedContent: content))
    }
}
