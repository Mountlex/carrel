import SwiftUI

struct SettingsView: View {
    @Environment(AuthManager.self) private var authManager
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var viewModel: SettingsViewModel?
    @State private var showingLogoutConfirmation = false
    @State private var showingDeleteConfirmation = false
    @State private var pdfCacheSize: Int64 = 0
    @State private var thumbnailCacheSize: Int64 = 0
    @State private var showingRemoveDownloadsConfirmation = false
    @State private var isRemovingDownloads = false

    var body: some View {
        ZStack {
            GlassBackdrop()
            Group {
                if let viewModel = viewModel {
                    settingsContent(viewModel: viewModel)
                } else {
                    ProgressView()
                }
            }
        }
        .navigationTitle("Settings")
        .task {
            if viewModel == nil {
                viewModel = SettingsViewModel(authManager: authManager)
            }
            await viewModel?.loadUser()
            await viewModel?.loadNotificationPreferences()
        }
        .task {
            pdfCacheSize = await PDFCache.shared.cacheSize()
            thumbnailCacheSize = await ThumbnailCache.shared.cacheSize()
        }
        .onChange(of: authManager.userID) { _, userID in
            viewModel?.cancelPendingUpdates()
            guard userID != nil else {
                viewModel = nil
                return
            }
            let replacement = SettingsViewModel(authManager: authManager)
            viewModel = replacement
            Task {
                await replacement.loadUser()
                await replacement.loadNotificationPreferences()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await viewModel?.resumeNotificationSettings() }
            }
        }
    }

    @ViewBuilder
    private func settingsContent(viewModel: SettingsViewModel) -> some View {
        ScrollView {
            VStack(spacing: 20) {
                GlassSection(title: "Account") {
                    accountSectionContent(viewModel: viewModel)
                }

                GlassSection(title: "Notifications") {
                    notificationsSectionContent(viewModel: viewModel)
                }

                GlassSection(title: "Background Refresh") {
                    backgroundRefreshSectionContent(viewModel: viewModel)
                }

                GlassSection(title: "Storage") {
                    storageSectionContent()
                }

                GlassSection(title: "About") {
                    aboutSectionContent()
                }

                Button(role: .destructive) {
                    showingLogoutConfirmation = true
                } label: {
                    HStack {
                        Spacer()
                        Text("Sign Out")
                            .foregroundStyle(GlassTheme.error)
                        Spacer()
                    }
                    .padding(.vertical, 6)
                }
                .buttonStyle(.glass)
                .accessibilityHint("Sign out of your account")

                Button("Delete Account", role: .destructive) {
                    showingDeleteConfirmation = true
                }
                .frame(minHeight: 44)
                .disabled(viewModel.isDeletingAccount)
                .confirmationDialog("Delete your account permanently?", isPresented: $showingDeleteConfirmation, titleVisibility: .visible) {
                    Button("Delete Account", role: .destructive) {
                        Task { await viewModel.deleteAccount() }
                    }
                } message: {
                    Text("This permanently deletes your Carrel account, repositories, papers, and stored files. Your original Git repositories are not deleted. This cannot be undone.")
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 20)
        }
        .alert(
            "Sign Out",
            isPresented: $showingLogoutConfirmation
        ) {
            Button("Cancel", role: .cancel) {}
            Button("Sign Out", role: .destructive) {
                Task {
                    await viewModel.logout()
                }
            }
        } message: {
            Text("Are you sure you want to sign out?")
        }
        .alert("Error", isPresented: Binding(
            get: { viewModel.error != nil },
            set: { if !$0 { viewModel.clearError() } }
        )) {
            Button("OK") {
                viewModel.clearError()
            }
        } message: {
            Text(viewModel.error ?? "Unknown error")
        }
    }

    @ViewBuilder
    private func accountSectionContent(viewModel: SettingsViewModel) -> some View {
        if let user = viewModel.user {
            HStack(spacing: 16) {
                // Avatar
                if let imageUrl = user.image, let url = URL(string: imageUrl) {
                    AsyncImage(url: url) { phase in
                        switch phase {
                        case .success(let image):
                            image
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        default:
                            avatarPlaceholder
                        }
                    }
                    .frame(width: 56, height: 56)
                    .clipShape(Circle())
                } else {
                    avatarPlaceholder
                }

                VStack(alignment: .leading, spacing: 4) {
                    if let name = user.name {
                        Text(name)
                            .font(.headline)
                    }

                    if let email = user.email {
                        Text(email)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    // Show connected providers
                    HStack(spacing: 4) {
                        if user.hasGitHubToken == true {
                            ProviderBadge(provider: "github")
                        }
                        if user.hasGitLabToken == true {
                            ProviderBadge(provider: "gitlab")
                        }
                        if user.hasOverleafCredentials == true {
                            ProviderBadge(provider: "overleaf")
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if viewModel.isLoading {
            HStack {
                Spacer()
                ProgressView()
                Spacer()
            }
            .frame(maxWidth: .infinity, alignment: .center)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(viewModel.userLoadError ?? "Your account could not be loaded.")
                    .foregroundStyle(.secondary)
                Button("Try Again") { Task { await viewModel.loadUser() } }
                    .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func storageSectionContent() -> some View {
        VStack(alignment: .leading, spacing: 12) {
            LabeledContent("Downloaded PDFs", value: formatBytes(pdfCacheSize))
            Divider()
            LabeledContent("Preview Images", value: formatBytes(thumbnailCacheSize))
            Divider()
            Text("Downloaded files let you read papers offline. Removing them frees space on this device, including papers you keep offline.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                showingRemoveDownloadsConfirmation = true
            } label: {
                HStack {
                    Spacer()
                    if isRemovingDownloads { ProgressView() }
                    Text(isRemovingDownloads ? "Removing Downloads…" : "Remove Downloads")
                    Spacer()
                }
                .frame(minHeight: 44)
            }
            .buttonStyle(.glass)
            .disabled(isRemovingDownloads || (pdfCacheSize == 0 && thumbnailCacheSize == 0))
            .accessibilityHint("Removes downloaded PDFs and preview images from this device")
            .confirmationDialog(
                "Remove downloaded files?",
                isPresented: $showingRemoveDownloadsConfirmation,
                titleVisibility: .visible
            ) {
                Button("Remove Downloads", role: .destructive) {
                    Task {
                        isRemovingDownloads = true
                        await PDFCache.shared.clearCache()
                        await ThumbnailCache.shared.clearCache()
                        pdfCacheSize = await PDFCache.shared.cacheSize()
                        thumbnailCacheSize = await ThumbnailCache.shared.cacheSize()
                        isRemovingDownloads = false
                    }
                }
            } message: {
                Text("This includes papers you keep offline. You will need an internet connection to download them again. Your papers and repositories will remain in your account.")
            }
        }
    }

    private func notificationsSectionContent(viewModel: SettingsViewModel) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if viewModel.isNotificationsLoading || (!viewModel.hasLoadedNotificationPreferences && viewModel.notificationLoadError == nil) {
                ProgressView("Loading notification settings…")
                    .font(.subheadline)
            }
            if let message = viewModel.notificationLoadError {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Try Again") { Task { await viewModel.loadNotificationPreferences() } }
                    .frame(minHeight: 44)
            }
            if viewModel.hasLoadedNotificationPreferences {
                notificationControls(viewModel: viewModel)
                    .disabled(viewModel.isNotificationsLoading)
            }
            if viewModel.isNotificationsUpdating {
                ProgressView("Saving changes…")
                    .font(.caption)
            }
        }
    }

    private func notificationControls(viewModel: SettingsViewModel) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Enable Notifications", isOn: preferenceBinding(\.enabled, viewModel: viewModel))
                .disabled(viewModel.isRequestingNotificationAuthorization)

            if viewModel.notificationPreferences.enabled {
                if viewModel.notificationAuthorizationStatus == .denied {
                    Text("Notifications are enabled for your account, but blocked on this device. Allow them in Settings to receive alerts here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .frame(minHeight: 44)
                } else if viewModel.notificationAuthorizationStatus == .notDetermined {
                    Button("Allow Notifications on This Device") {
                        Task { await viewModel.authorizeNotificationsOnThisDevice() }
                    }
                    .frame(minHeight: 44)
                    .disabled(viewModel.isRequestingNotificationAuthorization)
                }
            }

            Divider()

            Toggle("Build Completed", isOn: preferenceBinding(\.buildSuccess, viewModel: viewModel))
                .disabled(!viewModel.notificationPreferences.enabled)

            Divider()

            Toggle("Build Failed", isOn: preferenceBinding(\.buildFailure, viewModel: viewModel))
                .disabled(!viewModel.notificationPreferences.enabled)

            Divider()

            Toggle("Paper Updated", isOn: preferenceBinding(\.paperUpdated, viewModel: viewModel))
                .disabled(!viewModel.notificationPreferences.enabled || !viewModel.notificationPreferences.backgroundSync)

            if !viewModel.notificationPreferences.backgroundSync {
                Text("Allow Background Refresh to receive update notifications.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("Update Notification Frequency") {
                    Picker(
                        "Update Notification Frequency",
                        selection: intPreferenceBinding(\.updateCooldownMinutes, viewModel: viewModel)
                    ) {
                        ForEach(updateCooldownOptions, id: \.self) { minutes in
                            Text(updateCooldownLabel(minutes))
                                .tag(minutes)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                }
                .disabled(
                    !viewModel.notificationPreferences.enabled
                    || !viewModel.notificationPreferences.paperUpdated
                    || !viewModel.notificationPreferences.backgroundSync
                )

                Text("If new commits arrive while a paper is already out of sync, we will notify you at most once per interval when Background Refresh is allowed. Choose Never to disable update notifications.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .tint(GlassTheme.accent)
    }

    private func backgroundRefreshSectionContent(viewModel: SettingsViewModel) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("Allow Background Refresh", isOn: preferenceBinding(\.backgroundSync, viewModel: viewModel))
                .disabled(!viewModel.hasLoadedNotificationPreferences || viewModel.isNotificationsLoading)
                .accessibilityHint("Allows periodic sync checks for enabled repositories.")

            Divider()

            Toggle(
                "Default for repositories",
                isOn: Binding(
                    get: { viewModel.backgroundRefreshDefault },
                    set: { isOn in
                        Task { await viewModel.setBackgroundRefreshDefault(isOn) }
                    }
                )
            )
            .disabled(!viewModel.hasLoadedBackgroundRefreshDefault || viewModel.isLoading || viewModel.isBackgroundRefreshDefaultUpdating)

            if viewModel.isBackgroundRefreshDefaultUpdating {
                ProgressView("Saving default…")
                    .font(.caption)
            }

            Divider()

            Text("Allow Background Refresh pauses or resumes all background refresh tasks. The default applies to repositories set to use it.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .tint(GlassTheme.accent)
    }

    private func preferenceBinding(
        _ keyPath: WritableKeyPath<NotificationPreferences, Bool>,
        viewModel: SettingsViewModel
    ) -> Binding<Bool> {
        Binding(
            get: { viewModel.notificationPreferences[keyPath: keyPath] },
            set: { value in
                Task { await viewModel.setNotificationPreference(keyPath, to: value) }
            }
        )
    }

    private func intPreferenceBinding(
        _ keyPath: WritableKeyPath<NotificationPreferences, Int>,
        viewModel: SettingsViewModel
    ) -> Binding<Int> {
        Binding(
            get: { viewModel.notificationPreferences[keyPath: keyPath] },
            set: { value in
                Task { await viewModel.setNotificationPreference(keyPath, to: value) }
            }
        )
    }

    private var updateCooldownOptions: [Int] {
        [0, 15, 30, 60, -1]
    }

    private func updateCooldownLabel(_ minutes: Int) -> String {
        if minutes < 0 {
            return "Never"
        }
        if minutes == 0 {
            return "Every update"
        }
        return "\(minutes) minutes"
    }

    private func aboutSectionContent() -> some View {
        VStack(alignment: .leading, spacing: 12) {
            LabeledContent("Version", value: Bundle.main.appVersionString)
            Divider()
            LabeledContent("Build", value: Bundle.main.buildNumber)
            Divider()
            Link("Privacy Policy", destination: AuthManager.siteURL.appendingPathComponent("privacy"))
                .frame(minHeight: 44)
            if let websiteURL = URL(string: "https://carrelapp.com") {
                Divider()
                Link(destination: websiteURL) {
                    HStack {
                        Text("Website")
                        Spacer()
                        Image(systemName: "arrow.up.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .foregroundStyle(.primary)
            }
        }
    }

    private var avatarPlaceholder: some View {
        Circle()
            .fill(.quaternary)
            .frame(width: 56, height: 56)
            .overlay {
                Image(systemName: "person.fill")
                    .foregroundStyle(.tertiary)
            }
    }
}

struct ProviderBadge: View {
    let provider: String

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: iconName)
                .font(.caption2)

            Text(displayName)
                .font(.caption2)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .glassEffect(.regular, in: Capsule())
    }

    private var displayName: String {
        switch provider.lowercased() {
        case "github": return "GitHub"
        case "gitlab": return "GitLab"
        case "overleaf": return "Overleaf"
        default: return provider.capitalized
        }
    }

    private var iconName: String {
        switch provider.lowercased() {
        case "github": return "network"
        case "gitlab": return "server.rack"
        case "overleaf": return "leaf"
        default: return "key"
        }
    }
}

extension Bundle {
    var appVersionString: String {
        infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
    }

    var buildNumber: String {
        infoDictionary?["CFBundleVersion"] as? String ?? "1"
    }
}

private func formatBytes(_ bytes: Int64) -> String {
    if bytes == 0 { return "0 MB" }
    let mb = Double(bytes) / (1024 * 1024)
    if mb < 0.1 { return "<0.1 MB" }
    return String(format: "%.1f MB", mb)
}

#Preview {
    NavigationStack {
        SettingsView()
    }
    .environment(AuthManager())
}
