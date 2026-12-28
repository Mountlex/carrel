import Foundation
import PDFKit
import CryptoKit

nonisolated struct PDFDownloadIdentity: Hashable, Sendable {
    let accountID: String
    let paperID: String

    var storageKey: String {
        let data = (try? JSONEncoder().encode([accountID, paperID])) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

nonisolated struct DownloadedPDF: Sendable {
    let url: URL
    let data: Data
    var revision: Date? = nil
}

nonisolated private struct PDFDownloadReference: Codable, Equatable {
    let url: URL
    let revision: Date?

    func isAtLeastAsNew(as other: Date?) -> Bool {
        guard let revision else { return false }
        return other.map { $0 <= revision } ?? true
    }
}

nonisolated enum PDFCacheError: Error, LocalizedError {
    case invalidPDF
    case invalidURL
    case fileTooLarge(size: Int)
    case networkError(underlying: Error)
    case invalidResponse
    case badStatusCode(Int)

    var errorDescription: String? {
        switch self {
        case .invalidPDF:
            return "The downloaded file is not a readable PDF. Try downloading it again."
        case .invalidURL:
            return "Invalid URL for caching"
        case .fileTooLarge(let size):
            return "PDF file too large: \(size / 1024 / 1024)MB exceeds 50MB limit"
        case .networkError(let error):
            return "Network error: \(error.localizedDescription)"
        case .invalidResponse:
            return "Invalid response from server"
        case .badStatusCode(let statusCode):
            return "Server returned status \(statusCode)"
        }
    }

    var isRetryable: Bool {
        switch self {
        case .badStatusCode(let statusCode):
            return (500...599).contains(statusCode)
        case .invalidResponse, .fileTooLarge, .invalidURL, .invalidPDF:
            return false
        case .networkError:
            return true
        }
    }
}

actor PDFCache {
    static let shared = PDFCache()

    private let fileManager: FileManager
    private let cacheDirectory: URL
    /// Papers the user chose to keep offline. Unlike Caches, iOS never clears this folder.
    private let offlineDirectory: URL
    private let maxFileSize: Int
    private let session: URLSession
    private var generation = 0
    private var downloadedVersions: [String: PDFDownloadReference]
    private var offlineVersions: [String: PDFDownloadReference]
    private var validatedFiles: [URL: PDFFileStamp] = [:]
    private let maxTotalSize: Int64 = 500 * 1024 * 1024 // 500MB total cache limit

    static let defaultMaxFileSize = 50 * 1024 * 1024

    init(directory: URL? = nil, offlineDirectory: URL? = nil, session: URLSession = .shared, maxFileSize: Int = PDFCache.defaultMaxFileSize) {
        self.session = session
        self.maxFileSize = maxFileSize
        let fileManager = FileManager.default
        self.fileManager = fileManager

        // Get caches directory, fallback to temp directory if unavailable (extremely rare on iOS)
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        self.cacheDirectory = directory ?? caches.appendingPathComponent("PDFCache", isDirectory: true)
        self.offlineDirectory = offlineDirectory ?? directory?.appendingPathComponent("Offline", isDirectory: true)
            ?? fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("OfflinePapers", isDirectory: true)
        let keptOffline = (try? Data(contentsOf: self.offlineDirectory.appendingPathComponent("offline.json")))
            .flatMap { try? JSONDecoder().decode([String: PDFDownloadReference].self, from: $0) } ?? [:]
        self.offlineVersions = keptOffline
        let indexURL = self.cacheDirectory.appendingPathComponent("downloads.json")
        if let data = try? Data(contentsOf: indexURL) {
            self.downloadedVersions = (try? JSONDecoder().decode([String: PDFDownloadReference].self, from: data))
                ?? (try? JSONDecoder().decode([String: URL].self, from: data))?
                    .mapValues { PDFDownloadReference(url: $0, revision: nil) }
                ?? [:]
        } else {
            self.downloadedVersions = [:]
        }
        // iOS may have cleared Caches, including its index.
        self.downloadedVersions.merge(keptOffline) { cached, _ in cached }

        // Create cache directory if needed
        try? fileManager.createDirectory(at: self.cacheDirectory, withIntermediateDirectories: true)
    }

    // Check if a PDF is cached without loading it
    func isCached(url: URL) -> Bool {
        fileManager.fileExists(atPath: storedFileURL(for: url).path)
    }

    /// The server's newest URL is independent from the last version downloaded
    /// on this device. Account-scoped references survive app restarts.
    @discardableResult
    func rememberDownload(for identity: PDFDownloadIdentity, url: URL, revision: Date? = nil, onlyIfMissing: Bool = false) -> Bool {
        guard !Task.isCancelled, isCached(url: url) else { return false }
        let key = identity.storageKey
        if let previous = downloadedVersions[key], isCached(url: previous.url) {
            if previous.url != url {
                // A resumed gallery may still hold metadata from before the rebuild.
                if onlyIfMissing || previous.isAtLeastAsNew(as: revision) { return false }
            } else if let previousRevision = previous.revision,
                      revision.map({ $0 <= previousRevision }) ?? true {
                return true
            }
        }
        let reference = PDFDownloadReference(url: url, revision: revision)
        guard downloadedVersions[key] != reference else { return true }
        downloadedVersions[key] = reference
        persistDownloadedVersions()
        return true
    }

    func lastDownloadedPDF(for identity: PDFDownloadIdentity) -> DownloadedPDF? {
        let key = identity.storageKey
        guard let reference = downloadedVersions[key] else { return nil }
        guard let data = getCachedPDF(for: reference.url) else {
            // The newest download was cleared. An older copy may still be kept offline.
            let kept = offlineVersions[key].flatMap { $0 != reference && isCached(url: $0.url) ? $0 : nil }
            downloadedVersions[key] = kept
            persistDownloadedVersions()
            return kept == nil ? nil : lastDownloadedPDF(for: identity)
        }
        return DownloadedPDF(url: reference.url, data: data, revision: reference.revision)
    }

    func hasDownloadedVersion(for identity: PDFDownloadIdentity) -> Bool {
        guard let reference = downloadedVersions[identity.storageKey] else { return false }
        let file = storedFileURL(for: reference.url)
        if let stamp = fileStamp(file), validatedFiles[file] == stamp { return true }
        return lastDownloadedPDF(for: identity) != nil
    }

    /// Delete every file kept for a paper that no longer exists.
    func removeDownloads(for identity: PDFDownloadIdentity, currentURL: URL?) {
        let key = identity.storageKey
        let kept = offlineVersions.removeValue(forKey: key)
        if kept != nil { try? persistOfflineVersions() }
        let downloaded = downloadedVersions.removeValue(forKey: key)
        persistDownloadedVersions()
        for url in Set([kept?.url, downloaded?.url, currentURL].compactMap(\.self)) { discard(url) }
    }

    // MARK: - Keep Offline

    var hasPapersKeptOffline: Bool { !offlineVersions.isEmpty }

    func isKeptOffline(_ identity: PDFDownloadIdentity) -> Bool {
        offlineVersions[identity.storageKey] != nil
    }

    /// Download the PDF if needed and move it to storage that iOS does not clear.
    func keepOffline(_ identity: PDFDownloadIdentity, url: URL, revision: Date?) async throws {
        try await storeOffline(identity, url: url, revision: revision, isAllowed: { true })
    }

    /// Replace a kept PDF after the paper was rebuilt. The older copy stays readable until then.
    /// - Returns: whether a newer PDF was stored
    func updateKeptOffline(
        _ identity: PDFDownloadIdentity, url: URL, revision: Date?, inBackground: Bool = false
    ) async throws -> Bool {
        let key = identity.storageKey
        guard let kept = offlineVersions[key] else { return false }
        if isStoredOffline(kept.url), kept.url == url || kept.isAtLeastAsNew(as: revision) { return false }
        // The user may remove the paper from offline storage while the download runs.
        try await storeOffline(
            identity, url: url, revision: revision, inBackground: inBackground,
            isAllowed: { self.offlineVersions[key] != nil }
        )
        return true
    }

    private func storeOffline(
        _ identity: PDFDownloadIdentity, url: URL, revision: Date?, inBackground: Bool = false, isAllowed: () -> Bool
    ) async throws {
        let requestGeneration = generation
        // The library can lag behind the reader. Keep the newest version known here.
        let known = downloadedVersions[identity.storageKey].flatMap { isCached(url: $0.url) ? $0 : nil }
        if known.map({ $0.url == url || !$0.isAtLeastAsNew(as: revision) }) ?? true {
            _ = try await fetchPDF(from: url, inBackground: inBackground)
            try Task.checkCancellation()
            guard requestGeneration == generation, isAllowed() else { throw CancellationError() }
            rememberDownload(for: identity, url: url, revision: revision)
        }
        guard let latest = lastDownloadedPDF(for: identity) else { throw PDFCacheError.invalidPDF }
        try fileManager.createDirectory(at: offlineDirectory, withIntermediateDirectories: true)
        offlineDirectory.excludeFromBackup()
        let file = offlineFileURL(for: latest.url)
        if !isStoredOffline(latest.url) { try latest.data.write(to: file, options: .atomic) }
        validatedFiles[file] = fileStamp(file)
        let previous = offlineVersions.updateValue(
            PDFDownloadReference(url: latest.url, revision: latest.revision), forKey: identity.storageKey
        )
        do {
            try persistOfflineVersions()
        } catch {
            // The index still names the previous PDF, so keep that one.
            offlineVersions[identity.storageKey] = previous
            releaseOfflineFile(for: latest.url)
            throw error
        }
        // One copy is enough.
        try? fileManager.removeItem(at: cacheFileURL(for: latest.url))
        if let previous, previous.url != latest.url { discard(previous.url) }
    }

    /// The PDF stays available as an ordinary download until iOS needs the space.
    func stopKeepingOffline(_ identity: PDFDownloadIdentity) {
        guard let kept = offlineVersions.removeValue(forKey: identity.storageKey) else { return }
        try? persistOfflineVersions()
        releaseOfflineFile(for: kept.url)
        evictIfNeeded(protecting: cacheFileURL(for: kept.url))
    }

    /// A paper no longer uses this PDF. Another one may still need it.
    private func discard(_ url: URL) {
        if isReferenced(url) { releaseOfflineFile(for: url) } else { removeStoredFiles(for: url) }
    }

    /// Move a PDF that is no longer kept offline back to the cache, or delete it if nothing uses it.
    private func releaseOfflineFile(for url: URL) {
        guard !offlineVersions.values.contains(where: { $0.url == url }) else { return }
        let file = offlineFileURL(for: url)
        let cacheFile = cacheFileURL(for: url)
        if isReferenced(url), !fileManager.fileExists(atPath: cacheFile.path) {
            createCacheDirectory()
            do { try fileManager.moveItem(at: file, to: cacheFile) } catch { return }
        }
        try? fileManager.removeItem(at: file)
        validatedFiles.removeValue(forKey: file)
    }

    /// iOS may delete the whole folder while the app is suspended.
    private func createCacheDirectory() {
        try? fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    private func isReferenced(_ url: URL) -> Bool {
        offlineVersions.values.contains { $0.url == url } || downloadedVersions.values.contains { $0.url == url }
    }

    private func isStoredOffline(_ url: URL) -> Bool {
        fileManager.fileExists(atPath: offlineFileURL(for: url).path)
    }

    private func removeStoredFiles(for url: URL) {
        for file in [cacheFileURL(for: url), offlineFileURL(for: url)] {
            try? fileManager.removeItem(at: file)
            validatedFiles.removeValue(forKey: file)
        }
    }

    private func persistOfflineVersions() throws {
        let data = try JSONEncoder().encode(offlineVersions)
        try data.write(to: offlineDirectory.appendingPathComponent("offline.json"), options: .atomic)
    }

    private func persistDownloadedVersions() {
        guard let data = try? JSONEncoder().encode(downloadedVersions) else { return }
        createCacheDirectory()
        try? data.write(to: cacheDirectory.appendingPathComponent("downloads.json"), options: .atomic)
    }

    // Get cached PDF data if available
    func getCachedPDF(for url: URL) -> Data? {
        let cacheFile = storedFileURL(for: url)
        guard fileManager.fileExists(atPath: cacheFile.path) else {
            return nil
        }

        // Update modification date for LRU tracking
        try? fileManager.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: cacheFile.path
        )

        guard let size = try? cacheFile.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maxFileSize,
              let data = try? Data(contentsOf: cacheFile), isValidPDF(data) else {
            try? fileManager.removeItem(at: cacheFile)
            validatedFiles.removeValue(forKey: cacheFile)
            return nil
        }
        validatedFiles[cacheFile] = fileStamp(cacheFile)
        return data
    }

    // Cache PDF data
    func cachePDF(_ data: Data, for url: URL) throws {
        guard data.count <= maxFileSize else { throw PDFCacheError.fileTooLarge(size: data.count) }
        guard isValidPDF(data) else { throw PDFCacheError.invalidPDF }
        let cacheFile = cacheFileURL(for: url)
        createCacheDirectory()
        // A failed write must not remove the older readable version first.
        try data.write(to: cacheFile, options: .atomic)
        validatedFiles[cacheFile] = fileStamp(cacheFile)
        evictIfNeeded(protecting: cacheFile)
    }

    /// Fetch PDF, using cache if available. Background downloads have little time, so they
    /// try once, and they respect Low Data Mode.
    func fetchPDF(from url: URL, inBackground: Bool = false) async throws -> Data {
        let requestGeneration = generation
        try Task.checkCancellation()
        // Check cache first
        if let cached = getCachedPDF(for: url) {
            return cached
        }

        // Fetch from network with retry
        let data = try await fetchWithRetry(from: url, maxRetries: inBackground ? 1 : 3, allowsLowDataMode: !inBackground)

        // Validate file size
        guard data.count <= maxFileSize else {
            throw PDFCacheError.fileTooLarge(size: data.count)
        }

        // Cache for next time
        try Task.checkCancellation()
        guard requestGeneration == generation else { throw CancellationError() }
        try cachePDF(data, for: url)

        return data
    }

    private func fetchWithRetry(from url: URL, maxRetries: Int, allowsLowDataMode: Bool) async throws -> Data {
        var lastError: Error?
        for attempt in 0..<maxRetries {
            do {
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
                request.setValue("application/pdf", forHTTPHeaderField: "Accept")
                request.allowsConstrainedNetworkAccess = allowsLowDataMode
                let (bytes, response) = try await session.bytes(for: request)
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw PDFCacheError.invalidResponse
                }
                guard (200...299).contains(httpResponse.statusCode) else {
                    throw PDFCacheError.badStatusCode(httpResponse.statusCode)
                }
                if response.expectedContentLength > Int64(maxFileSize) {
                    throw PDFCacheError.fileTooLarge(size: Int(clamping: response.expectedContentLength))
                }
                var data = Data()
                for try await byte in bytes {
                    if data.count % 65_536 == 0 { try Task.checkCancellation() }
                    guard data.count < maxFileSize else { throw PDFCacheError.fileTooLarge(size: data.count + 1) }
                    data.append(byte)
                }
                guard isValidPDF(data) else { throw PDFCacheError.invalidPDF }
                return data
            } catch {
                if let cacheError = error as? PDFCacheError, !cacheError.isRetryable {
                    throw cacheError
                }
                lastError = error
                // Don't retry on cancellation
                if Task.isCancelled { throw error }
                // Wait before retry with exponential backoff
                if attempt < maxRetries - 1 {
                    try await Task.sleep(for: .milliseconds(500 * (attempt + 1)))
                }
            }
        }
        throw PDFCacheError.networkError(underlying: lastError ?? URLError(.unknown))
    }

    private func isValidPDF(_ data: Data) -> Bool {
        guard data.count <= maxFileSize, let document = PDFDocument(data: data) else { return false }
        return document.pageCount > 0
    }

    // Clear all stored PDFs, including those kept offline, and prevent in-flight downloads from restoring them.
    func clearCache() {
        generation += 1
        downloadedVersions.removeAll()
        offlineVersions.removeAll()
        validatedFiles.removeAll()
        try? fileManager.removeItem(at: offlineDirectory)
        try? fileManager.removeItem(at: cacheDirectory)
        createCacheDirectory()
    }

    /// Size in bytes of all stored PDFs, including those kept offline
    func cacheSize() -> Int64 {
        size(of: cacheDirectory) + size(of: offlineDirectory)
    }

    private func size(of directory: URL) -> Int64 {
        guard let files = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }

        return files.filter { $0.pathExtension == "pdf" }.reduce(0) { total, file in
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return total + Int64(size)
        }
    }

    /// Where the PDF can be read: the copy kept offline, if there is one, or the cache.
    private func storedFileURL(for url: URL) -> URL {
        isStoredOffline(url) ? offlineFileURL(for: url) : cacheFileURL(for: url)
    }

    private func cacheFileURL(for url: URL) -> URL {
        cacheDirectory.appendingPathComponent(filename(for: url))
    }

    private func offlineFileURL(for url: URL) -> URL {
        offlineDirectory.appendingPathComponent(filename(for: url))
    }

    private func filename(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined() + ".pdf"
    }

    private struct PDFFileStamp: Equatable {
        let size: Int
        let modifiedAt: Date
    }

    private func fileStamp(_ file: URL) -> PDFFileStamp? {
        guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let size = values.fileSize, let modifiedAt = values.contentModificationDate else { return nil }
        return PDFFileStamp(size: size, modifiedAt: modifiedAt)
    }

    // MARK: - LRU Eviction

    /// Evict oldest files until cache is under the size limit. Papers kept offline do not count.
    private func evictIfNeeded(protecting savedFile: URL) {
        let currentSize = size(of: cacheDirectory)
        let targetSize = maxTotalSize

        guard currentSize > targetSize else { return }

        // Get all files with their modification dates
        guard let files = try? fileManager.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        ) else { return }

        // Sort by modification date (oldest first) for LRU eviction
        let sortedFiles = files.filter { $0.pathExtension == "pdf" }.compactMap { url -> (url: URL, date: Date, size: Int64)? in
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]),
                  let date = values.contentModificationDate,
                  let size = values.fileSize else { return nil }
            return (url, date, Int64(size))
        }.sorted { $0.date < $1.date }

        var freedBytes: Int64 = 0
        let bytesToFree = currentSize - targetSize

        for file in sortedFiles {
            guard freedBytes < bytesToFree else { break }
            guard file.url != savedFile else { continue }
            try? fileManager.removeItem(at: file.url)
            validatedFiles.removeValue(forKey: file.url)
            freedBytes += file.size
        }
    }
}
