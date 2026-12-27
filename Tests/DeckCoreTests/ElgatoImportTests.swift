import Foundation
import XCTest
@testable import DeckCore

private extension ElgatoImport.Row {
    /// Everything the review says about the key.
    var detail: String { [before, after, difference, missing].joined(separator: " ") }
}

/// Uses made-up profiles only.
final class ElgatoImportTests: XCTestCase {
    private typealias Keys = [String: [String: Any]]

    private let first = UUID(), second = UUID(), folder = UUID()
    private let appPath = "/Applications/Example.app"
    private var example: AppTarget { AppTarget(path: appPath, bundleID: "test.example", identity: "fixture") }

    // MARK: - Helpers

    private func key(_ action: String, _ settings: [String: Any] = [:], title: String = "") -> [String: Any] {
        ["UUID": action, "Name": "Action", "Settings": settings, "State": 0, "States": [["Title": title]]]
    }

    private func system(_ action: String, _ settings: [String: Any] = [:], title: String = "") -> [String: Any] {
        key("com.elgato.streamdeck." + action, settings, title: title)
    }

    private func link(_ id: UUID, title: String = "") -> [String: Any] {
        system("profile.openchild", ["ProfileUUID": id.uuidString.lowercased()], title: title)
    }

    private var back: [String: Any] { system("profile.backtoparent") }

