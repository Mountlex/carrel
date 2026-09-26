import SwiftUI

struct AddPaperFromRepoView: View {
    let repository: Repository
    @State private var viewModel: AddPaperFromRepoViewModel
    @State private var selectedFilePath: String?
    @State private var createdPaperID: String?
    @State private var createdPaperAccountID: String?
    @State private var configureDetent: PresentationDetent = .large
    @Environment(\.dismiss) private var dismiss
    @Environment(AuthManager.self) private var authManager

    init(repository: Repository) {
        self.repository = repository
        self._viewModel = State(initialValue: AddPaperFromRepoViewModel(repository: repository))
    }

    var body: some View {
        fileBrowserSection
            .navigationTitle("Add Paper")
            .navigationBarTitleDisplayMode(.inline)
            .task {
                await viewModel.loadFiles()
            }
            .onDisappear { viewModel.cancelLoading() }
            .sheet(item: Binding(
                get: { selectedFilePath.map { SelectedFile(path: $0) } },
                set: { selectedFilePath = $0?.path }
            ), onDismiss: {
                guard let paperID = createdPaperID else { return }
                let accountID = createdPaperAccountID
                createdPaperID = nil
                createdPaperAccountID = nil
                guard authManager.isAuthenticated, accountID != nil, authManager.userID == accountID else { return }
                dismiss()
                AppNavigationCoordinator.shared.openPaper(id: paperID, buildOnOpen: true)
            }) { file in
                ConfigurePaperSheet(
                    repository: repository,
                    filePath: file.path,
                    onCreated: { paperID in
                        createdPaperID = paperID
                        createdPaperAccountID = authManager.userID
                        selectedFilePath = nil
                    }
                )
                .presentationDetents([.medium, .large], selection: $configureDetent)
                .presentationDragIndicator(.visible)
            }
    }

    // MARK: - File Browser Section

    private var fileBrowserSection: some View {
        VStack(spacing: 0) {
            // Breadcrumb navigation
            breadcrumbNavigation
                .padding(.horizontal)
                .padding(.bottom, 8)

            Divider()

            // File list
            if viewModel.isLoadingFiles || (!viewModel.hasLoadedFiles && viewModel.loadError == nil) {
                Spacer()
                ProgressView("Loading files...")
                Spacer()
            } else if let error = viewModel.loadError {
                Spacer()
                ContentUnavailableView {
                    Label("Failed to Load", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Retry") {
                        Task {
                            await viewModel.loadFiles()
                        }
                    }
                }
                Spacer()
            } else if viewModel.files.isEmpty {
                Spacer()
                ContentUnavailableView {
                    Label("No Files", systemImage: "folder")
                } description: {
                    Text("No .tex or .pdf files found in this directory.")
                }
                Spacer()
            } else {
                fileList
            }
        }
    }

    private var breadcrumbNavigation: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                // Root button
                Button {
                    Task {
                        await viewModel.navigateToBreadcrumb(index: -1)
                    }
                } label: {
                    Image(systemName: "house.fill")
                        .font(.caption)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityLabel("Repository root")
                .accessibilityHint("Show files at the top level")

                if !viewModel.breadcrumbs.isEmpty {
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }

                ForEach(Array(viewModel.breadcrumbs.enumerated()), id: \.offset) { index, name in
                    Button {
                        Task {
                            await viewModel.navigateToBreadcrumb(index: index)
                        }
                    } label: {
                        Text(name)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("Folder, \(name)")
                    .accessibilityHint("Show files in this folder")

                    if index < viewModel.breadcrumbs.count - 1 {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
            }
        }
    }

    private var fileList: some View {
        ScrollView {
            LazyVStack(spacing: 8) {
                // Back button if not at root
                if !viewModel.currentPath.isEmpty {
                    Button {
                        Task {
                            await viewModel.navigateUp()
                        }
                    } label: {
                            FileRow(
                                icon: "arrow.left",
                                iconColor: .secondary,
                                name: "Parent Folder",
                                isTracked: false,
                                isInteractive: false
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Go up one folder")
                }

                ForEach(viewModel.files) { file in
                    if file.isDirectory {
                        Button {
                            Task {
                                await viewModel.navigateToFolder(file)
                            }
                        } label: {
                            FileRow(
                                icon: "folder.fill",
                                iconColor: .blue,
                                name: file.name,
                                isTracked: false,
                                isInteractive: false
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Folder, \(file.name)")
                        .accessibilityHint("Open folder")
                    } else {
                        let isTracked = viewModel.isFileTracked(file.path)
                        if isTracked {
                            // Already tracked - show but don't allow tapping
                            FileRow(
                                icon: file.isTexFile ? "doc.text.fill" : "doc.fill",
                                iconColor: .secondary,
                                name: file.name,
                                isTracked: true,
                                isInteractive: false
                            )
                        } else {
                            Button {
                                configureDetent = .large
                                selectedFilePath = file.path
                            } label: {
                                FileRow(
                                    icon: file.isTexFile ? "doc.text.fill" : "doc.fill",
                                    iconColor: file.isTexFile ? .green : .red,
                                    name: file.name,
                                    isTracked: false,
                                    isInteractive: false
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("Add this file as a paper")
                        }
                    }
                }
            }
            .padding()
        }
    }

}

// MARK: - Helper Types

private struct SelectedFile: Identifiable {
    let path: String
    var id: String { path }
}

// MARK: - File Row Component

private struct FileRow: View {
    let icon: String
    let iconColor: Color
    let name: String
    let isTracked: Bool
    let isInteractive: Bool
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        GlassRow(isInteractive: isInteractive) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(iconColor)
                    .frame(width: 24)
                    .accessibilityHidden(true)

                Text(name)
                    .font(.body)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                    .truncationMode(.middle)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(isTracked ? .secondary : .primary)

                Spacer()

                if isTracked {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(GlassTheme.success)
                        .accessibilityHidden(true)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(isTracked ? "Already added" : "")
    }
}

#Preview {
    NavigationStack {
        AddPaperFromRepoView(repository: .preview)
    }
    .environment(AuthManager())
}
