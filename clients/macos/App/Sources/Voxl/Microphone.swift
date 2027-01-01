import AppKit
import Observation
import VoxlKit

/// Who has this Mac's microphone: one machine at most, and only after the user turned it on.
@MainActor @Observable
final class Microphone {
    /// Why it went off without the user turning it off.
    enum Loss { case closed, disconnected, taken }

    /// Says that it went on or off. Two of the same are still two.
    struct Notice: Equatable {
        let isOn: Bool
        var reason: String?
        private let id = UUID()

        init(isOn: Bool, reason: String? = nil) {
            self.isOn = isOn
            self.reason = reason
        }
    }

    private(set) var notice: Notice?
    /// The machine it's on for, from the moment the user asked.
    var user: UUID? { session?.id }
    @ObservationIgnored var onProblem: ((MicrophoneProblem) -> Void)?

    @ObservationIgnored private var session: MachineSession?
    /// The machine was told, so it isn't just waiting for permission or the device.
    @ObservationIgnored private var isOn = false
    @ObservationIgnored private var input: (any MicrophoneInput)?
    @ObservationIgnored private let makeInput: () -> any MicrophoneInput

    init(input: @escaping () -> any MicrophoneInput = { MicrophoneCapture() }) { makeInput = input }

    func toggle(for session: MachineSession) {
        if self.session === session { return stop() }
        guard session.takesMicrophone else { return }
        stop()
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
                isOn = true
                notice = Notice(isOn: true)
            } catch {
                self?.failed(input, error)
            }
        }
    }

    /// Turns it off and lets go of the input device.
    func stop() { stop(because: nil) }

    private func stop(because reason: String?) {
        if isOn { notice = Notice(isOn: false, reason: reason) }
        isOn = false
        input?.stop()
        input = nil
        session?.setMicrophone(false)
        session = nil
    }

    func lost(by session: MachineSession, _ loss: Loss) {
        guard self.session === session else { return }
        let name = session.machine.name
        switch loss {
        case .closed: stop()
        case .disconnected: stop(because: "“\(name)” disconnected")
        case .taken: stop(because: "another device took over on “\(name)”")
        }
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
