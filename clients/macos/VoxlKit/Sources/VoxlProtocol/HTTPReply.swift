import Foundation

/// Reads an HTTP/1.1 answer as it arrives. Strict about where the body ends, because that's
/// what tells a whole download from a part of one.
public struct HTTPReply: Sendable {
    public enum Problem: Error { case malformed }

    public private(set) var status: Int?
    /// The body's size, if the server says so up front.
    public private(set) var length: Int64?
    /// The whole answer is here.
    public private(set) var isComplete = false

    private enum Body { case none, counted(Int64), chunked(Chunk), untilClosed }
    private enum Chunk { case size, data(Int64), dataEnd, trailer }

    private static let maxLine = 32 << 10
    private var body = Body.none
    private var pending = Data()

    public init() {}

    /// Takes the next bytes and returns the part of the body in them.
    public mutating func receive(_ data: Data) throws -> [Data] {
        guard !isComplete else { return [] }
        pending.append(data)
        while status == nil {
            guard let end = pending.range(of: Data("\r\n\r\n".utf8)) else {
                guard pending.count <= Self.maxLine else { throw Problem.malformed }
                return []
            }
            let head = pending[..<end.lowerBound]
            pending = Data(pending[end.upperBound...])
            try readHead(String(decoding: head, as: UTF8.self))
        }
        return try readBody()
    }

    /// The connection is closed. True if that was the end of the answer, and it's not known to
    /// be cut short.
    public mutating func close() -> Bool {
        if !isComplete, status != nil, case .untilClosed = body { isComplete = true }
        return isComplete
    }

    /// Whether the server said where the body ends, so that a part can't pass for all of it.
    public var hasKnownEnd: Bool { if case .untilClosed = body { false } else { true } }

    private mutating func readHead(_ text: String) throws {
        let lines = text.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ", maxSplits: 2)
        guard first.count >= 2, first[0].hasPrefix("HTTP/1."), first[1].count == 3, let code = Int(first[1]), code >= 100
        else { throw Problem.malformed }
        // 100 Continue and the like come before the real one.
        if code < 200 { return }

        var lengths = Set<Int64>(), isChunked = false
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw Problem.malformed }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            switch line[..<colon].lowercased() {
            case "content-length":
                guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int64(value) else { throw Problem.malformed }
                lengths.insert(n)
            case "transfer-encoding":
                guard value.lowercased() == "chunked" else { throw Problem.malformed }
                isChunked = true
            case "content-encoding":
                guard value.lowercased() == "identity" else { throw Problem.malformed }
            default: break
            }
        }
        guard lengths.count <= 1, !isChunked || lengths.isEmpty else { throw Problem.malformed }
        status = code
        length = lengths.first
        if code == 204 || code == 304 || length == 0 {
            isComplete = true
        } else if isChunked {
            body = .chunked(.size)
        } else {
            body = length.map(Body.counted) ?? .untilClosed
        }
    }

    private mutating func readBody() throws -> [Data] {
        var out: [Data] = []
        while !isComplete, !pending.isEmpty {
            switch body {
            case .none:
                return out
            case .untilClosed:
                out.append(pending)
                pending = Data()
            case .counted(let left):
                let part = take(left)
                out.append(part)
                let rest = left - Int64(part.count)
                body = .counted(rest)
                isComplete = rest == 0
            case .chunked(.data(let left)):
                let part = take(left)
                out.append(part)
                let rest = left - Int64(part.count)
                body = .chunked(rest == 0 ? .dataEnd : .data(rest))
            case .chunked(let expected):
                guard let line = try takeLine() else { return out }
                switch expected {
                case .size:
                    let digits = line.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces)
                    guard !digits.isEmpty, digits.utf8.count <= 15, digits.allSatisfy(\.isHexDigit), let n = Int64(digits, radix: 16)
                    else { throw Problem.malformed }
                    body = .chunked(n == 0 ? .trailer : .data(n))
                case .dataEnd:
                    guard line.isEmpty else { throw Problem.malformed }
                    body = .chunked(.size)
                default:
                    if line.isEmpty { isComplete = true }
                }
            }
        }
        return out
    }

    private mutating func take(_ most: Int64) -> Data {
        let n = Int(min(most, Int64(pending.count)))
        let part = pending.prefix(n)
        pending = Data(pending.dropFirst(n))
        return Data(part)
    }

    private mutating func takeLine() throws -> String? {
        guard let end = pending.range(of: Data("\r\n".utf8)) else {
            guard pending.count <= Self.maxLine else { throw Problem.malformed }
            return nil
        }
        let line = String(decoding: pending[..<end.lowerBound], as: UTF8.self)
        pending = Data(pending[end.upperBound...])
        return line
    }
}
