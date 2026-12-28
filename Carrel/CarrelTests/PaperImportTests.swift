import Foundation
import PDFKit
import Testing
import UIKit
@testable import Carrel

@MainActor
struct PaperImportTests {
    @Test func readingAFileSuggestsItsNameAndKeepsTheOriginal() async throws {
        let file = try write(pdfData(), named: "My Paper.pdf")
        let imported = try await ImportedPDF.read(from: file)
        #expect(imported.suggestedTitle == "My Paper")
        #expect(imported.data == (try Data(contentsOf: file)))
        let thumbnail = try #require(await imported.thumbnail().flatMap { UIImage(data: $0) })
        #expect(thumbnail.size.width <= 800 && thumbnail.size.height <= 1200)
        #expect(thumbnail.size.width > 100)
    }

    @Test func onlyTheCopyThatIOSMadeIsRemoved() async throws {
        let copy = try write(pdfData(), named: "Shared.pdf", folder: "Inbox")
        _ = try await ImportedPDF.read(from: copy, inbox: copy.deletingLastPathComponent())
        #expect(!FileManager.default.fileExists(atPath: copy.path))

        let original = try write(pdfData(), named: "Mine.pdf", folder: "Inbox")
        _ = try await ImportedPDF.read(from: original)
        #expect(FileManager.default.fileExists(atPath: original.path))
    }

    @Test func unreadableAndProtectedFilesAreRejected() async throws {
        let text = try write(Data("not a pdf".utf8), named: "fake.pdf")
        await #expect(throws: PDFImportError.notReadable) { try await ImportedPDF.read(from: text) }

        let locked = try write(Data(), named: "locked.pdf")
        try #require(PDFDocument(data: pdfData())).write(to: locked, withOptions: [
            .userPasswordOption: "secret", .ownerPasswordOption: "owner",
        ])
        await #expect(throws: PDFImportError.passwordProtected) { try await ImportedPDF.read(from: locked) }
    }

    @Test func aFailedAddCanBeRetriedWithoutUploadingAgain() async throws {
        var uploads: [String] = []
        var created: [(title: String, pdf: String, thumbnail: String?)] = []
        var attempts = 0
        let model = PaperImportViewModel(
            file: ImportedPDF(suggestedTitle: "Draft", data: pdfData()), userID: "user",
            upload: { _, type in
                uploads.append(type)
                return "stored-\(uploads.count)"
            },
            createPaper: { title, pdf, thumbnail, _ in
                attempts += 1
                if attempts == 1 { throw URLError(.networkConnectionLost) }
                created.append((title, pdf, thumbnail))
                return "paper"
            }
        )
        model.title = "  Final title "
        #expect(await model.add() == nil)
        #expect(model.error != nil)
        #expect(await model.add() == "paper")
        #expect(model.error == nil)
        #expect(uploads == ["image/png", "application/pdf"])
        #expect(created.first?.title == "Final title")
        #expect(created.first?.pdf == "stored-2")
        #expect(created.first?.thumbnail == "stored-1")
    }

    @Test func aFailedPreviewDoesNotStopTheUpload() async {
        var thumbnails: [String?] = []
        let model = PaperImportViewModel(
            file: ImportedPDF(suggestedTitle: "Draft", data: pdfData()), userID: "user",
            upload: { _, type in
                if type == "image/png" { throw URLError(.timedOut) }
                return "pdf"
            },
            createPaper: { _, _, thumbnail, _ in
                thumbnails.append(thumbnail)
                return "paper"
            }
        )
        #expect(await model.add() == "paper")
        #expect(thumbnails == [nil])
    }

    @Test func aBlankTitleCannotBeAdded() async {
        let model = PaperImportViewModel(
            file: ImportedPDF(suggestedTitle: "Draft", data: pdfData()), userID: "user",
            upload: { _, _ in Issue.record("A paper without a title was uploaded"); return "" },
            createPaper: { _, _, _, _ in "" }
        )
        model.title = "   "
        #expect(!model.canAdd)
        #expect(await model.add() == nil)
    }

    private func write(_ data: Data, named name: String, folder: String = "Files") throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent(name)
        try data.write(to: file)
        return file
    }

    private func pdfData() -> Data {
        UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
            context.beginPage()
            ("Imported paper" as NSString).draw(at: CGPoint(x: 20, y: 20), withAttributes: nil)
        }
    }
}
