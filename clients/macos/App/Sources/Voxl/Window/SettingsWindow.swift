import AppKit

/// voxl → Settings…: the appearance and the menu bar icon. Each applies at once. A panel, so
/// it doesn't keep voxl running after the last window closes.
@MainActor
final class SettingsWindow: NSPanel {
    private let appearanceSetting: AppearanceSetting
    private let menuBar: MenuBarIcon
    let appearanceControl = NSSegmentedControl(
        labels: AppearanceSetting.Choice.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    let menuBarSwitch = NSSwitch()

    init(appearance: AppearanceSetting, menuBar: MenuBarIcon) {
        appearanceSetting = appearance
        self.menuBar = menuBar
        super.init(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        title = "Settings"
        isReleasedWhenClosed = false
        isRestorable = false
        hidesOnDeactivate = false
        tabbingMode = .disallowed
        // Also over a full screen window.
        collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        titlebarAppearsTransparent = true
        backgroundColor = Palette.frame
        build()
        menuBar.onUpdate = { [weak self] in self?.refresh() }
        refresh()
    }

    private func build() {
        appearanceControl.target = self
        appearanceControl.action = #selector(chooseAppearance)
        menuBarSwitch.target = self
        menuBarSwitch.action = #selector(switchMenuBar)
        menuBarSwitch.controlSize = .small
        let rows = [("Appearance", appearanceControl), ("Show in menu bar", menuBarSwitch)].map { title, control in
            control.setAccessibilityLabel(title)
            let label = NSTextField(labelWithString: title)
            // The control says it.
            label.cell?.setAccessibilityElement(false)
            return [label, control]
        }
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 0
        grid.columnSpacing = 32
        grid.column(at: 1).xPlacement = .trailing
        for i in rows.indices {
            grid.row(at: i).height = 44
            grid.row(at: i).yPlacement = .center
        }

        let card = NSBox(), line = NSBox(), content = NSView()
        card.boxType = .custom
        card.titlePosition = .noTitle
        card.contentViewMargins = .zero
        card.cornerRadius = MainWindow.cornerRadius
        card.fillColor = Palette.panel
        card.borderColor = Palette.edge
        line.boxType = .separator
        line.setAccessibilityElement(false)
        for (view, parent) in [(card, content), (grid, card.contentView!), (line, card.contentView!)] {
            view.translatesAutoresizingMaskIntoConstraints = false
            parent.addSubview(view)
        }
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: content.topAnchor, constant: 4),
            card.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            card.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            card.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            grid.topAnchor.constraint(equalTo: card.topAnchor),
            grid.bottomAnchor.constraint(equalTo: card.bottomAnchor),
            grid.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            grid.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            line.centerYAnchor.constraint(equalTo: card.centerYAnchor),
            line.leadingAnchor.constraint(equalTo: grid.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: grid.trailingAnchor),
        ])
        contentView = content
        setContentSize(content.fittingSize)
        initialFirstResponder = appearanceControl
        appearanceControl.nextKeyView = menuBarSwitch
        menuBarSwitch.nextKeyView = appearanceControl
    }

    /// Opens it, or brings it forward, on the display in use.
    func show(on screen: NSScreen?) {
        if !isVisible, let area = (screen ?? .main)?.visibleFrame {
            setFrameOrigin(NSPoint(x: (area.midX - frame.width / 2).rounded(), y: (area.midY + area.height / 6 - frame.height / 2).rounded()))
        }
        makeKeyAndOrderFront(nil)
    }

    /// The View menu has the menu bar icon's setting too.
    private func refresh() {
        appearanceControl.selectedSegment = AppearanceSetting.Choice.allCases.firstIndex(of: appearanceSetting.choice) ?? 0
        menuBarSwitch.state = menuBar.isOn ? .on : .off
    }

    @objc private func chooseAppearance() {
        appearanceSetting.choice = AppearanceSetting.Choice.allCases[appearanceControl.selectedSegment]
    }

    @objc private func switchMenuBar() {
        menuBar.isOn = menuBarSwitch.state == .on
        // Without the icon the main window may have opened, over this one.
        makeKeyAndOrderFront(nil)
    }

    /// A machine's window stays the main one, for the menus and when this closes.
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { performClose(sender) }
}
