import Foundation
import Testing
@testable import DeckCore

// AC-087. Values only: no file, app or device is looked up.
struct SharedLayoutPackageTests {
    private static let sender = "/Users/sender"
    private static let reader = "/Users/reader"
    private static let deviceID = String(repeating: "a", count: 64)

    private struct Fixture {
        let server = UUID()
        let music = AppTarget(path: "/Users/sender/Applications/Music.app", bundleID: "com.example.Music",
                              identity: "sender-identity")
        let web = AppTarget(path: "/Applications/Web.app", bundleID: "com.apple.Safari.WebApp." + UUID().uuidString,
                            identity: "web2:sender-identity", isWebApp: true)
        let icon: AppIcon
        let copy = ShortcutChord(keyCode: 8, modifiers: .command)
        let list: MultiAction
        var board = Board(first: [])
        var page: UUID { board.pages[0] }

        init() throws {
            var pixels = Data(repeating: 90, count: 80 * 70 * 4)
            pixels[0] = 3
            icon = try #require(AppIcon(width: 80, height: 70, rgba: pixels))
            let open = MultiStep(command: .local(.openApp(music), wait: true))
            list = MultiAction(name: "작업 시작", steps: [
                open, MultiStep(command: .shortcut(copy, openedBy: open.id)),
                MultiStep(command: .delay(5), continueOnFailure: true),
                MultiStep(command: .ha(server, "light.desk", .on)),
                MultiStep(command: .local(.url("https://example.com/docs?page=2"), wait: false))
            ])
            try board.saveMulti(list)
            func key(_ title: String, _ tap: KeyAction?, _ hold: KeyAction? = nil) -> Entry {
                var entry = Entry(tile: Tile(title: title, symbol: "star", colorIndex: 2), visible: true)
                entry.action = tap
                entry.longAction = hold
                return entry
            }
            var app = key("음악", .local(.openApp(music)), .local(.quit(web)))
            app.tile.appIcon = icon
            app.appBackground = AppBackground(target: music, running: 0x123456, stopped: 0x654321, showLocked: true)
            app.cancelOverride = false
            try board.set(app, at: 0, on: page)
            var usage = key("사용량", .quota(QuotaBinding(.codex, allowLocked: true)), .multi(list.id))
            usage.tile.appIcon = icon
            usage.serviceDisplay = .codex
            usage.serviceLocked = true
            try board.set(usage, at: 1, on: page)
            var mouse = key("마우스", .local(.shortcut(ShortcutBinding(
                chord: copy, target: .application(bundleID: "com.example.Editor", path: "/Applications/Editor.app")))),
                .local(.media(.playPause)))
            mouse.serviceDisplay = .fixed
            mouse.battery = BatteryRule(target: BatteryTarget(kind: .mouse, id: SharedLayoutPackageTests.deviceID),
                                        icon: true, background: BatteryPalette(normal: 1, low: 2, critical: 3),
                                        showLocked: true)
            try board.set(mouse, at: 2, on: page)
            try board.set(key("문서", .local(.file("/Users/sender/Documents/plan.pdf")),
                              .local(.folder("/Users/other/Shared"))), at: 3, on: page)
            var light = key("조명", .ha(HABinding(serverID: server, entityID: "light.desk", controlLocked: true)))
            light.homeStatusLocked = true
            light.display = KeyDisplay(kind: .sensor, serverID: server, entityID: "sensor.power", showLocked: true)
            try board.set(light, at: 4, on: page)
            var draft = key("초안", nil)
            draft.importIssue = .unsupported
            draft.importDraft = .multi([
                ImportDraftStep(id: UUID(), kind: .open, command: .local(.openApp(music), wait: true)),
                ImportDraftStep(id: UUID(), kind: .shortcut, command: nil, suggestedChord: copy)
            ])
            try board.set(draft, at: 5, on: page)
            board.timing = LongPressSettings(recognition: 45, cancellation: 150, cancellationEnabled: false)
            try board.setPageLocked(page, enabled: true)
        }

