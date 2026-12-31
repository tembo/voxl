import Foundation
import Testing
@testable import VoxlProtocol

@Suite struct FileRequestTests {
    @Test func namesCannotReachBeyondTheirPlaceInARequest() {
        let request = FileRequest.upload("a&path=/etc b\r\nX: y#%é", sub: "x/y&z", length: 3, batch: "ab\r\nEvil: 1")
        #expect(request.target == "/files/upload?name=a%26path%3D%2Fetc%20b%0D%0AX%3A%20y%23%25%C3%A9&sub=x%2Fy%26z")
        let head = String(decoding: request.head(host: "10.0.0.2:6901", authorization: "Authorization: Bearer synthetic"), as: UTF8.self)
        #expect(!head.contains("Evil"))
        #expect(head.hasSuffix("Content-Length: 3\r\n\r\n") && head.contains("\r\nX-Voxl-Upload: 1\r\n"))
        #expect(head.components(separatedBy: "synthetic").count == 2 && !request.target.contains("synthetic"))
    }

    @Test func theHelloSaysWhatIsOn() throws {
        func files(_ json: String) -> FileAccess? {
            guard case .hello(let hello)? = ServerMessage.parse(text: #"{"t":"hello","w":1,"h":1\#(json)}"#) else { return nil }
            return hello.files
        }
        let linux = files(#","files":{"upload":true,"download":false,"dir":"Downloads","drop":true}"#)
        #expect(linux?.upload == true && linux?.download == false && linux?.folder == "Downloads" && linux?.dropsIntoApps == true)
        #expect(files(#","files":{}"#)?.upload == false)
        #expect(files("") == nil)
        let watched = files(#","readOnly":true,"files":{"upload":true,"download":true,"drop":true}"#)
        #expect(watched?.upload == false && watched?.dropsIntoApps == false && watched?.download == true)
        // Something else there mustn't cost the whole hello.
        guard case .hello? = ServerMessage.parse(text: #"{"t":"hello","w":1,"h":1,"files":7}"#) else { return #expect(Bool(false)) }
    }

    @Test func aListingLeavesOutNamesThatArePaths() throws {
        let json = #"{"path":"","entries":[{"name":"b","dir":false,"size":1,"mtime":1},{"name":"../x","dir":false,"size":1,"mtime":9},{"name":"..","dir":true,"size":1,"mtime":9},{"name":"new","dir":false,"size":1,"mtime":5},{"name":"z","dir":true,"size":0,"mtime":0}]}"#
        let folder = try JSONDecoder().decode(RemoteFolder.self, from: Data(json.utf8))
        #expect(folder.files.map(\.name) == ["z", "new", "b"])
        #expect(RemotePath.parent("a/b/c") == "a/b" && RemotePath.parent("a") == "" && RemotePath.join("", "a") == "a")
    }
}
