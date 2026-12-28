import Foundation
import CryptoKit

/// An account-scoped index makes cached documents discoverable after restarting offline.
actor LibraryStore {
    static let shared = LibraryStore()
    private let directory: URL
    private var activeAccount: String?
    /// Counts saved and cleared lists, so that slower work can tell whether its own is still the newest.
    private(set) var changes = 0

    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PaperLibrary", isDirectory: true)
    }

    func activate(accountID: String) -> [Paper] {
        guard !Task.isCancelled else { return [] }
        activeAccount = accountID
        return load(accountID: accountID)
    }

    func load(accountID: String) -> [Paper] {
        guard let data = try? Data(contentsOf: fileURL(accountID: accountID)),
              let papers = try? JSONDecoder().decode([Paper].self, from: data) else { return [] }
        return papers
    }

    /// - Returns: false when the list belongs to an account that is no longer active.
    @discardableResult
    func save(_ papers: [Paper], accountID: String) throws -> Bool {
        guard activeAccount == accountID, !Task.isCancelled else { return false }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directory.excludeFromBackup()
        try JSONEncoder().encode(papers).write(to: fileURL(accountID: accountID), options: .atomic)
        changes += 1
        return true
    }

    /// For work in the background, where the library may not be open yet.
    /// - Parameter previousChanges: the value of `changes` when this list was requested
    /// - Returns: false when the app saved a newer list or signed out in the meantime.
    func save(_ papers: [Paper], accountID: String, ifUnchangedSince previousChanges: Int) throws -> Bool {
        guard changes == previousChanges, activeAccount == nil || activeAccount == accountID else { return false }
        activeAccount = accountID
        return try save(papers, accountID: accountID)
    }

    func clear(accountID: String?) {
        activeAccount = nil
        changes += 1
        if let accountID {
            try? FileManager.default.removeItem(at: fileURL(accountID: accountID))
        }
    }

    private func fileURL(accountID: String) -> URL {
        let key = SHA256.hash(data: Data(accountID.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(key).appendingPathExtension("json")
    }
}

nonisolated extension URL {
    /// Downloaded account content can always be fetched again, so it stays out of device backups.
    func excludeFromBackup() {
        var url = self
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }
}
