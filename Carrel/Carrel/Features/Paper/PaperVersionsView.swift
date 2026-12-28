import SwiftUI

/// Earlier builds of a repository paper. Opening one never changes the paper itself.
struct PaperVersionsView: View {
    let paper: Paper
    @State private var versions: [PaperVersion]?
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var updatingVersionID: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Version History")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                }
                .navigationDestination(for: PaperVersion.self) { version in
                    PaperVersionReader(paperID: paper.id, version: version)
                }
        }
        .task { await load() }
        .alert("Error", isPresented: Binding(get: { actionError != nil }, set: { if !$0 { actionError = nil } })) {
            Button("OK") { actionError = nil }
        } message: {
            Text(actionError ?? "Unknown error")
        }
    }

    @ViewBuilder
    private var content: some View {
        if let versions, !versions.isEmpty {
            List {
                Section {
                    ForEach(versions) { row($0) }
                } footer: {
                    Text("Older versions are removed automatically. Pin a version to keep it.")
                }
            }
        } else if versions != nil {
            ContentUnavailableView(
                "No Earlier Versions", systemImage: "clock.arrow.circlepath",
                description: Text("When this paper is rebuilt, its previous PDF appears here.")
            )
        } else if let loadError {
            ContentUnavailableView {
                Label("Unable to Load Versions", systemImage: "exclamationmark.triangle")
            } description: {
                Text(loadError)
            } actions: {
                Button("Try Again") { Task { await load() } }
                    .buttonStyle(.bordered)
            }
        } else {
            ProgressView("Loading versions…")
        }
    }

    private func row(_ version: PaperVersion) -> some View {
        NavigationLink(value: version) {
            VStack(alignment: .leading, spacing: 4) {
                Text(version.title)
                    .lineLimit(2)
                HStack(spacing: 6) {
                    if version.isPinned {
                        Image(systemName: "pin.fill")
                            .accessibilityLabel("Pinned")
                    }
                    Text(version.details)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
        .disabled(version.pdfURL == nil)
        .swipeActions { pinButton(version) }
        .contextMenu { pinButton(version) }
    }

    private func pinButton(_ version: PaperVersion) -> some View {
        Button {
            Task { await togglePin(version) }
        } label: {
            Label(version.isPinned ? "Unpin" : "Pin", systemImage: version.isPinned ? "pin.slash" : "pin")
        }
        .tint(GlassTheme.accent)
        .disabled(updatingVersionID != nil)
    }

    private func load() async {
        loadError = nil
        do {
            versions = try await ConvexService.shared.listPaperVersions(paperID: paper.id)
        } catch {
            guard !Task.isCancelled else { return }
            loadError = NetworkMonitor.shared.isConnected
                ? error.userMessage : "Connect to the internet to see earlier versions."
        }
    }

    private func togglePin(_ version: PaperVersion) async {
        guard updatingVersionID == nil else { return }
        updatingVersionID = version.id
        defer { updatingVersionID = nil }
        do {
            let isPinned = try await ConvexService.shared.setVersionPinned(id: version.id, pinned: !version.isPinned)
            if let index = versions?.firstIndex(where: { $0.id == version.id }) { versions?[index].isPinned = isPinned }
        } catch {
            actionError = "Couldn’t change this version. \(error.userMessage)"
        }
    }
}

private struct PaperVersionReader: View {
    let paperID: String
    let version: PaperVersion
    @State private var findRequest = 0
    @State private var isFullScreen = false

    var body: some View {
        Group {
            if let url = version.pdfURL {
                PDFReaderView(
                    paperID: paperID, url: url, revision: version.createdAt,
                    findRequest: findRequest, isCurrentVersion: false, isFullScreen: $isFullScreen
                )
            }
        }
        .navigationTitle(version.createdAt.formatted(date: .abbreviated, time: .shortened))
        .navigationBarTitleDisplayMode(.inline)
        .readerFullScreen(isFullScreen)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Find in PDF", systemImage: "magnifyingglass") { findRequest += 1 }
            }
        }
    }
}

extension PaperVersion {
    private var date: String { createdAt.formatted(date: .abbreviated, time: .shortened) }

    private var message: String? {
        commitMessage?.split(whereSeparator: \.isNewline).first.map(String.init)
    }

    /// What changed or, for versions saved without that information, when it was built.
    var title: String { message ?? date }

    var details: String {
        var parts = [message == nil ? nil : date, "Commit \(commitHash.prefix(7))"].compactMap(\.self)
        if let pageCount { parts.append(pageCount == 1 ? "1 page" : "\(pageCount) pages") }
        return parts.joined(separator: " · ")
    }
}
