import SwiftUI
import VoxlKit

/// Everything below the toolbar: a rounded area with a thin black margin, showing the
/// desktop or what's going on instead.
struct MachineView: View {
    let session: MachineSession?
    let model: AppModel
    let windows: Windows

    /// Black to the left, right and bottom of the area.
    static let margin: CGFloat = 8

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        let isLive = session?.isLive == true
        ZStack {
            // A message fills the area. A live desktop has its own frame, on the black.
            if !isLive {
                shape.fill(Color(white: 0.075))
                    .strokeBorder(Self.hairline, lineWidth: 1)
            }
            if let session {
                StreamHost(session: session)
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(Self.hairline, lineWidth: 1).allowsHitTesting(false) }
                    .aspectRatio(session.desktop, contentMode: .fit)
                    .opacity(isLive ? 1 : 0)
                    .accessibilityHidden(!isLive)
                if !isLive { StateView(session: session, model: model) }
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
        .padding([.horizontal, .bottom], Self.margin)
        .background(.black, ignoresSafeAreaEdges: .all)
    }

    private static let hairline = Color(nsColor: .separatorColor)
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
