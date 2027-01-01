import Foundation

/// What a voxl server sends over `/ws` (src/server.rs, web/src/protocol.ts). Messages and
/// fields this app doesn't know are ignored, so a newer server keeps working.
public enum ServerMessage: Equatable, Sendable {
    case hello(Hello)
    /// The server's timestamp, kept as the exact text it sent: the pong echoes it.
    case ping(String)
    case clipboard(String)
    /// The server is dropping this connection; reconnect.
    case close
    case video(VideoPacket)
    /// One Opus packet of desktop audio.
    case audio(Data)
    case cursor(CursorImage)
    case clipboardImage(Data)
    /// This client has the machine's microphone, or lost it to another one.
    case microphone(Bool)

    /// Parses a text message; nil for one that isn't understood.
    public static func parse(text: String) -> ServerMessage? {
        struct Envelope: Decodable { let t: String }
        let data = Data(text.utf8)
        let decoder = JSONDecoder()
        guard let type = try? decoder.decode(Envelope.self, from: data).t else { return nil }
        switch type {
        case "hello":
            return (try? decoder.decode(Hello.self, from: data)).map(ServerMessage.hello)
        case "ping":
            struct Ping: Decodable { let s: Stamp }
            return (try? decoder.decode(Ping.self, from: data)).map { .ping($0.s.text) }
        case "clip":
            struct Clip: Decodable { let d: String }
            return (try? decoder.decode(Clip.self, from: data)).map { .clipboard($0.d) }
        case "mic":
            struct Microphone: Decodable { let on: Bool }
            return (try? decoder.decode(Microphone.self, from: data)).map { .microphone($0.on) }
        case "close":
            return .close
        default:
            return nil
        }
    }

    /// Parses a binary message, which starts with a type byte; nil for one that isn't
    /// understood or is cut short.
    public static func parse(binary: Data) -> ServerMessage? {
        guard let type = binary.first else { return nil }
        switch type {
        case 0x01: return VideoPacket(message: binary).map(ServerMessage.video)
        case 0x02: return .audio(binary.dropFirst())
        case 0x03: return CursorImage(message: binary).map(ServerMessage.cursor)
        case 0x04:
            let png = binary.dropFirst()
            return png.isEmpty ? nil : .clipboardImage(png)
        default: return nil
        }
    }

    /// A ping's timestamp: a number today, but opaque to the client.
    private struct Stamp: Decodable {
        let text: String
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let n = try? c.decode(UInt64.self) { text = String(n) } else { text = try c.decode(String.self) }
        }
    }
}

/// The server's description of its desktop, sent on connect and after every resize.
public struct Hello: Decodable, Equatable, Sendable {
    /// A horizontal band of the screen, encoded as its own H.264 stream.
    public struct Stripe: Decodable, Equatable, Sendable {
        public let y: Int
        public let height: Int

        public init(y: Int, height: Int) {
            self.y = y
            self.height = height
        }

        public init(from decoder: Decoder) throws {
            var c = try decoder.unkeyedContainer()
            y = try c.decode(Int.self)
            height = try c.decode(Int.self)
        }
    }

    /// Desktop size in pixels.
    public let width: Int
    public let height: Int
    public let stripes: [Stripe]
    /// "linux", "macos" or "windows".
    public let os: String?
    /// The server only shows its desktop and ignores input.
    public let readOnly: Bool
    /// Nil if the server doesn't transfer files.
    public let files: FileAccess?
    /// It takes this client's microphone.
    public let microphone: Bool

    enum CodingKeys: String, CodingKey { case w, h, stripes, os, readOnly, files, mic }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        width = try c.decode(Int.self, forKey: .w)
        height = try c.decode(Int.self, forKey: .h)
        let listed = try c.decodeIfPresent([Stripe].self, forKey: .stripes) ?? []
        stripes = listed.isEmpty ? [Stripe(y: 0, height: height)] : listed
        os = try c.decodeIfPresent(String.self, forKey: .os)
        readOnly = try c.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
        let files = try? c.decodeIfPresent(FileAccess.self, forKey: .files)
        self.files = readOnly ? files?.withoutUploads : files
        let mic = try c.decodeIfPresent(Bool.self, forKey: .mic) ?? false
        microphone = mic && !readOnly
    }
}

/// One stripe's update: a 16-byte header, then Annex B H.264.
public struct VideoPacket: Equatable, Sendable {
    public static let headerLength = 16

    public let isKeyframe: Bool
    public let frame: UInt32
    public let stripe: Int
    /// How many stripe updates make up this frame.
    public let parts: Int
    /// Top of the stripe on the desktop.
    public let y: Int
    public let payload: Data

    public init?(message b: Data) {
        guard b.count > Self.headerLength, b.first == 0x01 else { return nil }
        let r = ByteReader(b)
        isKeyframe = r.u8(1) & 1 == 1
        frame = r.u32(2)
        stripe = Int(r.u8(10))
        parts = Int(r.u8(12))
        y = Int(r.u16(14))
        payload = b.dropFirst(Self.headerLength)
        guard parts > 0 else { return nil }
    }
}

/// The remote cursor, which the app draws itself so the pointer has no stream latency.
public struct CursorImage: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let hotX: Int
    public let hotY: Int
    /// RGBA rows, not premultiplied. Empty when the remote hides its cursor.
    public let rgba: Data

    public var isHidden: Bool { rgba.isEmpty }

    public init?(message b: Data) {
        guard b.count >= 14, b.first == 0x03 else { return nil }
        let r = ByteReader(b)
        width = Int(r.u16(2))
        height = Int(r.u16(4))
        hotX = Int(r.u16(6))
        hotY = Int(r.u16(8))
        let length = width * height * 4
        guard b.count >= 14 + length else { return nil }
        rgba = b.dropFirst(14).prefix(length)
    }
}

/// Big-endian reads at offsets from a message's start (a `Data` slice may not start at 0).
private struct ByteReader {
    private let data: Data
    init(_ data: Data) { self.data = data }
    func u8(_ i: Int) -> UInt8 { data[data.startIndex + i] }
    func u16(_ i: Int) -> UInt16 { UInt16(u8(i)) << 8 | UInt16(u8(i + 1)) }
    func u32(_ i: Int) -> UInt32 { UInt32(u16(i)) << 16 | UInt32(u16(i + 2)) }
}
