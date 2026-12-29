import SwiftUI
import VoxlKit

/// The whole window: the tab strip, then the desktop in a rounded frame with a thin black
/// margin around it.
struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            TabStrip()
                .frame(height: Design.stripHeight)
            ContentArea()
                .padding([.horizontal, .bottom], Design.margin)
        }
        .background(.black)
        .overlay {
            if let editor = model.editor {
                MachineEditor(editor: editor)
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
            }
        }
        .animation(.snappy(duration: 0.2), value: model.editor)
        .tint(.white)
        .ignoresSafeArea()
    }
}

private struct ContentArea: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Design.contentRadius, style: .continuous)
        let isLive = model.selected?.isLive == true
        ZStack {
            // A message fills a panel. A live desktop has its own frame, on the window's black.
            shape.fill(Design.surface)
                .strokeBorder(Design.hairline, lineWidth: 1)
                .opacity(isLive ? 0 : 1)
            // One view per open tab, so a machine's last picture is there at once when it's
            // selected, and the two crossfade.
            ForEach(model.tabs) { session in
                let isSelected = session.id == model.selectedID
                StreamHost(session: session, isActive: isSelected && model.editor == nil && !model.isSwitcherShown)
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(Design.hairline, lineWidth: 1).allowsHitTesting(false) }
                    .aspectRatio(session.desktop, contentMode: .fit)
                    .opacity(isSelected && session.hasPicture ? 1 : 0)
                    .allowsHitTesting(isSelected && session.isLive)
                    .accessibilityHidden(!isSelected)
            }
            if let session = model.selected {
                StateOverlay(session: session)
                    .id(session.id)
                    .transition(.opacity)
            } else {
                EmptyState()
                    .transition(.opacity)
            }
        }
        .clipShape(shape)
    }
}

/// Puts a machine's stream view in the window, and gives it the mouse and keyboard while
/// it's active.
private struct StreamHost: NSViewRepresentable {
    let session: MachineSession
    let isActive: Bool

    func makeNSView(context: Context) -> StreamView { session.view }

    func updateNSView(_ view: StreamView, context: Context) {
        // Hidden tabs are still in the window, where AppKit tells them about the mouse.
        let takesInput = isActive && session.state == .connected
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
