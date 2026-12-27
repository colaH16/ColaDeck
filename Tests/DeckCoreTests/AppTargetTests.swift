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

    @Test func malformedTargetsAndUnsupportedMultiStepsAreInvalid() {
        let app = AppTarget(path: "/Demo.app", bundleID: appID, identity: "fixture")
        #expect(!MultiCommand.local(.quit(app), wait: false).isValid)
        #expect(!MultiCommand.local(.openApp(app), wait: false).isValid)
        #expect(MultiCommand.local(.app(app.path), wait: true).isValid)
        #expect(!LocalAction.quit(AppTarget(path: app.path, bundleID: "", identity: "fixture")).isValid)
        #expect(!LocalAction.quit(AppTarget(path: "/Demo", bundleID: appID, identity: "fixture")).isValid)
        #expect(!LocalAction.quit(AppTarget(path: app.path, bundleID: appID, identity: "")).isValid)
        #expect(!LocalAction.openApp(AppTarget(path: app.path, bundleID: appID, identity: "fixture", isWebApp: true)).isValid)
    }
}
