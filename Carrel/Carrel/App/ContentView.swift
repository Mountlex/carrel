import SwiftUI
import Combine

struct ContentView: View {
    @Environment(AuthManager.self) private var authManager
    @Environment(AppNavigationCoordinator.self) private var appNavigation
    @State private var hasCheckedStoredTokens = false

    var body: some View {
        Group {
            if !hasCheckedStoredTokens {
                ZStack {
                    Color(uiColor: .systemBackground)
                        .ignoresSafeArea()
                    ProgressView()
                }
            } else if authManager.isAuthenticated {
                MainTabView()
            } else {
                LoginView()
            }
        }
        .alert("Unable to Add PDF", isPresented: Binding(
            get: { appNavigation.importError != nil }, set: { if !$0 { appNavigation.importError = nil } }
        )) {
            Button("OK") { appNavigation.importError = nil }
        } message: {
            Text(appNavigation.importError ?? "")
        }
        .task {
            guard !hasCheckedStoredTokens else { return }
            await authManager.loadStoredTokens()
            PushNotificationManager.shared.setAuthenticated(authManager.isAuthenticated)
            hasCheckedStoredTokens = true
        }
        .onChange(of: authManager.isAuthenticated) { _, isAuthenticated in
            PushNotificationManager.shared.setAuthenticated(isAuthenticated)
            // Something opened before signing in waits. What is left over from this account does not.
            if !isAuthenticated { appNavigation.reset() }
        }
        .onReceive(ConvexService.shared.$isAuthenticated.removeDuplicates()) { isReady in
            if isReady { PushNotificationManager.shared.retryRegistrationIfNeeded() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .networkStatusChanged)) { notification in
            guard let isConnected = notification.object as? Bool, isConnected else { return }
            Task {
                await authManager.refreshSessionIfNeededOnAppActive()
                PushNotificationManager.shared.retryRegistrationIfNeeded()
            }
        }
    }
}

struct MainTabView: View {
    @Environment(AuthManager.self) private var authManager
    /// Opened once the form to add it has closed
    @State private var addedPaper: (id: String, accountID: String)?
    @Environment(AppNavigationCoordinator.self) private var appNavigation

    var body: some View {
        TabView(selection: Binding(
            get: { appNavigation.selectedTab },
            set: { appNavigation.selectedTab = $0 }
        )) {
            NavigationStack {
                GalleryView()
            }
            .tag(AppNavigationCoordinator.Tab.papers)
            .tabItem {
                Label("Papers", systemImage: "doc.text.fill")
            }

            NavigationStack {
                RepositoryListView()
            }
            .tag(AppNavigationCoordinator.Tab.repositories)
            .tabItem {
                Label("Repositories", systemImage: "folder.fill")
            }

            NavigationStack {
                SettingsView()
            }
            .tag(AppNavigationCoordinator.Tab.settings)
            .tabItem {
                Label("Settings", systemImage: "gear")
            }
        }
        .tint(GlassTheme.accent)
        .sheet(item: Binding(get: { appNavigation.importedPDF }, set: { appNavigation.importedPDF = $0 }), onDismiss: {
            if let addedPaper, authManager.isAuthenticated, authManager.userID == addedPaper.accountID {
                appNavigation.openPaper(id: addedPaper.id)
            }
            addedPaper = nil
        }) { file in
            if let userID = authManager.userID {
                PaperImportSheet(file: file, userID: userID) { paperID in
                    addedPaper = (paperID, userID)
                    appNavigation.importedPDF = nil
                }
            }
        }
    }
}

#Preview {
    ContentView()
        .environment(AuthManager())
        .environment(AppNavigationCoordinator.shared)
}
