import Foundation
import Security

actor KeychainManager {
    static let shared = KeychainManager()

    private let service: String

    private enum Keys {
        static let convexAuthToken = "convex_auth_token"
        static let refreshToken = "refresh_token"
        static let pendingRefresh = "pending_refresh"
        static let pendingRevocations = "pending_revocations"
    }

    init(service: String = "com.carrel.app") { self.service = service }

    // MARK: - Convex Auth Token

    func saveConvexAuthToken(_ token: String) throws {
        guard let data = token.data(using: .utf8) else {
            throw KeychainError.saveFailed(errSecParam)
        }
        try save(key: Keys.convexAuthToken, data: data)
    }

    func loadConvexAuthToken() -> String? {
        guard let data = load(key: Keys.convexAuthToken),
              let token = String(data: data, encoding: .utf8) else {
            return nil
        }
        return token
    }

    func clearConvexAuthToken() {
        delete(key: Keys.convexAuthToken)
    }

    // MARK: - Refresh Token

    func saveRefreshToken(_ token: String) throws {
        guard let data = token.data(using: .utf8) else {
            throw KeychainError.saveFailed(errSecParam)
        }
        try save(key: Keys.refreshToken, data: data)
    }

    func loadRefreshToken() -> String? {
        guard let data = load(key: Keys.refreshToken),
              let token = String(data: data, encoding: .utf8) else {
            return nil
        }
        return token
    }

    func clearRefreshToken() {
        delete(key: Keys.refreshToken)
        delete(key: Keys.pendingRefresh)
    }

    func clearAllTokens() {
        clearConvexAuthToken()
        clearRefreshToken()
    }

    /// Write the pair in one actor turn so sign-out cannot interleave the two writes.
    func saveSession(accessToken: String, refreshToken: String?) throws {
        try saveConvexAuthToken(accessToken)
        if let refreshToken {
            try saveRefreshToken(refreshToken)
            delete(key: Keys.pendingRefresh)
        }
    }

    /// Keep the proposed replacement across timeouts, app termination, and
    /// failed Keychain writes. The server accepts retries of this exact pair.
    func prepareRefreshRequest() throws -> [String: String]? {
        guard let token = loadRefreshToken() else { return nil }
        guard token.hasPrefix("v2.") else { return ["refreshToken": token] }
        if let data = load(key: Keys.pendingRefresh),
           let pending = try? JSONDecoder().decode([String: String].self, from: data),
           pending["refreshToken"] == token, pending["nextRefreshToken"] != nil {
            return pending
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else { throw KeychainError.saveFailed(status) }
        let nextToken = "v2." + bytes.map { String(format: "%02x", $0) }.joined()
        let pending = ["refreshToken": token, "nextRefreshToken": nextToken]
        try save(key: Keys.pendingRefresh, data: JSONEncoder().encode(pending))
        return pending
    }

    func pendingRevocations() -> [String] {
        guard let data = load(key: Keys.pendingRevocations) else { return [] }
        return (try? JSONDecoder().decode([String].self, from: data)) ?? []
    }

    func enqueueRevocation(_ token: String) throws {
        var tokens = pendingRevocations()
        if !tokens.contains(token) { tokens.append(token) }
        try save(key: Keys.pendingRevocations, data: JSONEncoder().encode(tokens))
    }

    func finishRevocation(_ token: String) throws {
        let remaining = pendingRevocations().filter { $0 != token }
        try save(key: Keys.pendingRevocations, data: JSONEncoder().encode(remaining))
    }

    // MARK: - Generic Keychain Operations

    private func save(key: String, data: Data) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]

        let match: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: service, kSecAttrAccount as String: key]
        let update = SecItemUpdate(match as CFDictionary, [kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainError.saveFailed(update) }
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.saveFailed(status)
        }
    }

    private func load(key: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        guard status == errSecSuccess else {
            return nil
        }

        return result as? Data
    }

    @discardableResult
    private func delete(key: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]

        let status = SecItemDelete(query as CFDictionary)
        // Success if deleted or item didn't exist
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

enum KeychainError: Error, LocalizedError {
    case saveFailed(OSStatus)
    case loadFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .saveFailed(let status):
            return "Failed to save to Keychain: \(status)"
        case .loadFailed(let status):
            return "Failed to load from Keychain: \(status)"
        }
    }
}
