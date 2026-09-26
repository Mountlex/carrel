import Foundation
import SwiftUI
import UserNotifications

@MainActor
struct SettingsDependencies {
    var loadUser: () async throws -> User?
    var loadNotificationPreferences: () async throws -> NotificationPreferences
    var saveNotificationPreferences: (NotificationPreferences) async throws -> Void
    var saveBackgroundRefreshDefault: (Bool) async throws -> Void
    var authorizationStatus: () async -> UNAuthorizationStatus
    var requestAuthorization: () async -> Bool
    var syncDeviceRegistration: (Bool) -> Void

    static let live = SettingsDependencies(
        loadUser: { try await ConvexService.shared.getViewer() },
        loadNotificationPreferences: { try await ConvexService.shared.getNotificationPreferences() },
        saveNotificationPreferences: { try await ConvexService.shared.updateNotificationPreferences($0) },
        saveBackgroundRefreshDefault: { try await ConvexService.shared.updateBackgroundRefreshDefault($0) },
        authorizationStatus: { await PushNotificationManager.shared.currentAuthorizationStatus() },
        requestAuthorization: { await PushNotificationManager.shared.requestAuthorization() },
        syncDeviceRegistration: { PushNotificationManager.shared.setNotificationsEnabled($0) }
    )
}

@Observable
@MainActor
final class SettingsViewModel {
    private(set) var user: User?
    private(set) var isLoading = false
    private(set) var error: String?
    private(set) var isDeletingAccount = false
    private(set) var notificationPreferences: NotificationPreferences = .default
    private(set) var isNotificationsLoading = false
    private(set) var isNotificationsUpdating = false
    private(set) var hasLoadedNotificationPreferences = false
    private(set) var notificationLoadError: String?
    private(set) var notificationAuthorizationStatus: UNAuthorizationStatus = .notDetermined
    private(set) var isRequestingNotificationAuthorization = false
    private(set) var backgroundRefreshDefault = true
    private(set) var hasLoadedBackgroundRefreshDefault = false
    private(set) var isBackgroundRefreshDefaultUpdating = false
    private(set) var userLoadError: String?

    private var confirmedNotificationPreferences: NotificationPreferences = .default
    private var notificationEditRevision = 0
    private var notificationFieldRevisions: [PartialKeyPath<NotificationPreferences>: Int] = [:]
    private var notificationSaveTask: Task<Void, Never>?
    private var sessionGeneration = 0
    private var acceptsUpdates = true
    private let accountID: String?
    private let authManager: AuthManager
    private let dependencies: SettingsDependencies

    init(authManager: AuthManager, dependencies: SettingsDependencies = .live) {
        self.authManager = authManager
        self.accountID = authManager.userID
        self.dependencies = dependencies
    }

    private var isCurrentSession: Bool {
        acceptsUpdates && authManager.userID == accountID
    }

    private func isCurrentSession(_ generation: Int) -> Bool {
        isCurrentSession && sessionGeneration == generation && !Task.isCancelled
    }

    /// The view's lifetime is not the account's lifetime: saves may finish when a
    /// tab is hidden, but must stop as soon as this account is left.
    func cancelPendingUpdates() {
        sessionGeneration += 1
        acceptsUpdates = false
        notificationSaveTask?.cancel()
        notificationSaveTask = nil
        notificationFieldRevisions.removeAll()
        isNotificationsUpdating = false
        isNotificationsLoading = false
        isBackgroundRefreshDefaultUpdating = false
        isLoading = false
        isRequestingNotificationAuthorization = false
        error = nil
    }

    func loadUser() async {
        guard isCurrentSession, !isLoading, !isBackgroundRefreshDefaultUpdating else { return }
        let generation = sessionGeneration
        isLoading = true
        userLoadError = nil
        defer { if sessionGeneration == generation { isLoading = false } }

        do {
            let loadedUser = try await dependencies.loadUser()
            guard isCurrentSession(generation) else { return }
            user = loadedUser
            if let user {
                backgroundRefreshDefault = user.backgroundRefreshDefault ?? true
                hasLoadedBackgroundRefreshDefault = true
            } else {
                userLoadError = "Your account could not be loaded."
            }
        } catch {
            guard isCurrentSession(generation) else { return }
            userLoadError = "Your account could not be loaded. Try again when you are connected."
        }
    }

