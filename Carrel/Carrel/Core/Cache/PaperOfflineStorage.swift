import Foundation

/// "Keep Offline" as offered in the library and in the reader.
@MainActor
enum PaperOfflineStorage {
    /// - Returns: the outcome, ready to show to the user
    static func setKept(_ keep: Bool, paper: Paper, identity: PDFDownloadIdentity) async -> ToastMessage {
        guard keep else {
            await PDFCache.shared.stopKeepingOffline(identity)
            return ToastMessage(text: "No longer kept offline", type: .info)
        }
        guard let url = paper.pdfUrl.flatMap({ URL(string: $0) }) else {
            return ToastMessage(text: "This paper doesn’t have a PDF yet", type: .error)
        }
        do {
            try await PDFCache.shared.keepOffline(identity, url: url, revision: paper.updatedAt)
            return ToastMessage(text: "This paper stays available offline", type: .success)
        } catch {
            return ToastMessage(
                text: NetworkMonitor.shared.isConnected
                    ? "Couldn’t download this paper. Try again."
                    : "Connect to the internet to keep this paper offline.",
                type: .error
            )
        }
    }
}
