import SwiftUI
import VoxlKit
import VoxlProtocol

/// What the add sheet starts with, from a nearby machine or a link.
struct MachineDraft {
    var address: ServerAddress
    var name = ""
    /// Any web page can open a link, so the sheet says to check it.
    var isLink = false
}

/// The sheet for adding or changing a machine.
struct MachineEditor: View {
    let model: AppModel
    /// The machine to change; nil adds one.
    let existing: Machine?
    let draft: MachineDraft?

    private enum Field { case address, password, name }
    @State private var address = ""
    @State private var password = ""
    @State private var name = ""
    @State private var editing: MachineForm
    @FocusState private var focus: Field?

    init(model: AppModel, existing: Machine?, draft: MachineDraft?, onClose: @escaping @MainActor (UUID?) -> Void) {
        self.model = model
        self.existing = existing
        self.draft = draft
        _editing = State(initialValue: MachineForm(existing: existing, save: model.save, onClose: onClose))
    }

    var body: some View {
        VStack(spacing: 0) {
            switch editing.question {
            case nil: form
            case .certificate(let change): certificate(change)
            case .unencrypted(let host): unencrypted(host)
            }
        }
        .frame(width: 440)
        .fixedSize()
        .onExitCommand(perform: editing.cancel)
        .onAppear(perform: fill)
        .onChange(of: [address, password, name], editing.edited)
        .onDisappear(perform: editing.close)
    }

    // MARK: Steps

    @ViewBuilder private var form: some View {
        Form {
            if existing == nil, draft == nil, !model.nearby.isEmpty {
                Section("On This Network") {
                    ForEach(model.nearby) { machine in
                        Button { choose(machine) } label: {
                            LabeledContent(machine.name, value: machine.address.text)
                                .lineLimit(1)
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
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
                if let problem = editing.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                        .fixedSize(horizontal: false, vertical: true)
                } else if draft?.isLink == true {
                    Text("A link filled this in. Add it only if you know this machine.")
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(maxHeight: 480)
        .autocorrectionDisabled()
        .onSubmit(submit)
        buttons {
            if editing.isBusy { ProgressView().controlSize(.small) }
            Button("Cancel", role: .cancel, action: editing.cancel).keyboardShortcut(.cancelAction)
            Button(existing == nil ? "Add" : "Save", action: submit)
                .keyboardShortcut(.defaultAction)
                .disabled(ServerAddress(address) == nil || editing.isBusy)
        }
    }

    @ViewBuilder private func certificate(_ change: CertificateChange) -> some View {
        Form {
            Section {
                if let trusted = change.trusted { fingerprint("Trusted", trusted) }
                fingerprint(change.trusted == nil ? "SHA-256" : "Now", change.presented)
            } header: {
                Text(change.title)
                Text(change.explanation)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        buttons {
            Button("Back", role: .cancel, action: editing.back).keyboardShortcut(.cancelAction)
            // A changed certificate isn't the default answer.
            if change.trusted == nil {
                Button("Trust", action: editing.confirm).keyboardShortcut(.defaultAction)
            } else {
                Button("Trust New Certificate", action: editing.confirm)
            }
        }
    }

    private func fingerprint(_ title: String, _ value: String) -> some View {
        LabeledContent(title) { Text(value).font(.caption.monospaced()).textSelection(.enabled) }
    }

    @ViewBuilder private func unencrypted(_ host: String) -> some View {
        Form {
            Section {} header: {
                Text("Connection Isn’t Encrypted")
                Text("Others on the network can read the password and see the screen of “\(host)”. Start voxl with --tls to protect it. Tailscale connections are already encrypted.")
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        buttons {
            Button("Back", role: .cancel, action: editing.back).keyboardShortcut(.cancelAction)
            Button("Connect Anyway", action: editing.confirm)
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
            password = editing.loadPassword(from: model.secrets)
        } else if let draft {
            address = draft.address.text
            password = draft.address.password ?? ""
            name = draft.name
        }
        focus = draft == nil ? .address : .password
    }

    private func choose(_ machine: NearbyMachine) {
        address = machine.address.text
        name = machine.name
        // One typed for another machine isn't for this one.
        password = ""
        focus = .password
    }

    /// A pasted sign-in link brings its password along. It belongs in its own field.
    private func splitLink() {
        guard let parsed = ServerAddress(address), let secret = parsed.password else { return }
        password = secret
        address = parsed.text
    }

    private func submit() { editing.submit(address: address, name: name, password: password) }
}
