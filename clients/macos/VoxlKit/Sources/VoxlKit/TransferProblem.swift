import Foundation
import VoxlProtocol

/// Why a file didn't get across, in words for the user.
public enum TransferProblem: LocalizedError, Equatable, Sendable {
    case turnedOff
    case signInRefused
    /// The password wasn't sent.
    case certificateChanged
    case tooLarge
    case machineIsFull
    case macIsFull
    case lostConnection
    /// The file changed during the transfer, so what arrived isn't one version of it.
    case changed
    case vanished
    /// This Mac couldn't read or write it.
    case local(String)
    /// The machine said no and why.
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .turnedOff: "File transfer is turned off on this machine."
        case .signInRefused: "The machine didn’t accept the password."
        case .certificateChanged: "The machine’s certificate changed, so nothing was sent."
        case .tooLarge: "It’s larger than this machine allows."
        case .machineIsFull: "The machine’s disk is full."
        case .macIsFull: "There isn’t enough space on this Mac."
        case .lostConnection: "The connection was lost."
        case .changed: "It changed during the transfer. Try again."
        case .vanished: "It isn’t there any more."
        case .local(let why), .refused(let why): why
        }
    }

    /// The next file would fail the same way.
    public var endsBatch: Bool {
        switch self {
        case .turnedOff, .signInRefused, .certificateChanged, .machineIsFull, .macIsFull, .lostConnection: true
        case .tooLarge, .changed, .vanished, .local, .refused: false
        }
    }

    /// From an answer other than 200.
    init(status: Int, body: Data) {
        struct Reason: Decodable { let error: String }
        let said = (try? JSONDecoder().decode(Reason.self, from: body))?.error ?? ""
        switch status {
        case 401: self = .signInRefused
        case 403 where said.hasSuffix("disabled"): self = .turnedOff
        case 404: self = .vanished
        case 413: self = .tooLarge
        // ENOSPC on Unix, ERROR_DISK_FULL on Windows, and a used up quota.
        case 500... where ["os error 28)", "os error 112)", "os error 122)"].contains(where: said.contains): self = .machineIsFull
        case _ where !said.isEmpty:
            let text = said.unicodeScalars.map { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format ? " " : String($0) }
            self = .refused("The machine said: \(text.joined().prefix(200))")
        default: self = .refused("The machine answered with an error (\(status)).")
        }
    }

    /// From a failed system call.
    init(errno code: Int32) {
        self = code == ENOSPC || code == EDQUOT ? .macIsFull : .local(String(cString: strerror(code)) + ".")
    }

    /// From anything thrown here.
    public init(_ error: any Error) {
        if let problem = error as? TransferProblem { self = problem; return }
        let cocoa = error as NSError
        let isFull = cocoa.domain == NSCocoaErrorDomain && cocoa.code == NSFileWriteOutOfSpaceError
        self = isFull ? .macIsFull : .local(error.localizedDescription)
    }
}