    private func json(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object)
    }

    private func panel(_ keys: Keys, name: String = "", type: String = "Keypad") throws -> Data {
        let actions: Any = keys.isEmpty ? NSNull() : keys
        let controller: [String: Any] = ["Type": type, "Actions": actions]
        let root: [String: Any] = ["Name": name, "Controllers": [controller]]
        return try json(root)
    }

    private func path(_ id: UUID) -> String { "Profiles/\(id.uuidString)/manifest.json" }

    private func files(_ pages: [UUID], _ panels: [UUID: Keys], version: String = "3.0") throws -> [String: Data] {
        let start = UUID().uuidString
        let list: [String: Any] = [
            "Current": start, "Default": start, "Pages": pages.map { $0.uuidString.lowercased() },
        ]
        let root: [String: Any] = ["Version": version, "Name": "Test", "Pages": list]
        var files = ["manifest.json": try json(root)]
        for (id, keys) in panels { files[path(id)] = try panel(keys) }
        return files
    }

    private func load(
        _ files: [String: Data], targets: [String: ElgatoImport.PathKind] = [:], media: [Int: MediaAction] = [:]
    ) throws -> ElgatoImport {
        try ElgatoImport(manifests: files, environment: .init(
            inspect: { targets[$0] }, media: media,
            inspectApp: { path in
                guard targets[path] == .app else { return nil }
                return AppTarget(path: path, bundleID: "test.example", identity: "fixture")
            },
            isMissing: { targets[$0] == nil }, candidates: { _ in [] }
        ))
    }

    /// Imports a page with a single key.
    private func load(
        only key: [String: Any], targets: [String: ElgatoImport.PathKind] = [:], media: [Int: MediaAction] = [:]
    ) throws -> ElgatoImport {
        try load(files([first], [first: ["1,1": key]]), targets: targets, media: media)
    }

    private func assertFails(
        _ files: [String: Data], _ expected: ElgatoImport.Failure, _ name: String = "", line: UInt = #line
    ) {
        XCTAssertThrowsError(try load(files), name, line: line) {
            XCTAssertEqual($0 as? ElgatoImport.Failure, expected, name, line: line)
        }
    }

    /// The single key after applying, with or without approval.
    private func entry(_ value: ElgatoImport, approved: Bool, line: UInt = #line) throws -> Entry {
        let board = try value.applying(to: Board(first: []), approved: approved ? [0] : [])
        return try XCTUnwrap(board.slots(board.pages[1])[6], line: line)
    }

    private func assertUnsupported(_ value: ElgatoImport, _ name: String, line: UInt = #line) throws {
        XCTAssertEqual(value.rows.map(\.status), [.unsupported], name, line: line)
        XCTAssertEqual(value.rows.map(\.canApprove), [false], name, line: line)
        let key = try entry(value, approved: false, line: line)
        XCTAssertNil(key.action, name, line: line)
        XCTAssertNil(key.longAction, name, line: line)
        XCTAssertEqual(key.importIssue, .unsupported, name, line: line)
        XCTAssertEqual(key.tile.subtitle?.hasPrefix("미지원"), true, name, line: line)
    }

    private func reloaded(_ board: Board) throws -> Board {
        try JSONDecoder().decode(Board.self, from: JSONEncoder().encode(board)).validated()
    }

    // MARK: - Structure

    func testAppendsPagesAndSharedFoldersWithoutTouchingTheBoard() throws {
        var board = Board(first: [Tile(title: "Mine", symbol: "star", colorIndex: 1)])
        _ = try board.createFolder(name: "Shared")
        var profile = try files([first, second], [
            first: ["4,2": link(folder, title: "Shared")],
            second: ["0,0": link(folder)],
            folder: ["0,0": back, "2,1": system("unknown.thing", title: "Inside")],
        ])
        profile[path(UUID())] = Data("not JSON".utf8) // Nothing leads here, so it is never read.

        let value = try load(profile)
        XCTAssertEqual([value.pageCount, value.folderCount], [2, 1])
        XCTAssertEqual(value.rows.map(\.id), Array(0..<4))
        XCTAssertEqual(value.rows.map(\.location), [
            "원본 페이지 1 · 15번 키", "원본 페이지 2 · 1번 키",
            "원본 폴더 1 ‘Shared’ · 1번 키", "원본 폴더 1 ‘Shared’ · 8번 키",
        ])

        let once = try value.applying(to: board, approved: [])
        XCTAssertEqual(once.pages.count, 3)
        XCTAssertEqual(once.folderIDs.count, 2, "The same name does not merge")
        XCTAssertEqual(once.normalStart, board.normalStart)
        XCTAssertEqual(once.lockedStart, board.lockedStart)
        for id in board.pages + board.folderIDs { XCTAssertEqual(once.slots(id), board.slots(id)) }

        let target = try XCTUnwrap(once.destination(from: once.pages[1], index: 14, locked: false))
        XCTAssertEqual(once.destination(from: once.pages[2], index: 0, locked: false), target)
        XCTAssertFalse(board.contains(target))
        XCTAssertNotEqual(target, folder)
        XCTAssertEqual(once.slots(target)[0]?.kind, .back)
        XCTAssertEqual(once.slots(target)[7]?.tile.title, "Inside")
        for page in once.pages.dropFirst() {
            XCTAssertTrue(once.slots(page, locked: true).allSatisfy { $0 == nil }, "Nothing shows while locked")
        }

        let twice = try value.applying(to: once, approved: [])
        XCTAssertEqual([twice.pages.count, twice.folderIDs.count], [5, 3], "Each import is separate")
    }

    func testRejectsBrokenProfiles() throws {
        let other = UUID()
        let app = system("system.openapp")
        assertFails([:], .malformed)
        assertFails(["manifest.json": Data("[]".utf8)], .malformed)
        assertFails(try files([], [:]), .malformed, "no pages")
        assertFails(try files([first, first], [first: [:]]), .malformed, "repeated page")
        assertFails(try files([first], [first: [:]], version: "2.0"), .unsupportedVersion)
        assertFails(try files([first], [:]), .missingReference, "page")
        assertFails(try files([first], [first: ["0,0": link(folder)]]), .missingReference, "folder")
        assertFails(try files([first], [first: ["0,0": system("profile.openchild")]]), .missingReference, "no ID")
        assertFails(try files([first], [first: ["0,0": link(first)]]), .cycle, "page link")
        assertFails(try files([first], [
            first: ["0,0": link(folder)], folder: ["0,0": back, "1,0": link(other)],
            other: ["0,0": back, "1,0": link(folder)],
        ]), .cycle, "folders")
        assertFails(try files([first], [first: ["0,0": link(folder)], folder: ["0,0": app]]), .protectedBack)
        for position in ["", "1", "1,1,1", "01,0", "a,0", "+1,0"] {
            assertFails(try files([first], [first: [position: app]]), .malformed, position)
        }
        for position in ["5,0", "0,3", "-1,0"] {
            assertFails(try files([first], [first: [position: app]]), .unsupportedDevice, position)
        }
        assertFails(try files([first], [first: ["0,0": ["Name": "No ID"]]]), .malformed, "no action ID")

        var profile = try files([first], [:])
        profile[path(first)] = try panel(["0,0": app], type: "Encoder")
        assertFails(profile, .unsupportedDevice, "dial")
        profile[path(first)] = try panel([:])
        XCTAssertNoThrow(try load(profile))
        profile["Profiles/\(first.uuidString.lowercased())/manifest.json"] = try panel([:])
        assertFails(profile, .malformed, "one ID in two spellings")
        profile = try files([first], [first: [:]])
        profile["manifest.json"] = Data(count: 5 * 1024 * 1024)
        assertFails(profile, .tooLarge)
    }

    func testFolderDepthMatchesTheBoard() throws {
        func chain(_ count: Int) throws -> [String: Data] {
            let ids = (0..<count).map { _ in UUID() }
            var panels: [UUID: Keys] = [first: ["1,0": link(ids[0])]]
            for (index, id) in ids.enumerated() {
                panels[id] = ["0,0": back]
                if index + 1 < count { panels[id]?["1,0"] = link(ids[index + 1]) }
            }
            return try files([first], panels)
        }
        let value = try load(chain(8))
        XCTAssertEqual(try value.applying(to: Board(first: []), approved: []).folderIDs.count, 8)
        assertFails(try chain(9), .tooDeep)
    }

    func testFullBoardIsRejectedAsAWhole() throws {
        var board = Board(first: [])
        while board.pages.count < 63 { _ = try board.addPage() }
        let value = try load(files([first], [first: ["0,0": link(folder)], folder: [:]]))
        XCTAssertThrowsError(try value.applying(to: board, approved: [])) {
            XCTAssertEqual($0 as? ElgatoImport.Failure, .noRoom)
        }
        let empty = try load(files([first], [first: [:]]))
        XCTAssertEqual(try empty.applying(to: board, approved: []).pages.count, 64)
    }

    // MARK: - Navigation

    func testPageKeysNeedApprovalOnlyWhereTheyLeaveTheProfile() throws {
        let keys: Keys = ["0,0": system("page.previous"), "1,0": system("page.next")]
        let value = try load(files([first, second], [first: keys, second: keys]))
        XCTAssertEqual(value.rows.map(\.status), [.review, .ready, .ready, .review])

        let board = try value.applying(to: Board(first: []), approved: [0])
        let pages = board.pages
        XCTAssertEqual(board.destination(from: pages[1], index: 0, locked: false), pages[0])
        XCTAssertEqual(board.destination(from: pages[1], index: 1, locked: false), pages[2])
        XCTAssertEqual(board.destination(from: pages[2], index: 0, locked: false), pages[1])
        XCTAssertNil(board.destination(from: pages[2], index: 1, locked: false), "Not approved")
        for page in pages.dropFirst() {
            XCTAssertTrue(board.slots(page).compactMap { $0 }.allSatisfy { $0.kind == .regular && !$0.visible })
        }

        let inside = try load(files([first], [
            first: ["0,0": link(folder)], folder: ["0,0": back, "1,0": system("page.next"), "2,0": back],
        ]))
        XCTAssertEqual(inside.rows.map(\.status), [.ready, .ready, .review, .unsupported])
        try assertUnsupported(load(only: back), "back on a page")
    }

    // MARK: - Local targets

    // AC-005, AC-053, AC-055
    func testAppsNeedApprovalToImportBothGestures() throws {
        let settings: [String: Any] = [
            "bundle_path": appPath, "is_bundle": true, "args": "", "long_press": "quit", "exec": "/bin/ignored",
        ]
        let value = try load(only: system("system.openapp", settings), targets: [appPath: .app])
        let row = try XCTUnwrap(value.rows.first)
        XCTAssertEqual(row.status, .review)
        XCTAssertTrue(row.canApprove)
        XCTAssertEqual(row.title, "Example")
        XCTAssertTrue(row.detail.contains(appPath))
        XCTAssertTrue(row.detail.contains("길게"))

        let pending = try entry(value, approved: false)
        XCTAssertNil(pending.action)
        XCTAssertNil(pending.longAction)
        XCTAssertEqual(pending.tile.subtitle, "미승인: 앱 실행")
        XCTAssertEqual(pending.importIssue, .unapproved)
        let approved = try entry(value, approved: true)
        XCTAssertNil(approved.importIssue)
        XCTAssertEqual(approved.action, .local(.openApp(example)))
        XCTAssertEqual(approved.longAction, .local(.quit(example)))
        XCTAssertTrue(row.missing.isEmpty)
        XCTAssertTrue(row.after.contains("정상 종료"))
        XCTAssertNil(approved.tile.subtitle)
        XCTAssertFalse(approved.visible)

        let changes: [(String, Any)] = [
            ("args", "--flag"), ("args", ["--flag"]), ("args", 1), ("is_bundle", false), ("is_bundle", 1),
            ("bundle_path", "Example.app"), ("bundle_path", "/Applications/../Example.app"),
            ("bundle_path", "/bin/sh"), ("bundle_path", "/Applications/Missing.app"),
            ("bundle_path", "/Applications/\u{202E}Example.app"),
            ("bundle_id", "test.other"), ("bundle_id", false), ("bundle_id", "test..example"),
        ]
        for (name, change) in changes {
            var changed = settings
            changed[name] = change
            let value = try load(only: system("system.openapp", changed), targets: [appPath: .app])
            try assertUnsupported(value, "\(name): \(change)")
        }
    }

    // AC-055. Use only synthetic targets and never ask Launch Services for apps.
    func testMovedAppRequiresExactlyOneVerifiedCandidateAndExplicitConsent() throws {
        let old = "/Old/Example.app"
        let settings: [String: Any] = ["bundle_path": old, "is_bundle": true,
                                       "bundle_id": example.bundleID, "long_press": "quit"]
        let profile = try files([first], [first: ["1,1": system("system.openapp", settings)]])
        let app = example
        func preview(_ found: [AppTarget], original: ElgatoImport.PathKind? = nil,
                     missing: Bool = true) throws -> ElgatoImport {
            try ElgatoImport(manifests: profile, environment: .init(
                inspect: { $0 == app.path ? .app : original }, media: [:],
                inspectApp: { $0 == app.path ? app : nil }, isMissing: { $0 == old && missing },
                candidates: { $0 == app.bundleID ? found : [] }
            ))
        }
        let value = try preview([app])
        let row = try XCTUnwrap(value.rows.first)
        XCTAssertEqual(row.status, .review)
        XCTAssertTrue(row.difference.contains(old))
        XCTAssertTrue(row.after.contains(app.path) && row.after.contains(app.bundleID))
        XCTAssertEqual(row.appTarget, app)
        let pending = try entry(value, approved: false)
        XCTAssertNil(pending.action)
        XCTAssertNil(pending.longAction)
        XCTAssertEqual(pending.importIssue, .unapproved)
        let board = try reloaded(value.applying(to: Board(first: []), approved: [0]))
        let approved = try XCTUnwrap(board.slots(board.pages[1])[6])
        XCTAssertEqual(approved.action, .local(.openApp(app)))
        XCTAssertEqual(approved.longAction, .local(.quit(app)))
        XCTAssertNil(board.slots(board.pages[1], locked: true)[6])
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(board), as: UTF8.self).contains("Old"))

        let duplicate = AppTarget(path: "/Elsewhere/Example.app", bundleID: app.bundleID, identity: "other")
        let mismatch = AppTarget(path: app.path, bundleID: "test.other", identity: "fixture")
        let stale = AppTarget(path: app.path, bundleID: app.bundleID, identity: "replaced")
        for refused in try [preview([]), preview([app, duplicate]), preview([mismatch]), preview([stale]),
                            preview([app], original: .app, missing: false), preview([app], missing: false)] {
            try assertUnsupported(refused, "No unambiguous, verified app")
            XCTAssertThrowsError(try entry(refused, approved: true))
        }
    }

    // AC-055. A known extension alone proves neither a valid web app nor a valid native app.
    func testGenericOpenBindsOnlyTheInspectedAppAndNeverAddsQuit() throws {
        let web = AppTarget(path: "/Test/Applications/Site.app", bundleID: "com.apple.Safari.WebApp.\(UUID().uuidString)",
                            identity: "web", isWebApp: true)
        let item = system("system.open", ["path": web.path, "long_press": "quit"])
        let profile = try files([first], [first: ["1,1": item]])
        for app in [web, nil] {
            let value = try ElgatoImport(manifests: profile, environment: .init(
                inspect: { _ in .app }, media: [:], inspectApp: { _ in app },
                isMissing: { _ in false }, candidates: { _ in [] }
            ))
            if let app {
                let key = try entry(value, approved: true)
                XCTAssertEqual(key.action, .local(.openApp(app)))
                XCTAssertNil(key.longAction)
            } else {
                try assertUnsupported(value, "Rejected by app inspection")
            }
        }
        for longPress in ["none", "unknown", ""] {
            let key = system("system.openapp", ["bundle_path": appPath, "is_bundle": true, "long_press": longPress])
            let value = try load(only: key, targets: [appPath: .app])
            XCTAssertNil(try entry(value, approved: true).longAction)
        }
    }

    // AC-053, AC-055. Recheck even if the caller retained the original import object.
    func testReplacedAppCannotUseEarlierApproval() throws {
        final class Disk: @unchecked Sendable {
            private let lock = NSLock()
            private var current: AppTarget?
            func set(_ value: AppTarget?) { lock.withLock { current = value } }
            func read() -> AppTarget? { lock.withLock { current } }
        }
        let disk = Disk()
        disk.set(example)
        let key = system("system.openapp", ["bundle_path": appPath, "is_bundle": true, "long_press": "quit"])
        let value = try ElgatoImport(manifests: files([first], [first: ["1,1": key]]), environment: .init(
            inspect: { _ in .app }, media: [:], inspectApp: { _ in disk.read() },
            isMissing: { _ in false }, candidates: { _ in [] }
        ))
        XCTAssertTrue(try XCTUnwrap(value.rows.first).canApprove)
        for changed in [AppTarget(path: appPath, bundleID: example.bundleID, identity: "new"), nil] {
            disk.set(changed)
            XCTAssertThrowsError(try entry(value, approved: true)) {
                XCTAssertEqual($0 as? ElgatoImport.Failure, .invalidApproval)
            }
            XCTAssertEqual(try entry(value, approved: false).importIssue, .unapproved)
        }
    }

    func testOpensOnlyPlainPathsAndWebAddresses() throws {
        let targets: [String: ElgatoImport.PathKind] = ["/a/note.txt": .file, "/a/My Folder": .folder, appPath: .app]
        let accepted: [(String, LocalAction)] = [
            ("\"/a/note.txt\"", .file("/a/note.txt")), ("/a/My Folder", .folder("/a/My Folder")),
            ("\"\(appPath)\"", .openApp(example)), ("https://example.com/", .url("https://example.com/")),
        ]
        for (text, action) in accepted {
            let value = try load(only: system("system.open", ["path": text]), targets: targets)
            XCTAssertEqual(value.rows.map(\.status), [.review], text)
            XCTAssertNil(try entry(value, approved: false).action, text)
            XCTAssertEqual(try entry(value, approved: true).action, .local(action), text)
        }
        let refused = [
            "", "\"", "note.txt", "~/note.txt", "/a/missing", "/a/../a/note.txt", "\"/a/note.txt\" --flag",
            "\"/a/note.txt\" \"/b\"", "file:///a/note.txt", "ftp://example.com", "javascript:alert(1)",
            "https://user:pass@example.com", "https://example.com/?access_token=x", "https://example.com/?%74oken=x",
        ]
        for text in refused {
            try assertUnsupported(load(only: system("system.open", ["path": text]), targets: targets), text)
        }

        let site: [String: Any] = ["path": "https://example.com", "openInBrowser": true]
        XCTAssertEqual(try load(only: system("system.website", site)).rows.first?.status, .review)
        let request = site.merging(["openInBrowser": false]) { $1 }
        try assertUnsupported(load(only: system("system.website", request)), "background request")
    }

    func testHiddenURLValuesNeverBecomeActions() throws {
        for suffix in ["?private=1", "#private", "?code=private"] {
            let value = try load(only: system("system.open", ["path": "https://example.com/" + suffix]))
            try assertUnsupported(value, "hidden data")
            XCTAssertFalse(try XCTUnwrap(value.rows.first).detail.contains("private"))
        }
    }

    func testURLPathsNeverBecomeActionsOrLeak() throws {
        let addresses = [
            "https://maker.ifttt.com/trigger/test/with/key/private", "https://hooks.slack.com/services/T/B/private",
            "https://hooks.slack.com/services/T/B/%70rivate", "https://example.com/%2Fprivate",
            "https://example.com%2Fprivate", "https://example.com//private",
            "https://example.com/?\u{301}private", "https://example.com/#\u{301}private",
        ]
        for action in ["system.open", "system.website"] {
            for address in addresses {
                let name = "\(action): \(address)"
                let value = try load(only: system(action, ["path": address, "openInBrowser": true]))
                try assertUnsupported(value, name)
                let row = try XCTUnwrap(value.rows.first)
                // "rivate" also matches the escaped spelling.
                XCTAssertFalse((row.title + row.detail).contains("rivate"), name)
                let board = try value.applying(to: Board(first: []), approved: [])
                let saved = String(decoding: try JSONEncoder().encode(board), as: UTF8.self)
                XCTAssertFalse(saved.contains("rivate"), name)
            }
        }
    }

    func testV3MediaMappingAndVolumeConsent() throws {
        let keys: [MediaAction?] = [.previous, .playPause, .next, nil, .mute, .volumeUp, .volumeDown, nil]
        for (index, media) in keys.enumerated() {
            let item = system("system.multimedia", ["actionIdx": index])
            let value = try ElgatoImport(manifests: files([first], [first: ["1,1": item]]))
            guard let media else {
                try assertUnsupported(value, "stop or brightness")
                continue
            }
            let review = index == 5 || index == 6
            if review { XCTAssertNil(try entry(value, approved: false).action) }
            XCTAssertEqual(try entry(value, approved: review).action, .local(.media(media)))
        }
    }

    func testInspectionRefusesScriptsLinksAndNetworkFolders() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "ElgatoImport-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func make(_ name: String, mode: Int = 0o644) throws -> String {
            let path = root.appending(path: name).path(percentEncoded: false)
            try Data("text".utf8).write(to: URL(fileURLWithPath: path))
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
            return path
        }
        let note = try make("note.txt")
        XCTAssertEqual(ElgatoImport.PathKind.inspect(note), .file)
        XCTAssertEqual(ElgatoImport.PathKind.inspect(root.path(percentEncoded: false)), .folder)
        XCTAssertNil(ElgatoImport.PathKind.inspect(try make("run.sh")))
        XCTAssertNil(ElgatoImport.PathKind.inspect(try make("run.txt", mode: 0o755)))
        XCTAssertNil(ElgatoImport.PathKind.inspect(note + ".missing"))
        let alias = root.appending(path: "link.txt").path(percentEncoded: false)
        try FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: note)
        XCTAssertNil(ElgatoImport.PathKind.inspect(alias))
        for path in ["/net/host.invalid/a", "/Network/Servers/a", "/System/Volumes/Data/home/a"] {
            XCTAssertNil(ElgatoImport.PathKind.inspect(path), path)
        }
    }

    // MARK: - Services and unsupported keys

    func testServiceKeysAreOptIn() throws {
        let cases: [(String, KeyAction, Bool)] = [
            ("discord.mute", .discord(DiscordBinding(.mute)), false),
            ("discord.deafen", .discord(DiscordBinding(.deafen)), false),
            ("discord.pushto.talk", .discord(DiscordBinding(.talk)), false),
            ("discord.pushto.mute", .discord(DiscordBinding(.silence)), false),
            ("obsstudio.replaybuffer", .obs(.buffer), false),
            ("obsstudio.replaybuffer.save", .obs(.buffer), true),
        ]
        for (id, action, suppressesLong) in cases {
            let value = try load(only: key("com.elgato." + id, ["accessToken": "private"]))
            let row = try XCTUnwrap(value.rows.first)
            XCTAssertEqual(row.status, .review, id)
            XCTAssertTrue(row.canApprove, id)
            XCTAssertFalse(row.detail.contains("private"), id)
            let pending = try entry(value, approved: false)
            XCTAssertNil(pending.action, id)
            XCTAssertEqual(pending.tile.subtitle?.hasPrefix("미승인"), true, id)
            let approved = try entry(value, approved: true)
            XCTAssertEqual(approved.action, action, id)
            XCTAssertEqual(approved.suppressDefaultLong, suppressesLong, id)
            XCTAssertFalse(approved.visible, id)
        }
    }

    func testMediaKeysNeedAConfirmedNumber() throws {
        let known: [Int: MediaAction] = [7: .playPause]
        let value = try load(only: system("system.multimedia", ["actionIdx": 7]), media: known)
        XCTAssertEqual(value.rows.first?.status, .ready)
        XCTAssertEqual(try entry(value, approved: false).action, .local(.media(.playPause)))
        for index in [8, "7", true, NSNull()] as [Any] {
            let value = try load(only: system("system.multimedia", ["actionIdx": index]), media: known)
            try assertUnsupported(value, "\(index)")
        }
    }

    func testUnsupportedKeysKeepTheirPlaceAndReasonAfterSaving() throws {
        var routine = system("multiactions.routine")
        routine["Actions"] = [["Actions": [system("system.openapp", ["bundle_path": appPath])]]]
        let keys: Keys = [
            "0,0": routine, "1,0": system("system.hotkey"), "2,0": system("system.text", ["pastedText": "private"]),
            "3,0": key("com.example.plugin.run"), "4,0": key("com.elgato.discord.soundboard"),
            "0,1": key("com.elgato.obsstudio.scene"), "1,1": system("page.goto"),
        ]
        let value = try load(files([first], [first: keys]))
        XCTAssertEqual(value.rows.count, keys.count, "Nested actions are not imported")
        XCTAssertTrue(value.rows.allSatisfy { $0.status == .unsupported && !$0.canApprove })
        XCTAssertFalse(value.rows.contains { ($0.title + $0.detail).contains("private") })

        let board = try value.applying(to: Board(first: []), approved: [])
        let saved = try JSONDecoder().decode(Board.self, from: JSONEncoder().encode(board)).validated()
        XCTAssertEqual(saved, board)
        let slots = saved.slots(saved.pages[1])
        XCTAssertEqual(slots.indices.filter { slots[$0] != nil }, Array(0..<7))
        XCTAssertEqual(slots[0]?.tile.subtitle, "미지원: 다중 동작")
        XCTAssertTrue(slots.compactMap { $0 }.allSatisfy { $0.action == nil && $0.longAction == nil })
    }

    // MARK: - Comparison

    func testRowsCompareTheOriginalWithTheResult() throws {
        let app: [String: Any] = ["bundle_path": appPath, "is_bundle": true, "long_press": "quit"]
        var pictured = system("page.previous", title: "Back")
        pictured["States"] = [["Title": "Back", "Image": "Images/private.png"]]
        let value = try load(files([first, second], [
            first: ["0,0": system("page.next"), "1,0": system("system.openapp", app),
                    "2,0": system("system.multimedia", ["actionIdx": 5])],
            second: ["0,0": pictured, "1,0": system("system.text", ["pastedText": "private"])],
        ]), targets: [appPath: .app], media: [5: .volumeUp])
        let rows = value.rows
        XCTAssertEqual(rows.map(\.before),
                       ["다음 페이지로 이동", "짧게 앱 열기 · 길게 앱 종료", "미디어 · 음량 높이기", "이전 페이지로 이동", "텍스트 입력"])
        XCTAssertTrue(rows.allSatisfy { !$0.after.isEmpty })
        XCTAssertEqual(rows.map { $0.difference.isEmpty }, [true, true, false, true, true])
        XCTAssertEqual(rows.map { $0.missing.isEmpty }, [true, true, true, false, false])
        XCTAssertTrue(rows[1].after.contains(appPath), "Approval names its exact target")
        XCTAssertFalse(rows.contains { $0.detail.contains("private") })
    }

    func testFingerprintFollowsEveryFile() throws {
        let profile = try files([first], [first: ["0,0": system("system.hotkey", ["key": 1])]])
        let original = try load(profile).fingerprint
        XCTAssertEqual(try load(profile).fingerprint, original)
        var changed = profile
        changed[path(first)] = try panel(["0,0": system("system.hotkey", ["key": 2])])
        XCTAssertNotEqual(try load(changed).fingerprint, original, "Even if every row looks the same")
        changed = profile
        changed[path(second)] = try panel([:])
        XCTAssertNotEqual(try load(changed).fingerprint, original)
    }

    // MARK: - Import issues and page settings

    func testIssuesMarkOnlyKeysThatWereNotImported() throws {
        let app = system("system.openapp", ["bundle_path": appPath, "is_bundle": true])
        let value = try load(files([first], [
            first: ["0,0": link(folder), "1,0": system("system.hotkey"), "2,0": app,
                    "3,0": key("com.elgato.discord.mute")],
            folder: ["0,0": back, "1,0": key("com.example.plugin.run")],
        ]), targets: [appPath: .app])
        XCTAssertEqual(value.rows.map(\.status), [.ready, .unsupported, .review, .review, .ready, .unsupported])

        var board = try value.applying(to: Board(first: []), approved: [3])
        let page = board.pages[1]
        let inside = try XCTUnwrap(board.destination(from: page, index: 0, locked: false))
        XCTAssertEqual(board.slots(page).prefix(4).map { $0?.importIssue }, [nil, .unsupported, .unapproved, nil])
        XCTAssertEqual(board.slots(inside).prefix(2).map { $0?.importIssue }, [nil, .unsupported])
        let saved = String(decoding: try JSONEncoder().encode(board), as: UTF8.self)
        XCTAssertFalse(saved.contains("Example.app"), "The target of an unapproved key is not kept")

        try board.move(from: 1, to: 14, on: page)
        try board.swapSlots(2, 3, on: page)
        let slots = try reloaded(board).slots(page)
        XCTAssertEqual(slots[14]?.importIssue, .unsupported)
        XCTAssertEqual(slots[3]?.importIssue, .unapproved)
        XCTAssertNil(slots[1])
        XCTAssertNotNil(slots[2]?.action)
        XCTAssertNil(slots[2]?.importIssue)
    }

    func testIssuesAreNeverInferredFromOlderKeys() throws {
        for (caption, symbol) in [("미지원: 단축키", "nosign"), ("미승인: 앱 실행", "hourglass")] {
            var tile = Tile(title: "Old", symbol: symbol, colorIndex: 0)
            tile.subtitle = caption
            let data = try JSONEncoder().encode(Entry(tile: tile))
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("importIssue"))
            var board = Board(first: [])
            try board.set(JSONDecoder().decode(Entry.self, from: data), at: 0, on: board.normalStart)
            let next = try load(files([first], [first: [:]])).applying(to: board, approved: [])
            let old = try XCTUnwrap(try reloaded(next).slots(board.normalStart)[0])
            XCTAssertEqual(old.tile.subtitle, caption)
            XCTAssertNil(old.importIssue)
        }
    }

    func testImportedPagesStayHiddenAndPageSettingsAreKept() throws {
        var board = Board(first: [])
        let home = board.normalStart
        let visible = Entry(tile: Tile(title: "Mine", symbol: "star", colorIndex: 1), visible: true)
        try board.set(visible, at: 0, on: home)
        try board.renamePage(home, to: "Home")
        try board.setPageLocked(home, enabled: true)
        var blackout = board
        try blackout.setLockedStart(nil)

        let value = try load(files([first, second], [first: ["0,0": link(folder)], second: [:], folder: [:]]))
        for (old, start) in [(board, home), (blackout, nil)] as [(Board, UUID?)] {
            let next = try reloaded(value.applying(to: old, approved: []))
            XCTAssertEqual(next.activeLockedStart, start)
            XCTAssertEqual(next.lockedStart, old.lockedStart)
            XCTAssertEqual(next.lockedPages, [home])
            XCTAssertEqual(next.pageName(home), "Home")
            for page in next.pages.dropFirst() {
                XCTAssertNil(next.pageName(page))
                XCTAssertEqual(next.lockableKeyCount(page), 0)
                XCTAssertFalse(next.reachableLockedPages.contains(page))
            }
        }
    }

    func testOnlyOfferedRowsCanBeApproved() throws {
        let value = try load(files([first], [
            first: ["0,0": system("system.hotkey"), "1,0": link(folder), "2,0": key("com.elgato.discord.mute")],
            folder: [:],
        ]))
        for approved in [[0], [1], [2, 99], [-1]] as [Set<Int>] {
            XCTAssertThrowsError(try value.applying(to: Board(first: []), approved: approved)) {
                XCTAssertEqual($0 as? ElgatoImport.Failure, .invalidApproval)
            }
        }
        XCTAssertNoThrow(try value.applying(to: Board(first: []), approved: [2]))
    }

    func testTitlesAreCleanedAndShortened() throws {
        let title = "Two\nlines \u{202E}" + String(repeating: "가", count: 20)
        let value = try load(only: system("system.hotkey", title: title))
        XCTAssertEqual(value.rows.first?.title, "Two lines " + String(repeating: "가", count: 20))
        XCTAssertEqual(try entry(value, approved: false).tile.title, "Two lines 가가가가가…")
        let marks = "e" + String(repeating: "\u{301}", count: 5000)
        XCTAssertNoThrow(try entry(load(only: system("system.hotkey", title: marks)), approved: false))
    }

    func testErrorsAreInKorean() {
        let failures: [ElgatoImport.Failure] = [
            .malformed, .unsupportedVersion, .unsupportedDevice, .tooLarge, .missingReference, .cycle, .tooDeep,
            .protectedBack, .invalidApproval, .noRoom, .notApplied,
        ]
        for failure in failures {
            XCTAssertTrue(failure.localizedDescription.unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) })
        }
    }
}

