import SwiftUI

extension PaperStatus {
    func iconName(showsDownloadedIndicator: Bool = false) -> String {
        switch self {
        case .synced:
            return showsDownloadedIndicator ? "arrow.down.circle.fill" : "checkmark.circle.fill"
        case .pending:
            return "arrow.triangle.2.circlepath"
        case .building:
            return "ellipsis.circle.fill"
        case .error:
            return "exclamationmark.triangle.fill"
        case .uploaded, .unknown:
            return "doc.fill"
        }
    }

    func accessibilityLabel(showsDownloadedIndicator: Bool = false) -> String {
        switch self {
        case .synced:
            return showsDownloadedIndicator ? "up to date, downloaded" : "up to date"
        case .pending:
            return "changes available"
        case .building:
            return "building"
        case .error:
            return "error"
        case .uploaded:
            return "uploaded"
        case .unknown:
            return "status unknown"
        }
    }
}

/// Rich status indicator for paper detail view, showing status icon and relative time
struct PaperStatusIndicator: View {
    let paper: Paper
    var showsDownloadedIndicator: Bool = false
    var showsIcon = true

    var body: some View {
        HStack(spacing: 6) {
            if showsIcon { statusIcon }
            Text(statusText)
                .font(.subheadline)
        }
        .foregroundStyle(statusColor)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(showsDownloadedIndicator ? "\(statusText), downloaded" : statusText)
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch paper.status {
        case .building:
            ProgressView()
                .scaleEffect(0.7)
        case .synced, .pending, .error, .uploaded, .unknown:
            Image(systemName: paper.status.iconName(showsDownloadedIndicator: showsDownloadedIndicator))
        }
    }

    private var statusText: String {
        switch paper.status {
        case .building:
            return paper.compilationProgress ?? "Compiling..."
        case .synced:
            return "Up to date"
        case .pending:
            return "Changes available"
        case .error:
            if let error = paper.lastSyncError {
                if error.contains("not found") {
                    return "File missing"
                }
            }
            return "Update failed"
        case .uploaded:
            return "Uploaded"
        case .unknown:
            return ""
        }
    }

    private var statusColor: Color {
        switch paper.status {
        case .synced:
            return GlassTheme.success
        case .pending:
            return GlassTheme.warning
        case .building:
            return GlassTheme.accent
        case .error:
            return GlassTheme.error
        case .uploaded, .unknown:
            return GlassTheme.statusNeutral
        }
    }
}

#Preview {
    VStack(spacing: 16) {
        PaperStatusIndicator(paper: Paper.preview)
        PaperStatusIndicator(paper: Paper.preview, showsDownloadedIndicator: true)
        PaperStatusIndicator(paper: Paper.previewError)
    }
    .padding()
}
