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
        let shape = RoundedRectangle(cornerRadius: MainWindow.cornerRadius, style: .continuous)
        let selected = model.selected
        ZStack {
            // A message fills the area. A live desktop has its own frame, on the black.
            if selected?.isLive != true {
                shape.fill(Color(white: 0.075))
                    .strokeBorder(Self.hairline, lineWidth: 1)
            }
            // Every tab keeps its view, so a machine's last picture is there at once.
            ForEach(model.tabs) { session in
                let isShown = session === selected && session.isLive
                StreamHost(session: session, isSelected: session === selected)
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(Self.hairline, lineWidth: 1).allowsHitTesting(false) }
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
        .padding([.horizontal, .bottom], Self.margin)
    }

    private static let hairline = Color(nsColor: .separatorColor)
}

/// Puts a machine's stream view in the window, and gives it the mouse and keyboard while
/// it's selected and connected.
private struct StreamHost: NSViewRepresentable {
    let session: MachineSession
    let isSelected: Bool

    func makeNSView(context: Context) -> StreamView { session.view }

    func updateNSView(_ view: StreamView, context: Context) {
        // Hidden tabs are still in the window, where AppKit tells them about the mouse.
        let takesInput = isSelected && session.state == .connected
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
