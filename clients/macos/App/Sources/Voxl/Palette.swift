import AppKit
import SwiftUI

/// The app's own colours, each with a light and a dark value. Everything else is the system's.
///
/// They follow the appearance wherever AppKit or SwiftUI draws them. A layer's colours don't:
/// set those in `updateLayer`, which AppKit calls again when the appearance changes.
enum Palette {
    /// The window around its content. In full screen it's black around a picture in both.
    static let frame = color(0xEDECF0, 0x000000)
    /// Behind a message, and a tile without a picture.
    static let panel = color(0xF9F9FB, 0x131313)
    /// The line around those and around a picture.
    static let edge = NSColor.separatorColor

    /// Behind the tabs.
    static let track = color(0xE4E1E5, 0x191919)
    static let tabSeparator = color(0xCBC8CD, 0x2E2E2E, contrast: (0x8A898F, 0x6E6E6E))
    static let hoveredTab = color(0xD8D7DD, 0x242424)
    static let selectedTab = color(0xF4F3F5, 0x373737)
    /// In light, a tab only has a visible edge with Increase Contrast. Its shadow sets it apart.
    static let selectedTabEdge = color(0xF4F3F5, 0x505050, contrast: (0x76757B, 0x969696))
    static let inactiveTab = color(0xEEECF0, 0x282828)
    static let inactiveTabEdge = color(0xEEECF0, 0x414141, contrast: (0x8A898F, 0x7D7D7D))
    /// Under the selected tab. On the dark track there's nothing to see of one.
    static let tabShadow = NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .clear : .black.withAlphaComponent(0.072) }

    static let text = color(0x1E212A, 0xE0E0E0, contrast: (0x000000, 0xFFFFFF))
    static let secondaryText = color(0x5C5B61, 0x969696, contrast: (0x38373C, 0xC8C8C8))
    /// Small symbols.
    static let symbol = color(0x6E6D73, 0xA6A6A6, contrast: (0x38373C, 0xD0D0D0))
    /// Names and symbols in a window that isn't in front.
    static let inactiveText = color(0x77767C, 0x757575, contrast: (0x5C5B61, 0xA0A0A0))

    /// Around the chosen tile, and a picture that files are dragged over.
    static let ring = color(0x6E6D73, 0xE0E0E0, contrast: (0x222226, 0xFFFFFF))
    /// A notice over a picture. Solid, so it reads the same on any desktop.
    static let notice = color(0xFBFBFC, 0x1C1C1C)

    /// sRGB values. `contrast` is for the system's Increase Contrast setting.
    private static func color(_ light: Int, _ dark: Int, contrast: (light: Int, dark: Int)? = nil) -> NSColor {
        func srgb(_ hex: Int) -> NSColor {
            NSColor(
                srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        let plain = (light: srgb(light), dark: srgb(dark))
        let strong = contrast.map { (light: srgb($0.light), dark: srgb($0.dark)) } ?? plain
        return NSColor(name: nil) { appearance in
            switch appearance.bestMatch(from: [
                .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
            ]) {
            case .darkAqua: plain.dark
            case .accessibilityHighContrastAqua: strong.light
            case .accessibilityHighContrastDarkAqua: strong.dark
            default: plain.light
            }
        }
    }
}

extension View {
    /// The look of a notice over a machine's picture.
    func noticeStyle(in shape: some InsettableShape) -> some View {
        font(.callout.weight(.medium))
            .foregroundStyle(Color(nsColor: Palette.text), Color(nsColor: Palette.secondaryText))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(nsColor: Palette.notice), in: shape)
            .overlay { shape.strokeBorder(Color(nsColor: Palette.edge), lineWidth: 1).allowsHitTesting(false) }
    }
}
