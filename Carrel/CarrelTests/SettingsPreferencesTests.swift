import Foundation
import Testing
import UserNotifications
@testable import Carrel

@MainActor
struct SettingsPreferencesTests {
    @Test func loadingEnabledPreferencesNeverPromptsOrDisablesTheAccount() async {
        let fixture = SettingsFixture()
        fixture.preferences.enabled = true
        fixture.authorization = .denied
        let model = fixture.makeModel()

        await model.loadNotificationPreferences()

        #expect(model.notificationPreferences.enabled)
        #expect(model.notificationAuthorizationStatus == .denied)
        #expect(fixture.savedPreferences.isEmpty)
        #expect(fixture.authorizationRequests == 0)
        #expect(fixture.deviceRegistrationValues == [true])
    }

    @Test func returningFromSystemSettingsRefreshesOnlyConfirmedDeviceRegistration() async {
        let fixture = SettingsFixture()
        fixture.preferences.enabled = true
        fixture.authorization = .denied
        let model = fixture.makeModel()
        await model.resumeNotificationSettings()
        #expect(fixture.deviceRegistrationValues.isEmpty)
        await model.loadNotificationPreferences()

        fixture.authorization = .authorized
        await model.resumeNotificationSettings()

        #expect(model.notificationAuthorizationStatus == .authorized)
        #expect(fixture.deviceRegistrationValues == [true, true])
        #expect(fixture.savedPreferences.isEmpty)
        #expect(fixture.authorizationRequests == 0)
    }

    @Test func failedLoadingDoesNotRegisterDefaultsOrAllowUnsavedEdits() async {
        let fixture = SettingsFixture()
        fixture.failLoad = true
        let model = fixture.makeModel()

        await model.loadNotificationPreferences()
        await model.setNotificationPreference(\.enabled, to: true)

        #expect(!model.hasLoadedNotificationPreferences)
        #expect(model.notificationLoadError != nil)
        #expect(fixture.savedPreferences.isEmpty)
        #expect(fixture.deviceRegistrationValues.isEmpty)
        #expect(fixture.authorizationRequests == 0)
    }

    @Test func decliningDevicePermissionKeepsTheExplicitAccountPreference() async {
        let fixture = SettingsFixture()
        let model = fixture.makeModel()
        await model.loadNotificationPreferences()
        #expect(fixture.authorizationRequests == 0)

        await model.setNotificationPreference(\.enabled, to: true)

        #expect(fixture.authorizationRequests == 1)
        #expect(model.notificationAuthorizationStatus == .denied)
        #expect(model.notificationPreferences.enabled)
        #expect(fixture.savedPreferences.map(\.enabled) == [true])
        #expect(fixture.deviceRegistrationValues == [false, true])
    }

    @Test func failedWriteRestoresTheLastSavedSwitchAndDoesNotRegisterIt() async {
        let fixture = SettingsFixture()
        fixture.failSaves = true
        let model = fixture.makeModel()
        await model.loadNotificationPreferences()

        await model.setNotificationPreference(\.enabled, to: true)

        #expect(!model.notificationPreferences.enabled)
        #expect(!model.isNotificationsUpdating)
        #expect(model.error != nil)
        #expect(fixture.deviceRegistrationValues == [false])
        #expect(fixture.authorizationRequests == 0)
    }

    @Test func failedEarlierWritePreservesLaterEditsAndRebasesTheNextSave() async throws {
        let fixture = SettingsFixture()
        fixture.holdFirstSave = true
        let model = fixture.makeModel()
        await model.loadNotificationPreferences()

        let first = Task { await model.setNotificationPreference(\.buildSuccess, to: false) }
        try await waitUntil { fixture.firstSave != nil }
        let later = Task { await model.setNotificationPreference(\.buildFailure, to: false) }
        try await waitUntil { !model.notificationPreferences.buildFailure }
        #expect(model.isNotificationsUpdating)
        fixture.firstSave?.resume(throwing: URLError(.notConnectedToInternet))
        fixture.firstSave = nil
        await first.value
        await later.value

        #expect(model.notificationPreferences.buildSuccess)
        #expect(!model.notificationPreferences.buildFailure)
        #expect(fixture.savedPreferences.count == 2)
        #expect(fixture.savedPreferences.last?.buildSuccess == true)
        #expect(fixture.savedPreferences.last?.buildFailure == false)
        #expect(!model.isNotificationsUpdating)
    }

