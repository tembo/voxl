import SwiftUI
import VoxlKit

/// What's going on with a machine that isn't showing its desktop.
struct StateView: View {
    let session: MachineSession
    let model: AppModel
    /// Connecting is usually quick, so its message only shows after a moment.
    @State private var isSlow = false
    @State private var password = ""
    @FocusState private var isPasswordFocused: Bool

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: session.state) {
                isSlow = false
                try? await Task.sleep(for: .milliseconds(400))
                if !Task.isCancelled { isSlow = true }
            }
    }

    @ViewBuilder private var content: some View {
        let name = session.machine.name
        switch session.state {
        case .connected, .connecting, .disconnected:
            waiting("Connecting to “\(name)”…")
        case .reconnecting:
            waiting("Reconnecting to “\(name)”…")
        case .unreachable:
            message("“\(name)” Isn’t Responding", "wifi.exclamationmark",
                    "It may be asleep, turned off or on another network.") {
                Button("Try Again") { session.retry() }
            }
        case .notRunning:
            message("voxl Isn’t Running", "display.trianglebadge.exclamationmark",
                    "Start voxl on “\(name)” and it will connect automatically.") {
                Button("Try Again") { session.retry() }
            }
        case .wrongPassword:
            message("Password Needed", "lock", "The saved password for “\(name)” wasn’t accepted.") {
                HStack {
                    SecureField("Password", text: $password)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                        .focused($isPasswordFocused)
                        .onAppear { isPasswordFocused = true }
                        .onSubmit(connect)
                    Button("Connect", action: connect)
                        .disabled(password.isEmpty)
                }
                .fixedSize()
            }
        case .unknownCertificate(let fingerprint):
            message("Certificate Changed", "exclamationmark.shield",
                    "“\(name)” no longer has the certificate you trusted. Continue only if you know why it changed.") {
                Button("Trust New Certificate") { model.trust(fingerprint, for: session.id) }
            }
        case .refused(let reason):
            message("Connection Refused", "hand.raised", reason) {
                Button("Try Again") { session.retry() }
            }
        }
    }

    private func waiting(_ text: String) -> some View {
        ProgressView(text)
            .controlSize(.small)
            .foregroundStyle(.secondary)
            .opacity(isSlow ? 1 : 0)
    }

    private func message(
        _ title: String, _ symbol: String, _ detail: String, @ViewBuilder actions: () -> some View
    ) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: symbol)
        } description: {
            Text(detail)
        } actions: {
            actions()
        }
    }

    private func connect() {
        if !password.isEmpty { model.setPassword(password, for: session.id) }
    }
}
