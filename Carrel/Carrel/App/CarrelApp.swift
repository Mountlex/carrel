import SwiftUI

@main
struct CarrelApp: App {
    @State private var authManager = AuthManager.shared
    @State private var appNavigation = AppNavigationCoordinator.shared
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                if hasCompletedOnboarding {
                    ContentView()
                } else {
                    OnboardingView(hasCompletedOnboarding: $hasCompletedOnboarding)
                }
            }
            .environment(authManager)
            .environment(appNavigation)
            .onOpenURL { url in Task { await appNavigation.importPDF(from: url) } }
            .task {
                // Start network monitoring
                NetworkMonitor.shared.start()
                await PushNotificationManager.shared.refreshAuthorizationStatus()
                HapticManager.prepare()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .background { Task { await BackgroundLibraryRefresh.schedule() } }
                guard newPhase == .active else { return }
                Task {
                    HapticManager.prepare()
                    await authManager.refreshSessionIfNeededOnAppActive()
                    PushNotificationManager.shared.retryRegistrationIfNeeded()
                }
            }
        }
        .backgroundTask(.appRefresh(BackgroundLibraryRefresh.taskIdentifier)) {
            await BackgroundLibraryRefresh.schedule()
            await BackgroundLibraryRefresh.live.run()
        }
    }
}