    @Test func failedEarlierWriteDoesNotEraseANewerValueForTheSameField() async throws {
        let fixture = SettingsFixture()
        fixture.holdFirstSave = true
        let model = fixture.makeModel()
        await model.loadNotificationPreferences()

        let first = Task { await model.setNotificationPreference(\.updateCooldownMinutes, to: 15) }
        try await waitUntil { fixture.firstSave != nil }
        let later = Task { await model.setNotificationPreference(\.updateCooldownMinutes, to: 60) }
        try await waitUntil { model.notificationPreferences.updateCooldownMinutes == 60 }
        fixture.firstSave?.resume(throwing: URLError(.notConnectedToInternet))
        fixture.firstSave = nil
        await first.value
        await later.value

        #expect(model.notificationPreferences.updateCooldownMinutes == 60)
        #expect(fixture.savedPreferences.map(\.updateCooldownMinutes) == [15, 60])
    }

    @Test(arguments: [false, true])
    func leavingTheAccountStopsQueuedWritesAndIgnoresLateResults(saveFails: Bool) async throws {
        let fixture = SettingsFixture()
        fixture.holdFirstSave = true
        let model = fixture.makeModel()
        await model.loadNotificationPreferences()

        let first = Task { await model.setNotificationPreference(\.enabled, to: true) }
        try await waitUntil { fixture.firstSave != nil }
        let queued = Task { await model.setNotificationPreference(\.buildFailure, to: false) }
        try await waitUntil { !model.notificationPreferences.buildFailure }
        let abandonedPreferences = model.notificationPreferences

        // Sign-out and account changes invalidate the writer even if the network
        // request itself ignores cancellation and returns afterward.
        model.cancelPendingUpdates()
        if saveFails {
            fixture.firstSave?.resume(throwing: URLError(.notConnectedToInternet))
        } else {
            fixture.firstSave?.resume()
        }
        fixture.firstSave = nil
        await first.value
        await queued.value
        await model.setNotificationPreference(\.buildSuccess, to: false)
        await model.resumeNotificationSettings()

        #expect(fixture.savedPreferences.count == 1)
        #expect(fixture.deviceRegistrationValues == [false])
        #expect(fixture.authorizationRequests == 0)
        #expect(model.notificationPreferences == abandonedPreferences)
        #expect(model.error == nil)
        #expect(!model.isNotificationsUpdating)
    }

    @Test func failedRepositoryDefaultWriteRevertsTheSwitch() async {
        let fixture = SettingsFixture()
        let model = fixture.makeModel()
        await model.loadUser()

        await model.setBackgroundRefreshDefault(false)

        #expect(model.hasLoadedBackgroundRefreshDefault)
        #expect(model.backgroundRefreshDefault)
        #expect(!model.isBackgroundRefreshDefaultUpdating)
        #expect(model.error != nil)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            await Task.yield()
        }
        try #require(condition(), "The expected in-flight settings operation did not start")
    }
}

@MainActor
private final class SettingsFixture {
    var preferences = NotificationPreferences.default
    var authorization: UNAuthorizationStatus = .notDetermined
    var failLoad = false
    var failSaves = false
    var holdFirstSave = false
    var firstSave: CheckedContinuation<Void, Error>?
    var savedPreferences: [NotificationPreferences] = []
    var deviceRegistrationValues: [Bool] = []
    var authorizationRequests = 0

    func makeModel() -> SettingsViewModel {
        SettingsViewModel(authManager: AuthManager(), dependencies: SettingsDependencies(
            loadUser: {
                try JSONDecoder().decode(User.self, from: Data(#"{"_id":"settings-user","backgroundRefreshDefault":true}"#.utf8))
            },
            loadNotificationPreferences: {
                if self.failLoad { throw URLError(.notConnectedToInternet) }
                return self.preferences
            },
            saveNotificationPreferences: { preferences in
                self.savedPreferences.append(preferences)
                if self.holdFirstSave, self.savedPreferences.count == 1 {
                    try await withCheckedThrowingContinuation { self.firstSave = $0 }
                }
                if self.failSaves { throw URLError(.notConnectedToInternet) }
            },
            saveBackgroundRefreshDefault: { _ in throw URLError(.notConnectedToInternet) },
            authorizationStatus: { self.authorization },
            requestAuthorization: {
                self.authorizationRequests += 1
                self.authorization = .denied
                return false
            },
            syncDeviceRegistration: { self.deviceRegistrationValues.append($0) }
        ))
    }
}
