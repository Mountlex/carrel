import Foundation

/// An earlier build of a paper that the server still keeps.
nonisolated struct PaperVersion: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let commitHash: String
    let commitMessage: String?
    let createdAt: Date
    let pageCount: Int?
    var isPinned: Bool
    let pdfURL: URL?

    enum CodingKeys: String, CodingKey {
        case id = "_id"
        case commitHash, commitMessage, pageCount
        case createdAt = "versionCreatedAt"
        case isPinned = "pinned"
        case pdfURL = "pdfUrl"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        commitHash = try container.decode(String.self, forKey: .commitHash)
        commitMessage = try container.decodeIfPresent(String.self, forKey: .commitMessage)
        createdAt = Date(timeIntervalSince1970: try container.decode(Double.self, forKey: .createdAt) / 1000)
        pageCount = try container.decodeIfPresent(Double.self, forKey: .pageCount).map { Int($0) }
        isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        pdfURL = try container.decodeIfPresent(String.self, forKey: .pdfURL).flatMap { URL(string: $0) }
    }
}
