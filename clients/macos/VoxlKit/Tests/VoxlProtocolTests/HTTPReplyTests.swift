import Foundation
import Testing
@testable import VoxlProtocol

@Suite struct HTTPReplyTests {
    /// Feeds an answer in pieces of this size, then hangs up.
    private func read(_ text: String, by step: Int) throws -> (reply: HTTPReply, body: String, isWhole: Bool) {
        var reply = HTTPReply(), body = Data()
        let bytes = Data(text.utf8)
        for i in stride(from: 0, to: bytes.count, by: step) {
            for part in try reply.receive(bytes[i..<min(i + step, bytes.count)]) { body.append(part) }
        }
        let isWhole = reply.close()
        return (reply, String(decoding: body, as: UTF8.self), isWhole)
    }

    @Test(arguments: [1, 2, 7, 1000]) func readsBodiesHoweverTheyArrive(step: Int) throws {
        let counted = try read("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\ncontent-length: 5\r\n\r\nhelloEXTRA", by: step)
        #expect(counted.reply.status == 200 && counted.reply.length == 5 && counted.body == "hello" && counted.isWhole)
        let chunked = try read(
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\nA;x=y\r\n, 90123456\r\n0\r\nTrailer: 1\r\n\r\n", by: step)
        #expect(chunked.body == "hello, 90123456" && chunked.isWhole && chunked.reply.hasKnownEnd)
        let empty = try read("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n", by: step)
        #expect(empty.body == "" && empty.reply.isComplete)
    }

    @Test(arguments: [
        "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nhello",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n",
        "HTTP/1.1 200 OK\r\nContent-",
    ])
    func aPartIsNotTheWhole(text: String) throws {
        #expect(try !read(text, by: 3).isWhole)
    }

    @Test func aBodyThatEndsWithTheConnectionHasNoKnownEnd() throws {
        #expect(try !read("HTTP/1.1 200 OK\r\n\r\nhello", by: 3).reply.hasKnownEnd)
    }

    @Test(arguments: [
        "SSH-2.0-OpenSSH\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nContent-Length: 6\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: -1\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n-5\r\nhello",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhelloXX\r\n", String(repeating: "a", count: 40_000),
    ])
    func unclearAnswersAreRefused(text: String) {
        #expect(throws: HTTPReply.Problem.self) { try read(text, by: 5000) }
    }
}
