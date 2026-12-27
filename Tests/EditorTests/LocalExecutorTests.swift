import Foundation
import DeckCore
import Testing
import os
@testable import ColaDeck

@MainActor
private final class FakeOutput: LocalOutput {
    var volume: Float? = 0.5
    var muted: Bool? = false
    var accepts = true
    private(set) var writes = 0

    func setVolume(_ value: Float) -> Bool {
        writes += 1
        if accepts { volume = value }
        return accepts
    }

    func setMuted(_ value: Bool) -> Bool {
        writes += 1
        if accepts { muted = value }
        return accepts
    }
}

@MainActor
private final class FakeSystem: LocalSystem {
    var missing = false
    var app: LocalHandler? = LocalHandler(url: URL(fileURLWithPath: "/mock/Viewer.app"), id: "test.viewer")
    var finderURL: URL? = URL(fileURLWithPath: "/mock/Finder.app")
    var browserURL: URL? = URL(fileURLWithPath: "/mock/Browser.app")
    var canPostEvents = true
    var posts = true
    var device: FakeOutput? = FakeOutput()
    private(set) var calls: [String] = []

    private(set) var verified: [AppTarget] = []

    func resolve(_ path: String, as kind: LocalPath.Kind) -> URL? {
        if case .verified(let target) = kind {
            verified.append(target)
            return !missing && target.path == path ? URL(fileURLWithPath: target.resolvedPath) : nil
        }
        return missing ? nil : URL(fileURLWithPath: "/real" + path)
    }
    func handler(for file: URL) -> LocalHandler? { app }
    func finder() -> URL? { finderURL }
    func browser() -> URL? { browserURL }
    /// One per open request, called by a test the way macOS reports a failure later.
    private(set) var failures: [@MainActor () -> Void] = []

    func launch(_ app: URL, onFailure: @escaping @MainActor () -> Void) {
        calls.append("launch \(app.path)")
        failures.append(onFailure)
    }
    func open(_ item: URL, with app: URL, onFailure: @escaping @MainActor () -> Void) {
        calls.append("open \(item.isFileURL ? item.path : item.absoluteString) with \(app.lastPathComponent)")
        failures.append(onFailure)
    }
    func post(_ key: MediaKey) -> Bool {
        calls.append("post \(key)")
        return posts
    }
    func output() -> (any LocalOutput)? { device }
}

// Fakes only: no app, event, permission prompt or audio device is touched.
@MainActor
struct LocalExecutorTests {
    private static let actions: [LocalAction] = [
        .app("/Demo.app"), .file("/note.txt"), .folder("/Docs"), .url("https://example.com/a")
    ] + MediaAction.allCases.map(LocalAction.media)

    private func executor(_ system: FakeSystem, _ session: ConsoleSession = .unlocked) -> LocalExecutor {
        LocalExecutor(session: { session }, system: system)
    }

    @Test func dispatchesOnceToTheResolvedTarget() {
        let cases: [(LocalAction, String)] = [
            (.app("/Demo.app"), "launch /real/Demo.app"),
            (.file("/note.txt"), "open /real/note.txt with Viewer.app"),
            (.folder("/Docs"), "open /real/Docs with Finder.app"),
            (.url("https://example.com/a"), "open https://example.com/a with Browser.app"),
            (.media(.playPause), "post play"),
            (.media(.previous), "post previous"),
            (.media(.next), "post next")
        ]
        for (action, call) in cases {
            let system = FakeSystem()
            #expect(executor(system).perform(action))
            #expect(system.calls == [call])
            #expect(system.device?.writes == 0)
        }
    }

    // AC-055. Even a web app goes through the exact application launch API with no browser fallback.
    @Test func webAppUsesOnlyTheVerifiedBundle() {
        let system = FakeSystem()
        let target = AppTarget(path: "/Apps/Example.app", bundleID: "com.apple.Safari.WebApp." + UUID().uuidString,
                               identity: "fixture", resolvedPath: "/real/Example.app", isWebApp: true)
        #expect(executor(system).perform(.openApp(target)))
        for failure in system.failures { failure() }
        system.missing = true
        #expect(!executor(system).perform(.openApp(target)))
        #expect(!executor(system).perform(.quit(target)))
        #expect(system.verified == [target, target])
        #expect(system.calls == ["launch /real/Example.app"])
    }

    @Test func lateFailureIsReportedWithoutARetry() {
        for action: LocalAction in [.app("/Demo.app"), .file("/note.txt"), .folder("/Docs"),
                                    .url("https://example.com/a")] {
            let system = FakeSystem()
            let reports = OSAllocatedUnfairLock(initialState: 0)
            let accepted = executor(system).perform(action) { reports.withLock { $0 += 1 } }
            let early = reports.withLock { $0 }
            #expect(accepted && early == 0)
            #expect(system.failures.count == 1)
            for fail in system.failures { fail() }
            let late = reports.withLock { $0 }
            #expect(late == 1)
            #expect(system.calls.count == 1)
        }
    }

