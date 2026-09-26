import Foundation
import Testing
@testable import Carrel

@MainActor
struct PushRegistrationTests {
    @Test(arguments: [false, true])
    func reEnablingWaitsForPendingRemovalThenRegistersAgain(removalResponseFails: Bool) async throws {
        let fixture = PushRegistrationFixture()
        fixture.failRemovalResponse = removalResponseFails
        let manager = fixture.makeManager()
        manager.setAuthenticated(true)
        manager.setNotificationsEnabled(true)
        manager.updateDeviceToken(Data([1]))
        try await waitUntil { fixture.events == ["register:01"] }

        fixture.holdRemoval = true
        manager.setNotificationsEnabled(false)
        try await waitUntil { fixture.pendingRemoval != nil }
        manager.setNotificationsEnabled(true)
        fixture.pendingRemoval?.resume()
        fixture.pendingRemoval = nil
        try await waitUntil { fixture.events.count == 3 }

        #expect(fixture.events == ["register:01", "unregister:01", "register:01"])
        #expect(fixture.serverTokens == ["01"])
    }

    @Test func disablingDuringPendingRegistrationRemovesTheCompletedRegistration() async throws {
        let fixture = PushRegistrationFixture()
        fixture.holdRegistration = true
        let manager = fixture.makeManager()
        manager.setAuthenticated(true)
        manager.setNotificationsEnabled(true)
        manager.updateDeviceToken(Data([2]))
        try await waitUntil { fixture.pendingRegistration != nil }

        manager.setNotificationsEnabled(false)
        fixture.pendingRegistration?.resume()
        fixture.pendingRegistration = nil
        try await waitUntil { fixture.events.contains("unregister:02") }

        #expect(fixture.events.first == "register:02")
        #expect(fixture.serverTokens.isEmpty)
    }

    @Test func cachedSignInWaitsForBackendReadinessAndRegistersAfterReconnect() async throws {
        let fixture = PushRegistrationFixture()
        fixture.isReady = false
        let manager = fixture.makeManager()
        manager.setAuthenticated(true)
        manager.setNotificationsEnabled(true)
        manager.updateDeviceToken(Data([3]))
        try await waitUntil { fixture.readinessChecks > 0 }
        #expect(fixture.registrationAttempts == 0)

        // The app's cached sign-in remains true throughout the reconnect.
        fixture.isReady = true
        manager.retryRegistrationIfNeeded()
        try await waitUntil { fixture.serverTokens == ["03"] }
        #expect(fixture.registrationAttempts == 1)
    }

    @Test func registrationFailureRetriesWithABoundedBackoffThenRecoversOnNextForeground() async throws {
        let fixture = PushRegistrationFixture()
        fixture.registrationFailuresRemaining = 10
        let manager = fixture.makeManager()
        manager.setAuthenticated(true)
        manager.setNotificationsEnabled(true)
        manager.updateDeviceToken(Data([4]))
        try await waitUntil { fixture.registrationAttempts == 3 }
        for _ in 0..<20 { await Task.yield() }
        #expect(fixture.registrationAttempts == 3)
        #expect(fixture.retryDelays == [.seconds(1), .seconds(2)])
        #expect(fixture.serverTokens.isEmpty)

        fixture.registrationFailuresRemaining = 0
        manager.retryRegistrationIfNeeded()
        try await waitUntil { fixture.serverTokens == ["04"] }
        #expect(fixture.registrationAttempts == 4)
        manager.retryRegistrationIfNeeded()
        for _ in 0..<20 { await Task.yield() }
        #expect(fixture.registrationAttempts == 4, "A successful token must not be uploaded on every foreground event")
    }

    @Test func signOutDuringBackoffStopsRegistrationRetries() async throws {
        let fixture = PushRegistrationFixture()
        fixture.registrationFailuresRemaining = 10
        fixture.holdRetry = true
        let manager = fixture.makeManager()
        manager.setAuthenticated(true)
        manager.setNotificationsEnabled(true)
        manager.updateDeviceToken(Data([5]))
        try await waitUntil { fixture.pendingRetry != nil }
        manager.setAuthenticated(false)
        fixture.pendingRetry?.resume()
        fixture.pendingRetry = nil
        for _ in 0..<20 { await Task.yield() }

        #expect(fixture.registrationAttempts == 1)
        #expect(fixture.serverTokens.isEmpty)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            await Task.yield()
        }
        try #require(condition(), "The expected device-registration operation did not complete")
    }
}

@MainActor
private final class PushRegistrationFixture {
    var serverTokens: Set<String> = []
    var events: [String] = []
    var holdRemoval = false
    var failRemovalResponse = false
    var holdRegistration = false
    var pendingRemoval: CheckedContinuation<Void, Never>?
    var pendingRegistration: CheckedContinuation<Void, Never>?
    var isReady = true
    var readinessChecks = 0
    var registrationAttempts = 0
    var registrationFailuresRemaining = 0
    var retryDelays: [Duration] = []
    var holdRetry = false
    var pendingRetry: CheckedContinuation<Void, Never>?

    func makeManager() -> PushNotificationManager {
        PushNotificationManager(notificationsEnabled: false, registrationDependencies: PushRegistrationDependencies(
            authorizationStatus: { .authorized },
            registerToken: { token, _ in
                self.registrationAttempts += 1
                if self.registrationFailuresRemaining > 0 {
                    self.registrationFailuresRemaining -= 1
                    throw URLError(.networkConnectionLost)
                }
                if self.holdRegistration {
                    self.holdRegistration = false
                    await withCheckedContinuation { self.pendingRegistration = $0 }
                }
                self.serverTokens.insert(token)
                self.events.append("register:\(token)")
            },
            unregisterToken: { token in
                if self.holdRemoval {
                    self.holdRemoval = false
                    await withCheckedContinuation { self.pendingRemoval = $0 }
                }
                self.serverTokens.remove(token)
                self.events.append("unregister:\(token)")
                if self.failRemovalResponse { throw URLError(.networkConnectionLost) }
            },
            registerForRemoteNotifications: {},
            saveEnabledPreference: { _ in },
            isReady: {
                self.readinessChecks += 1
                return self.isReady
            },
            waitForRetry: { delay in
                self.retryDelays.append(delay)
                if self.holdRetry {
                    self.holdRetry = false
                    await withCheckedContinuation { self.pendingRetry = $0 }
                } else {
                    await Task.yield()
                }
            }
        ))
    }
}
