import SwiftUI

/// A recoverable connection state, separate from an empty account or a failed user action.
struct ConnectionStatusView: View {
    let state: SubscriptionState
    var hasContent = false
    let retry: () -> Void

    private var isOffline: Bool { !NetworkMonitor.shared.isConnected }
    private var title: String {
        if isOffline { return "You're Offline" }
        return state == .waitingForConnection ? "Connecting…" : "Unable to Update"
    }
    private var message: String {
        if isOffline {
            return hasContent ? "Showing saved content. Updates resume when you're online." : "Connect to the internet to load your content."
        }
        if state == .waitingForConnection { return "Waiting for a connection to your account. Your saved content is kept." }
        return hasContent ? "Showing the latest available content. We'll keep trying to reconnect." : "Your content couldn't be loaded. We'll keep trying to reconnect."
    }

    var body: some View {
        if hasContent {
            VStack(alignment: .leading, spacing: 8) {
                Label(message, systemImage: isOffline ? "wifi.slash" : "arrow.clockwise")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if !isOffline {
                    Button("Retry", action: retry)
                        .frame(minHeight: 44)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.regularMaterial)
        } else {
            ContentUnavailableView {
                Label(title, systemImage: isOffline ? "wifi.slash" : "arrow.clockwise")
            } description: {
                Text(message)
            } actions: {
                Button("Retry", action: retry)
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(GlassTheme.onAccent)
                    .disabled(isOffline)
            }
        }
    }
}
