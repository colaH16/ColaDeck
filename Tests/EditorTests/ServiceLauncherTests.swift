import Foundation
import DeckCore
import Testing
@testable import ColaDeck

// AC-020: only injected probes, no real applications, credentials or UI.
@MainActor
struct ServiceLauncherTests {
    private func entry(_ app: DeckService) -> Entry {
        var key = Entry(tile: Tile(title: "Demo", symbol: "star.fill", colorIndex: 1), visible: true)
        if app == .obs { key.obs = .launch }
        else { key.discord = DiscordBinding(.mute, muteWhileLocked: true) }
        return key
    }

    @Test(arguments: DeckService.allCases)
    func firstPressLaunchesOnly(_ app: DeckService) async throws {
        let key = entry(app)
        var count = 0
        let test = ServiceLauncher(running: { _ in count > 0 },
            locate: { URL(fileURLWithPath: "/mock/\($0.id).app") },
            verify: { a, url in url.lastPathComponent == "\(a.id).app" },
            launch: { _ in count += 1 }, session: { .unlocked })
        #expect(test.consume(key, screen: .unlocked))
        #expect(test.consume(key, screen: .unlocked))
        for _ in 0..<100 where count == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(count == 1)
        #expect(test.consume(key, screen: .unlocked) == (app == .obs))
        #expect(count == 1)
    }

    @Test(arguments: DeckService.allCases)
    func refusedWhenLockedOrInvalid(_ app: DeckService) async throws {
        let key = entry(app)
        var notices = [String]()
        let test = ServiceLauncher(running: { _ in false },
            locate: { _ in URL(fileURLWithPath: "/fake.app") }, verify: { _, _ in false },
            launch: { _ in Issue.record("Unexpected launch") }, session: { .unlocked })
        test.notice = { notices.append($0) }
        #expect(test.consume(key, screen: .locked))
        #expect(test.consume(key, screen: .unknown))
        #expect(notices.isEmpty)
        #expect(test.consume(key, screen: .unlocked))
        for _ in 0..<100 where notices.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(notices.last?.contains("서명") == true)
    }

    // AC-020. A release belonging to the launch is not a fresh control key.
    @Test(arguments: [OBSAction.buffer, .saveReplay, .record])
    func controlsLaunchOnlyUntilRunning(_ action: OBSAction) async throws {
        var key = entry(.obs)
        key.obs = action
        var launches = 0
        let launcher = ServiceLauncher(running: { $0 == .obs && launches != 0 },
            locate: { _ in URL(fileURLWithPath: "/mock/OBS.app") },
            verify: { app, _ in app == .obs },
            launch: { _ in launches += 1 }, session: { .unlocked })
        #expect(launcher.consume(key, screen: .unlocked))
        #expect(launcher.consume(key, screen: .unlocked))
        for _ in 0..<100 where launches == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(launches == 1)
        #expect(launcher.consume(key, screen: .locked))
        #expect(launcher.consume(key, screen: .unknown))
        #expect(!launcher.consume(key, screen: .unlocked))
    }

    @Test func sameKeyCannotBeOBSAndDiscord() throws {
        var board = Board(first: [])
        let key = entry(.obs)
        let page = board.normalStart
        // Mixed actions are unrepresentable in memory. Reject a conflicting v2 file.
        let encoder = JSONEncoder()
        var fields = try #require(JSONSerialization.jsonObject(with: encoder.encode(key)) as? [String: Any])
        fields["discord"] = try JSONSerialization.jsonObject(with: encoder.encode(DiscordBinding(.talk)))
        let invalid = try JSONSerialization.data(withJSONObject: fields)
        #expect(throws: BoardError.invalidStructure) { try JSONDecoder().decode(Entry.self, from: invalid) }
        try board.set(key, at: 0, on: page)
        let saved = try JSONEncoder().encode(board)
        let restored = try JSONDecoder().decode(Board.self, from: saved).validated()
        #expect(restored.slots(page)[0]?.obs == .launch)
    }
}
