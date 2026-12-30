import SwiftUI
import VoxlKit
import VoxlProtocol

/// Pairing in the add sheet: a code to type on the other machine, then Done.
struct PairingView: View {
    let pairing: Pairing

    /// With keyboard navigation on, Space presses the focused button.
    private enum Field { case cancel, done }
    @FocusState private var focus: Field?

    var body: some View {
        Form {
            Section {
                if case .code(let code) = pairing.step {
                    Text(verbatim: "\(code.prefix(3)) \(code.suffix(3))")
                        .font(.system(size: 44, weight: .medium).monospacedDigit())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .accessibilityLabel(code.map(String.init).joined(separator: " "))
                }
                if isListed {
                    LabeledContent("To remove it") {
                        Text(verbatim: PeerName.removalCommand(for: pairing.device))
                            .font(.callout.monospaced())
                            .textSelection(.enabled)
                    }
                }
            } header: {
                Text(verbatim: title)
                Text(verbatim: explanation)
            } footer: {
                if let problem = pairing.problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .onAppear(perform: pairing.start)
        // The focus only gets to Done if the user moves it there: not when the sheet opens, and
        // not when Done becomes enabled.
        .defaultFocus($focus, .cancel)
        .onChange(of: pairing.step) { if [.contacting, .askUser].contains(pairing.step) { focus = .cancel } }
        HStack { buttons }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .padding([.horizontal, .bottom], 20)
    }

    @ViewBuilder private var buttons: some View {
        switch pairing.step {
        case .contacting, .code, .askUser:
            if pairing.step != .askUser { ProgressView().controlSize(.small) }
            Button("Cancel", role: .cancel, action: pairing.cancel).keyboardShortcut(.cancelAction)
                .focused($focus, equals: .cancel)
            // Never the default button. It's there from the start, so that it doesn't turn up
            // under the pointer of someone about to click Cancel.
            Button("Done", action: pairing.done).disabled(pairing.step != .askUser)
                .focused($focus, equals: .done)
                // Return and Enter are easily pressed by habit. Space and VoiceOver press it.
                .onKeyPress(keys: [.return, "\u{3}"]) { _ in .handled }
        case .failed:
            Button("Cancel", role: .cancel, action: pairing.cancel).keyboardShortcut(.cancelAction)
            Button("Try Again", action: pairing.start).keyboardShortcut(.defaultAction)
        case .cancelled:
            Button("Close", action: pairing.cancel).keyboardShortcut(.cancelAction)
        }
    }

    /// The machine may list this Mac, though it wasn't paired.
    private var isListed: Bool {
        switch pairing.step {
        case .failed, .cancelled: pairing.mayBeListed
        default: false
        }
    }

    private var title: String {
        let machine = pairing.machine
        return switch pairing.step {
        case .contacting: "Contacting “\(machine)”…"
        case .code: "Type This Code on “\(machine)”"
        case .askUser: "Does “\(machine)” Say “Paired.”?"
        case .cancelled: "Pairing Cancelled"
        case .failed(let why):
            switch why {
            case .notFound: "No voxl Found"
            case .unencrypted: "“\(machine)” Isn’t Encrypted"
            case .notOpen: "“\(machine)” Isn’t Ready to Pair"
            case .wrongCode: "Wrong Code"
            case .refused: "Request Refused"
            case .timedOut: "Time Ran Out"
            case .busy: "Another Device Is Pairing"
            case .tooManyRequests: "Too Many Requests"
            case .certificateChanged: "Certificate Changed"
            case .machineFailed: "“\(machine)” Couldn’t Finish"
            case .connectionLost: "Connection Lost"
            case .unknownOutcome: "Pairing Didn’t Finish"
            case .unexpected: "Pairing Failed"
            }
        }
    }

    private var explanation: String {
        let machine = pairing.machine
        return switch pairing.step {
        case .contacting: "This Mac asks it for a pairing code. No password is sent."
        case .code: "Enter it in the terminal where “voxl pair” is running."
        case .askUser:
            "Look at the terminal where you typed the code. Click Done only if it says “Paired.” If it doesn’t, click Cancel: another machine could be posing as “\(machine)”."
        case .cancelled:
            "Nothing was saved on this Mac. If the terminal said “Paired.”, “\(machine)” still lists this Mac. Run this command there:"
        case .failed(let why):
            switch why {
            case .notFound:
                "Check the address, that voxl is running there and that this Mac can reach it."
            case .unencrypted:
                "Pairing needs an encrypted connection. Run “voxl pair” on it to see how to start voxl with encryption."
            case .notOpen:
                "Run “voxl pair” on it, then try again. If it doesn’t know that command, update voxl there."
            case .wrongCode:
                "The code typed on “\(machine)” isn’t the one shown here. Try again to get a new one. If it was typed correctly, something on the network may be interfering."
            case .refused:
                "The request was turned down on “\(machine)”. To pair, try again and type the code there."
            case .timedOut:
                "The code wasn’t typed in time. Try again to get a new one."
            case .busy:
                "“\(machine)” is handling another request. Try again in a few seconds."
            case .tooManyRequests:
                "“\(machine)” is getting too many requests. Wait a few seconds, then try again."
            case .certificateChanged:
                "“\(machine)” showed a different certificate than a moment ago, so pairing stopped. Something on the network may be interfering."
                    + (pairing.mayBeListed ? " If the terminal said “Paired.”, run this command there:" : "")
            case .machineFailed:
                "voxl couldn’t store this Mac’s key. The terminal on “\(machine)” says why."
                    + (pairing.mayBeListed ? " If “voxl devices” there lists this Mac, run this command:" : "")
            case .connectionLost:
                "This Mac wasn’t paired. Check the network, run “voxl pair” on “\(machine)” again if it has ended, then try again."
            case .unknownOutcome:
                "This Mac wasn’t paired. If the terminal said “Paired.”, “\(machine)” still lists it. Run this command there, then pair again:"
            case .unexpected:
                "“\(machine)” gave an answer this Mac doesn’t understand. Update voxl on both, then try again."
            }
        }
    }
}
