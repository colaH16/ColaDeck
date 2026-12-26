import Foundation
import Testing
@testable import DeckCore

private let commandK = ShortcutChord(keyCode: 40, modifiers: .command)
private let secretApp = ShortcutTarget.application(bundleID: "com.example.secret", path: "/Missing-ColaDeck/Secret.app")

struct ShortcutBindingTests {
    @Test func targetsTheCurrentAppByDefault() {
        #expect(ShortcutBinding(chord: commandK).target == .current)
    }

    @Test func acceptsEverySupportedKeyWithAndWithoutModifiers() {
        for code in ShortcutChord.keys {
            for bits in UInt8(0)..<16 {
                let chord = ShortcutChord(keyCode: code, modifiers: ShortcutModifiers(rawValue: bits))
                #expect(ShortcutBinding(chord: chord).isValid, "key \(code), bits \(bits)")
                #expect(LocalAction.shortcut(ShortcutBinding(chord: chord, target: secretApp)).isValid)
            }
        }
    }

    /// Command, Shift, Fn and unassigned codes, then an unknown modifier bit.
    @Test(arguments: [(55, 0), (56, 8), (63, 0), (52, 1), (500, 0), (.max, 0), (40, 16), (40, 255)] as [(UInt16, UInt8)])
    func rejectsUnsupportedChords(_ code: UInt16, _ bits: UInt8) {
        let chord = ShortcutChord(keyCode: code, modifiers: ShortcutModifiers(rawValue: bits))
        for target in [ShortcutTarget.current, secretApp] {
            #expect(!ShortcutBinding(chord: chord, target: target).isValid)
            #expect(!LocalAction.shortcut(ShortcutBinding(chord: chord, target: target)).isValid)
        }
    }

    @Test(arguments: ["com.apple.Safari", "com.example.my-app_2", "Demo", "7.zip"])
    func acceptsBundleIDs(_ id: String) {
        let target = ShortcutTarget.application(bundleID: id, path: "/Applications/Demo.app")
        #expect(ShortcutBinding(chord: commandK, target: target).isValid)
    }

    @Test(arguments: ["", " ", ".", ".com", "com.", "com..demo", "com.example app", "com.example/app", "com.example.*",
                      "com.예시.app", "com.example.demo\n", "com.example\0.demo", "com.example.\u{202E}demo"])
    func rejectsBundleIDs(_ id: String) {
        let target = ShortcutTarget.application(bundleID: id, path: "/Applications/Demo.app")
        #expect(!ShortcutBinding(chord: commandK, target: target).isValid)
    }

    @Test func limitsBundleIDLength() {
        for (count, valid) in [(255, true), (256, false)] {
            let id = String(repeating: "a", count: count)
            let target = ShortcutTarget.application(bundleID: id, path: "/Applications/Demo.app")
            #expect(ShortcutBinding(chord: commandK, target: target).isValid == valid)
        }
    }

    @Test(arguments: ["", "Demo.app", "~/Demo.app", "file:///Applications/Demo.app", "/Applications/Demo", "/bin/sh",
                      "/Applications/../Demo.app", "/Applications//Demo.app", "/Applications/De\nmo.app",
                      "/Applications/De\0mo.app"])
    func rejectsAppPaths(_ path: String) {
        let target = ShortcutTarget.application(bundleID: "com.example.demo", path: path)
        #expect(!ShortcutBinding(chord: commandK, target: target).isValid)
    }

