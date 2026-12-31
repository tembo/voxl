import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VoxlKit
import VoxlProtocol

/// The files of the machine in front, in a small window that stays with the machine's.
@MainActor
final class FilesPanel: NSPanel, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private let model: AppModel
    private let front: () -> MainWindow
    /// The folder last shown of each machine.
    private var folders: [UUID: String] = [:]
    private weak var session: MachineSession?
    private var files: [RemoteFile] = []
    private var isCutShort = false
    private var loading: Task<Void, Never>?

    private let up = NSButton(image: NSImage(systemSymbolName: "chevron.up", accessibilityDescription: "Enclosing Folder")!, target: nil, action: nil)
    private let place = NSTextField(labelWithString: "")
    private let table = FilesTable()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let download = NSButton(title: "Download", target: nil, action: nil)
    private let notice = NSHostingView(rootView: AnyView(EmptyView()))

    init(model: AppModel, front: @escaping () -> MainWindow) {
        self.model = model
        self.front = front
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 360),
            styleMask: [.titled, .closable, .resizable, .utilityWindow], backing: .buffered, defer: true)
        title = "Files"
        isReleasedWhenClosed = false
        isRestorable = false
        // Dragging to another app may mean going there first.
        hidesOnDeactivate = false
        collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        contentMinSize = NSSize(width: 340, height: 220)
        delegate = self
        build()
        for name in [NSWindow.didBecomeMainNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: nil)
        }
    }

    private func build() {
        up.target = self
        up.action = #selector(goUp)
        up.bezelStyle = .accessoryBarAction
        up.setContentHuggingPriority(.required, for: .horizontal)
        up.toolTip = "Enclosing Folder (⌘↑)"
        place.lineBreakMode = .byTruncatingMiddle
        place.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        place.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        for (id, title, width) in [("name", "Name", 220.0), ("size", "Size", 74), ("date", "Date Modified", 116)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            column.minWidth = 50
            column.resizingMask = id == "name" ? [.autoresizingMask, .userResizingMask] : .userResizingMask
            table.addTableColumn(column)
        }
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = true
        table.usesAlternatingRowBackgroundColors = true
        table.style = .fullWidth
        table.rowHeight = 22
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openRow)
        table.onOpen = { [weak self] in self?.openSelection() }
        table.onUp = { [weak self] in self?.goUp() }
        // Only copies go out, and only to other apps.
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([], forLocal: true)
        table.setAccessibilityLabel("Files")
        let scroll = NSScrollView()
        scroll.contentView = FilesClipView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.horizontalScrollElasticity = .none
        scroll.borderType = .noBorder

        message.alignment = .center
        message.textColor = .secondaryLabelColor
        download.target = self
        download.action = #selector(downloadSelection)
        download.bezelStyle = .push
        notice.sizingOptions = [.intrinsicContentSize]
        notice.setContentHuggingPriority(.defaultLow, for: .horizontal)
        notice.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let content = NSView()
        for view in [up, place, scroll, message, notice, download] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            up.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 8),
            up.topAnchor.constraint(equalTo: content.topAnchor, constant: 6),
            place.leadingAnchor.constraint(equalTo: up.trailingAnchor, constant: 6),
            place.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            place.centerYAnchor.constraint(equalTo: up.centerYAnchor),
            scroll.topAnchor.constraint(equalTo: up.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            message.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            message.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            message.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            download.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 10),
            download.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
            download.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
            notice.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            notice.trailingAnchor.constraint(lessThanOrEqualTo: download.leadingAnchor, constant: -12),
            notice.centerYAnchor.constraint(equalTo: download.centerYAnchor),
        ])
        contentView = content
        initialFirstResponder = table
    }

    // MARK: Showing it

    func toggle() {
        if isVisible { return close() }
        let window = front()
        if !setFrameUsingName("files") {
            setFrameOrigin(NSPoint(x: window.frame.maxX - frame.width - 28, y: window.frame.minY + 28))
        }
        setFrameAutosaveName("files")
        model.isShowingFiles = true
        attach(to: window)
        makeKeyAndOrderFront(nil)
        refresh()
        // Also finds what the machine's own apps save meanwhile.
        loading = Task { [weak self] in
            await self?.load()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                if self?.occlusionState.contains(.visible) == true { await self?.load() }
            }
        }
    }

    /// Stays in front of the machine's window, and goes where that goes.
    private func attach(to window: MainWindow) {
        guard parent !== window else { return }
        parent?.removeChildWindow(self)
        window.addChildWindow(self, ordered: .above)
    }

    func windowWillClose(_ notification: Notification) {
        loading?.cancel()
        loading = nil
        parent?.removeChildWindow(self)
        model.isShowingFiles = false
        show(nil)
    }

    @objc private func windowChanged(_ notification: Notification) {
        guard isVisible, let window = notification.object as? MainWindow, window === front() else { return }
        attach(to: window)
        refresh()
    }

    override var canBecomeMain: Bool { false }
    /// Escape closes it, as it does other panels.
    override func cancelOperation(_ sender: Any?) { close() }

    /// Follows the machine in front, now and whenever that changes.
    private func refresh() {
        guard model.isShowingFiles else { return }
        withObservationTracking {
            let new = front().session
            _ = (new?.state, new?.fileAccess, model.isShowingAll)
            show(new)
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.refresh()
                await self?.load()
            }
        }
    }

    private var folder: String { session.map { folders[$0.id] ?? $0.fileAccess?.folder ?? "" } ?? "" }

    private func show(_ new: MachineSession?) {
        if session !== new {
            session = new
            fill([], isCutShort: false)
            notice.rootView = AnyView(new.map { TransferNotice(transfers: $0.transfers, directions: [.download], isCompact: true) })
        }
        title = new.map { "Files on \($0.machine.name)" } ?? "Files"
        updateControls()
        guard let new else { return say("No machine is open.") }
        if new.state != .connected {
            fill([], isCutShort: false)
            say("“\(new.machine.name)” isn’t connected.")
        } else if new.fileAccess.map({ $0.upload || $0.download }) != true {
            fill([], isCutShort: false)
            say("File transfer is turned off on this machine.")
        }
    }

    private func say(_ text: String) { message.stringValue = text }

    private func updateControls() {
        place.stringValue = RemotePath.title(folder)
        up.isEnabled = !folder.isEmpty && session?.state == .connected
        download.isEnabled = canDownload && !table.selectedRowIndexes.isEmpty
    }

    private var canDownload: Bool { session?.state == .connected && session?.fileAccess?.download == true }

    // MARK: Contents

    private func load() async {
        guard isVisible, let session, session.state == .connected,
              let access = session.fileAccess, access.upload || access.download
        else { return }
        let folder = folder
        let result: Result<RemoteFolder, any Error>
        do { result = .success(try await session.transfers.list(folder)) } catch { result = .failure(error) }
        // Unless it went on to another folder or machine meanwhile.
        guard self.session === session, self.folder == folder, session.state == .connected else { return }
        switch result {
        case .success(let contents):
            fill(contents.files, isCutShort: contents.isCutShort)
            say(files.isEmpty ? "No files here." : "")
        case .failure(let error):
            fill([], isCutShort: false)
            say("This folder can’t be shown. \(TransferProblem(error).localizedDescription)")
        }
        updateControls()
    }

    private func fill(_ new: [RemoteFile], isCutShort: Bool) {
        self.isCutShort = isCutShort
        table.toolTip = isCutShort ? "Only the first \(RemoteFolder.limit) files are shown." : nil
        guard new != files else { return }
        let selected = Set(table.selectedRowIndexes.map { files[$0].name })
        files = new
        table.reloadData()
        table.sizeToFit()
        table.selectRowIndexes(IndexSet(files.indices.filter { selected.contains(files[$0].name) }), byExtendingSelection: false)
    }

    private func go(to folder: String) {
        guard let session else { return }
        folders[session.id] = folder
        table.deselectAll(nil)
        fill([], isCutShort: false)
        say("")
        updateControls()
        Task { await load() }
    }

    @objc private func goUp() {
        if up.isEnabled { go(to: RemotePath.parent(folder)) }
    }

    @objc private func openRow() {
        if table.clickedRow >= 0 { openSelection() }
    }

    /// Goes to a folder, or saves a file. A file from a machine is never opened here.
    private func openSelection() {
        let rows = table.selectedRowIndexes
        if rows.count == 1, let row = rows.first, files[row].isFolder {
            go(to: RemotePath.join(folder, files[row].name))
        } else {
            downloadSelection()
        }
    }

    // MARK: Saving

    /// Saves to Downloads, and asks what to do about files that are there already.
    @objc private func downloadSelection() {
        guard canDownload, let session, let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        else { return }
        let folder = folder, chosen = table.selectedRowIndexes.map { files[$0] }
        Task {
            for file in chosen {
                var destination = Destination(folder: downloads, name: file.savedName, conflict: .keepBoth)
                if destination.isTaken {
                    guard let choice = await ask(about: destination) else { continue }
                    destination.conflict = choice
                }
                Task { [destination] in await session.transfers.download(file, in: folder, to: destination) }
            }
        }
    }

    /// Nil to leave this one out.
    private func ask(about destination: Destination) async -> Destination.Conflict? {
        let alert = NSAlert()
        alert.messageText = "“\(destination.name)” is already in Downloads."
        alert.informativeText = "Replacing it can’t be undone."
        alert.addButton(withTitle: "Keep Both")
        alert.addButton(withTitle: "Replace").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        switch await alert.beginSheetModal(for: self) {
        case .alertFirstButtonReturn: return .keepBoth
        case .alertSecondButtonReturn: return .replace
        default: return nil
        }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { files.count }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let column else { return nil }
        let file = files[row]
        let cell = tableView.makeView(withIdentifier: column.identifier, owner: nil) as? NSTableCellView ?? FilesTable.cell(column.identifier)
        switch column.identifier.rawValue {
        case "name":
            cell.textField?.stringValue = LocalName.clean(file.name)
            cell.imageView?.image = NSWorkspace.shared.icon(for: file.isFolder ? .folder : file.type)
        case "size":
            cell.textField?.stringValue = file.isFolder ? "–" : file.size.formatted(.byteCount(style: .file))
        default:
            let date = Date(timeIntervalSince1970: file.modified / 1000)
            cell.textField?.stringValue = Calendar.current.isDateInToday(date)
                ? date.formatted(date: .omitted, time: .shortened) : date.formatted(date: .abbreviated, time: .omitted)
        }
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) { updateControls() }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        guard canDownload, let session else { return nil }
        return PromisedDownload.provider(for: files[row], in: folder, from: session)
    }
}