    @Test func onlyAnErrorCountsAsFailure() async {
        let success = LocalExecutor.completion { Issue.record("Success reported as failure") }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let failure = LocalExecutor.completion { continuation.resume() }
            // macOS calls back on a background queue.
            DispatchQueue.global().async {
                success(nil, nil)
                failure(nil, NSError(domain: "test", code: 1))
            }
        }
    }

    @Test(arguments: [ConsoleSession.locked, .unknown])
    func refusesUnlessUnlocked(_ session: ConsoleSession) {
        for action in Self.actions {
            let system = FakeSystem()
            #expect(!executor(system, session).perform(action))
            #expect(system.calls.isEmpty)
            #expect(system.device?.writes == 0)
        }
    }

    @Test func refusesWhenLockedDuringLookup() {
        for action in Self.actions {
            let system = FakeSystem()
            var states: [ConsoleSession] = [.unlocked]
            let test = LocalExecutor(session: { states.popLast() ?? .locked }, system: system)
            #expect(!test.perform(action))
            #expect(system.calls.isEmpty)
            #expect(system.device?.writes == 0)
        }
    }

    @Test func refusesInvalidActions() {
        let system = FakeSystem()
        for action: LocalAction in [.app("/bin/sh"), .file("note.txt"), .folder("/a/../b"),
                                    .url("https://user@example.com"), .url("file:///etc/hosts")] {
            #expect(!executor(system).perform(action))
        }
        #expect(system.calls.isEmpty)
    }

    @Test func refusesMissingTargetsAndApps() {
        let system = FakeSystem()
        system.missing = true
        for action: LocalAction in [.app("/Demo.app"), .file("/note.txt"), .folder("/Docs")] {
            #expect(!executor(system).perform(action))
        }
        system.missing = false
        system.app = nil
        system.finderURL = nil
        system.browserURL = nil
        for action: LocalAction in [.file("/note.txt"), .folder("/Docs"), .url("https://example.com")] {
            #expect(!executor(system).perform(action))
        }
        #expect(system.calls.isEmpty)
    }

    @Test func refusesFilesWhoseDefaultAppRunsThem() {
        let ids: [String?] = ["com.apple.Terminal", "org.python.PythonLauncher", nil]
        for id in ids {
            let system = FakeSystem()
            system.app = LocalHandler(url: URL(fileURLWithPath: "/mock/Runner.app"), id: id)
            #expect(!executor(system).perform(.file("/note.txt")))
            #expect(system.calls.isEmpty)
        }
    }

    @Test func mediaKeysNeedPermission() {
        let system = FakeSystem()
        system.canPostEvents = false
        #expect(!executor(system).perform(.media(.playPause)))
        #expect(system.calls.isEmpty)
        // Volume does not depend on it.
        #expect(executor(system).perform(.media(.volumeUp)))
    }

    @Test func failedMediaKeyIsNotRetried() {
        let system = FakeSystem()
        system.posts = false
        #expect(!executor(system).perform(.media(.next)))
        #expect(system.calls == ["post next"])
    }

    @Test func encodesMediaKeys() {
        #expect(MediaKey.play.data(down: true) == 0x100A00)
        #expect(MediaKey.play.data(down: false) == 0x100B00)
        #expect(MediaKey.next.data(down: true) == 0x110A00)
        #expect(MediaKey.previous.data(down: true) == 0x120A00)
    }

    @Test func volumeMovesFivePoints() throws {
        let cases: [(MediaAction, Float, Float)] = [
            (.volumeUp, 0.5, 0.55), (.volumeDown, 0.5, 0.45), (.volumeUp, 0.98, 1), (.volumeDown, 0.02, 0)
        ]
        for (action, start, end) in cases {
            let system = FakeSystem()
            let output = try #require(system.device)
            output.volume = start
            #expect(executor(system).perform(.media(action)))
            let volume = try #require(output.volume)
            #expect(abs(volume - end) < 0.0001)
            #expect(output.writes == 1)
            #expect(output.muted == false)
        }
    }

    @Test func volumeAtTheLimitSucceedsWithoutWriting() throws {
        let system = FakeSystem()
        let output = try #require(system.device)
        output.volume = 1
        #expect(executor(system).perform(.media(.volumeUp)))
        output.volume = 0
        #expect(executor(system).perform(.media(.volumeDown)))
        #expect(output.writes == 0)
    }

    @Test func muteToggles() throws {
        let system = FakeSystem()
        let output = try #require(system.device)
        #expect(executor(system).perform(.media(.mute)))
        #expect(output.muted == true)
        #expect(executor(system).perform(.media(.mute)))
        #expect(output.muted == false)
        #expect(output.volume == 0.5)
    }

    @Test(arguments: [MediaAction.volumeUp, .volumeDown, .mute])
    func reportsUnavailableOutput(_ action: MediaAction) throws {
        let system = FakeSystem()
        let output = try #require(system.device)
        output.accepts = false
        #expect(!executor(system).perform(.media(action)))
        #expect(output.writes == 1)
        output.volume = .nan
        output.muted = nil
        #expect(!executor(system).perform(.media(action)))
        output.volume = nil
        #expect(!executor(system).perform(.media(action)))
        #expect(output.writes == 1)
        system.device = nil
        #expect(!executor(system).perform(.media(action)))
    }
}