extension ElgatoImportTests {
    private func routine(_ steps: [[String: Any]]) -> [String: Any] {
        var key = system("multiactions.routine")
        key["Actions"] = [["Actions": steps]]
        return key
    }

    // AC-056, AC-053. Multiple reasons are independent of approval and execution.
    func testReasonsSeparateLossAppearanceTargetsAndConnections() throws {
        var pictured = system("system.multimedia", ["actionIdx": 1])
        pictured["States"] = [["Title": "12345678901234567", "Image": "Images/private.png"]]
        let app = system("system.openapp", ["bundle_path": appPath, "is_bundle": true, "long_press": "unknown"])
        let profile = try files([first], [first: [
            "0,0": pictured, "1,0": app, "2,0": key("com.elgato.discord.mute"),
            "3,0": key("com.elgato.obsstudio.replaybuffer"), "4,0": system("system.text"),
            "0,1": system("system.open", ["path": "/Example.pdf"]),
            "1,1": system("system.open", ["path": "/Example"]),
            "2,1": system("system.website", ["path": "https://example.com"]),
        ]])
        let value = try load(profile, targets: [appPath: .app, "/Example.pdf": .file, "/Example": .folder],
                             media: [1: .playPause])
        XCTAssertEqual(value.rows.map { $0.reasons.map(\.kind) }, [
            [.appearance, .appearance], [.targetCheck, .actionLoss], [.behaviorChange, .connection],
            [.behaviorChange, .connection], [.unsupported], [.targetCheck], [.targetCheck], [.targetCheck],
        ])
        XCTAssertEqual(value.rows.map(\.canApprove), [false, true, true, true, false, true, true, true])
        let board = try value.applying(to: Board(first: []), approved: [])
        let slots = board.slots(board.pages[1])
        XCTAssertEqual(slots[0]?.action, .local(.media(.playPause)))
        XCTAssertEqual(slots[1]?.importIssue, .unapproved)
        XCTAssertEqual(slots[4]?.importIssue, .unsupported)
    }