extension RemoteFile {
    /// Its name on this Mac.
    var savedName: String { isFolder ? LocalName.zip(name) : LocalName.clean(name) }
    /// What its name says it is.
    var type: UTType {
        if isFolder { return .zip }
        return UTType(filenameExtension: (LocalName.clean(name) as NSString).pathExtension, conformingTo: .data) ?? .data
    }
}

/// A file being dragged out of the panel. It's only fetched once it's dropped, to where the
/// other app says.
private final class PromisedDownload: NSObject, NSFilePromiseProviderDelegate, Sendable {
    private let file: RemoteFile
    private let folder: String
    private let session: MachineSession
    private static let queue = OperationQueue()

    @MainActor static func provider(for file: RemoteFile, in folder: String, from session: MachineSession) -> NSFilePromiseProvider {
        let delegate = PromisedDownload(file, folder, session)
        let provider = NSFilePromiseProvider(fileType: file.type.identifier, delegate: delegate)
        // The provider doesn't keep its delegate.
        provider.userInfo = delegate
        return provider
    }

    private init(_ file: RemoteFile, _ folder: String, _ session: MachineSession) {
        (self.file, self.folder, self.session) = (file, folder, session)
    }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { Self.queue }
    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { file.savedName }

    func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        // The name in `url` is free, or the other app chose to use it. Never write over a file.
        let destination = Destination(folder: url.deletingLastPathComponent(), name: url.lastPathComponent, conflict: .keepBoth)
        Task { @MainActor [file, folder, session] in
            completionHandler(await session.transfers.download(file, in: folder, to: destination))
        }
    }
}

