import SwiftUI

/// Adds a repository from a connected account or by its link.
struct AddRepositorySheet: View {
    /// The repositories already in the account, or nil while they are loading
    let existing: [Repository]?
    let onAdded: (String) -> Void
    @State private var viewModel = AddRepositoryViewModel()
    @State private var addTask: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let addedURLs = Set((existing ?? []).map { AddRepositoryViewModel.normalized($0.gitUrl) })
        NavigationStack {
            List {
                linkSection
                if !viewModel.connectedProviders.isEmpty { searchField }
                ForEach(viewModel.connectedProviders, id: \.self) { provider in
                    accountSection(provider, addedURLs: addedURLs)
                }
                accountsSection
            }
            .navigationTitle("Add Repository")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        addTask?.cancel()
                        dismiss()
                    }
                }
            }
            .alert("Unable to Add Repository", isPresented: Binding(
                get: { viewModel.error != nil }, set: { if !$0 { viewModel.clearError() } }
            )) {
                Button("OK") { viewModel.clearError() }
            } message: {
                Text(viewModel.error ?? "")
            }
        }
        .interactiveDismissDisabled(viewModel.addingURL != nil)
        .task { await viewModel.load() }
        // An imported PDF or signing out can also close this form.
        .onDisappear { addTask?.cancel() }
    }

    private var linkSection: some View {
        Section {
            HStack {
                TextField("https://github.com/owner/repository", text: $viewModel.link)
                    .keyboardType(.URL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.done)
                    .onSubmit(addLink)
                    .accessibilityLabel("Repository link")
                if let url = viewModel.addingURL, !isListed(url) {
                    ProgressView()
                } else {
                    Button("Add", action: addLink)
                        .buttonStyle(.borderless)
                        .disabled(viewModel.trimmedLink.isEmpty || viewModel.addingURL != nil)
                }
            }
            .frame(minHeight: 44)
        } header: {
            Text("Repository Link")
        } footer: {
            Text("Paste the link of a GitHub, GitLab, or Overleaf project.")
        }
    }

    private var searchField: some View {
        Section("Your Repositories") {
            HStack {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search", text: $viewModel.searchText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
            }
            .frame(minHeight: 44)
        }
    }

    @ViewBuilder
    private func accountSection(_ provider: RepositoryProvider, addedURLs: Set<String>) -> some View {
        Section(provider.displayName) {
            switch viewModel.lists[provider] ?? .loading {
            case .loading:
                ProgressView("Loading repositories…")
            case .failed(let message):
                Text(message).foregroundStyle(.secondary)
                Button("Try Again") { Task { await viewModel.loadList(provider) } }
            case .loaded(let repositories):
                let matches = viewModel.matching(repositories)
                if matches.isEmpty {
                    Text(repositories.isEmpty ? "No repositories in this account." : "No matching repositories.")
                        .foregroundStyle(.secondary)
                }
                ForEach(matches) { repository in
                    row(repository, isAdded: addedURLs.contains(AddRepositoryViewModel.normalized(repository.url)))
                }
            }
        }
    }

    private func row(_ repository: AccountRepository, isAdded: Bool) -> some View {
        Button {
            add { await viewModel.add(repository) }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(repository.fullName)
                        .foregroundStyle(isAdded ? .secondary : .primary)
                    if let description = repository.description, !description.isEmpty {
                        Text(description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                Spacer()
                if viewModel.addingURL == repository.url {
                    ProgressView()
                } else if isAdded {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(GlassTheme.success)
                        .accessibilityHidden(true)
                } else if repository.isPrivate {
                    Image(systemName: "lock")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel("Private")
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isAdded || existing == nil || viewModel.addingURL != nil)
        .accessibilityElement(children: .combine)
        .accessibilityValue(isAdded ? "Already added" : "")
    }

    private var accountsSection: some View {
        Section {
            if let message = viewModel.userLoadError {
                Text(message).foregroundStyle(.secondary)
                Button("Try Again") { Task { await viewModel.load() } }
            }
            Link("Manage Accounts on the Website", destination: AuthManager.siteURL.appendingPathComponent("repositories"))
        } footer: {
            Text("Connect GitHub, GitLab, Overleaf, or a self-hosted GitLab there to add private projects.")
        }
    }

    private func isListed(_ url: String) -> Bool {
        viewModel.lists.values.contains { list in
            if case .loaded(let repositories) = list { return repositories.contains { $0.url == url } }
            return false
        }
    }

    private func addLink() {
        guard !viewModel.trimmedLink.isEmpty else { return }
        add { await viewModel.addLink(existing: existing) }
    }

    private func add(_ operation: @escaping @MainActor () async -> String?) {
        addTask = Task {
            guard let repositoryID = await operation(), !Task.isCancelled else { return }
            HapticManager.success()
            onAdded(repositoryID)
        }
    }
}
