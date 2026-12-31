import SwiftUI
import VoxlKit

/// Everything below the tabs: a rounded area with a thin black margin, showing the selected
/// machine's desktop or what's going on instead.
struct MachineView: View {
    let model: AppModel
    let window: MainWindow

    /// Black to the left, right and bottom of the area.
    static let margin: CGFloat = 8

    var body: some View {
        let isFullScreen = window.fullScreen.isOn
        let shape = RoundedRectangle(cornerRadius: isFullScreen ? 0 : MainWindow.cornerRadius, style: .continuous)
        let hairline = isFullScreen ? .clear : Color(nsColor: .separatorColor)
        let selected = window.session
        ZStack {
            // A message fills the area. A live desktop has its own frame, on the black.
            if selected?.isLive != true {
                shape.fill(Color(white: 0.075))
                    .strokeBorder(hairline, lineWidth: 1)
            }
            // Every tab keeps its view, so a machine's last picture is there at once.
            ForEach(window.sessions) { session in
                let isShown = session === selected && session.isLive
                StreamHost(
                    view: session.view, hasKeyboard: session === selected && session.state == .connected,
                    takesInput: session === selected && session.takesInput, covered: window.fullScreen.covered)
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(hairline, lineWidth: 1).allowsHitTesting(false) }
                    .overlay(alignment: .top) {
                        if isShown {
                            SharpeningNotice(enabled: session.sharpenVideo)
                                .allowsHitTesting(false)
                        }
                    }
                    .aspectRatio(session.desktop, contentMode: .fit)
                    .opacity(isShown ? 1 : 0)
                    .allowsHitTesting(isShown)
                    .accessibilityHidden(!isShown)
            }
            if let selected {
                if !selected.isLive { StateView(session: selected, model: model).id(selected.id) }
            } else if !model.expanded.isEmpty {
                ContentUnavailableView {
                    Label("Open in Another Window", systemImage: "macwindow.on.rectangle")
                } description: {
                    Text("Close a machine’s own window to have it here as a tab again.")
                } actions: {
                    ForEach(model.expanded) { session in
                        Button("Show “\(session.machine.name)”") { window.show(session.id) }
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("No Machines Open", systemImage: "display")
                } description: {
                    Text(!model.nearby.isEmpty
                        ? "Choose a machine found on this network, or add another."
                        : model.machines.isEmpty
                        ? "Add a computer running voxl to see its screen here."
                        : "Choose a machine from the toolbar, or add another.")
                } actions: {
                    VStack {
                        // The switcher and the add sheet list all of them.
                        ForEach(model.nearby.prefix(4)) { machine in
                            Button(machine.name) { window.add(machine) }
                        }
                        Button("Add Machine…") { window.edit(nil) }
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding([.horizontal, .bottom], isFullScreen ? 0 : Self.margin)
    }
}

/// Puts a machine's stream view in the window, and gives it the mouse and keyboard while
/// it's selected and shows the machine as it is now.
private struct StreamHost: NSViewRepresentable {
    let view: StreamView
    /// From when it's connected, so that keys pressed before there's a picture go nowhere
    /// instead of making the window beep.
    let hasKeyboard: Bool
    /// Hidden tabs are still in the window, where AppKit tells them about the mouse.
    let takesInput: Bool
    let covered: CGFloat

    /// In a view of this window's own: a machine that moves to another window takes only the
    /// stream view with it, whichever window SwiftUI updates first.
    func makeNSView(context: Context) -> NSView {
        let host = NSView()
        view.frame = host.bounds
        view.autoresizingMask = [.width, .height]
        host.addSubview(view)
        return host
    }

    func updateNSView(_ host: NSView, context: Context) {
        view.acceptsInput = takesInput
        view.covered = covered
        // After this update: the window isn't set on the first one.
        DispatchQueue.main.async {
            guard let window = view.window, view.superview === host else { return }
            if hasKeyboard {
                if window.firstResponder !== view { window.makeFirstResponder(view) }
            } else if window.firstResponder === view {
                window.makeFirstResponder(nil)
            }
        }
    }
}

/// Only show a notice when the user changes the setting.
private struct SharpeningNotice: View {
    let enabled: Bool
    @State private var notice: Bool?

    var body: some View {
        ZStack {
            if let notice {
                Label(notice ? "Upscale sharpening on" : "Upscale sharpening off", systemImage: "display")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.8), in: Capsule())
                    .padding(.top, 16)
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
