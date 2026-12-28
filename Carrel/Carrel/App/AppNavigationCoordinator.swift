import Foundation

@Observable
@MainActor
final class AppNavigationCoordinator {
    static let shared = AppNavigationCoordinator()

    enum Tab: Hashable {
        case papers
        case repositories
        case settings
    }

    var selectedTab: Tab = .papers
    private(set) var pendingPaperID: String?
    private(set) var pendingPaperBuildOnOpen = false
    /// A PDF waiting to be added. It stays here until the user has signed in.
    var importedPDF: ImportedPDF?
    var importError: String?
    var isAddingRepository = false

    private init() {}

    func openPaper(id: String, buildOnOpen: Bool = false) {
        selectedTab = .papers
        pendingPaperBuildOnOpen = buildOnOpen
        pendingPaperID = id
    }

    func consumePendingPaper(id: String) {
        guard pendingPaperID == id else { return }
        pendingPaperID = nil
        pendingPaperBuildOnOpen = false
    }

    func addRepository() {
        selectedTab = .repositories
        isAddingRepository = true
    }

    /// Forget everything that was started by the account that just signed out.
    func reset() {
        pendingPaperID = nil
        pendingPaperBuildOnOpen = false
        importedPDF = nil
        importError = nil
        isAddingRepository = false
    }

    /// Read a PDF chosen in Carrel or sent from another app.
    func importPDF(from url: URL) async {
        guard url.isFileURL else { return }
        do {
            let file = try await ImportedPDF.read(from: url)
            selectedTab = .papers
            // The form to add the PDF cannot appear on top of another one.
            isAddingRepository = false
            importedPDF = file
        } catch {
            importError = error.localizedDescription
        }
    }
}
