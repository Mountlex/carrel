import Foundation

nonisolated struct Paper: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let title: String?
    let authors: [String]?
    let pdfUrl: String?
    let thumbnailUrl: String?
    let isUpToDate: Bool?
    let buildStatus: String?
    let isPublic: Bool
    let shareSlug: String?
    let repositoryId: String?
    let repositoryName: String?
    let trackedFileId: String?
    let compilationProgress: String?
    let lastSyncError: String?
    let lastSyncedAt: Date?
    let lastAffectedCommitTime: Date?
    let lastAffectedCommitAuthor: String?
    let createdAt: Date
    let updatedAt: Date

    /// Only papers that come from a tracked repository file can be built. Uploads cannot.
    var canBuild: Bool { repositoryId != nil && trackedFileId != nil }

    /// The time used to order the library: the last source change, or when an upload was added.
    var sortDate: Date { repositoryId == nil ? createdAt : (lastAffectedCommitTime ?? updatedAt) }

    // Derive status from isUpToDate, buildStatus, and lastSyncError (matches web app)
    var status: PaperStatus {
        if buildStatus == "building" { return .building }
        if let error = lastSyncError, !error.isEmpty { return .error }
        if isUpToDate == true { return .synced }
        if isUpToDate == false { return .pending }
        if isUpToDate == nil { return .uploaded }
        return .unknown
    }

    enum CodingKeys: String, CodingKey {
        case id = "_id"
        case title, authors, pdfUrl, thumbnailUrl
        case isUpToDate, buildStatus
        case isPublic, shareSlug, repositoryId, repositoryName, trackedFileId
        case compilationProgress, lastSyncError
        case lastSyncedAt, lastAffectedCommitTime, lastAffectedCommitAuthor
        case createdAt, updatedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decodeIfPresent(String.self, forKey: .title)
        authors = try container.decodeIfPresent([String].self, forKey: .authors)
        pdfUrl = try container.decodeIfPresent(String.self, forKey: .pdfUrl)
        thumbnailUrl = try container.decodeIfPresent(String.self, forKey: .thumbnailUrl)
        isUpToDate = try container.decodeIfPresent(Bool.self, forKey: .isUpToDate)
        buildStatus = try container.decodeIfPresent(String.self, forKey: .buildStatus)
        isPublic = try container.decodeIfPresent(Bool.self, forKey: .isPublic) ?? false
        shareSlug = try container.decodeIfPresent(String.self, forKey: .shareSlug)
        repositoryId = try container.decodeIfPresent(String.self, forKey: .repositoryId)
        repositoryName = try container.decodeIfPresent(String.self, forKey: .repositoryName)
        trackedFileId = try container.decodeIfPresent(String.self, forKey: .trackedFileId)
        compilationProgress = try container.decodeIfPresent(String.self, forKey: .compilationProgress)
        lastSyncError = try container.decodeIfPresent(String.self, forKey: .lastSyncError)

        // Parse timestamps (Convex sends milliseconds)
        if let lastSyncedMs = try container.decodeIfPresent(Double.self, forKey: .lastSyncedAt) {
            lastSyncedAt = Date(timeIntervalSince1970: lastSyncedMs / 1000)
        } else {
            lastSyncedAt = nil
        }

        if let lastAffectedMs = try container.decodeIfPresent(Double.self, forKey: .lastAffectedCommitTime) {
            lastAffectedCommitTime = Date(timeIntervalSince1970: lastAffectedMs / 1000)
        } else {
            lastAffectedCommitTime = nil
        }

        lastAffectedCommitAuthor = try container.decodeIfPresent(String.self, forKey: .lastAffectedCommitAuthor)

        if let createdMs = try container.decodeIfPresent(Double.self, forKey: .createdAt) {
            createdAt = Date(timeIntervalSince1970: createdMs / 1000)
        } else {
            createdAt = Date()
        }

        if let updatedMs = try container.decodeIfPresent(Double.self, forKey: .updatedAt) {
            updatedAt = Date(timeIntervalSince1970: updatedMs / 1000)
        } else {
            updatedAt = Date()
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(authors, forKey: .authors)
        try container.encodeIfPresent(pdfUrl, forKey: .pdfUrl)
        try container.encodeIfPresent(thumbnailUrl, forKey: .thumbnailUrl)
        try container.encodeIfPresent(isUpToDate, forKey: .isUpToDate)
        try container.encodeIfPresent(buildStatus, forKey: .buildStatus)
        try container.encode(isPublic, forKey: .isPublic)
        try container.encodeIfPresent(shareSlug, forKey: .shareSlug)
        try container.encodeIfPresent(repositoryId, forKey: .repositoryId)
        try container.encodeIfPresent(repositoryName, forKey: .repositoryName)
        try container.encodeIfPresent(trackedFileId, forKey: .trackedFileId)
        try container.encodeIfPresent(compilationProgress, forKey: .compilationProgress)
        try container.encodeIfPresent(lastSyncError, forKey: .lastSyncError)
        try container.encodeIfPresent(lastSyncedAt.map { $0.timeIntervalSince1970 * 1000 }, forKey: .lastSyncedAt)
        try container.encodeIfPresent(lastAffectedCommitTime.map { $0.timeIntervalSince1970 * 1000 }, forKey: .lastAffectedCommitTime)
        try container.encodeIfPresent(lastAffectedCommitAuthor, forKey: .lastAffectedCommitAuthor)
        try container.encode(createdAt.timeIntervalSince1970 * 1000, forKey: .createdAt)
        try container.encode(updatedAt.timeIntervalSince1970 * 1000, forKey: .updatedAt)
    }
}

nonisolated enum PaperStatus: String, Codable, Sendable {
    case synced
    case pending
    case building
    case error
    case uploaded
    case unknown

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let value = try container.decode(String.self)
        self = PaperStatus(rawValue: value) ?? .unknown
    }
}

nonisolated struct PapersResponse: Codable, Sendable {
    let papers: [Paper]

    init(from decoder: Decoder) throws {
        // The API returns an array directly
        let container = try decoder.singleValueContainer()
        papers = try container.decode([Paper].self)
    }
}
