import SwiftUI
import VoxlKit

/// Everything below the toolbar: the desktop with a thin margin, or what's going on instead.
struct MachineView: View {
    let session: MachineSession?
    let model: AppModel
    let windows: Windows

    var body: some View {
        ZStack {
            if let session {
                StreamHost(session: session)
                    .modifier(DesktopFrame())
                    .aspectRatio(session.desktop, contentMode: .fit)
                    .padding(8)
                    .opacity(session.isLive ? 1 : 0)
                    .accessibilityHidden(!session.isLive)
                if !session.isLive { StateView(session: session, model: model) }
            } else {
                ContentUnavailableView {
                    Label("No Machines Open", systemImage: "display")
                } description: {
                    Text(model.machines.isEmpty
                        ? "Add a computer running voxl to see its screen here."
                        : "Choose a machine from the toolbar, or add another.")
                } actions: {
                    Button("Add Machine…") { windows.add() }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Rounds the desktop to sit evenly inside the window's own corners, with a hairline edge.
private struct DesktopFrame: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            frame(content, ConcentricRectangle(corners: .concentric(minimum: 8), isUniform: true))
        } else {
            frame(content, RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
    }

    private func frame(_ content: Content, _ shape: some Shape) -> some View {
        content
            .clipShape(shape)
            .overlay { shape.stroke(Color(nsColor: .separatorColor)).allowsHitTesting(false) }
    }
}

/// Puts a machine's stream view in the window, and gives it the mouse and keyboard while
/// it's connected.
private struct StreamHost: NSViewRepresentable {
    let session: MachineSession

    func makeNSView(context: Context) -> StreamView { session.view }

    func updateNSView(_ view: StreamView, context: Context) {
        let takesInput = session.state == .connected
        view.acceptsInput = takesInput
        // After this update: the window isn't set on the first one.
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            if takesInput {
                if window.firstResponder !== view { window.makeFirstResponder(view) }
            } else if window.firstResponder === view {
                window.makeFirstResponder(nil)
            }
        }
    }
}
