import SwiftUI
import VoxlKit

/// Sizes and colours used in more than one place.
enum Design {
    static let stripHeight: CGFloat = 46
    static let tabHeight: CGFloat = 32
    /// Black frame around the desktop.
    static let margin: CGFloat = 8
    static let contentRadius: CGFloat = 11
    static let lightsInset: CGFloat = 18
    static let lightsSpacing: CGFloat = 22
    static let lightsWidth: CGFloat = lightsInset + 2 * lightsSpacing + 14

    static let surface = Color(white: 0.075)
    static let raised = Color(white: 0.16)
    static let hover = Color(white: 0.105)
    static let hairline = Color.white.opacity(0.10)
}

extension ConnectionState {
    var color: Color {
        switch self {
        case .connected: Color(red: 0.30, green: 0.82, blue: 0.47)
        case .connecting, .reconnecting: Color(red: 0.98, green: 0.77, blue: 0.28)
        case .wrongPassword, .unknownCertificate, .refused: Color(red: 0.98, green: 0.55, blue: 0.30)
        case .disconnected, .unreachable, .notRunning: Color(white: 0.42)
        }
    }

    /// For the switcher and VoiceOver.
    var label: String {
        switch self {
        case .disconnected: "Not connected"
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .reconnecting: "Reconnecting"
        case .unreachable: "Not answering"
        case .notRunning: "voxl isn’t running"
        case .wrongPassword: "Password needed"
        case .unknownCertificate: "Certificate changed"
        case .refused: "Refused"
        }
    }
}

struct StatusDot: View {
    let state: ConnectionState

    private var isTrying: Bool { state == .connecting || state == .reconnecting }

    var body: some View {
        Circle()
            .fill(state.color)
            .frame(width: 7, height: 7)
            .phaseAnimator([1, 0.35], trigger: isTrying) { dot, opacity in
                dot.opacity(isTrying ? opacity : 1)
            } animation: { _ in .easeInOut(duration: 0.7) }
            .accessibilityLabel(state.label)
    }
}

/// A capsule button: white for the one main action, quiet otherwise.
struct PillButtonStyle: ButtonStyle {
    var isProminent = false
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(isProminent ? Color.black : .white)
            .padding(.horizontal, 16)
            .frame(height: 32)
            .background(
                isProminent ? Color(white: isHovered ? 1 : 0.93) : Color(white: isHovered ? 0.22 : 0.17),
                in: .capsule)
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
            .contentShape(.capsule)
            .onHover { isHovered = $0 }
            .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}

/// A small square icon button for the tab strip.
struct IconButtonStyle: ButtonStyle {
    var size: CGFloat = 28
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(isHovered ? Color.white : Color(white: 0.6))
            .frame(width: size, height: size)
            .background(Color(white: configuration.isPressed ? 0.24 : 0.17).opacity(isHovered ? 1 : 0), in: .rect(cornerRadius: size * 0.3))
            .contentShape(.rect)
            .onHover { isHovered = $0 }
            .animation(.easeOut(duration: 0.12), value: isHovered)
    }
}