        func encode(settings: SharedLayoutSettings? = nil) throws -> Data {
            try SharedLayoutPackage.encode(board, address: "https://ha.test", server: server, symbols: ["star"],
                                           settings: settings, home: SharedLayoutPackageTests.sender)
        }
    }

    @Test func keepsEveryDefinitionWithFreshIdentifiersAndNoGrants() throws {
        let fixture = try Fixture()
        let settings = SharedLayoutSettings(brightness: .init(enabled: true, normal: 60, locked: 5), feedback: .strong)
        let data = try fixture.encode(settings: settings)
        let text = String(decoding: data, as: UTF8.self)
        for secret in ["sender", "other", fixture.server.uuidString, Self.deviceID, fixture.list.id.uuidString,
                       fixture.web.bundleID] {
            #expect(!text.contains(secret), "\(secret)")
        }

        let package = try SharedLayoutPackage.decode(data, home: Self.reader)
        let board = package.layout.board
        let slots = board.slots(board.pages[0])
        #expect(package.settings == settings && !package.isLegacy)
        #expect(package.icons == [fixture.icon])
        #expect(board.timing == fixture.board.timing)

        guard case .local(.openApp(let music))? = slots[0]?.action,
              case .local(.quit(let web))? = slots[0]?.longAction else {
            Issue.record("Lost app actions")
            return
        }
        #expect(music.path == "/Users/reader/Applications/Music.app" && music.bundleID == "com.example.Music")
        #expect(music.identity != fixture.music.identity)
        #expect(web.isWebApp && web.bundleID != fixture.web.bundleID)
        #expect(slots[0]?.appBackground == AppBackground(target: music, running: 0x123456, stopped: 0x654321))
        #expect(slots[0]?.tile.appIcon?.rgba == fixture.icon.rgba && slots[1]?.tile.appIcon == fixture.icon)
        #expect(slots[0]?.cancelOverride == false)
        #expect(slots[1]?.action == .quota(QuotaBinding(.codex)) && slots[1]?.serviceDisplay == .codex)
        #expect(slots[2]?.action == fixture.board.slots(fixture.page)[2]?.action)
        #expect(slots[2]?.longAction == .local(.media(.playPause)))
        #expect(slots[2]?.battery?.target?.kind == .mouse && slots[2]?.battery?.target?.id != Self.deviceID)
        #expect(slots[2]?.battery?.background == BatteryPalette(normal: 1, low: 2, critical: 3))
        #expect(slots[3]?.action == .local(.file("/Users/reader/Documents/plan.pdf")))
        #expect(slots[3]?.longAction == .local(.folder("/Users/reader/Shared")))
        #expect(slots[4]?.ha?.serverID == package.layout.addressServer)
        #expect(slots[4]?.ha?.serverID != fixture.server && slots[4]?.display?.entityID == "sensor.power")
        guard case .multi(let steps)? = slots[5]?.importDraft else {
            Issue.record("Lost draft")
            return
        }
        #expect(slots[5]?.importIssue == .unsupported)
        #expect(steps.map(\.kind) == [.open, .shortcut] && steps[1].suggestedChord == fixture.copy)

        let list = try #require(board.multis.first)
        #expect(slots[1]?.longAction == .multi(list.id) && list.id != fixture.list.id)
        #expect(list.steps.count == 5 && list.requiresTargetPreflight == true)
        #expect(list.steps[1].command == .shortcut(fixture.copy, openedBy: list.steps[0].id))
        #expect(list.steps.map(\.continueOnFailure) == [false, false, true, false, false])

        #expect(board.lockedPages.isEmpty && board.activeLockedStart == nil)
        for entry in slots.compactMap({ $0 }) { #expect(!entry.hasLockGrant && !entry.visible) }
        #expect(package.lockDefinitions.contains { $0.contains("5번") && $0.contains("짧게 실행") })
        #expect(package.warnings.contains { $0.contains("마우스") })
        let shown = package.layout.disclosure.joined(separator: "\n")
        for part in ["Music.app", "plan.pdf", "https://example.com/docs?page=2", "⌘C", "Codex", "80×70", "#123456"] {
            #expect(shown.contains(part), "\(part)")
        }
        // Every read makes new identifiers.
        let again = try SharedLayoutPackage.decode(data, home: Self.reader)
        #expect(again.layout.addressServer != package.layout.addressServer)
    }

    @Test func appendingLeavesExistingPagesAloneAndGrantsNothing() throws {
        let fixture = try Fixture()
        let package = try SharedLayoutPackage.decode(fixture.encode(), home: Self.reader)
        let shared = package.layout.board, mine = UUID()
        let server = try #require(package.layout.addressServer)
        let current = fixture.board
        let plan = try BoardRestore.plan(current: current, backup: shared, pages: Set(shared.pages), trusted: false,
                                         allowPersonalActions: true, homeMapping: [server: mine])
        #expect(plan.board.slots(current.pages[0]) == current.slots(current.pages[0]))
        #expect(plan.board.lockedPages == current.lockedPages && plan.board.timing == current.timing)
        let added = plan.board.slots(plan.board.pages[1])
        #expect(added[4]?.ha?.serverID == mine && added[4]?.display?.serverID == mine)
        #expect(added[2]?.battery != nil && added[5]?.importDraft != nil && added[0]?.tile.appIcon == fixture.icon)
        #expect(added.allSatisfy { $0?.hasLockGrant != true })
    }

    @Test func batteryPaletteSurvivesAndAccountIsHidden() throws {
        var board = Board(first: [])
        var key = Entry(tile: Tile(title: "a@b.com", symbol: "star", colorIndex: 0))
        let palette = BatteryPalette(normal: 1, low: 2, critical: 3)
        key.serviceDisplay = .fixed
        let device = BatteryTarget(kind: .keyboard, id: Self.deviceID)
        key.battery = BatteryRule(target: device, icon: true, background: palette)
        try board.set(key, at: 0, on: board.pages[0])
        let data = try SharedLayoutPackage.encode(board, address: nil, server: nil, symbols: ["star"])
        #expect(!String(decoding: data, as: UTF8.self).contains("a@b.com"))
        let result = try SharedLayoutPackage.decode(data).layout.board
        #expect(result.slots(result.pages[0])[0]?.battery?.background == palette)
    }

    @Test func secretsInAddressesAreCutAndReported() throws {
        var board = Board(first: [])
        var key = Entry(tile: Tile(title: "웹", symbol: "star", colorIndex: 0))
        key.action = .local(.url("https://example.com/a?access_token=hunter2"))
        try board.set(key, at: 0, on: board.pages[0])
        let data = try SharedLayoutPackage.encode(board, address: nil, server: nil, symbols: ["star"])
        #expect(!String(decoding: data, as: UTF8.self).contains("hunter2"))
        let package = try SharedLayoutPackage.decode(data)
        #expect(package.layout.board.slots(package.layout.board.pages[0])[0]?.action == .local(.url("https://example.com/")))
        #expect(package.warnings.contains { $0.contains("1번") && $0.contains("웹 주소") })
    }

    @Test(arguments: [
        ("https://example.com/watch?v=dQw4w9WgXcQ", true),
        ("https://example.com/@name/posts/2024", true),
        ("https://example.com/authors/alice", true),
        ("https://example.com/oauth/hunter2", false),
        ("https://example.com/#/oauth2/authorize/hunter2", false),
        ("https://example.com/?params=access_token%3Dhunter2", false),
        ("https://example.com/#/reset-password/hunter2", false),
        ("https://example.com/?next=%2Fverify-email%2Fhunter2", false),
        ("https://example.com/#/reset/hunter2", false),
        ("https://example.com/?next=https%3A%2F%2Fb.test%2Fwebhooks%2Fhunter2", false),
        ("https://example.com/?accountId=alice", false),
        ("https://example.com/login?authCode=123456", false),
        ("https://example.com/?next=https%3A%2F%2Fuser%3Apin%40localhost%2F", false),
        ("https://example.com/a?token=x", false),
        ("https://example.com/a#id_token=x", false),
        ("https://example.com/a?next=https%3A%2F%2Fb.test%2F%3Fapi_key%3Dx", false),
        ("https://example.com/a?next=%2568ttps%253A%252F%252Fb.test%253Fsecret%253Dx", false),
        ("https://example.com/api/webhook/abc", false),
        ("https://example.com/share/3f2504e0-4f89-41d3-9a0c-0305e82c3301", false),
        ("https://example.com/d/1a2b3c4d5e6f7g8h9i0jKLMN", false),
        ("https://example.com/?u=me@example.com", false),
        ("https://user:pass@example.com/", false)
    ])
    func classifiesAddresses(address: String, isSafe: Bool) {
        #expect(SharedLayoutPrivacy.isSafe(address: address) == isSafe)
        #expect(SharedLayoutPrivacy.isSafe(address: SharedLayoutPrivacy.origin(of: address)))
    }

    @Test(arguments: [
        ("/Users/sender/a.txt", "~/a.txt"), ("/Users/sender", "~"), ("/Users/Else/a", "~/a"),
        ("/System/Volumes/Data/Users/x/a", "~/a"), ("/Volumes/Disk/Users/x/a", "~/a"),
        ("/Users/Shared/a", "/Users/Shared/a"), ("/Applications/A.app", "/Applications/A.app"),
        ("/Users/sender/Library/CloudStorage/GoogleDrive-me@x.test/a", "~/Library/CloudStorage/GoogleDrive-account/a")
    ])
    func hidesHomeFolders(path: String, expected: String) {
        let result = SharedLayoutPrivacy.path(path, home: Self.sender)
        #expect(result == expected)
        #expect(SharedLayoutPrivacy.path(result, home: nil) == result)
    }

    @Test func repeatedIconBudgetCountsEverySlotBeforePreview() throws {
        var file = try JSONDecoder().decode(SharedCompleteFile.self, from: Fixture().encode())
        let icon = try #require(AppIcon(rgba: Data(repeating: 255, count: 64 * 64 * 4)))
        file.icons = [icon]
        var page = file.pages[0]
        var key = try #require(page.slots[0])
        key.icon = 0
        page.slots = Array(repeating: key, count: 15)
        file.pages = Array(repeating: page, count: 60)
        let encoded = try JSONEncoder().encode(file)
        #expect(encoded.count < SharedLayoutPackage.sizeLimit)
        do {
            _ = try JSONDecoder().decode(SharedCompleteFile.self, from: encoded)
            Issue.record("Repeated inline icons exceed the board budget")
        } catch SharedLayoutError.tooLarge {}
    }

    @Test func refusesHostileFilesAndStillReadsVersionOne() throws {
        typealias Object = [String: Any]
        let fixture = try Fixture()
        let file = try #require(JSONSerialization.jsonObject(with: fixture.encode()) as? Object)
        func refuses(_ change: (inout Object) -> Void) throws -> Bool {
            var copy = file
            change(&copy)
            let data = try JSONSerialization.data(withJSONObject: copy)
            do { _ = try SharedLayoutPackage.decode(data, home: Self.reader) } catch { return error is SharedLayoutError }
            return false
        }
        #expect(try !refuses { _ in })
        #expect(try refuses { $0["formatVersion"] = 3 })
        #expect(try refuses { $0["icons"] = [Any]() })
        #expect(try refuses { $0["icons"] = ($0["icons"] as? [Any] ?? []) + ($0["icons"] as? [Any] ?? []) })
        #expect(try refuses { $0["pages"] = [["slots": Array(repeating: NSNull(), count: 100_000)]] })
        #expect(try refuses { $0["apps"] = [["path": "/Users/someone/A.app", "bundleID": "a.b"]] })
        #expect(try refuses { $0["start"] = 9 })
        #expect(try refuses { $0["lockedStart"] = -1 })
        #expect(try refuses { $0["settings"] = ["brightness": ["enabled": true, "normal": 900, "locked": 1] as Object] })

        let old = try SharedLayout.encode(fixture.board, address: nil, server: nil, symbols: ["star"])
        let package = try SharedLayoutPackage.decode(old)
        #expect(package.isLegacy && package.settings == nil && !package.warnings.isEmpty)
        #expect(package.layout.board.pages.count == 1)
    }
}
