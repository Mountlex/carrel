import SwiftUI
import UIKit
import Testing
@testable import Carrel

@MainActor
struct GlassThemeContrastTests {
    @Test func statusTextMeetsContrastOnSystemSurfacesAndTintedBadges() throws {
        let surfaces: [UIColor] = [
            .systemBackground, .secondarySystemBackground, .tertiarySystemBackground,
            .systemGray6, .secondarySystemGroupedBackground
        ]
        for style in [UIUserInterfaceStyle.light, .dark] {
            for accessibilityContrast in [UIAccessibilityContrast.normal, .high] {
                let traits = UITraitCollection {
                    $0.userInterfaceStyle = style
                    $0.accessibilityContrast = accessibilityContrast
                }
                let minimum = accessibilityContrast == .high ? 7.0 : 4.5
                let buttonInk = try rgb(GlassTheme.onAccentUIColor.resolvedColor(with: traits))
                let accentFill = try rgb(GlassStatusColor.accent.uiColor.resolvedColor(with: traits))
                #expect(contrast(buttonInk, accentFill) >= minimum,
                        "Insufficient contrast for filled accent buttons")
                for status in GlassStatusColor.allCases {
                    let foreground = try rgb(status.uiColor.resolvedColor(with: traits))
                    for surface in surfaces {
                        let background = try rgb(surface.resolvedColor(with: traits))
                        // StatusBadge applies the foreground hue at 12% opacity.
                        let badge = zip(foreground, background).map { $0 * 0.12 + $1 * 0.88 }
                        #expect(contrast(foreground, background) >= minimum,
                                "Insufficient text contrast for \(status), \(style), \(accessibilityContrast)")
                        #expect(contrast(foreground, badge) >= minimum,
                                "Insufficient badge contrast for \(status), \(style), \(accessibilityContrast)")
                    }
                }
            }
        }
    }

    private func rgb(_ color: UIColor) throws -> [Double] {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        try #require(color.getRed(&red, green: &green, blue: &blue, alpha: &alpha))
        return [Double(red), Double(green), Double(blue)]
    }

    // WCAG relative-luminance contrast, using 4.5:1 normally and 7:1 for
    // Increase Contrast: https://www.w3.org/WAI/WCAG22/Understanding/contrast-minimum.html
    private func contrast(_ first: [Double], _ second: [Double]) -> Double {
        let a = luminance(first), b = luminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }

    private func luminance(_ channels: [Double]) -> Double {
        let linear = channels.map { value in
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return zip(linear, [0.2126, 0.7152, 0.0722]).reduce(0) { $0 + $1.0 * $1.1 }
    }
}
