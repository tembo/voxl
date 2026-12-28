import Foundation

/// H.264 as voxl sends it (Annex B: units separated by start codes), rewritten for
/// VideoToolbox, which wants each unit prefixed with its length and the parameter sets
/// handed over separately.
public struct AnnexB: Equatable, Sendable {
    public private(set) var sps: Data?
    public private(set) var pps: Data?
    /// Every other unit, each with a 4-byte big-endian length in front.
    public private(set) var avcc = Data()

    public init(_ stream: Data) {
        avcc.reserveCapacity(stream.count + 16)
        stream.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            var i = Self.startCode(in: b, from: 0)
            while i < b.count {
                let start = i + 3
                let next = Self.startCode(in: b, from: start)
                // A 4-byte start code's leading zero, and any padding, isn't part of the
                // unit: a unit never ends in a zero byte.
                var end = next
                while end > start, b[end - 1] == 0 { end -= 1 }
                if end > start { add(UnsafeRawBufferPointer(rebasing: b[start..<end])) }
                i = next
            }
        }
    }

    private mutating func add(_ unit: UnsafeRawBufferPointer) {
        switch unit[0] & 0x1f {
        case 7: sps = Data(unit)
        case 8: pps = Data(unit)
        case 9: break  // access unit delimiter
        default:
            let n = UInt32(unit.count)
            avcc.append(contentsOf: [UInt8(n >> 24), UInt8(n >> 16 & 0xff), UInt8(n >> 8 & 0xff), UInt8(n & 0xff)])
            avcc.append(contentsOf: unit)
        }
    }

    /// Offset of the next 00 00 01 at or after `from`, or the end.
    private static func startCode(in b: UnsafeRawBufferPointer, from: Int) -> Int {
        var i = from
        while i + 2 < b.count {
            if b[i + 2] > 1 {
                i += 3
            } else if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                return i
            } else {
                i += 1
            }
        }
        return b.count
    }
}
