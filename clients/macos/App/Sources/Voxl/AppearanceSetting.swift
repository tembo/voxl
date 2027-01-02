import AppKit

/// Light, dark or the Mac's own, for every window and menu. Light until the user chooses.
@MainActor
final class AppearanceSetting {
    static let key = "appearance"

    enum Choice: String, CaseIterable {
        case light, dark, system

        var title: String {
            switch self {
            case .light: "Light"
            case .dark: "Dark"
            case .system: "Match System"
            }
        }

        /// Nil follows the Mac.
        fileprivate var appearance: NSAppearance? {
            switch self {
            case .light: NSAppearance(named: .aqua)
            case .dark: NSAppearance(named: .darkAqua)
            case .system: nil
            }
        }
    }

    /// Saved, and applied at once.
    var choice: Choice {
        get { UserDefaults.standard.string(forKey: Self.key).flatMap(Choice.init) ?? .light }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Self.key)
            apply()
        }
    }

    /// Every open window changes with it.
    func apply() { NSApp.appearance = choice.appearance }
}
