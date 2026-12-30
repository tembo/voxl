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
                StreamHost(
                    view: session.view, hasKeyboard: session === selected && session.state == .connected,
                    takesInput: session === selected && session.takesInput)
                    .clipShape(shape)
                    .overlay { shape.strokeBorder(Self.hairline, lineWidth: 1).allowsHitTesting(false) }
                    .overlay(alignment: .top) {
                        if isShown {
                            MouseCaptureNotice(capture: session.view.mouseCapture)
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
        .padding([.horizontal, .bottom], Self.margin)
    }

    private static let hairline = Color(nsColor: .separatorColor)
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

    func makeNSView(context: Context) -> StreamView { view }

    func updateNSView(_ view: StreamView, context: Context) {
        view.acceptsInput = takesInput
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

/// Show changes only. Opening a tab with a free pointer should stay quiet.
private struct MouseCaptureNotice: View {
    let capture: StreamView.MouseCapture
    @State private var notice: Bool?

    var body: some View {
        ZStack {
            if let captured = notice {
                Label(captured ? "Mouse captured · Esc to release" : "Mouse released",
                      systemImage: captured ? "lock.fill" : "lock.open.fill")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.8), in: Capsule())
                    .padding(.top, 16)
            }
        }
        .onChange(of: capture.isCaptured) { _, captured in notice = captured }
        .task(id: notice) {
            guard notice != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            withAnimation(.easeOut(duration: 0.15)) { notice = nil }
        }
    }
}
