/// The keys and buttons this app is holding down on a machine. The server's release-all lets
/// go of what every viewer holds, so it's only for when there's something here to let go of.
public struct HeldInput: Equatable, Sendable {
    /// By Mac key code, with the keysym each was pressed as.
    private var keys: [UInt16: UInt32] = [:]
    private var buttons: Set<Int> = []

    public init() {}

    public func keysym(of code: UInt16) -> UInt32? { keys[code] }

    /// Nil if the key is down already.
    public mutating func press(_ code: UInt16, as keysym: UInt32) -> Command? {
        keys.updateValue(keysym, forKey: code) == nil ? .key(keysym, down: true) : nil
    }

    /// Nil if the key isn't down: it was let go of before, or went down somewhere else.
    public mutating func release(_ code: UInt16) -> Command? {
        keys.removeValue(forKey: code).map { .key($0, down: false) }
    }

    public mutating func button(_ number: Int, down: Bool) -> Command? {
        if down { buttons.insert(number) } else if buttons.remove(number) == nil { return nil }
        return .button(number, down: down)
    }

    /// Lets go of everything. Nil if nothing is held.
    public mutating func releaseAll() -> Command? {
        guard !keys.isEmpty || !buttons.isEmpty else { return nil }
        self = HeldInput()
        return .releaseAll
    }
}
