import SwiftUI

struct GlassCard<Content: View>: View {
    let content: Content
    var isInteractive: Bool

    init(isInteractive: Bool = false, @ViewBuilder content: () -> Content) {
        self.isInteractive = isInteractive
        self.content = content()
    }

    var body: some View {
        content
            .modifier(GlassCardSurface())
    }
}

/// The common card material for papers, repositories, and settings sections.
struct GlassCardSurface: ViewModifier {
    func body(content: Content) -> some View {
        let cardShape = RoundedRectangle(cornerRadius: GlassTheme.cardCornerRadius, style: .continuous)
        content
            .glassEffect(.regular.tint(GlassTheme.cardTint), in: cardShape)
            .overlay {
                cardShape
                    .strokeBorder(GlassTheme.cardStroke, lineWidth: 0.8)
                    .allowsHitTesting(false)
            }
    }
}

struct GlassSection<Content: View>: View {
    let title: String?
    let content: Content

    init(title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title = title {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            GlassCard {
                content
                    .padding()
            }
        }
    }
}

struct GlassButton<Label: View>: View {
    let action: () -> Void
    let label: Label

    init(action: @escaping () -> Void, @ViewBuilder label: () -> Label) {
        self.action = action
        self.label = label()
    }

    var body: some View {
        Button(action: action) {
            label
        }
        .buttonStyle(.glass)
    }
}

enum GlassTheme {
    static let heroCornerRadius: CGFloat = 22
    static let cardCornerRadius: CGFloat = 18
    static let rowCornerRadius: CGFloat = 14
    static let rowPadding: CGFloat = 12
    static let bannerCornerRadius: CGFloat = 12

    static let heroTint: Color = Color.white.opacity(0.12)
    static let cardTint: Color = Color.white.opacity(0.08)
    static let overlayTint: Color = Color.white.opacity(0.18)

    static let cardStroke: Color = Color(uiColor: .separator).opacity(0.25)
    static let overlayStroke: Color = Color.white.opacity(0.28)

    static let accent = GlassStatusColor.accent.color
    static let info = accent
    static let onAccentUIColor = UIColor { $0.userInterfaceStyle == .dark ? .black : .white }
    static let onAccent = Color(uiColor: onAccentUIColor)
    static let success = GlassStatusColor.success.color
    static let warning = GlassStatusColor.warning.color
    static let error = GlassStatusColor.error.color
    static let statusNeutral = GlassStatusColor.neutral.color

    static let motion = Animation.spring(response: 0.32, dampingFraction: 0.86, blendDuration: 0.12)
    static let quickMotion = Animation.easeInOut(duration: 0.22)

    static var rowShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: rowCornerRadius, style: .continuous)
    }

    static var bannerShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: bannerCornerRadius, style: .continuous)
    }
}

/// Text and symbols share semantic hues, with darker ink on light surfaces and
/// brighter ink on dark surfaces. Increase Contrast selects the stronger pair.
nonisolated enum GlassStatusColor: CaseIterable, Sendable {
    case accent, success, warning, error, neutral

    var color: Color { Color(uiColor: uiColor) }

    var uiColor: UIColor {
        UIColor { traits in resolvedColor(for: traits) }
    }

    func resolvedColor(for traits: UITraitCollection) -> UIColor {
        let palette: (light: UInt32, dark: UInt32, highLight: UInt32, highDark: UInt32)
        switch self {
        case .accent: palette = (0x00638E, 0x38BDF8, 0x004366, 0xE0F2FE)
        case .success: palette = (0x166534, 0x4ADE80, 0x0B4B24, 0xBBF7D0)
        case .warning: palette = (0x8A4B00, 0xFBBF24, 0x562D00, 0xFEF3C7)
        case .error: palette = (0xB42323, 0xFB8282, 0x7F1414, 0xFFE0E0)
        case .neutral: palette = (0x52525B, 0xBDBDC5, 0x3F3F46, 0xF4F4F5)
        }
        let isDark = traits.userInterfaceStyle == .dark
        let highContrast = traits.accessibilityContrast == .high
        let hex = highContrast
            ? (isDark ? palette.highDark : palette.highLight)
            : (isDark ? palette.dark : palette.light)
        return UIColor(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1
        )
    }
}

struct GlassBackdrop: View {
    var body: some View {
        LinearGradient(
            colors: [
                Color(.systemBackground),
                Color(.systemGray6),
                Color(.systemBackground).opacity(0.96)
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .ignoresSafeArea()
    }
}

struct GlassRow<Content: View>: View {
    let isInteractive: Bool
    let content: Content

    init(isInteractive: Bool = false, @ViewBuilder content: () -> Content) {
        self.isInteractive = isInteractive
        self.content = content()
    }

    var body: some View {
        let rowShape = GlassTheme.rowShape
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(GlassTheme.rowPadding)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: rowShape)
            .overlay {
                rowShape
                    .strokeBorder(GlassTheme.cardStroke, lineWidth: 0.7)
            }
    }
}

private struct CardPressFeedbackModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var isPressed = false

    func body(content: Content) -> some View {
        content
            .scaleEffect(isPressed && !reduceMotion ? 0.985 : 1)
            .opacity(isPressed ? 0.95 : 1)
            .animation(reduceMotion ? nil : GlassTheme.quickMotion, value: isPressed)
            .simultaneousGesture(
                LongPressGesture(minimumDuration: 0.01, maximumDistance: 16)
                    .updating($isPressed) { value, state, _ in
                        state = value
                    }
            )
    }
}

extension View {
    func cardPressFeedback() -> some View {
        modifier(CardPressFeedbackModifier())
    }
}

#Preview {
    VStack(spacing: 20) {
        GlassCard {
            VStack {
                Text("Glass Card")
                    .font(.headline)
                Text("With some content")
                    .foregroundStyle(.secondary)
            }
            .padding()
        }

        GlassCard(isInteractive: true) {
            VStack {
                Text("Interactive Glass Card")
                    .font(.headline)
                Text("Tap me!")
                    .foregroundStyle(.secondary)
            }
            .padding()
        }

        GlassSection(title: "Section Title") {
            Text("Section content goes here")
        }

        GlassButton(action: {}) {
            Text("Glass Button")
                .padding()
        }
    }
    .padding()
    .background(Color.gray.opacity(0.3))
}