    // AC-056. No guess for stop, missing or invalid media. A selection alone cannot activate it.
    func testManualMediaNeedsApprovalAndCanBeSavedInactive() throws {
        for settings in [[:], ["actionIdx": 3], ["actionIdx": false], ["actionIdx": "1"]] as [[String: Any]] {
            let value = try load(only: system("system.multimedia", settings), media: [0: .previous, 1: .playPause])
            XCTAssertEqual(value.rows.first?.draft, .media(nil))
            XCTAssertThrowsError(try entry(value, approved: true))
            XCTAssertEqual(try entry(value, approved: false).importDraft, .media(nil))
            for action in MediaAction.allCases {
                let edits = [0: ImportDraft.media(action)]
                let pending = try reloaded(value.applying(to: Board(first: []), approved: [], edits: edits))
                let key = try XCTUnwrap(pending.slots(pending.pages[1])[6])
                XCTAssertNil(key.action)
                XCTAssertEqual(key.importIssue, .unapproved)
                XCTAssertEqual(key.importDraft, .media(action))
                let saved = try reloaded(value.applying(to: Board(first: []), approved: [0], edits: edits))
                let active = try XCTUnwrap(saved.slots(saved.pages[1])[6])
                XCTAssertEqual(active.action, .local(.media(action)))
                XCTAssertNil(active.importDraft)
                XCTAssertFalse(active.visible)
            }
        }
        let ordinary = try load(only: system("system.text"))
        XCTAssertThrowsError(try ordinary.applying(to: Board(first: []), approved: [0], edits: [0: .media(.mute)]))
    }

