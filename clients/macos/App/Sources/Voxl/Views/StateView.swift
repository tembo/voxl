import SwiftUI
import VoxlKit

/// What's going on with a machine that isn't showing its desktop.
struct StateView: View {
    let session: MachineSession
    let model: AppModel
    /// Opens the sheet that pairs with a machine.
    let pair: (Machine) -> Void
    /// Connecting is usually quick, so its message only shows after a moment.
    @State private var isSlow = false
    @State private var password = ""
    /// The Keychain didn't save the password.
    @State private var problem: String?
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
        case .connected where session.wasLive, .reconnecting:
            waiting("Reconnecting to “\(name)”…")
        case .connected, .connecting:
            waiting("Connecting to “\(name)”…")
        case .disconnected:
            message("Not Connected", "network.slash", "A link opened voxl, so “\(name)” is waiting for you.") {
                Button("Connect") { session.retry() }
            }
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
            message("Password Needed", "lock", problem ?? "The saved password for “\(name)” wasn’t accepted.") {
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
            let change = CertificateChange(
                url: session.machine.url, trusted: session.machine.certificate, presented: fingerprint)
            ContentUnavailableView {
                Label(change.title, systemImage: "exclamationmark.shield")
            } description: {
                Text(change.explanation)
                Fingerprints(change: change).padding(.top, 6)
            } actions: {
                Button("Trust New Certificate") { model.trust(fingerprint, for: session.id) }
            }
        case .keyRefused:
            message("Not Paired Anymore", "lock", "“\(name)” no longer accepts this Mac’s key. To pair again, run “voxl pair” on it.") {
                Button("Pair Again…") { pair(session.machine) }
            }
        case .keyWithheld(.certificateChanged):
            message("Certificate Changed", "exclamationmark.shield",
                    "“\(name)” doesn’t have the certificate it was paired with, so this Mac didn’t send its key. voxl may have been set up again, or something else is at its address. To pair again, run “voxl pair” on it.") {
                Button("Pair Again…") { pair(session.machine) }
            }
        case .keyWithheld(.unencrypted):
            message("Connection Isn’t Encrypted", "lock.open",
                    "This Mac only sends its key for “\(name)” over an encrypted connection. Start voxl with --tls, then run “voxl pair” on it.") {
                Button("Pair Again…") { pair(session.machine) }
            }
        case .passwordUnavailable(let reason):
            message("Can’t Sign In", "lock.slash", reason) {
                Button("Try Again") { session.retry() }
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
        guard !password.isEmpty else { return }
        problem = nil
        do { try model.setPassword(password, for: session.id) } catch { problem = error.localizedDescription }
    }
}

extension CertificateChange {
    var title: String { trusted == nil ? "Trust This Machine?" : "Certificate Changed" }

    var explanation: String {
        trusted == nil
            ? "“\(host)” uses a certificate it made itself. voxl will remember it and warn you if it changes."
            : "“\(host)” no longer has the certificate you trusted. Continue only if you know why it changed."
    }
}

/// The certificate a machine shows, next to the one trusted before.
struct Fingerprints: View {
    let change: CertificateChange

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 12, verticalSpacing: 6) {
            if let trusted = change.trusted { row("Trusted", trusted) }
            row(change.trusted == nil ? "SHA-256" : "Now", change.presented)
        }
        .font(.caption)
    }

    private func row(_ title: String, _ fingerprint: String) -> some View {
        GridRow {
            Text(title)
            // Two halves, one under the other, so that two fingerprints are easy to compare.
            Text(verbatim: "\(fingerprint.prefix(48))\n\(fingerprint.dropFirst(48))")
                .monospaced()
                .multilineTextAlignment(.leading)
                .textSelection(.enabled)
        }
    }
}
