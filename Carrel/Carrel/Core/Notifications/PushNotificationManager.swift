import Foundation
import SwiftUI
import UserNotifications
import UIKit

@MainActor
struct PushRegistrationDependencies {
    var authorizationStatus: @MainActor () async -> UNAuthorizationStatus
    var registerToken: @MainActor (String, String) async throws -> Void
    var unregisterToken: @MainActor (String) async throws -> Void
    var registerForRemoteNotifications: @MainActor () -> Void
    var saveEnabledPreference: @MainActor (Bool) -> Void
    var isReady: @MainActor () -> Bool
    var waitForRetry: @MainActor (Duration) async throws -> Void
    var loadEnabledPreference: @MainActor () async throws -> Bool = { throw CancellationError() }

    static let live = PushRegistrationDependencies(
        authorizationStatus: { await UNUserNotificationCenter.current().notificationSettings().authorizationStatus },
        registerToken: { token, environment in
            try await ConvexService.shared.registerDeviceToken(
                token, platform: "ios", environment: environment,
                deviceId: UIDevice.current.identifierForVendor?.uuidString, appVersion: nil
            )
        },
        unregisterToken: { try await ConvexService.shared.unregisterDeviceToken($0) },
        registerForRemoteNotifications: { UIApplication.shared.registerForRemoteNotifications() },
        saveEnabledPreference: { UserDefaults.standard.set($0, forKey: "notifications_enabled") },
        isReady: { NetworkMonitor.shared.isConnected && ConvexService.shared.isAuthenticated },
        waitForRetry: { @MainActor delay in try await Task.sleep(for: delay) },
        loadEnabledPreference: { try await ConvexService.shared.getNotificationPreferences().enabled }
    )
}

@Observable
@MainActor
final class PushNotificationManager {
    static let shared = PushNotificationManager()
    private static let notificationsEnabledKey = "notifications_enabled"

    private(set) var authorizationStatus: UNAuthorizationStatus = .notDetermined
    private var deviceToken: String?
    private var lastRegisteredToken: String?
    private var isAuthenticated = false
    /// This device's copy of the account preference
    private var notificationsEnabled: Bool
    private var hasAccountPreference = false
    private var preferenceRevision = 0
    private var registrationTask: Task<Void, Never>?
    private var authenticationGeneration = 0
    private var registrationRevision = 0
    private let registrationDependencies: PushRegistrationDependencies

    init(notificationsEnabled: Bool? = nil, registrationDependencies: PushRegistrationDependencies = .live) {
        self.notificationsEnabled = notificationsEnabled ?? (UserDefaults.standard.object(
            forKey: Self.notificationsEnabledKey
        ) as? Bool ?? false)
        self.registrationDependencies = registrationDependencies
    }

    private var apnsEnvironment: String {
        #if DEBUG
        return "sandbox"
        #else
        return "production"
        #endif
    }

    func refreshAuthorizationStatus() async {
        let status = await registrationDependencies.authorizationStatus()
        authorizationStatus = status
        if notificationsEnabled, status == .authorized || status == .provisional {
            registerForRemoteNotifications()
        }
    }

    func currentAuthorizationStatus() async -> UNAuthorizationStatus {
        let status = await registrationDependencies.authorizationStatus()
        authorizationStatus = status
        return status
    }

    func requestAuthorization() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        authorizationStatus = settings.authorizationStatus

