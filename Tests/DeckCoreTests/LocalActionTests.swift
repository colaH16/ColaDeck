import Foundation
import Testing
@testable import DeckCore

struct LocalActionTests {
    @Test func roundTrips() throws {
        let actions: [LocalAction] = [
            .app("/Applications/Demo.app"), .file("/Users/demo/메모.txt"), .folder("/Users/demo"),
            .url("https://example.com/a?b=c#d")
        ] + MediaAction.allCases.map(LocalAction.media)
        let data = try JSONEncoder().encode(actions)
        #expect(try JSONDecoder().decode([LocalAction].self, from: data) == actions)
        let allValid = actions.allSatisfy(\.isValid)
        #expect(allValid)
        #expect(Set(actions).count == actions.count)
    }

    /// These names are stored in board files.
    @Test func mediaNamesAreStable() {
        #expect(MediaAction.allCases.map(\.rawValue)
            == ["playPause", "previous", "next", "volumeUp", "volumeDown", "mute"])
    }

    @Test func rejectsUnknownMedia() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([MediaAction].self, from: Data(#"["eject"]"#.utf8))
        }
    }

    @Test(arguments: ["", "relative/file", "~/file", "file:///tmp/a", "/a/../b", "/a/./b", "/a//b", "/..",
                      "/a\0b", "/a\nb", "/" + String(repeating: "a", count: 1024)])
    func rejectsPaths(_ path: String) {
        #expect(!LocalAction.file(path).isValid)
        #expect(!LocalAction.folder(path).isValid)
        #expect(!LocalAction.app(path + ".app").isValid || path.isEmpty)
    }

    @Test func pathsDependOnKind() {
        #expect(LocalAction.app("/Applications/Demo.APP").isValid)
        #expect(LocalAction.app("/Applications/Demo.app/").isValid)
        #expect(!LocalAction.app("/Applications/Demo").isValid)
        #expect(!LocalAction.app("/bin/sh").isValid)
        #expect(LocalAction.folder("/").isValid)
        #expect(LocalAction.folder("/Users/demo/").isValid)
        #expect(!LocalAction.file("/").isValid)
        #expect(!LocalAction.file("/Users/demo/").isValid)
        #expect(LocalAction.file("/missing/..hidden/가족 👨‍👩‍👧.txt").isValid)
    }

    @Test(arguments: ["http://example.com", "HTTPS://Example.com/", "https://example.com:8443/path",
                      "http://localhost:3000", "http://nas/", "http://192.168.0.10/", "http://[::1]:8080/",
                      "https://xn--bj0bj06e.kr/", "https://example.com/%ED%95%9C?q=a%20b", "https://example.com/한국",
                      "https://example.com/@user"])
    func acceptsWebURLs(_ text: String) {
        #expect(LocalAction.url(text).isValid)
    }

    @Test(arguments: ["", "example.com", "https:example.com", "https:/example.com", "https://", "https:///path",
                      "file:///etc/hosts", "javascript:alert(1)", "ftp://example.com", "x-apple://example.com",
                      "javascript://example.com", " https://example.com", "https://example.com/a b",
                      "https://example.com\n", "https://example.com/\u{202E}gpj"])
    func rejectsOtherURLs(_ text: String) {
        #expect(!LocalAction.url(text).isValid)
    }

    @Test(arguments: ["user@example.com", "user:pass@example.com", "@example.com", "example.com\\@evil.test",
                      "example.com%2F@evil.test", "exa%6dple.com", "example.com:", "example.com:0",
                      "example.com:65536", "example.com:+80", "example.com:80:80", "-a.com", "a-.com", "a..com",
                      ".com", ".", "a_b.com", "예시.kr", "1", "127.1", "0x7f.0.0.1", "0177.0.0.1", "256.0.0.1",
                      "1.2.3.4.5", "[::1", "[]", "[::1]80", "[fe80::1%25en0]", "[example.com]"])
    func rejectsHosts(_ authority: String) {
        #expect(!LocalAction.url("https://\(authority)/").isValid)
    }

    @Test(arguments: ["%", "%2", "%zz", "a%2"])
    func rejectsBrokenEscapes(_ path: String) {
        #expect(!LocalAction.url("https://example.com/\(path)").isValid)
    }

    @Test func limitsURLLength() {
        let base = "https://example.com/"
        #expect(LocalAction.url(base + String(repeating: "a", count: 2048 - base.count)).isValid)
        #expect(!LocalAction.url(base + String(repeating: "a", count: 2049 - base.count)).isValid)
    }
}
