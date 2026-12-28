import SwiftUI
import VoxlKit
import VoxlProtocol

/// The card for adding or changing a machine, in the middle of the dimmed window.
struct MachineEditor: View {
    @Environment(AppModel.self) private var model
    let editor: AppModel.Editor

    private enum Field { case address, password, name }
    /// What the user has to agree to before a password is sent.
    private enum Question: Equatable {
        case certificate(ServerProbe.Found)
        case unprotected(ServerProbe.Found)
    }

    @State private var address = ""
    @State private var password = ""
    @State private var name = ""
    @State private var isBusy = false
    @State private var problem: String?
    @State private var question: Question?
    @FocusState private var focus: Field?

    var body: some View {
        ZStack {
            Color.black.opacity(0.55)
                .contentShape(.rect)
                .onTapGesture(perform: close)
            VStack(alignment: .leading, spacing: 0) {
                switch question {
                case nil: form
                case .certificate(let found): certificate(found)
                case .unprotected(let found): unprotected(found)
                }
            }
            .padding(24)
            .frame(width: 420)
            .background(Color(white: 0.11), in: .rect(cornerRadius: 18, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Design.hairline, lineWidth: 1) }
            .shadow(color: .black.opacity(0.6), radius: 40, y: 16)
        }
        .onExitCommand(perform: close)
        .onAppear(perform: fill)
    }

    // MARK: Steps

    @ViewBuilder private var form: some View {
        Text(editor == .add ? "Add Machine" : "Edit Machine").font(.system(size: 17, weight: .semibold))
        VStack(alignment: .leading, spacing: 14) {
            field("Address", hint: "IP address, host name or sign-in link", .address) {
                TextField("", text: $address)
                    .onChange(of: address, splitLink)
            }
            field("Password", hint: nil, .password) { SecureField("", text: $password) }
            field("Name", hint: nil, .name) {
                TextField("", text: $name, prompt: Text(ServerAddress(address)?.suggestedName ?? ""))
            }
        }
        .padding(.top, 18)
        if let problem {
            Label(problem, systemImage: "exclamationmark.circle")
                .font(.system(size: 12))
                .foregroundStyle(ConnectionState.wrongPassword.color)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 14)
        }
        buttons {
            Button("Cancel", action: close).buttonStyle(PillButtonStyle())
            Button(action: submit) {
                ZStack {
                    Text(editor == .add ? "Connect" : "Save").opacity(isBusy ? 0 : 1)
                    if isBusy { ProgressView().controlSize(.mini).environment(\.colorScheme, .light) }
                }
            }
            .buttonStyle(PillButtonStyle(isProminent: true))
            .disabled(ServerAddress(address) == nil || isBusy)
        }
    }

    @ViewBuilder private func certificate(_ found: ServerProbe.Found) -> some View {
        Text("Trust this machine?").font(.system(size: 17, weight: .semibold))
        Text("\(found.url.host() ?? "It") made its own certificate, so nobody else vouches for it. voxl Desktop will remember it and warn you if it ever changes.")
            .explanation()
        VStack(alignment: .leading, spacing: 5) {
            Text("SHA-256 fingerprint").font(.system(size: 11)).foregroundStyle(.secondary)
            Text(found.certificate ?? "")
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(white: 0.07), in: .rect(cornerRadius: 10))
        .padding(.top, 14)
        buttons {
            Button("Back") { question = nil }.buttonStyle(PillButtonStyle())
            Button("Trust and Connect") { save(found) }.buttonStyle(PillButtonStyle(isProminent: true))
        }
    }

    @ViewBuilder private func unprotected(_ found: ServerProbe.Found) -> some View {
        Text("This connection isn’t encrypted").font(.system(size: 17, weight: .semibold))
        Text("Anyone on the network between here and \(found.url.host() ?? "there") can read the password and see the screen. Start voxl with --tls to protect it. Over Tailscale it’s already encrypted.")
            .explanation()
        buttons {
            Button("Back") { question = nil }.buttonStyle(PillButtonStyle())
            Button("Connect Anyway") { save(found) }.buttonStyle(PillButtonStyle(isProminent: true))
        }
    }

    // MARK: Pieces

    private func field(_ title: String, hint: String?, _ which: Field, @ViewBuilder _ input: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.system(size: 12, weight: .medium))
                Spacer()
                if let hint { Text(hint).font(.system(size: 11)).foregroundStyle(.tertiary) }
            }
            input()
                .textFieldStyle(.plain)
                .font(.system(size: 14))
                .focused($focus, equals: which)
                .onSubmit(submit)
                .autocorrectionDisabled()
                .accessibilityLabel(title)
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(Color(white: 0.065), in: .rect(cornerRadius: 9, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(.white.opacity(focus == which ? 0.32 : 0.10), lineWidth: 1)
                }
                .animation(.easeOut(duration: 0.12), value: focus)
        }
    }

    private func buttons(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 10) {
            Spacer()
            content()
        }
        .padding(.top, 24)
    }

    // MARK: Actions

    private func fill() {
        if case .edit(let id) = editor, let machine = model.machines.first(where: { $0.id == id }) {
            address = machine.url.absoluteString
            name = machine.name
            password = Secrets.password(for: id) ?? ""
        }
        focus = .address
    }

    /// A pasted sign-in link brings its password along. It belongs in its own field.
    private func splitLink() {
        guard let parsed = ServerAddress(address), let secret = parsed.password, let url = parsed.candidates.first else { return }
        password = secret
        address = url.absoluteString
    }

    private func submit() {
        guard !isBusy, let parsed = ServerAddress(address) else { return }
        isBusy = true
        problem = nil
        Task {
            let found = await ServerProbe.find(parsed)
            isBusy = false
            guard let found else {
                if case .edit = editor, let url = parsed.candidates.first {
                    // It may just be asleep: keep the change.
                    return save(url: url, certificate: known(at: url))
                }
                problem = "No voxl found at \(parsed.host). Check that it’s running there and that this Mac can reach it."
                return
            }
            if let certificate = found.certificate, certificate != known(at: found.url) {
                question = .certificate(found)
            } else if found.isUnprotected {
                question = .unprotected(found)
            } else {
                save(found)
            }
        }
    }

    private var existing: Machine? {
        if case .edit(let id) = editor { model.machines.first { $0.id == id } } else { nil }
    }

    /// The certificate already accepted for this machine, unless the host changed.
    private func known(at url: URL) -> String? {
        existing?.url.host() == url.host() ? existing?.certificate : nil
    }

    private func save(_ found: ServerProbe.Found) { save(url: found.url, certificate: found.certificate) }

    private func save(url: URL, certificate: String?) {
        let typed = name.trimmingCharacters(in: .whitespaces)
        var machine = existing ?? Machine(name: "", url: url)
        machine.name = typed.isEmpty ? ServerAddress(url.absoluteString)?.suggestedName ?? "Machine" : typed
        machine.url = url
        machine.certificate = certificate
        guard model.save(machine, password: password) else {
            question = nil
            problem = "The Keychain didn’t save the password, so nothing was changed."
            return
        }
        close()
    }

    private func close() { model.editor = nil }
}

private extension Text {
    func explanation() -> some View {
        font(.system(size: 13)).lineSpacing(2).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true).padding(.top, 8)
    }
}
