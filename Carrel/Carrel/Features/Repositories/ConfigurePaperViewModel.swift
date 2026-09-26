import Foundation
import Observation

nonisolated struct NewPaperRequest: Equatable, Sendable {
    let repositoryID: String
    let filePath: String
    let title: String
    let pdfSourceType: String
    let compiler: String?
}

@Observable
@MainActor
final class ConfigurePaperViewModel {
    typealias CreatePaper = @MainActor (NewPaperRequest) async throws -> String

    var title: String
    var compiler: Compiler = .pdflatex
    private(set) var isAdding = false
    private(set) var error: String?
    private(set) var createdPaperID: String?

    let filePath: String
    private let repositoryID: String
    private let createPaper: CreatePaper
    private var isActive = true
    private var generation = 0

    init(repositoryID: String, filePath: String, createPaper: CreatePaper? = nil) {
        self.repositoryID = repositoryID
        self.filePath = filePath
        self.createPaper = createPaper ?? { request in
            try await ConvexService.shared.addTrackedFile(
                repositoryId: request.repositoryID,
                filePath: request.filePath,
                title: request.title,
                pdfSourceType: request.pdfSourceType,
                compiler: request.compiler
            ).paperId
        }
        let filename = filePath.split(separator: "/").last.map(String.init) ?? filePath
        title = (filename as NSString).deletingPathExtension
    }

    var isTexFile: Bool { filePath.lowercased().hasSuffix(".tex") }
    var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canAddPaper: Bool { isActive && !isAdding && createdPaperID == nil && !trimmedTitle.isEmpty }

    /// Returns a navigation handoff only while this form still belongs to the user.
    /// A submitted server mutation may finish even if the account/view disappears.
    func addPaper(shouldContinue: @MainActor () -> Bool = { true }) async -> String? {
        guard isActive, shouldContinue(), !Task.isCancelled, !isAdding, createdPaperID == nil else { return nil }
        guard !trimmedTitle.isEmpty else {
            error = "Enter a title for this paper."
            return nil
        }

        let request = NewPaperRequest(
            repositoryID: repositoryID,
            filePath: filePath,
            title: trimmedTitle,
            pdfSourceType: isTexFile ? "compile" : "committed",
            compiler: isTexFile ? compiler.rawValue : nil
        )
        let requestGeneration = generation
        isAdding = true
        error = nil
        defer { if generation == requestGeneration { isAdding = false } }

        do {
            let paperID = try await createPaper(request)
            guard isActive, shouldContinue(), !Task.isCancelled, generation == requestGeneration else { return nil }
            createdPaperID = paperID
            return paperID
        } catch {
            guard isActive, shouldContinue(), !Task.isCancelled, generation == requestGeneration else { return nil }
            self.error = error.localizedDescription.localizedCaseInsensitiveContains("already exists")
                ? "This file is already in your library. Open it from Papers instead."
                : "Couldn’t add this paper. Your entries are kept so you can try again. \(error.localizedDescription)"
            return nil
        }
    }

    func leave() {
        isActive = false
        generation += 1
        isAdding = false
    }
}
