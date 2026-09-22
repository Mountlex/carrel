import Foundation
import Testing
@testable import Carrel

struct MobileSignInTests {
    @Test func requestKeepsVerifierOutOfBrowserURL() throws {
        let request = try MobileSignInRequest()
        let url = request.url(siteURL: URL(string: "https://example.com")!, provider: "github")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        #expect(request.verifier.count == 43)
        #expect(request.challenge.count == 43)
        #expect(request.state != request.verifier)
        #expect(!url.absoluteString.contains(request.verifier))
        #expect(items.first { $0.name == "codeChallenge" }?.value == request.challenge)
    }

    @Test func callbacksMustBelongToTheCurrentRequest() throws {
        let request = try MobileSignInRequest()
        let code = try request.authorizationCode(from: URL(string: "carrel://auth/callback?code=one-use&state=\(request.state)")!)
        #expect(code == "one-use")
        let invalid = [
            "carrel://auth/callback?code=one-use&state=another-request",
            "carrel://auth/callback?accessToken=secret&state=\(request.state)",
            "https://auth/callback?code=one-use&state=\(request.state)",
            "carrel://other/callback?code=one-use&state=\(request.state)",
            "carrel://auth/callback?code=a&code=b&state=\(request.state)",
            "carrel://auth/callback?code=a&state=\(request.state)&state=\(request.state)",
            "carrel://auth/callback?code=&state=\(request.state)"
        ]
        for value in invalid {
            #expect(throws: SessionError.invalidCallback) { try request.authorizationCode(from: URL(string: value)!) }
        }
    }

    @Test func requestsHaveIndependentSecrets() throws {
        let first = try MobileSignInRequest(), second = try MobileSignInRequest()
        #expect(first.verifier != second.verifier)
        #expect(first.state != second.state)
    }

    @Test func localSessionClaimsDecodeMillisecondsCorrectly() {
        let payload = Data(#"{"sub":"account|mobile:session","exp":2000000000}"#.utf8).base64EncodedString()
        let claims = SessionToken("header.\(payload).signature")
        #expect(claims?.userID == "account")
        #expect(claims?.expiresAt == Date(timeIntervalSince1970: 2_000_000_000))
        #expect(SessionToken("invalid") == nil)
    }

    @Test func interruptedRefreshRetainsTheSameRequestAfterRestart() async throws {
        let service = "com.carrel.tests.\(UUID().uuidString)"
        let first = KeychainManager(service: service)
        try await first.saveSession(accessToken: "access", refreshToken: "v2.original")
        let request = try #require(await first.prepareRefreshRequest())
        let nextToken = try #require(request["nextRefreshToken"])
        #expect(nextToken.hasPrefix("v2."))
        #expect(nextToken.count == 67)
        #expect(nextToken.dropFirst(3).allSatisfy { "0123456789abcdef".contains($0) })

        // Simulate termination after the server rotates but before we save its response.
        let restarted = KeychainManager(service: service)
        #expect(try await restarted.prepareRefreshRequest() == request)
        try await restarted.saveSession(accessToken: "new-access", refreshToken: nextToken)
        let subsequent = try #require(await restarted.prepareRefreshRequest())
        #expect(subsequent["refreshToken"] == nextToken)
        #expect(subsequent["nextRefreshToken"] != nextToken)
        await restarted.clearAllTokens()
        #expect(try await restarted.prepareRefreshRequest() == nil)

        // Sign-out clears the pending secret as well as the saved credentials.
        try await restarted.saveRefreshToken("v2.original")
        #expect(try await restarted.prepareRefreshRequest() != request)
        await restarted.clearAllTokens()
    }

    @Test func legacyRefreshAndNewSignInDoNotReusePendingRotations() async throws {
        let keychain = KeychainManager(service: "com.carrel.tests.\(UUID().uuidString)")
        try await keychain.saveSession(accessToken: "access", refreshToken: "legacy")
        #expect(try await keychain.prepareRefreshRequest() == ["refreshToken": "legacy"])
        try await keychain.saveSession(accessToken: "renewed-access", refreshToken: nil)
        #expect(await keychain.loadRefreshToken() == "legacy")
        try await keychain.saveSession(accessToken: "access", refreshToken: "v2.first")
        let pending = try await keychain.prepareRefreshRequest()
        try await keychain.saveSession(accessToken: "another-access", refreshToken: "v2.second")
        let next = try await keychain.prepareRefreshRequest()
        #expect(next?["refreshToken"] == "v2.second")
        #expect(next?["nextRefreshToken"] != pending?["nextRefreshToken"])
        await keychain.clearAllTokens()
    }
}
