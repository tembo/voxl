import SwiftUI
import VoxlKit

/// The top of the window: the switcher beside the traffic lights, then a tab per machine.
struct TabStrip: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowChrome.self) private var chrome

    private static let spacing: CGFloat = 4
    private static let widest: CGFloat = 200
    private static let narrowest: CGFloat = 64

    @State private var dragged: UUID?
    /// How far the dragged tab is from its place in the row.
    @State private var offset: CGFloat = 0
    @State private var startIndex = 0

    var body: some View {
        HStack(spacing: 10) {
            Switcher()
            GeometryReader { space in
                let plus: CGFloat = 32
                let count = CGFloat(max(model.tabs.count, 1))
                let width = min(Self.widest, max(Self.narrowest, (space.size.width - plus) / count - Self.spacing))
                HStack(spacing: Self.spacing) {
                    ForEach(Array(model.tabs.enumerated()), id: \.element.id) { index, session in
                        Tab(session: session, isSelected: session.id == model.selectedID)
                            .frame(width: width)
                            .offset(x: dragged == session.id ? offset : 0)
                            .zIndex(dragged == session.id ? 1 : 0)
                            .gesture(reorder(session.id, at: index, step: width + Self.spacing))
                            .transition(.scale(scale: 0.9).combined(with: .opacity))
                    }
                    Button { model.editor = .add } label: {
                        Image(systemName: "plus").font(.system(size: 13, weight: .medium))
                    }
                    .buttonStyle(IconButtonStyle())
                    .help("Add Machine (⌘T)")
                    .accessibilityLabel("Add Machine")
                }
                .frame(maxHeight: .infinity)
            }
        }
        .padding(.leading, chrome.isFullScreen ? Design.margin : Design.lightsWidth + 14)
        .padding(.trailing, 60)
        .background(WindowDragArea())
    }

    /// The tab follows the pointer, and takes a neighbour's place when it's past its middle.
    private func reorder(_ id: UUID, at index: Int, step: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .global)
            .onChanged { g in
                if dragged != id {
                    dragged = id
                    startIndex = index
                    model.select(id)
                }
                let last = model.tabs.count - 1
                let travel = min(max(g.translation.width, -CGFloat(startIndex) * step), CGFloat(last - startIndex) * step)
                let target = startIndex + Int((travel / step).rounded())
                model.moveTab(id, to: target)
                offset = travel - CGFloat(target - startIndex) * step
            }
            .onEnded { _ in
                withAnimation(.snappy(duration: 0.2)) { offset = 0 } completion: { dragged = nil }
                model.save()
            }
    }
}

private struct Tab: View {
    @Environment(AppModel.self) private var model
    let session: MachineSession
    let isSelected: Bool
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        HStack(spacing: 8) {
            StatusDot(state: session.state)
            Text(session.machine.name)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(isSelected ? .white : Color(white: isHovered ? 0.8 : 0.6))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            if isHovered {
                Button { model.close(session.id) } label: {
                    Image(systemName: "xmark").font(.system(size: 8.5, weight: .bold))
                }
                .buttonStyle(IconButtonStyle(size: 18))
                .help("Close Tab")
                .accessibilityLabel("Close \(session.machine.name)")
                .transition(.opacity)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 7)
        .frame(height: Design.tabHeight)
        .background {
            shape.fill(isSelected ? Design.raised : Design.hover.opacity(isHovered ? 1 : 0))
                // The selected tab is lifted: lit along its top edge, with a soft shadow.
                .overlay {
                    shape.strokeBorder(
                        LinearGradient(colors: [.white.opacity(0.16), .white.opacity(0.04)], startPoint: .top, endPoint: .bottom),
                        lineWidth: 1
                    ).opacity(isSelected ? 1 : 0)
                }
                .shadow(color: .black.opacity(isSelected ? 0.6 : 0), radius: 5, y: 2)
        }
        .contentShape(shape)
        .onTapGesture { model.select(session.id) }
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .contextMenu {
            Button("Edit…") { model.editor = .edit(session.id) }
            Button("Reconnect") { session.retry() }
            Divider()
            Button("Close Tab") { model.close(session.id) }
            Button("Remove Machine", role: .destructive) { model.remove(session.id) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.select(session.id) }
    }
}