    // AC-056, AC-037. Missing middle target blocks both shortcuts, including after reload.
    func testRoutinePreservesUnresolvedStepsThenCreatesIndependentApprovedLists() throws {
        let shortcut = system("system.hotkey", ["press": ["key": "F18"]])
        let missing = system("system.open", ["path": "/private-unverified"])
        let key = routine([shortcut, missing, shortcut])
        let profile = try files([first], [first: ["0,0": key, "1,0": key]])
        let value = try load(profile)
        let original = try XCTUnwrap(value.rows.first?.draft)
        XCTAssertEqual(try load(profile).rows.first?.draft, original)
        guard case .multi(var steps) = original else { return XCTFail() }
        XCTAssertEqual(steps.map(\.kind), [.shortcut, .open, .shortcut])
        XCTAssertTrue(steps.allSatisfy { $0.command == nil })
        XCTAssertEqual(value.rows[0].reasons.map(\.stepIndex), [0, 1, 2])
        XCTAssertTrue(value.rows[0].reasons.contains { $0.message.contains("2단계") })
        let chord = try XCTUnwrap(steps[0].suggestedChord)
        XCTAssertEqual(chord.label, "F18")
        let base = Board(first: [])
        let inactive = try reloaded(value.applying(to: base, approved: []))
        XCTAssertTrue(inactive.multis.isEmpty)
        XCTAssertEqual(inactive.slots(inactive.pages[1])[0]?.importDraft, original)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(inactive), as: UTF8.self).contains("private-unverified"))
        steps[0].command = .local(.shortcut(ShortcutBinding(chord: chord)), wait: false)
        steps[2].command = steps[0].command
        XCTAssertThrowsError(try value.applying(to: base, approved: [0], edits: [0: .multi(steps)]))
        steps[1].command = .local(.url("https://example.com"), wait: false)
        XCTAssertThrowsError(try value.applying(to: base, approved: [0], edits: [0: .multi(steps.reversed())]))
        let edits: [Int: ImportDraft] = [0: .multi(steps), 1: .multi(steps)]
        let pending = try reloaded(value.applying(to: base, approved: [], edits: edits))
        XCTAssertTrue(pending.multis.isEmpty)
        let plan = try BoardRestore.plan(current: base, backup: pending, pages: nil, trusted: false)
        let restored = try XCTUnwrap(plan.board.slots(plan.board.pages[1])[0])
        guard case .multi(let cleaned) = restored.importDraft else { return XCTFail("Lost step structure") }
        XCTAssertEqual(cleaned.map(\.kind), steps.map(\.kind))
        XCTAssertTrue(cleaned.allSatisfy { $0.command == nil && $0.suggestedChord == nil })
        XCTAssertEqual(restored.importIssue, .unsupported)
        XCTAssertTrue(plan.warnings.contains { $0.contains("초안") })
        var unsafe = steps
        unsafe[1].command = .local(.url("https://example.com/private"), wait: false)
        XCTAssertFalse(ImportDraft.multi(unsafe).isValid)
        XCTAssertEqual(pending.slots(pending.pages[1])[0]?.importIssue, .unapproved)
        let board = try reloaded(value.applying(to: base, approved: [0, 1], edits: edits))
        XCTAssertEqual(board.multis.count, 2)
        XCTAssertNotEqual(board.multis[0].id, board.multis[1].id)
        XCTAssertTrue(Set(board.multis[0].steps.map(\.id)).isDisjoint(with: board.multis[1].steps.map(\.id)))
        for (index, list) in board.multis.enumerated() {
            XCTAssertEqual(list.steps.map(\.command), steps.compactMap(\.command))
            XCTAssertEqual(board.slots(board.pages[1])[index]?.action, .multi(list.id))
        }
        let appended = try value.applying(to: board, approved: [0], edits: edits)
        XCTAssertEqual(appended.multis.count, 3)
        XCTAssertTrue(appended.multis.starts(with: board.multis))
    }

    // AC-056. Only exact tenths and single groups of 2...10 steps are representable.
    func testRoutineLimitsAndUnrecognizedActionsNeverDropSteps() throws {
        func delay(_ ms: Any) -> [String: Any] { system("multiactions.delay", ["delay": ms]) }
        for last in [9_900, 10_000] {
            let sequence = Array(repeating: delay(10_000), count: 5) + [delay(last)]
            let value = try load(only: routine(sequence))
            XCTAssertEqual(value.rows[0].canApprove, last < 10_000)
            if last == 10_000 {
                XCTAssertThrowsError(try entry(value, approved: true))
                XCTAssertNotNil(try entry(value, approved: false).importDraft)
            }
        }
        for count in [1, 2, 10, 11] {
            let value = try load(only: routine(Array(repeating: delay(100), count: count)))
            if (2...10).contains(count) {
                XCTAssertTrue(value.rows[0].canApprove)
                let result = try value.applying(to: Board(first: []), approved: [0])
                XCTAssertEqual(result.multis.first?.steps.map(\.command), Array(repeating: .delay(1), count: count))
            } else {
                XCTAssertNil(value.rows[0].draft)
                XCTAssertThrowsError(try entry(value, approved: true))
            }
        }
        for invalid in [delay(0), delay(150), delay(10_100), delay(true), delay("100"),
                        system("system.text", ["pastedText": "private"]), routine([delay(100), delay(200)])] {
            let value = try load(only: routine([delay(10_000), invalid]))
            guard case .multi(let steps) = value.rows[0].draft else { return XCTFail() }
            XCTAssertEqual(steps.first?.command, .delay(100))
            XCTAssertNil(steps.last?.command)
            XCTAssertThrowsError(try entry(value, approved: true))
            XCTAssertNil(try entry(value, approved: false).action)
        }
    }
}
