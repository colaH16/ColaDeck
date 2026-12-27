import Foundation
import Testing
@testable import DeckCore

struct AppTargetTests {
    private let appID = "test.fixture.Demo"

    private func withApp(_ test: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let app = root.appendingPathComponent("Demo.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents")
        let binary = contents.appendingPathComponent("MacOS/Demo")
        try fm.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("fixture only".utf8).write(to: binary)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        let info = ["CFBundleIdentifier": appID, "CFBundleExecutable": "Demo", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        try test(app)
    }

    @Test func storedTargetDetectsMovementAndReplacement() throws {
        try withApp { app in
            let original = try #require(AppTarget.inspect(app.path))
            #expect(original.matchesDisk() && !original.isWebApp)
            let commands: [LocalAction] = [.openApp(original), .quit(original), .app(app.path)]
            let encoded = try JSONEncoder().encode(commands)
            let new = app.deletingLastPathComponent().appendingPathComponent("Moved.app")
            try FileManager.default.moveItem(at: app, to: new)
            #expect(!original.matchesDisk())
            let candidate = try #require(AppTarget.inspect(new.path))
            #expect(candidate.identity == original.identity)
            #expect(candidate != original)
            #expect(try JSONDecoder().decode([LocalAction].self, from: encoded) == commands)
            #expect(commands.allSatisfy { $0.isValid })
            let binary = new.appendingPathComponent("Contents/MacOS/Demo")
            try Data("different bytes".utf8).write(to: binary)
            #expect(!candidate.matchesDisk())
        }
    }

    @Test func symlinkRetargetAndEscapingExecutableAreRejected() throws {
        try withApp { app in
            try withApp { other in
                let fm = FileManager.default
                let link = app.deletingLastPathComponent().appendingPathComponent("Link.app")
                try fm.createSymbolicLink(at: link, withDestinationURL: app)
                let target = try #require(AppTarget.inspect(link.path))
                #expect(target.matchesDisk())
                try fm.removeItem(at: link)
                try fm.createSymbolicLink(at: link, withDestinationURL: other)
                #expect(!target.matchesDisk())
                let binary = app.appendingPathComponent("Contents/MacOS/Demo")
                try fm.removeItem(at: binary)
                try fm.createSymbolicLink(at: binary, withDestinationURL: other.appendingPathComponent("Contents/MacOS/Demo"))
                #expect(AppTarget.inspect(app.path) == nil)
            }
        }
    }

    @Test func webTemplateMustHaveMatchingIdentitySafeManifestAndValidSeal() throws {
        let uuid = UUID().uuidString
        let id = "com.apple.Safari.WebApp." + uuid
        let template: [String: Any] = ["TemplateAppUUID": uuid, "CFBundleIdentifier": "com.apple.Safari.WebApp",
                                       "teamIdentifier": "0000000000", "defaultarguments": true]
        let info: [String: Any] = [
            "CFBundleIdentifier": id, "CFBundlePackageType": "AAPL", "LSTemplateApplication": true,
            "LSTemplateApplicationParameters": template, "Manifest": ["start_url": "https://example.test/"]
        ]
        #expect(AppTarget.validWebTemplate(info, id: id))
        let changes: [[String: Any]] = [
            ["LSTemplateApplication": 1], ["CFBundleExecutable": "Other"],
            ["CFBundleIdentifier": "com.apple.Safari"],
            ["Manifest": ["start_url": "file:///tmp/test"]],
            ["LSTemplateApplicationParameters": template.merging(["TemplateAppUUID": UUID().uuidString]) { $1 }],
            ["LSTemplateApplicationParameters": template.merging(["arguments": ["unknown"]]) { $1 }]
        ]
        for change in changes {
            #expect(!AppTarget.validWebTemplate(info.merging(change) { $1 }, id: id))
        }
        try withApp { app in
            let contents = app.appendingPathComponent("Contents")
            try FileManager.default.removeItem(at: contents.appendingPathComponent("MacOS"))
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                .write(to: contents.appendingPathComponent("Info.plist"))
            #expect(AppTarget.inspect(app.path) == nil)
        }
    }

    // AC-055, AC-064. The same checks apply to a key and to either kind of app step.
    @Test func malformedTargetsAreInvalidForKeysAndLists() {
        let webID = "com.apple.Safari.WebApp." + UUID().uuidString
        let invalid = [
            AppTarget(path: "/Demo.app", bundleID: "", identity: "fixture"),
            AppTarget(path: "/Demo", bundleID: appID, identity: "fixture"),
            AppTarget(path: "/Demo.app", bundleID: appID, identity: ""),
            AppTarget(path: "/Demo.app", bundleID: appID, identity: "fixture", resolvedPath: "/net/Other.app"),
            AppTarget(path: "/Demo.app", bundleID: appID, identity: "web2:fixture"),
            AppTarget(path: "/Site.app", bundleID: webID, identity: "fixture"),
            AppTarget(path: "/Site.app", bundleID: webID, identity: "web2:", isWebApp: true),
            AppTarget(path: "/Site.app", bundleID: "com.apple.Safari", identity: "fixture", isWebApp: true),
            AppTarget(path: "/Site.app", bundleID: "com.apple.Safari.WebApp.invalid", identity: "fixture", isWebApp: true)
        ]
        for target in invalid {
            for action in [LocalAction.openApp(target), .quit(target)] {
                #expect(!action.isValid)
                #expect(!MultiCommand.local(action, wait: false).isValid)
                #expect(!MultiCommand.local(action, wait: true).isValid)
            }
        }
    }
}
