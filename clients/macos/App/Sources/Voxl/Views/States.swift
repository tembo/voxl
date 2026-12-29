import SwiftUI
import VoxlKit

/// The window before any machine has a tab.
struct EmptyState: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            Emblem()
            Text(model.machines.isEmpty ? "Your machines, one keystroke away" : "No tabs open")
                .font(.system(size: 22, weight: .semibold))
                .padding(.top, 28)
            Text(model.machines.isEmpty
                ? "Add a computer running voxl to see its screen here."
                : "Pick a machine from the switcher, or add another one.")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .padding(.top, 8)
            HStack(spacing: 10) {
                Button("Add Machine") { model.editor = .add }
                    .buttonStyle(PillButtonStyle(isProminent: true))
                if !model.machines.isEmpty {
                    Button("Show Machines") { model.isSwitcherShown = true }
                        .buttonStyle(PillButtonStyle())
                }
            }
            .padding(.top, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            RadialGradient(colors: [Color(white: 0.13), .clear], center: .center, startRadius: 0, endRadius: 420)
        }
    }
}

/// Three small screens, the front one lit.
private struct Emblem: View {
    var body: some View {
        ZStack {
            screen(lit: false).rotationEffect(.degrees(-9)).offset(x: -46, y: 7)
            screen(lit: false).rotationEffect(.degrees(9)).offset(x: 46, y: 7)
            screen(lit: true)
        }
        .accessibilityHidden(true)
    }

    private func screen(lit: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return shape
            .fill(LinearGradient(
                colors: lit ? [Color(white: 0.30), Color(white: 0.17)] : [Color(white: 0.17), Color(white: 0.11)],
                startPoint: .top, endPoint: .bottom))
            .strokeBorder(.white.opacity(lit ? 0.22 : 0.10), lineWidth: 1)
            .frame(width: 104, height: 68)
            .overlay(alignment: .topLeading) {
                Capsule().fill(.white.opacity(lit ? 0.55 : 0.18)).frame(width: 22, height: 4).padding(10)
            }
            .shadow(color: .black.opacity(0.5), radius: 14, y: 8)
    }
}

/// What's going on with the selected machine, over its last picture, when it isn't live.
struct StateOverlay: View {
    @Environment(AppModel.self) private var model
    let session: MachineSession
    /// Connecting is usually quick, so its message only shows after a moment.
    @State private var isSlow = false

    var body: some View {
        ZStack {
            if !session.isLive {
                if session.hasPicture {
                    Rectangle().fill(.ultraThinMaterial)
                    Color.black.opacity(0.45)
                }
                message
                    .frame(maxWidth: 400)
                    .multilineTextAlignment(.center)
                    .padding(24)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.smooth(duration: 0.25), value: session.isLive)
        .task(id: session.state) {
            isSlow = false
            try? await Task.sleep(for: .milliseconds(400))
            if !Task.isCancelled { isSlow = true }
        }
    }

    @ViewBuilder private var message: some View {
        let name = session.machine.name
        switch session.state {
        case .connected, .connecting, .disconnected:
            waiting("Connecting to \(name)…")
        case .reconnecting:
            waiting("Reconnecting to \(name)…")
        case .unreachable:
            Message(symbol: "moon.zzz", title: "\(name) isn’t answering",
                    detail: "It may be asleep, off, or on another network. It’ll appear here as soon as it’s back.") {
                Button("Try Now") { session.retry() }.buttonStyle(PillButtonStyle(isProminent: true))
                Button("Edit…") { model.editor = .edit(session.id) }.buttonStyle(PillButtonStyle())
            }
        case .notRunning:
            Message(symbol: "play.slash", title: "voxl isn’t running on \(name)",
                    detail: "The computer is on, but nothing answers at \(session.machine.url.host() ?? "its address"). Start voxl there and it’ll connect.") {
                Button("Try Now") { session.retry() }.buttonStyle(PillButtonStyle(isProminent: true))
                Button("Edit…") { model.editor = .edit(session.id) }.buttonStyle(PillButtonStyle())
            }
        case .wrongPassword:
            PasswordPrompt(session: session)
        case .unknownCertificate(let fingerprint):
            Message(symbol: "lock.trianglebadge.exclamationmark", title: "\(name) has a different certificate",
                    detail: "Either voxl was set up again there, or something else is answering in its place. Only continue if you know why it changed.") {
                Button("Trust New Certificate") { model.trust(fingerprint, for: session.id) }.buttonStyle(PillButtonStyle())
            }
        case .refused(let reason):
            Message(symbol: "hand.raised", title: "\(name) turned the connection away", detail: reason) {
                Button("Try Again") { session.retry() }.buttonStyle(PillButtonStyle(isProminent: true))
                Button("Edit…") { model.editor = .edit(session.id) }.buttonStyle(PillButtonStyle())
            }
        }
    }

    private func waiting(_ text: String) -> some View {
        VStack(spacing: 16) {
            ProgressView().controlSize(.small)
            Text(text).font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
        }
        .opacity(isSlow ? 1 : 0)
        .animation(.easeOut(duration: 0.2), value: isSlow)
    }
}

private struct Message<Actions: View>: View {
    let symbol: String
    let title: String
    let detail: String
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: symbol)
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.secondary)
                .frame(height: 40)
            Text(title)
                .font(.system(size: 18, weight: .semibold))
                .padding(.top, 16)
            Text(detail)
                .font(.system(size: 13))
                .lineSpacing(2)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .padding(.top, 8)
            HStack(spacing: 10) { actions }
                .padding(.top, 22)
        }
    }
}

private struct PasswordPrompt: View {
    @Environment(AppModel.self) private var model
    let session: MachineSession
    @State private var password = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        Message(symbol: "key.horizontal", title: "\(session.machine.name) needs its password",
                detail: "The saved one wasn’t accepted. Unless it’s given a password, voxl makes up a new one each time it starts.") {
            SecureField("Password", text: $password)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($isFocused)
                .multilineTextAlignment(.leading)
                .padding(.horizontal, 14)
                .frame(width: 210, height: 32)
                .background(Color(white: 0.12), in: .capsule)
                .overlay { Capsule().strokeBorder(.white.opacity(isFocused ? 0.3 : 0.12), lineWidth: 1) }
                .onSubmit(connect)
            Button("Connect", action: connect)
                .buttonStyle(PillButtonStyle(isProminent: true))
                .disabled(password.isEmpty)
        }
        .onAppear { isFocused = true }
    }

    private func connect() {
        if !password.isEmpty { model.setPassword(password, for: session.id) }
    }
}
