import SwiftUI

struct RepositoryCard: View {
    let repository: Repository
    var isRefreshing: Bool = false
    var showsBackgroundRefreshBadge: Bool = true
    var onOpenSettings: (() -> Void)? = nil
    var onOpen: (() -> Void)? = nil
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @ScaledMetric(relativeTo: .title3) private var providerIconWidth: CGFloat = 28

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if let onOpen {
                Button(action: onOpen) { cardContent }
                    .buttonStyle(.plain)
                    .accessibilityLabel(accessibilityLabel)
                    .accessibilityHint("View papers and add tracked files")
            } else {
                cardContent
            }
            if let onOpenSettings {
                Button(action: onOpenSettings) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                }
                .buttonStyle(.capsuleLiquidGlass)
                .accessibilityLabel("Settings for \(repository.name)")
                .padding(16)
            }
        }
    }

    private var cardContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header: Provider icon and name
            HStack(spacing: 10) {
                Image(systemName: repository.provider.iconName)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: providerIconWidth)

                VStack(alignment: .leading, spacing: 2) {
                    Text(repository.name)
                        .font(.headline)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)

                    Text(repository.provider.displayName)
                        .font(.caption)
                        .foregroundStyle(metadataColor)
                }

                Spacer()

                if isRefreshing {
                    ProgressView()
                        .scaleEffect(0.8)
                } else {
                    statusDot
                }

                if onOpenSettings != nil {
                    Color.clear.frame(width: 44, height: 44)
                        .accessibilityHidden(true)
                }
            }

            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    counts
                    if showsBackgroundRefreshBadge { backgroundRefreshStat("Background") }
                    commitTime
                }
            } else {
                // Leave out the word "Background" before it has to wrap.
                ViewThatFits(in: .horizontal) {
                    statsRow(backgroundTitle: "Background")
                    statsRow(backgroundTitle: nil)
                }
                .lineLimit(1)
            }

            if let failure {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(GlassTheme.error)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .modifier(GlassCardSurface())
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }

    private func statsRow(backgroundTitle: String?) -> some View {
        HStack(spacing: 16) {
            counts
            if showsBackgroundRefreshBadge { backgroundRefreshStat(backgroundTitle) }
            Spacer()
            commitTime
        }
    }

    @ViewBuilder
    private var counts: some View {
        stat("doc.text", "\(repository.paperCount)")
            .font(.subheadline)
            .foregroundStyle(metadataColor)
        if repository.papersWithErrors > 0 {
            stat("exclamationmark.triangle", "\(repository.papersWithErrors)")
                .font(.subheadline)
                .foregroundStyle(GlassTheme.error)
        }
    }

    private func backgroundRefreshStat(_ title: String?) -> some View {
        stat("clock.arrow.trianglehead.counterclockwise.rotate.90", title)
            .font(.caption)
            .foregroundStyle(metadataColor)
    }

    @ViewBuilder
    private var commitTime: some View {
        if let lastCommitTime = repository.lastCommitTime {
            stat("clock", lastCommitTime.relativeFormatted)
                .font(.caption)
                .foregroundStyle(metadataColor)
        }
    }

    private func stat(_ systemImage: String, _ text: String?) -> some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
            if let text { Text(text).monospacedDigit() }
        }
    }

    private var failure: String? {
        repository.syncStatus == .error && !isRefreshing ? repository.lastSyncError : nil
    }

    private var metadataColor: Color {
        colorSchemeContrast == .increased ? .primary : .secondary
    }

    /// Accessibility label for the entire card
    private var accessibilityLabel: String {
        var components: [String] = [repository.name]
        components.append(repository.provider.displayName)
        components.append("\(repository.paperCount) papers")

        if repository.papersWithErrors > 0 {
            components.append("\(repository.papersWithErrors) with errors")
        }

        if isRefreshing {
            components.append("checking for updates")
        } else {
            components.append(statusAccessibilityLabel)
        }
        if let failure { components.append(failure) }

        return components.joined(separator: ", ")
    }

    /// Accessibility label for the status
    private var statusAccessibilityLabel: String {
        if repository.syncStatus == .error {
            return "repository check failed"
        }

        switch repository.paperSyncStatus {
        case .inSync:
            return "all papers up to date"
        case .needsSync:
            return "changes available"
        case .neverSynced:
            return "not checked yet"
        case .noPapers:
            return "no papers tracked"
        }
    }

    private var statusDot: some View {
        Image(systemName: statusSymbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(statusColor)
            .accessibilityLabel(statusAccessibilityLabel)
    }

    private var statusSymbol: String {
        if repository.syncStatus == .error { return "exclamationmark.triangle.fill" }
        switch repository.paperSyncStatus {
        case .inSync: return "checkmark.circle.fill"
        case .needsSync: return "arrow.triangle.2.circlepath"
        case .neverSynced, .noPapers: return "circle.dashed"
        }
    }

    private var statusColor: Color {
        // First check if there's a sync error at the repository level
        if repository.syncStatus == .error {
            return GlassTheme.error
        }

        // Then check paper sync status
        switch repository.paperSyncStatus {
        case .inSync:
            return GlassTheme.success
        case .needsSync:
            return GlassTheme.warning
        case .neverSynced, .noPapers:
            return GlassTheme.statusNeutral
        }
    }

}

#Preview {
    VStack(spacing: 16) {
        RepositoryCard(repository: .preview)
        RepositoryCard(repository: .previewOutdated)
        RepositoryCard(repository: .previewWithErrors)
        RepositoryCard(repository: .preview, isRefreshing: true)
    }
    .padding()
}
