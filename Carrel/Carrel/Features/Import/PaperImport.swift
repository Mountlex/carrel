import PDFKit
import UIKit

/// A PDF the user picked or sent to Carrel, before it is added to the library.
nonisolated struct ImportedPDF: Identifiable, Equatable, Sendable {
    let id = UUID()
    let suggestedTitle: String
    let data: Data

    /// Read a file the user chose, and remove the copy iOS made when it came from another app.
    @concurrent static func read(
        from url: URL, inbox: URL = .documentsDirectory.appendingPathComponent("Inbox")
    ) async throws -> ImportedPDF {
        let isScoped = url.startAccessingSecurityScopedResource()
        defer {
            if isScoped { url.stopAccessingSecurityScopedResource() }
            if url.deletingLastPathComponent().resolvingSymlinksInPath().path == inbox.resolvingSymlinksInPath().path {
                try? FileManager.default.removeItem(at: url)
            }
        }
        let limit = PDFCache.defaultMaxFileSize
        if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > limit { throw PDFImportError.tooLarge }
        let data = try Data(contentsOf: url)
        guard data.count <= limit else { throw PDFImportError.tooLarge }
        guard let document = PDFDocument(data: data) else { throw PDFImportError.notReadable }
        guard !document.isLocked else { throw PDFImportError.passwordProtected }
        guard document.pageCount > 0 else { throw PDFImportError.notReadable }
        return ImportedPDF(suggestedTitle: url.deletingPathExtension().lastPathComponent, data: data)
    }

    /// The first page as a PNG, at the size the website uses for previews
    @concurrent func thumbnail() async -> Data? {
        guard let page = PDFDocument(data: data)?.page(at: 0) else { return nil }
        let size = page.bounds(for: .cropBox).size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = min(800 / size.width, 1200 / size.height, 3)
        return page.thumbnail(of: CGSize(width: size.width * scale, height: size.height * scale), for: .cropBox).pngData()
    }
}

nonisolated enum PDFImportError: LocalizedError {
    case notReadable, passwordProtected, tooLarge

    var errorDescription: String? {
        switch self {
        case .notReadable: "This file is not a readable PDF."
        case .passwordProtected: "Password-protected PDFs can’t be added."
        case .tooLarge: "PDFs can be up to 50 MB."
        }
    }
}

@Observable
@MainActor
final class PaperImportViewModel {
    typealias Upload = @MainActor (Data, String) async throws -> String
    typealias CreatePaper = @MainActor (_ title: String, _ pdf: String, _ thumbnail: String?, _ size: Int) async throws -> String

    let file: ImportedPDF
    var title: String
    private(set) var thumbnail: Data?
    private(set) var isAdding = false
    private(set) var error: String?
    private let upload: Upload
    private let createPaper: CreatePaper
    /// Kept so that trying again does not upload the same file twice
    private var storedPDF: String?
    private var storedThumbnail: String?

    init(file: ImportedPDF, userID: String, upload: Upload? = nil, createPaper: CreatePaper? = nil) {
        self.file = file
        title = file.suggestedTitle
        self.upload = upload ?? { try await ConvexService.shared.uploadFile($0, contentType: $1) }
        self.createPaper = createPaper ?? { title, pdf, thumbnail, size in
            try await ConvexService.shared.addUploadedPaper(
                userID: userID, title: title, pdfStorageID: pdf, thumbnailStorageID: thumbnail, fileSize: size
            )
        }
    }

    var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    var canAdd: Bool { !isAdding && !trimmedTitle.isEmpty }

    func loadThumbnail() async {
        thumbnail = await file.thumbnail()
    }

    /// - Returns: the ID of the new paper, or nil if it could not be added
    func add() async -> String? {
        guard canAdd else { return nil }
        isAdding = true
        error = nil
        defer { isAdding = false }
        do {
            if thumbnail == nil { await loadThumbnail() }
            // The preview is optional. The paper is not.
            if storedThumbnail == nil, let thumbnail { storedThumbnail = try? await upload(thumbnail, "image/png") }
            let pdf = if let storedPDF { storedPDF } else { try await upload(file.data, "application/pdf") }
            storedPDF = pdf
            try Task.checkCancellation()
            return try await createPaper(trimmedTitle, pdf, storedThumbnail, file.data.count)
        } catch {
            guard !Task.isCancelled else { return nil }
            self.error = "Couldn’t add this paper. \(error.userMessage)"
            return nil
        }
    }
}
