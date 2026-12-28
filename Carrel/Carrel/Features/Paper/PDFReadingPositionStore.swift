import Foundation

/// Remembers where each paper was last read, per account and paper, on this device.
@MainActor
final class PDFReadingPositionStore {
    static let shared = PDFReadingPositionStore()
    private static let key = "reading_positions"

    private struct Entry: Codable {
        let position: PDFReadingPosition
        let savedAt: Date
    }

    private let defaults: UserDefaults
    private let limit: Int
    private var entries: [String: Entry]

    init(defaults: UserDefaults = .standard, limit: Int = 200) {
        self.defaults = defaults
        self.limit = limit
        entries = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
    }

    func position(for identity: PDFDownloadIdentity) -> PDFReadingPosition? {
        entries[identity.storageKey]?.position
    }

    func save(_ position: PDFReadingPosition, for identity: PDFDownloadIdentity) {
        let key = identity.storageKey
        guard entries[key]?.position != position else { return }
        entries[key] = Entry(position: position, savedAt: Date())
        if entries.count > limit, let oldest = entries.min(by: { $0.value.savedAt < $1.value.savedAt }) {
            entries.removeValue(forKey: oldest.key)
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: Self.key)
    }

    func clear() {
        entries = [:]
        defaults.removeObject(forKey: Self.key)
    }
}