    /// These shapes are stored in board files.
    @Test func encodingIsStable() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let expected: [(ShortcutTarget, String)] = [
            (.current, #"{"current":{}}"#),
            (secretApp, #"{"application":{"bundleID":"com.example.secret","path":"/Missing-ColaDeck/Secret.app"}}"#)
        ]
        for (target, stored) in expected {
            let action = LocalAction.shortcut(ShortcutBinding(chord: commandK, target: target))
            let json = #"{"shortcut":{"_0":{"chord":{"keyCode":40,"modifiers":1},"target":\#(stored)}}}"#
            let data = try encoder.encode(action)
            #expect(String(decoding: data, as: UTF8.self) == json)
            #expect(try JSONDecoder().decode(LocalAction.self, from: Data(json.utf8)) == action)
        }
    }
}

/// Shortcuts in v6 boards. The app does not exist: only its syntax is checked.
final class ShortcutBoardTests {
    private let folder = FileManager.default.temporaryDirectory
        .appending(path: "ShortcutBoardTests-\(UUID().uuidString)")
    private var url: URL { folder.appending(path: "board.json") }
    private var store: BoardStore { BoardStore(url: url) }

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Written before shortcuts existed. Keep it literal.
    private static let olderV5 = #"""
    {"version":5,"board":{
    "pages":["00000000-0000-0000-0000-000000000000"],
    "normalStart":"00000000-0000-0000-0000-000000000000",
    "lockedStart":"00000000-0000-0000-0000-000000000000",
    "usesCommonTiming":true,
    "panels":[
    {"id":"00000000-0000-0000-0000-000000000000","slots":[
    {"tile":{"title":"앱","symbol":"star","colorIndex":0},"kind":"regular","visible":false,"suppressDefaultLong":false,
    "action":{"local":{"_0":{"app":{"_0":"/Missing-ColaDeck/Demo.app"}}}},
    "longAction":{"local":{"_0":{"media":{"_0":"mute"}}}}},
    {"tile":{"title":"웹","symbol":"star","colorIndex":1},"kind":"regular","visible":true,"suppressDefaultLong":false,
    "action":{"local":{"_0":{"url":{"_0":"https://example.com/"}}}}},
    null,null,null,null,null,null,null,null,null,null,null,null,null]}]}}
    """#

    private func entry(_ action: KeyAction?, long: KeyAction? = nil) -> Entry {
        var entry = Entry(tile: Tile(title: "키", symbol: "star", colorIndex: 0))
        entry.action = action
        entry.longAction = long
        return entry
    }

    private func shortcut(_ target: ShortcutTarget, _ chord: ShortcutChord = commandK) -> KeyAction {
        .local(.shortcut(ShortcutBinding(chord: chord, target: target)))
    }

    private func board(_ entry: Entry) throws -> Board {
        var board = Board(first: [])
        try board.set(entry, at: 0, on: board.normalStart)
        return board
    }

    /// The file must be refused, kept as it is, and described without its contents.
    private func refusal(of data: Data, _ name: String) throws -> BoardMigrationFailure? {
        try data.write(to: url)
        var failure: BoardMigrationFailure?
        do {
            _ = try store.load()
        } catch {
            failure = error as? BoardMigrationFailure
            let text = String(reflecting: error).lowercased()
            #expect(!text.contains("secret") && !text.contains("missing-coladeck"), "\(name)")
        }
        #expect(throws: (any Error).self, "\(name)") { try self.store.save(Board(first: [])) }
        #expect(try Data(contentsOf: url) == data, "\(name)")
        return failure
    }

    @Test func survivesSaveAndReloadInBothSlots() throws {
        let plain = ShortcutChord(keyCode: 0, modifiers: [])
        let function = ShortcutChord(keyCode: 90, modifiers: [.command, .option, .control, .shift])
        for target in [ShortcutTarget.current, secretApp] {
            for entry in [entry(shortcut(target)), entry(nil, long: shortcut(target)),
                          entry(shortcut(target, plain), long: shortcut(target, function)),
                          entry(.obs(.launch), long: shortcut(target)), entry(shortcut(target), long: .nextPage)] {
                let saved = try board(entry)
                try store.save(saved)
                let data = try Data(contentsOf: url)
                let loaded = try store.load()
                #expect(loaded == saved)
                #expect(loaded.slots(loaded.normalStart)[0] == entry)
                #expect(try Data(contentsOf: url) == data, "Loading must not rewrite the file")
                #expect(try StoredBoard(board: data).version == StoredBoard.currentVersion)
            }
        }
    }

    @Test func olderV5FileMigratesOnceAndAcceptsAShortcut() throws {
        let data = Data(Self.olderV5.utf8)
        try data.write(to: url)
        let loaded = try store.load()
        let upgraded = try Data(contentsOf: url)
        #expect(upgraded != data)
        #expect(try store.load() == loaded)
        #expect(try Data(contentsOf: url) == upgraded)
        let page = loaded.normalStart
        let slots = loaded.slots(page)
        #expect(slots[0]?.action == .local(.app("/Missing-ColaDeck/Demo.app")))
        #expect(slots[0]?.longAction == .local(.media(.mute)))
        #expect(slots[1]?.action == .local(.url("https://example.com/")))

        var edited = loaded
        let added = entry(shortcut(.current), long: shortcut(secretApp))
        try edited.set(added, at: 5, on: page)
        try store.save(edited, replacing: loaded)
        var expected = slots
        expected[5] = added
        #expect(try store.load().slots(page) == expected)
        #expect(try StoredBoard(board: Data(contentsOf: url)).version == StoredBoard.currentVersion)
    }

    @Test func invalidShortcutsLeaveTheBoardUnchanged() throws {
        var board = try board(entry(shortcut(secretApp)))
        let before = board
        let page = board.normalStart
        let invalid = [
            shortcut(.current, ShortcutChord(keyCode: 55, modifiers: .command)),
            shortcut(.current, ShortcutChord(keyCode: 40, modifiers: ShortcutModifiers(rawValue: 16))),
            shortcut(.application(bundleID: "", path: "/Missing-ColaDeck/Secret.app")),
            shortcut(.application(bundleID: "com.example.secret", path: "Secret.app"))
        ]
        for action in invalid {
            for entry in [entry(action), entry(nil, long: action)] {
                #expect(throws: BoardError.invalidStructure) { try board.set(entry, at: 0, on: page) }
                #expect(board == before)
            }
        }
    }

    @Test func invalidStoredShortcutsAreRefusedWithoutRewriting() throws {
        let changes: [(old: String, new: String, code: String)] = [
            (#""keyCode":40"#, #""keyCode":55"#, "invalidContent"),
            (#""keyCode":40"#, #""keyCode":500"#, "invalidContent"),
            (#""modifiers":1"#, #""modifiers":16"#, "invalidContent"),
            ("com.example.secret", "", "invalidContent"),
            ("com.example.secret", "com..secret", "invalidContent"),
            ("Secret.app", "Secret.sh", "invalidContent"),
            ("Secret.app", "..", "invalidContent"),
            (#""keyCode":40"#, #""keyCode":"K""#, "damaged"),
            (#""chord":"#, #""keys":"#, "damaged"),
            (#""bundleID":"#, #""name":"#, "damaged"),
            (#""application":"#, #""process":"#, "damaged"),
            (#""keyCode":40"#, #""keyCode":40,"text":"Secret""#, "unknownField"),
            (#""chord":"#, #""repeat":2,"chord":"#, "unknownField"),
            (#""bundleID":"#, #""launch":true,"bundleID":"#, "unknownField")
        ]
        for entry in [entry(shortcut(secretApp)), entry(nil, long: shortcut(secretApp))] {
            let valid = String(decoding: try StoredBoard.encode(board(entry)), as: UTF8.self)
            for (old, new, code) in changes {
                try #require(valid.components(separatedBy: old).count == 2, "\(old)")
                let data = Data(valid.replacingOccurrences(of: old, with: new).utf8)
                let failure = try refusal(of: data, new)
                #expect(failure?.code == code, "\(new)")
                #expect(failure?.sourceVersion == 6, "\(new)")
                #expect(failure?.location == "panels[0].slots[0]", "\(new)")
            }
        }
    }

    @Test func unknownStoredTargetNeverFallsBackToTheCurrentApp() throws {
        let valid = String(decoding: try StoredBoard.encode(board(entry(shortcut(.current)))), as: UTF8.self)
        let target = #""target":{"current":{}}"#
        try #require(valid.components(separatedBy: target).count == 2)
        for new in [#""target":{}"#, #""target":null"#, #""target":"current""#, #""target":{"frontmost":{}}"#,
                    #""target":{"current":{"launch":true}}"#, #""target":{"current":{},"other":{}}"#, #""other":{}"#] {
            let failure = try refusal(of: Data(valid.replacingOccurrences(of: target, with: new).utf8), new)
            #expect(failure?.sourceVersion == 6, "\(new)")
        }
    }

    @Test func filesBeforeV5CannotHoldShortcuts() throws {
        let action = String(decoding: try JSONEncoder().encode(shortcut(.current)), as: UTF8.self)
        for (version, fixture) in [(3, BoardFixtures.v3), (4, BoardFixtures.v4)] {
            let text = fixture.replacingOccurrences(of: #"{"obs":{"_0":"buffer"}}"#, with: action)
            try #require(text != fixture)
            let failure = try refusal(of: Data(text.utf8), "v\(version)")
            #expect(failure?.code == "unknownField")
            #expect(failure?.sourceVersion == version)
        }
    }
}
