import SwiftUI
import VoxlKit

/// Everything below the tabs: a rounded area with a thin margin, showing the selected
/// machine's desktop or what's going on instead.
struct MachineView: View {
    let model: AppModel
    let window: MainWindow
    @State private var microphone: Microphone.Notice?
    /// The machine whose desktop was on screen last, until another has been awaited for a moment.
    @State private var last: UUID?

    /// To the left, right and bottom of the area.
    static let margin: CGFloat = 8

    var body: some View {
        let isFullScreen = window.fullScreen.isOn
        let shape = RoundedRectangle(cornerRadius: isFullScreen ? 0 : MainWindow.cornerRadius, style: .continuous)
        let hairline = isFullScreen ? .clear : Color(nsColor: Palette.edge)
        let selected = window.session
        let live = selected?.isLive == true ? selected?.id : nil
        // The first picture is usually quick. The panel would flash between two dark desktops.
        let held = live == nil && selected?.state.isWaiting == true ? last : nil
        ZStack {
            // A message fills the area. A live desktop has its own frame, on the window.
            if live == nil, !window.sessions.contains(where: { $0.id == held }) {
                shape.fill(Color(nsColor: Palette.panel))
                    .strokeBorder(hairline, lineWidth: 1)
            }
            // Every tab keeps its view, so a machine's last picture is there at once.
            ForEach(window.sessions) { session in
                let isShown = session === selected && session.isLive
                StreamHost(
                    session: session,
                    hasKeyboard: session === selected && session.state == .connected && !model.isShowingAll,
                    takesInput: session === selected && session.takesInput && !model.isShowingAll, covered: window.fullScreen.covered)
                    .clipShape(shape)
                    .overlay { shape.inset(by: -1).strokeBorder(hairline, lineWidth: 1).allowsHitTesting(false) }
                    .overlay(alignment: .top) {
                        if isShown {
                            SharpeningNotice(enabled: session.sharpenVideo)
                                .allowsHitTesting(false)
                                // They have the same place.
                                .opacity(microphone == nil ? 1 : 0)
                        }
                    }
                    .aspectRatio(session.desktop, contentMode: .fit)
                    .opacity(isShown || session.id == held ? 1 : 0)
                    .allowsHitTesting(isShown)
                    .accessibilityHidden(!isShown)
            }
            if let selected {
                if !selected.isLive { StateView(session: selected, model: model).id(selected.id) }
                TransferOverlay(session: selected, model: model)
            } else if !model.expanded.isEmpty {
                ContentUnavailableView {
                    Label("Open in Another Window", systemImage: "macwindow.on.rectangle")
                } description: {
                    Text("Close a machine’s own window to have it here as a tab again.")
                        .foregroundStyle(Color(nsColor: Palette.secondaryText))
                } actions: {
                    ForEach(model.expanded) { session in
                        Button("Show “\(session.machine.name)”") { window.show(session.id) }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("No Machines Open", systemImage: "display")
                } description: {
                    Text(model.machines.isEmpty
                        ? "Add a computer running voxl to see its screen here."
                        : "Choose a machine from the toolbar, or add another.")
                        .foregroundStyle(Color(nsColor: Palette.secondaryText))
                } actions: {
                    Button("Add Machine…") { window.edit(nil) }
                }
            }
        }
        .task(id: live) {
            if live == nil { do { try await Task.sleep(for: StateView.patience) } catch { return } }
            last = live
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Over whatever is shown: the machine may be in another tab, or just disconnected.
        .overlay(alignment: .top) {
            if let microphone {
                NoticeLabel(
                    text: "Microphone " + (microphone.isOn ? "on" : "off") + (microphone.reason.map { ": " + $0 } ?? ""),
                    symbol: microphone.isOn ? "mic" : "mic.slash")
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: model.microphone.notice) { _, new in microphone = new }
        .task(id: microphone) {
            guard let microphone else { return }
            // One that comes unasked takes longer to notice and read.
            do { try await Task.sleep(for: .seconds(microphone.reason == nil ? 2 : 5)) } catch { return }
            withAnimation(.easeOut(duration: 0.15)) { self.microphone = nil }
        }
        .padding([.horizontal, .bottom], isFullScreen ? 0 : Self.margin)
    }
}

/// Puts a machine's stream view in the window, and gives it the mouse and keyboard while
/// it's selected and shows the machine as it is now.
private struct StreamHost: NSViewRepresentable {
    let session: MachineSession
    private var view: StreamView { session.view }
    /// From when it's connected, so that keys pressed before there's a picture go nowhere
    /// instead of making the window beep.
    let hasKeyboard: Bool
    /// Hidden tabs are still in the window, where AppKit tells them about the mouse.
    let takesInput: Bool
    let covered: CGFloat

    /// In a view of this window's own: a machine that moves to another window takes only the
    /// stream view with it, whichever window SwiftUI updates first.
    func makeNSView(context: Context) -> DropHost {
        let host = DropHost()
        view.frame = host.bounds
        view.autoresizingMask = [.width, .height]
        host.addSubview(view)
        return host
    }

    func updateNSView(_ host: DropHost, context: Context) {
        view.acceptsInput = takesInput
        view.covered = covered
        host.session = session
        host.isShown = takesInput
        // After this update: the window isn't set on the first one.
        DispatchQueue.main.async {
            guard let window = view.window, view.superview === host else { return }
            if hasKeyboard {
                // The overview may have opened since, and has the keyboard then.
                if (window as? MainWindow)?.model.isShowingAll == true { return }
                if window.firstResponder !== view { window.makeFirstResponder(view) }
            } else if window.firstResponder === view {
                window.makeFirstResponder(nil)
            }
        }
    }
}

/// A short message at the top of the picture.
private struct NoticeLabel: View {
    let text: String
    let symbol: String

    var body: some View {
        Label(text, systemImage: symbol)
            .noticeStyle(in: Capsule())
            .padding(.top, 16)
    }
}

/// Only show a notice when the user changes the setting.
private struct SharpeningNotice: View {
    let enabled: Bool
    @State private var notice: Bool?

    var body: some View {
        ZStack {
            if let notice {
                NoticeLabel(text: notice ? "Upscale sharpening on" : "Upscale sharpening off", symbol: "display")
            }
        }
        .onChange(of: enabled) { _, value in notice = value }
        .task(id: notice) {
            guard notice != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            withAnimation(.easeOut(duration: 0.15)) { notice = nil }
        }
    }
}