    func loadNotificationPreferences() async {
        guard isCurrentSession, !isNotificationsLoading, !isNotificationsUpdating else { return }
        let generation = sessionGeneration
        isNotificationsLoading = true
        notificationLoadError = nil
        defer { if sessionGeneration == generation { isNotificationsLoading = false } }

        do {
            let preferences = try await dependencies.loadNotificationPreferences()
            guard isCurrentSession(generation) else { return }
            notificationPreferences = preferences
            confirmedNotificationPreferences = preferences
            hasLoadedNotificationPreferences = true
            // Hydration never asks permission or writes account preferences. Only
            // a confirmed value may change this device's push registration.
            dependencies.syncDeviceRegistration(preferences.enabled)
            await refreshNotificationAuthorization()
        } catch {
            guard isCurrentSession(generation) else { return }
            notificationLoadError = "Notification settings could not be loaded. Try again when you are connected."
        }
    }

    func refreshNotificationAuthorization() async {
        guard isCurrentSession else { return }
        let generation = sessionGeneration
        let status = await dependencies.authorizationStatus()
        guard isCurrentSession(generation) else { return }
        notificationAuthorizationStatus = status
    }

    func resumeNotificationSettings() async {
        let generation = sessionGeneration
        await refreshNotificationAuthorization()
        if isCurrentSession(generation), hasLoadedNotificationPreferences {
            dependencies.syncDeviceRegistration(confirmedNotificationPreferences.enabled)
        }
    }

    func setNotificationPreference<Value: Equatable>(
        _ keyPath: WritableKeyPath<NotificationPreferences, Value>,
        to value: Value
    ) async {
        guard isCurrentSession, hasLoadedNotificationPreferences, !isNotificationsLoading,
              notificationPreferences[keyPath: keyPath] != value else { return }
        let generation = sessionGeneration
        notificationPreferences[keyPath: keyPath] = value
        notificationEditRevision += 1
        notificationFieldRevisions[keyPath] = notificationEditRevision

        // Every caller awaits the same serial writer. Later edits remain visible
        // while an earlier request is in flight, and are sent in the next request.
        if notificationSaveTask == nil {
            isNotificationsUpdating = true
            notificationSaveTask = Task { await persistNotificationEdits(generation: generation) }
        }
        await notificationSaveTask?.value
        guard isCurrentSession(generation) else { return }

        if keyPath == \NotificationPreferences.enabled, value as? Bool == true,
           notificationPreferences.enabled, confirmedNotificationPreferences.enabled {
            await requestNotificationAuthorizationIfNeeded()
        }
    }

    private func persistNotificationEdits(generation: Int) async {
        defer {
            if sessionGeneration == generation {
                isNotificationsUpdating = false
                notificationSaveTask = nil
            }
        }
        while isCurrentSession(generation), !notificationFieldRevisions.isEmpty {
            let preferences = notificationPreferences
            let revision = notificationEditRevision
            do {
                try await dependencies.saveNotificationPreferences(preferences)
                guard isCurrentSession(generation) else { return }
                confirmedNotificationPreferences = preferences
                dependencies.syncDeviceRegistration(preferences.enabled)
                NotificationCenter.default.post(name: .accountPreferencesChanged, object: nil)
            } catch {
                guard isCurrentSession(generation) else { return }
                // Roll back only fields from this request. A newer edit, even to
                // the same switch, must not be erased by an older failed request.
                restoreFailedPreference(\.enabled, through: revision)
                restoreFailedPreference(\.buildSuccess, through: revision)
                restoreFailedPreference(\.buildFailure, through: revision)
                restoreFailedPreference(\.paperUpdated, through: revision)
                restoreFailedPreference(\.backgroundSync, through: revision)
                restoreFailedPreference(\.updateCooldownMinutes, through: revision)
                self.error = "Could not save notification settings. Unsaved changes were restored. \(error.localizedDescription)"
            }
            notificationFieldRevisions = notificationFieldRevisions.filter { $0.value > revision }
        }
    }