/// Only scrolls up and down, so the names always show from their start.
private final class FilesClipView: NSClipView {
    override func constrainBoundsRect(_ proposed: NSRect) -> NSRect {
        var bounds = super.constrainBoundsRect(proposed)
        bounds.origin.x = 0
        return bounds
    }
}

/// The panel's list. Return opens, ⌘↑ goes up, and dragging starts from a row's text or icon.
final class FilesTable: NSTableView {
    var onOpen: (() -> Void)?
    var onUp: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let isCommand = event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command
        switch event.specialKey {
        case .carriageReturn, .enter: onOpen?()
        case .upArrow where isCommand: onUp?()
        case .downArrow where isCommand: onOpen?()
        default: super.keyDown(with: event)
        }
    }

    static func cell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = NSTableCellView(), text = NSTextField(labelWithString: "")
        cell.identifier = id
        text.lineBreakMode = .byTruncatingMiddle
        text.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(text)
        cell.textField = text
        var leading = cell.leadingAnchor
        if id.rawValue == "name" {
            let icon = NSImageView()
            icon.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(icon)
            cell.imageView = icon
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: leading, constant: 2),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16),
            ])
            leading = icon.trailingAnchor
        } else {
            text.textColor = .secondaryLabelColor
        }
        NSLayoutConstraint.activate([
            text.leadingAnchor.constraint(equalTo: leading, constant: 4),
            text.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }
}