/// Metadata checks on harmless files in a private temporary folder. Nothing is opened.
struct LocalPathTests {
    private let files = FileManager.default

    private func withRoot(_ body: (URL) throws -> Void) throws {
        let root = files.temporaryDirectory.appendingPathComponent("LocalPathTests-\(UUID().uuidString)")
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try body(root)
    }

    private func write(_ name: String, in root: URL, mode: Int = 0o644) throws -> String {
        let url = root.appendingPathComponent(name)
        try Data("demo".utf8).write(to: url)
        try files.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url.path
    }

    private func makeApp(_ name: String, in root: URL, type: String = "APPL", binary: Bool = true) throws -> String {
        let app = root.appendingPathComponent(name)
        let code = app.appendingPathComponent("Contents/MacOS")
        try files.createDirectory(at: code, withIntermediateDirectories: true)
        let info = ["CFBundleExecutable": "Demo", "CFBundleIdentifier": "test.demo", "CFBundlePackageType": type]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: app.appendingPathComponent("Contents/Info.plist"))
        if binary { _ = try write("Demo", in: code, mode: 0o755) }
        return app.path
    }

    @Test func acceptsOnlyTheMatchingKind() throws {
        try withRoot { root in
            let file = try write("note.txt", in: root)
            let app = try makeApp("Demo.app", in: root)
            #expect(LocalPath.resolve(file, as: .file)?.lastPathComponent == "note.txt")
            #expect(LocalPath.resolve(root.path, as: .folder)?.lastPathComponent == root.lastPathComponent)
            #expect(LocalPath.resolve(root.path + "/", as: .folder) != nil)
            #expect(LocalPath.resolve(app, as: .app)?.lastPathComponent == "Demo.app")

            #expect(LocalPath.resolve(file, as: .folder) == nil)
            #expect(LocalPath.resolve(file, as: .app) == nil)
            #expect(LocalPath.resolve(root.path, as: .file) == nil)
            #expect(LocalPath.resolve(root.path, as: .app) == nil)
            #expect(LocalPath.resolve(app, as: .file) == nil)
            #expect(LocalPath.resolve(app, as: .folder) == nil)
            for kind in [LocalPath.Kind.app, .file, .folder] {
                #expect(LocalPath.resolve(root.path + "/missing.app", as: kind) == nil)
            }
        }
    }

    @Test(arguments: ["run.command", "run.sh", "run.PY", "run.scpt", "run.js", "link.webloc", "link.fileloc",
                      "setup.pkg", "fake.app"])
    func refusesRunnableFiles(_ name: String) throws {
        try withRoot { root in
            let file = try write(name, in: root)
            #expect(LocalPath.resolve(file, as: .file) == nil)
        }
    }

    @Test func refusesExecutablePermission() throws {
        try withRoot { root in
            let tool = try write("tool", in: root, mode: 0o755)
            let note = try write("note.txt", in: root, mode: 0o744)
            #expect(LocalPath.resolve(tool, as: .file) == nil)
            #expect(LocalPath.resolve(note, as: .file) == nil)
        }
    }

    @Test func tellsMissingFromUnsupported() throws {
        try withRoot { root in
            let note = try write("note.txt", in: root)
            let shared = try write("shared.pdf", in: root, mode: 0o755)
            let package = root.appendingPathComponent("memo.rtfd")
            try files.createDirectory(at: package, withIntermediateDirectories: true)
            let app = try makeApp("Demo.app", in: root)
            let broken = try makeApp("Broken.app", in: root, binary: false)

            for usable: LocalAction in [.file(note), .folder(root.path), .app(app), .media(.mute)] {
                #expect(LocalPath.state(of: usable) == .usable)
            }
            for unsupported: LocalAction in [.file(shared), .file(package.path), .folder(note), .app(broken)] {
                #expect(LocalPath.state(of: unsupported) == .unsupported)
            }
            let missing = root.path + "/missing"
            for gone: LocalAction in [.file(missing), .folder(missing), .app(missing + ".app")] {
                #expect(LocalPath.state(of: gone) == .missing)
            }
        }
    }

    @Test func refusesUnreadableFiles() throws {
        // Root can read everything.
        guard getuid() != 0 else { return }
        try withRoot { root in
            let file = try write("note.txt", in: root, mode: 0o000)
            #expect(LocalPath.resolve(file, as: .file) == nil)
        }
    }

    @Test func refusesLinksToFilesAndFolders() throws {
        try withRoot { root in
            let folder = root.appendingPathComponent("Docs")
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = try write("note.txt", in: folder)
            let app = try makeApp("Demo.app", in: root)
            func link(_ name: String, to target: String) throws -> String {
                let path = root.appendingPathComponent(name).path
                try files.createSymbolicLink(atPath: path, withDestinationPath: target)
                return path
            }
            let linkedFile = try link("link.txt", to: file)
            let disguised = try link("App", to: app)
            let linked = try link("Linked", to: folder.path)
            let otherApp = try link("Other.app", to: app)
            let fakeApp = try link("Fake.app", to: folder.path)
            #expect(LocalPath.resolve(linkedFile, as: .file) == nil)
            #expect(LocalPath.resolve(disguised, as: .folder) == nil)
            #expect(LocalPath.resolve(linked, as: .folder) == nil)
            #expect(LocalPath.resolve(linked + "/", as: .folder) == nil)
            // A linked parent resolves to the real file, and an app link to the real app.
            let real = try #require(LocalPath.resolve(linked + "/note.txt", as: .file))
            #expect(real.path.hasSuffix("/Docs/note.txt"))
            #expect(LocalPath.resolve(otherApp, as: .app)?.lastPathComponent == "Demo.app")
            #expect(LocalPath.resolve(fakeApp, as: .app) == nil)
        }
    }

    @Test func refusesFinderAliases() throws {
        try withRoot { root in
            let target = URL(fileURLWithPath: try write("note.txt", in: root))
            let alias = root.appendingPathComponent("alias.txt")
            let data = try target.bookmarkData(options: .suitableForBookmarkFile)
            try URL.writeBookmarkData(data, to: alias)
            #expect(LocalPath.resolve(alias.path, as: .file) == nil)
        }
    }

    // AC-055. Selection, preview and execution share a fresh disk check, including linked app paths.
    @Test func verifiedAppRejectsAReplacementAtTheSamePath() throws {
        try withRoot { root in
            let original = try makeApp("Demo.app", in: root)
            let link = root.appendingPathComponent("Link.app").path
            try files.createSymbolicLink(atPath: link, withDestinationPath: original)
            let target = try #require(AppTarget.inspect(link))
            let actions: [LocalAction] = [.openApp(target), .quit(target)]
            for action in actions { #expect(LocalPath.state(of: action) == .usable) }
            #expect(LocalPath.resolve(link, as: .verified(target))?.path == target.resolvedPath)
            try files.moveItem(atPath: original, toPath: root.appendingPathComponent("Old.app").path)
            for action in actions { #expect(LocalPath.state(of: action) == .missing) }
            _ = try makeApp("Demo.app", in: root)
            for action in actions { #expect(LocalPath.state(of: action) == .unsupported) }
            #expect(LocalPath.resolve(link, as: .verified(target)) == nil)
        }
    }

    @Test func refusesBrokenApps() throws {
        try withRoot { root in
            let empty = try makeApp("Empty.app", in: root, binary: false)
            let plugin = try makeApp("Plugin.app", in: root, type: "BNDL")
            #expect(LocalPath.resolve(empty, as: .app) == nil)
            #expect(LocalPath.resolve(plugin, as: .app) == nil)
            let bare = root.appendingPathComponent("Bare.app")
            try files.createDirectory(at: bare, withIntermediateDirectories: true)
            #expect(LocalPath.resolve(bare.path, as: .app) == nil)
        }
    }
}

struct PathProbeTests {
    @Test func returnsTheResult() {
        let probe = PathProbe()
        for _ in 0..<3 {
            let url = probe.check("/a", as: .file, limit: .seconds(30)) { path, _ in URL(fileURLWithPath: path) }
            #expect(url?.path == "/a")
        }
        let refused = probe.check("/a", as: .file, limit: .seconds(30)) { _, _ in nil }
        #expect(refused == nil)
    }

    @Test func stuckPathFailsWithoutPilingUp() {
        let probe = PathProbe()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let runs = OSAllocatedUnfairLock(initialState: 0)
        for _ in 0..<3 {
            let url = probe.check("/stuck", as: .file, limit: .milliseconds(20)) { path, _ in
                runs.withLock { $0 += 1 }
                gate.wait()
                return URL(fileURLWithPath: path)
            }
            #expect(url == nil)
        }
        let count = runs.withLock { $0 }
        #expect(count <= 1)
        // Other paths still work.
        let other = probe.check("/ok", as: .file, limit: .seconds(30)) { path, _ in URL(fileURLWithPath: path) }
        #expect(other != nil)
    }
}