    private func restoreFailedPreference<Value>(
        _ keyPath: WritableKeyPath<NotificationPreferences, Value>, through revision: Int
    ) {
        if let fieldRevision = notificationFieldRevisions[keyPath], fieldRevision <= revision {
            notificationPreferences[keyPath: keyPath] = confirmedNotificationPreferences[keyPath: keyPath]
        }
    }

    func authorizeNotificationsOnThisDevice() async {
        guard isCurrentSession, hasLoadedNotificationPreferences, notificationPreferences.enabled else { return }
        await requestNotificationAuthorizationIfNeeded()
    }

    private func requestNotificationAuthorizationIfNeeded() async {
        guard isCurrentSession, !isRequestingNotificationAuthorization else { return }
        let generation = sessionGeneration
        isRequestingNotificationAuthorization = true
        defer { if sessionGeneration == generation { isRequestingNotificationAuthorization = false } }
        await refreshNotificationAuthorization()
        guard isCurrentSession(generation) else { return }
        if notificationAuthorizationStatus == .notDetermined {
            _ = await dependencies.requestAuthorization()
            guard isCurrentSession(generation) else { return }
            await refreshNotificationAuthorization()
        }
        // Device permission is distinct from the account preference. Denial on
        // this phone must not turn notifications off on the user's other devices.
    }

    func setBackgroundRefreshDefault(_ value: Bool) async {
        guard isCurrentSession, hasLoadedBackgroundRefreshDefault, !isLoading,
              !isBackgroundRefreshDefaultUpdating, backgroundRefreshDefault != value else { return }
        let generation = sessionGeneration
        let previousValue = backgroundRefreshDefault
        backgroundRefreshDefault = value
        isBackgroundRefreshDefaultUpdating = true
        defer { if sessionGeneration == generation { isBackgroundRefreshDefaultUpdating = false } }

        do {
            try await dependencies.saveBackgroundRefreshDefault(value)
            guard isCurrentSession(generation) else { return }
            NotificationCenter.default.post(name: .accountPreferencesChanged, object: nil)
        } catch {
            guard isCurrentSession(generation) else { return }
            backgroundRefreshDefault = previousValue
            self.error = "Could not save the background refresh default. \(error.localizedDescription)"
        }
    }

    func sendTestNotification() async {
        guard isCurrentSession else { return }
        let generation = sessionGeneration
        do {
            let result = try await ConvexService.shared.sendTestNotification()
            guard isCurrentSession(generation) else { return }
            if result.delivered == 0 {
                self.error = result.reason == "disabled"
                    ? "Enable notifications to send a test."
                    : "No device tokens registered yet."
            }
        } catch {
            guard isCurrentSession(generation) else { return }
            self.error = error.localizedDescription
        }
    }

    func setError(_ message: String) {
        error = message
    }

    func logout() async {
        guard isCurrentSession else { return }
        cancelPendingUpdates()
        await authManager.logout()
    }

    func deleteAccount() async {
        guard isCurrentSession, !isDeletingAccount else { return }
        cancelPendingUpdates()
        let generation = sessionGeneration
        isDeletingAccount = true
        defer { isDeletingAccount = false }
        do {
            try await ConvexService.shared.deleteAccount()
            guard sessionGeneration == generation, authManager.userID == accountID else { return }
            await authManager.logout(revokeRemoteSession: false)
        } catch {
            guard sessionGeneration == generation, authManager.userID == accountID else { return }
            acceptsUpdates = true
            // An interrupted preference write may have reached the server. Load
            // confirmed values again before allowing edits after deletion fails.
            hasLoadedNotificationPreferences = false
            hasLoadedBackgroundRefreshDefault = false
            await loadUser()
            await loadNotificationPreferences()
            guard isCurrentSession(generation) else { return }
            self.error = "Could not delete your account. \(error.localizedDescription)"
        }
    }

    func clearError() {
        error = nil
    }
}
