import AppKit

/// Light, dark or the Mac's own, for every window and menu. Light until the user chooses.
@MainActor
final class AppearanceSetting: NSObject, NSMenuItemValidation {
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

    var choice: Choice { UserDefaults.standard.string(forKey: Self.key).flatMap(Choice.init) ?? .light }

    /// Every open window changes with it.
    func apply() { NSApp.appearance = choice.appearance }

    // MARK: View menu

    /// View → Appearance.
    func makeMenu() -> NSMenuItem {
        let menu = NSMenu(title: "Appearance")
        for choice in Choice.allCases {
            let item = menu.addItem(withTitle: choice.title, action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice
        }
        let item = NSMenuItem(title: menu.title, action: nil, keyEquivalent: "")
        item.submenu = menu
        return item
    }

    @objc private func choose(_ item: NSMenuItem) {
        guard let choice = item.representedObject as? Choice else { return }
        UserDefaults.standard.set(choice.rawValue, forKey: Self.key)
        apply()
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        item.state = item.representedObject as? Choice == choice ? .on : .off
        return true
    }
}
