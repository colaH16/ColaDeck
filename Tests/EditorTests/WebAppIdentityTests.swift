import CryptoKit
import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-055. Exercise the real resource seal and both actions without ever launching a process in the bundle.
struct WebAppIdentityTests {
    @Test func repeatedInspectionOfSignedTemplate() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = root.appendingPathComponent("Fixture.app")
        let contents = app.appendingPathComponent("Contents")
        let plist = contents.appendingPathComponent("Info.plist")
        try fm.createDirectory(at: contents.appendingPathComponent("Resources"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let uuid = UUID().uuidString
        let id = "com.apple.Safari.WebApp." + uuid
        let start = "https://example.test/page?q=1#here"
        var info: [String: Any] = [
            "CFBundleIdentifier": id, "CFBundlePackageType": "AAPL", "LSTemplateApplication": true,
            "LSTemplateApplicationParameters": ["TemplateAppUUID": uuid, "CFBundleIdentifier": "com.apple.Safari.WebApp",
                                                "teamIdentifier": "0000000000", "defaultarguments": true],
            "Manifest": ["start_url": start]
        ]
        func write(_ format: PropertyListSerialization.PropertyListFormat = .binary, sign: Bool = true) throws {
            try PropertyListSerialization.data(fromPropertyList: info, format: format, options: 0)
                .write(to: plist, options: .atomic)
            guard sign else { return }
            let signer = Process()
            signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
            signer.arguments = ["--force", "--sign", "-", app.path]
            try signer.run()
            signer.waitUntilExit()
            try #require(signer.terminationStatus == 0)
        }
        try write(.xml)
        let target = try #require(AppTarget.inspect(app.path))
        let actions: [LocalAction] = [.openApp(target), .quit(target)]
        let saved = try JSONEncoder().encode(actions)
        #expect(!String(decoding: saved, as: UTF8.self).contains("example.test"))
        let restored = try JSONDecoder().decode([LocalAction].self, from: saved)
        func check(_ expected: LocalPath.State) {
            for action in restored { #expect(LocalPath.state(of: action) == expected) }
        }
        check(.usable)

        // A build 18 key may continue to use an exact match. Never silently convert it.
        var st = stat()
        try #require(lstat(app.path, &st) == 0)
        var hash = SHA256()
        hash.update(data: try Data(contentsOf: plist))
        hash.update(data: Data("\(st.st_ino):\(st.st_birthtimespec.tv_sec):\(st.st_birthtimespec.tv_nsec)".utf8))
        let legacy = AppTarget(path: app.path, bundleID: id, identity: Data(hash.finalize()).base64EncodedString(),
                               resolvedPath: target.resolvedPath, isWebApp: true)
        #expect(legacy.matchesDisk())

        try write()
        check(.usable)
        #expect(!legacy.matchesDisk())
        info["Manifest"] = ["start_url": start, "theme_color": "#FFFFFF", "name": "Updated"]
        try write(sign: false)
        check(.unsupported)
        try write()
        check(.usable)
        #expect(AppTarget.inspect(app.path) == target)
        for manifest in [["start_url": start + "2"], ["start_url": "https://other.test/"],
                         ["start_url": start, "scope": "/other/"], ["start_url": start, "unknown": "new"]] {
            info["Manifest"] = manifest
            try write()
            check(.unsupported)
        }
        info["Manifest"] = ["start_url": start]
        try write()
        check(.usable)
        let moved = root.appendingPathComponent("Moved.app")
        try fm.moveItem(at: app, to: moved)
        check(.missing)
        try fm.copyItem(at: moved, to: app)
        #expect(AppTarget.inspect(app.path) != nil)
        check(.unsupported)
    }
}