        if settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional {
            guard notificationsEnabled else { return true }
            registerForRemoteNotifications()
            return true
        }

        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(
                options: [.alert, .badge, .sound]
            )
            await refreshAuthorizationStatus()
            if granted, notificationsEnabled {
                registerForRemoteNotifications()
            }
            return granted
        } catch {
            return false
        }
    }

    func setNotificationsEnabled(_ enabled: Bool) {
        hasAccountPreference = true
        savePreference(enabled)
        queueDeviceRegistration()
    }

    private func savePreference(_ enabled: Bool) {
        preferenceRevision += 1
        notificationsEnabled = enabled
        registrationDependencies.saveEnabledPreference(enabled)
    }

    /// Read the preference of the signed-in account once, so that notifications work
    /// without opening Settings first. This never asks for permission.
    /// - Returns: whether the preference is known
    private func loadAccountPreferenceIfNeeded(generation: Int) async -> Bool {
        guard !hasAccountPreference else { return true }
        let revision = preferenceRevision
        guard let enabled = try? await registrationDependencies.loadEnabledPreference(),
              isAuthenticated, authenticationGeneration == generation, preferenceRevision == revision
        else { return hasAccountPreference }
        hasAccountPreference = true
        if notificationsEnabled != enabled { savePreference(enabled) }
        return true
    }

    func registerForRemoteNotifications() {
        registrationDependencies.registerForRemoteNotifications()
    }

    func setAuthenticated(_ authenticated: Bool) {
        if isAuthenticated != authenticated { authenticationGeneration += 1 }
        isAuthenticated = authenticated
        if !authenticated {
            // Force fresh registration on next login, without accepting a late
            // completion from a request started under the previous account.
            lastRegisteredToken = nil
            registrationRevision += 1
            // The next person to sign in here has their own preference.
            hasAccountPreference = false
            savePreference(false)
            return
        }
        queueDeviceRegistration()
    }

    func updateDeviceToken(_ data: Data) {
        deviceToken = data.map { String(format: "%02x", $0) }.joined()
        queueDeviceRegistration()
    }

    /// Called after foreground/session recovery, including when the cached sign-in
    /// Boolean never changed. Successful registrations do not upload the token again.
    func retryRegistrationIfNeeded() {
        guard isAuthenticated else { return }
        queueDeviceRegistration()
    }

    private func queueDeviceRegistration() {
        let previous = registrationTask
        let generation = authenticationGeneration
        registrationRevision += 1
        let revision = registrationRevision
        registrationTask = Task {
            // Register and unregister must never race. Read the latest preference
            // after the previous request finishes, then reconcile the actual token.
            await previous?.value
            // Coalesce simultaneous sign-in, APNs, and foreground events. A new
            // preference/account event also stops retries of an obsolete request.
            for attempt in 0..<3 {
                guard !Task.isCancelled, isAuthenticated, authenticationGeneration == generation,
                      revision == registrationRevision, registrationDependencies.isReady() else { return }
                // "Off" may only mean that the preference could not be loaded. Do not remove the device for that.
                let isKnown = await loadAccountPreferenceIfNeeded(generation: generation)
                if isKnown || notificationsEnabled, await reconcileDeviceRegistration(generation: generation) { return }
                guard attempt < 2, revision == registrationRevision else { return }
                do { try await registrationDependencies.waitForRetry(.seconds(attempt == 0 ? 1 : 2)) }
                catch { return }
            }
        }
    }

    private func unregisterDeviceToken(generation: Int) async -> Bool {
        guard let token = lastRegisteredToken ?? deviceToken else { return true }
        // Even a failed response may follow a successful server-side removal.
        // Re-enabling must establish registration again instead of trusting it.
        lastRegisteredToken = nil
        do {
            try await registrationDependencies.unregisterToken(token)
            guard isAuthenticated, authenticationGeneration == generation else { return true }
            lastRegisteredToken = nil
            return true
        } catch {
            #if DEBUG
            print("PushNotificationManager: Failed to unregister token: \(error)")
            #endif
            return false
        }
    }

    func handleSilentNotification(userInfo: [AnyHashable: Any]) async -> Bool {
        guard isAuthenticated else { return false }
        guard let aps = userInfo["aps"] as? [String: Any],
              aps["content-available"] as? Int == 1 else {
            return false
        }

        do {
            guard ConvexService.shared.isAuthenticated, let token = ConvexService.shared.authToken,
                  let account = SessionToken(token)?.userID else { return false }
            let papers = try await ConvexService.shared.refreshPapersOnce()
            // An ended session also returns an empty list, which must not replace the saved papers.
            if papers.isEmpty {
                guard try await ConvexService.shared.hasValidSession() else { return false }
            }
            guard isAuthenticated, ConvexService.shared.authToken == token, !Task.isCancelled else { return false }
            return try await LibraryStore.shared.save(papers, accountID: account)
        } catch {
            #if DEBUG
            print("PushNotificationManager: Background refresh failed: \(error)")
            #endif
            return false
        }
    }

    func handleNotificationResponse(userInfo: [AnyHashable: Any]) {
        guard let paperID = notificationPaperID(from: userInfo) else { return }
        AppNavigationCoordinator.shared.openPaper(id: paperID)
    }

    private func reconcileDeviceRegistration(generation: Int) async -> Bool {
        guard isAuthenticated, authenticationGeneration == generation else { return true }
        guard notificationsEnabled else {
            return await unregisterDeviceToken(generation: generation)
        }
        let status = await registrationDependencies.authorizationStatus()
        guard isAuthenticated, authenticationGeneration == generation else { return true }
        authorizationStatus = status
        // The preference can change while the system permission is being read.
        guard notificationsEnabled else {
            return await unregisterDeviceToken(generation: generation)
        }
        guard status == .authorized || status == .provisional else { return true }
        guard let token = deviceToken else {
            registerForRemoteNotifications()
            return true
        }
        guard token != lastRegisteredToken else { return true }
        guard registrationDependencies.isReady() else { return false }

        do {
            try await registrationDependencies.registerToken(token, apnsEnvironment)
            guard isAuthenticated, authenticationGeneration == generation else { return true }
            lastRegisteredToken = token
            return true
        } catch {
            #if DEBUG
            print("PushNotificationManager: Failed to register token: \(error)")
            #endif
            return false
        }
    }

    private func notificationPaperID(from userInfo: [AnyHashable: Any]) -> String? {
        if let paperID = userInfo["paperId"] as? String {
            return paperID
        }

        if let data = userInfo["data"] as? [String: Any],
           let paperID = data["paperId"] as? String {
            return paperID
        }

        if let data = userInfo["data"] as? [String: AnyHashable],
           let paperID = data["paperId"] as? String {
            return paperID
        }

        return nil
    }
}
