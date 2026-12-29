import SwiftUI
import VoxlKit

/// The pill beside the traffic lights: the current machine, and a list of all of them.
struct Switcher: View {
    @Environment(AppModel.self) private var model
    @State private var isHovered = false

    var body: some View {
        @Bindable var model = model
        Button { model.isSwitcherShown.toggle() } label: {
            HStack(spacing: 7) {
                if let session = model.selected {
                    StatusDot(state: session.state)
                    // As wide as the longest name, so the tabs hold still when it changes.
                    ZStack(alignment: .leading) {
                        ForEach(model.tabs) { Text($0.machine.name).hidden() }
                        Text(session.machine.name)
                    }
                    .lineLimit(1)
                } else {
                    Image(systemName: "display").font(.system(size: 11, weight: .medium))
                    Text("Machines")
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(Color(white: 0.5))
            }
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .background(Color(white: isHovered || model.isSwitcherShown ? 0.15 : 0.10), in: .capsule)
            .overlay { Capsule().strokeBorder(Design.hairline, lineWidth: 1) }
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 190)
        .fixedSize(horizontal: true, vertical: false)
        .onHover { isHovered = $0 }
        .animation(.easeOut(duration: 0.12), value: isHovered)
        .help("Switch Machine (⌘K)")
        .popover(isPresented: $model.isSwitcherShown, arrowEdge: .bottom) {
            SwitcherList().environment(model)
        }
    }
}

private struct SwitcherList: View {
    @Environment(AppModel.self) private var model
    /// Moves with the arrow keys and the pointer.
    @State private var highlighted: UUID?
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(model.machines) { row($0) }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(CGFloat(model.machines.count) * 46, 414))
            if !model.machines.isEmpty { Divider().padding(.vertical, 4) }
            Button { add() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "plus").frame(width: 20)
                    Text("Add Machine…")
                    Spacer()
                    Text("⌘T").foregroundStyle(.tertiary)
                }
                .font(.system(size: 13))
                .padding(.horizontal, 10)
                .frame(height: 32)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        .padding(8)
        .frame(width: 290)
        .focusable()
        .focusEffectDisabled()
        .focused($isFocused)
        .onKeyPress(.downArrow) { move(1) }
        .onKeyPress(.upArrow) { move(-1) }
        .onKeyPress(.return) {
            highlighted.map(open)
            return .handled
        }
        .onAppear {
            highlighted = model.selectedID ?? model.machines.first?.id
            isFocused = true
        }
    }

    private func row(_ machine: Machine) -> some View {
        let session = model.sessions[machine.id]
        let tab = model.library.tabs.firstIndex(of: machine.id)
        return Button { open(machine.id) } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol(machine.os))
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(machine.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    HStack(spacing: 5) {
                        StatusDot(state: session?.state ?? .disconnected).scaleEffect(0.8)
                        Text((session?.state ?? .disconnected).label)
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if let tab, tab < 9 {
                    Text("⌘\(tab + 1)").font(.system(size: 12)).foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            .background(.white.opacity(highlighted == machine.id ? 0.10 : 0), in: .rect(cornerRadius: 8))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { if $0 { highlighted = machine.id } }
        .contextMenu {
            Button("Edit…") {
                model.isSwitcherShown = false
                model.editor = .edit(machine.id)
            }
            Button("Remove Machine", role: .destructive) { model.remove(machine.id) }
        }
    }

    private func symbol(_ os: String?) -> String {
        switch os {
        case "macos": "macwindow"
        case "windows": "pc"
        default: "display"
        }
    }

    private func move(_ by: Int) -> KeyPress.Result {
        let ids = model.machines.map(\.id)
        guard !ids.isEmpty else { return .handled }
        let i = highlighted.flatMap(ids.firstIndex) ?? 0
        highlighted = ids[(i + by + ids.count) % ids.count]
        return .handled
    }

    private func open(_ id: UUID) {
        model.isSwitcherShown = false
        model.show(id)
    }

    private func add() {
        model.isSwitcherShown = false
        model.editor = .add
    }
}
