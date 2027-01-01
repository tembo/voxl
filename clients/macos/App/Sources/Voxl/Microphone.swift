import AppKit
import VoxlKit

/// Who has this Mac's microphone: one machine at most, and only after the user turned it on.
@MainActor
final class Microphone {
    /// The machine it's on for, from the moment the user asked.
    var user: UUID? { session?.id }
    var onProblem: ((MicrophoneProblem) -> Void)?

    private var session: MachineSession?
    private var input: (any MicrophoneInput)?
    private let makeInput: () -> any MicrophoneInput

    init(input: @escaping () -> any MicrophoneInput = { MicrophoneCapture() }) { makeInput = input }

    func toggle(for session: MachineSession) {
        let wasOn = self.session === session
        stop()
        guard !wasOn, session.takesMicrophone else { return }
        let input = makeInput()
        self.session = session
        self.input = input
        Task { [weak self] in
            do throws(MicrophoneProblem) {
                guard await input.isAllowed() else { throw .denied }
                // Turned off while macOS was asking.
                guard let self, self.input === input else { return }
                try await input.start(onPacket: session.microphonePackets) { [weak self] problem in
                    Task { @MainActor in self?.failed(input, problem) }
                }
                guard self.input === input else { return }
                session.setMicrophone(true)
            } catch {
                self?.failed(input, error)
            }
        }
    }

    /// Turns it off and lets go of the input device.
    func stop() {
        input?.stop()
        input = nil
        session?.setMicrophone(false)
        session = nil
    }

    func stop(for session: MachineSession) {
        if self.session === session { stop() }
    }

    private func failed(_ input: any MicrophoneInput, _ problem: MicrophoneProblem) {
        guard self.input === input else { return }
        stop()
        onProblem?(problem)
    }
}

extension MicrophoneProblem {
    static let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!

    @MainActor var alert: NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch self {
        case .denied:
            alert.messageText = "voxl Can’t Use the Microphone"
            alert.informativeText = "Allow it in System Settings, under Privacy & Security → Microphone, then turn it on again."
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Cancel")
        case .noInput:
            alert.messageText = "No Microphone Found"
            alert.informativeText = "Connect a microphone, or choose one in System Settings under Sound, then turn it on again."
        case .failed(let reason):
            alert.messageText = "The Microphone Didn’t Start"
            alert.informativeText = reason
        }
        return alert
    }
}
