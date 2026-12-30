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
        let isFullScreen = model.isFullScreen
        let shape = RoundedRectangle(cornerRadius: isFullScreen ? 0 : MainWindow.cornerRadius, style: .continuous)
        let hairline = isFullScreen ? .clear : Color(nsColor: .separatorColor)
        let selected = model.selected
        ZStack {
            // A message fills the area. A live desktop has its own frame, on the black.
            if selected?.isLive != true {
                shape.fill(Color(white: 0.075))
                    .strokeBorder(hairline, lineWidth: 1)
            }
            // Every tab keeps its view, so a machine's last picture is there at once.
            ForEach(model.tabs) { session in
                let isShown = session === selected && session.isLive
                StreamHost(
                    view: session.view, hasKeyboard: session === selected && session.state == .connected,
                    takesInput: session === selected && session.takesInput, covered: model.covered)
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(hairline, lineWidth: 1).allowsHitTesting(false) }
                    .aspectRatio(session.desktop, contentMode: .fit)
                    .opacity(isShown ? 1 : 0)
                    .allowsHitTesting(isShown)
                    .accessibilityHidden(!isShown)
            }
            if let selected {
                if !selected.isLive { StateView(session: selected, model: model).id(selected.id) }
            } else {
                ContentUnavailableView {
                    Label("No Machines Open", systemImage: "display")
                } description: {
                    Text(model.machines.isEmpty
                        ? "Add a computer running voxl to see its screen here."
                        : "Choose a machine from the toolbar, or add another.")
                } actions: {
                    Button("Add Machine…") { window.edit(nil) }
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

    func makeNSView(context: Context) -> StreamView { view }

    func updateNSView(_ view: StreamView, context: Context) {
        view.acceptsInput = takesInput
        view.covered = covered
        // After this update: the window isn't set on the first one.
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            if hasKeyboard {
                if window.firstResponder !== view { window.makeFirstResponder(view) }
            } else if window.firstResponder === view {
                window.makeFirstResponder(nil)
            }
        }
    }
}
