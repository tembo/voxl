/// What the app sends: short comma-separated text messages (web/src/protocol.ts `cmd`).
public enum Command: Equatable, Sendable {
    /// Acknowledges a frame and every one before it. voxl's rate control runs on these.
    case ack(UInt32)
    case pong(String)
    case video(Bool)
    case keyframe
    /// Pointer position in desktop pixels.
    case move(x: Int, y: Int)
    /// X button numbers: 1 left, 2 middle, 3 right, 8 back, 9 forward.
    case button(Int, down: Bool)
    /// Desktop pixels; positive `dy` scrolls down.
    case scroll(dx: Double, dy: Double)
    /// An X keysym.
    case key(UInt32, down: Bool)
    /// Lets go of every key and button.
    case releaseAll
    case clipboard(String)
    /// Takes the machine's microphone, from any other client that has it, or gives it up.
    case microphone(Bool)

    public var text: String {
        switch self {
        case .ack(let frame): "a,\(frame)"
        case .pong(let stamp): "po,\(stamp)"
        case .video(let on): "v,\(on ? 1 : 0)"
        case .keyframe: "kf"
        case .move(let x, let y): "m,\(x),\(y)"
        case .button(let n, let down): "b,\(n),\(down ? 1 : 0)"
        case .scroll(let dx, let dy): "sp,\(Self.tenths(dx)),\(Self.tenths(dy))"
        case .key(let keysym, let down): "k,\(keysym),\(down ? 1 : 0)"
        case .releaseAll: "r"
        case .clipboard(let text): "c,\(text)"
        case .microphone(let on): "mi,\(on ? 1 : 0)"
        }
    }

    private static func tenths(_ v: Double) -> Double { (v * 10).rounded() / 10 }
}
