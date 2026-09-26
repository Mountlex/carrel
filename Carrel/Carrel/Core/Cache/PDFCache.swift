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
    private let maxFileSize: Int
    private let session: URLSession
    private var generation = 0
    private var downloadedVersions: [String: PDFDownloadReference]
    private var validatedFiles: [URL: PDFFileStamp] = [:]
    private let maxTotalSize: Int64 = 500 * 1024 * 1024 // 500MB total cache limit

    init(directory: URL? = nil, session: URLSession = .shared, maxFileSize: Int = 50 * 1024 * 1024) {
        self.session = session
        self.maxFileSize = maxFileSize
        let fileManager = FileManager.default
        self.fileManager = fileManager

        // Get caches directory, fallback to temp directory if unavailable (extremely rare on iOS)
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        self.cacheDirectory = directory ?? caches.appendingPathComponent("PDFCache", isDirectory: true)
        let indexURL = self.cacheDirectory.appendingPathComponent("downloads.json")
        if let data = try? Data(contentsOf: indexURL) {
            self.downloadedVersions = (try? JSONDecoder().decode([String: PDFDownloadReference].self, from: data))
                ?? (try? JSONDecoder().decode([String: URL].self, from: data))?
                    .mapValues { PDFDownloadReference(url: $0, revision: nil) }
                ?? [:]
        } else {
            self.downloadedVersions = [:]
        }

        // Create cache directory if needed
        try? fileManager.createDirectory(at: self.cacheDirectory, withIntermediateDirectories: true)
    }

    // Check if a PDF is cached without loading it
    func isCached(url: URL) -> Bool {
        let cacheFile = cacheFileURL(for: url)
        return fileManager.fileExists(atPath: cacheFile.path)
    }

    /// The server's newest URL is independent from the last version downloaded
    /// on this device. Account-scoped references survive app restarts.
    @discardableResult
    func rememberDownload(for identity: PDFDownloadIdentity, url: URL, revision: Date? = nil, onlyIfMissing: Bool = false) -> Bool {
        guard !Task.isCancelled, isCached(url: url) else { return false }
        let key = identity.storageKey
        if let previous = downloadedVersions[key], isCached(url: previous.url) {
            if previous.url != url {
                if onlyIfMissing { return false }
                // A resumed gallery may still hold metadata from before the rebuild.
                if let previousRevision = previous.revision,
                   revision.map({ $0 <= previousRevision }) ?? true { return false }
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
            downloadedVersions.removeValue(forKey: key)
            persistDownloadedVersions()
            return nil
        }
        return DownloadedPDF(url: reference.url, data: data, revision: reference.revision)
    }

    func hasDownloadedVersion(for identity: PDFDownloadIdentity) -> Bool {
        guard let reference = downloadedVersions[identity.storageKey] else { return false }
        let file = cacheFileURL(for: reference.url)
        if let stamp = fileStamp(file), validatedFiles[file] == stamp { return true }
        return lastDownloadedPDF(for: identity) != nil
    }

    func forgetDownload(for identity: PDFDownloadIdentity) {
        downloadedVersions.removeValue(forKey: identity.storageKey)
        persistDownloadedVersions()
    }

    private func persistDownloadedVersions() {
        guard let data = try? JSONEncoder().encode(downloadedVersions) else { return }
        try? data.write(to: cacheDirectory.appendingPathComponent("downloads.json"), options: .atomic)
    }

    // Get cached PDF data if available
    func getCachedPDF(for url: URL) -> Data? {
        let cacheFile = cacheFileURL(for: url)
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
        // A failed write must not remove the older readable version first.
        try data.write(to: cacheFile, options: .atomic)
        validatedFiles[cacheFile] = fileStamp(cacheFile)
        evictIfNeeded(protecting: cacheFile)
    }

    // Fetch PDF, using cache if available
    func fetchPDF(from url: URL, forceReload: Bool = false) async throws -> Data {
        let requestGeneration = generation
        if forceReload { invalidate(url: url) }
        try Task.checkCancellation()
        // Check cache first
        if let cached = getCachedPDF(for: url) {
            return cached
        }

        // Fetch from network with retry
        let data = try await fetchWithRetry(from: url)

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

    private func fetchWithRetry(from url: URL, maxRetries: Int = 3) async throws -> Data {
        var lastError: Error?
        for attempt in 0..<maxRetries {
            do {
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
                request.setValue("application/pdf", forHTTPHeaderField: "Accept")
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

    func invalidate(url: URL) {
        try? fileManager.removeItem(at: cacheFileURL(for: url))
        validatedFiles.removeValue(forKey: cacheFileURL(for: url))
        downloadedVersions = downloadedVersions.filter { $0.value.url != url }
        persistDownloadedVersions()
    }

    // Clear all cached PDFs and prevent in-flight downloads from restoring them.
    func clearCache() {
        generation += 1
        downloadedVersions.removeAll()
        validatedFiles.removeAll()
        try? fileManager.removeItem(at: cacheDirectory)
        try? fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    // Get cache size in bytes
    func cacheSize() -> Int64 {
        guard let files = try? fileManager.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }

        return files.filter { $0.pathExtension == "pdf" }.reduce(0) { total, file in
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return total + Int64(size)
        }
    }

    private func cacheFileURL(for url: URL) -> URL {
        let hash = SHA256
            .hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return cacheDirectory.appendingPathComponent("\(hash).pdf")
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

    /// Evict oldest files until cache is under the size limit
    private func evictIfNeeded(protecting savedFile: URL) {
        let currentSize = cacheSize()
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
