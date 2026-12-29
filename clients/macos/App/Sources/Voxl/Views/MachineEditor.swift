import SwiftUI
import VoxlKit
import VoxlProtocol

/// The sheet for adding or changing a machine.
struct MachineEditor: View {
    let model: AppModel
    /// The machine to change; nil adds one.
    let existing: Machine?
    /// Called with the machine that was saved, or nil if it was cancelled.
    let onClose: (UUID?) -> Void

    private enum Field { case address, password, name }
    /// What the user has to agree to before a password is sent.
    private enum Question {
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
        VStack(spacing: 0) {
            switch question {
            case nil: form
            case .certificate(let found): certificate(found)
            case .unprotected(let found): unprotected(found)
            }
        }
        .frame(width: 440)
        .fixedSize()
        .onExitCommand { onClose(nil) }
        .onAppear(perform: fill)
    }

    // MARK: Steps

    @ViewBuilder private var form: some View {
        Form {
            Section {
                TextField("Address", text: $address, prompt: Text("Host name or IP address"))
                    .focused($focus, equals: .address)
                    .onChange(of: address, splitLink)
                SecureField("Password", text: $password, prompt: Text("Required"))
                    .focused($focus, equals: .password)
                TextField("Name", text: $name, prompt: Text(ServerAddress(address)?.suggestedName ?? "Optional"))
                    .focused($focus, equals: .name)
            } header: {
                Text(existing == nil ? "Add Machine" : "Edit Machine")
            } footer: {
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .autocorrectionDisabled()
        .onSubmit(submit)
        buttons {
            if isBusy { ProgressView().controlSize(.small) }
            Button("Cancel", role: .cancel) { onClose(nil) }.keyboardShortcut(.cancelAction)
            Button(existing == nil ? "Add" : "Save", action: submit)
                .keyboardShortcut(.defaultAction)
                .disabled(ServerAddress(address) == nil || isBusy)
        }
    }

    @ViewBuilder private func certificate(_ found: ServerProbe.Found) -> some View {
        Form {
            Section {
                LabeledContent("SHA-256") {
                    Text(found.certificate ?? "").font(.caption.monospaced()).textSelection(.enabled)
                }
            } header: {
                Text("Trust This Machine?")
                Text("“\(found.url.host() ?? "")” uses a certificate it made itself. voxl Desktop will remember it and warn you if it changes.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        buttons {
            Button("Back", role: .cancel) { question = nil }.keyboardShortcut(.cancelAction)
            Button("Trust") { save(found) }.keyboardShortcut(.defaultAction)
        }
    }

    @ViewBuilder private func unprotected(_ found: ServerProbe.Found) -> some View {
        Form {
            Section {} header: {
                Text("Connection Isn’t Encrypted")
                Text("Others on the network can read the password and see the screen of “\(found.url.host() ?? "")”. Start voxl with --tls to protect it. Tailscale connections are already encrypted.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        buttons {
            Button("Back", role: .cancel) { question = nil }.keyboardShortcut(.cancelAction)
            Button("Connect Anyway") { save(found) }
        }
    }

    private func buttons(@ViewBuilder _ content: () -> some View) -> some View {
        HStack {
            Spacer()
            content()
        }
        .padding([.horizontal, .bottom], 20)
    }

    // MARK: Actions

    private func fill() {
        if let existing {
            address = existing.url.absoluteString
            name = existing.name
            password = Secrets.password(for: existing.id) ?? ""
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
                if existing != nil, let url = parsed.candidates.first {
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
        onClose(machine.id)
    }
}
