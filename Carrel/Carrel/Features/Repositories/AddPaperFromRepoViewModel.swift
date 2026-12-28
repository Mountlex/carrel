import Foundation
import SwiftUI

enum Compiler: String, CaseIterable, Identifiable {
    case pdflatex
    case xelatex
    case lualatex

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .pdflatex: return "pdfLaTeX"
        case .xelatex: return "XeLaTeX"
        case .lualatex: return "LuaLaTeX"
        }
    }
}

@Observable
@MainActor
final class AddPaperFromRepoViewModel {
    let repository: Repository

    // File browser state
    private(set) var files: [RepositoryFile] = []
    private(set) var currentPath: String = ""
    private(set) var isLoadingFiles = false
    private(set) var hasLoadedFiles = false
    private(set) var loadError: String?

    // Tracked files (already added)
    private(set) var trackedFilePaths: Set<String> = []
    private var hasLoadedTrackedFiles = false
    private var loadRequestID = 0

    // Toast
    var toastMessage: ToastMessage?

    init(repository: Repository) {
        self.repository = repository
    }

    func isFileTracked(_ path: String) -> Bool {
        trackedFilePaths.contains(path)
    }

    // MARK: - Computed Properties

    var breadcrumbs: [String] {
        if currentPath.isEmpty {
            return []
        }
        return currentPath.components(separatedBy: "/")
    }

    // MARK: - File Browser

    func loadFiles(path: String? = nil) async {
        guard !Task.isCancelled else { return }
        let loadPath = path ?? currentPath
        loadRequestID += 1
        let requestID = loadRequestID

        isLoadingFiles = true
        loadError = nil
        defer {
            if requestID == loadRequestID { isLoadingFiles = false }
        }

        do {
            // Fetch files on every navigation.
            async let filesTask = ConvexService.shared.listRepositoryFiles(
                gitUrl: repository.gitUrl,
                path: loadPath.isEmpty ? nil : loadPath,
                branch: repository.defaultBranch
            )
            let trackedFiles: [TrackedFileInfo]?
            if hasLoadedTrackedFiles {
                trackedFiles = nil
            } else {
                trackedFiles = try await ConvexService.shared.listTrackedFiles(repositoryId: repository.id)
            }
            let fetchedFiles = try await filesTask

            // Ignore stale responses from older requests (rapid folder navigation).
            guard !Task.isCancelled, requestID == loadRequestID else { return }

            if let trackedFiles {
                trackedFilePaths = Set(trackedFiles.map { $0.filePath })
                hasLoadedTrackedFiles = true
            }

            // Sort: directories first, then files, alphabetically within each group
            let sorted = fetchedFiles.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory {
                    return lhs.isDirectory
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }

            // Filter to show only directories and selectable files (.tex, .pdf)
            files = sorted.filter { $0.isDirectory || $0.isSelectable }
            hasLoadedFiles = true
        } catch {
            guard !Task.isCancelled, requestID == loadRequestID else { return }
            loadError = error.userMessage
            #if DEBUG
            print("AddPaperFromRepoViewModel: Failed to load files: \(error)")
            #endif
        }
    }

    func cancelLoading() {
        loadRequestID += 1
        isLoadingFiles = false
    }

    func navigateToFolder(_ folder: RepositoryFile) async {
        guard folder.isDirectory else { return }
        currentPath = folder.path
        await loadFiles()
    }

    func navigateUp() async {
        guard !currentPath.isEmpty else { return }

        let components = currentPath.components(separatedBy: "/")
        if components.count <= 1 {
            currentPath = ""
        } else {
            currentPath = components.dropLast().joined(separator: "/")
        }

        await loadFiles()
    }

    func navigateToBreadcrumb(index: Int) async {
        let components = breadcrumbs
        guard index < components.count else { return }

        if index == -1 {
            // Navigate to root
            currentPath = ""
        } else {
            currentPath = components[0...index].joined(separator: "/")
        }

        await loadFiles()
    }
}
