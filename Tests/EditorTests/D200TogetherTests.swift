import Combine
import DeckCore
import DeckGuardShared
import Foundation
import SwiftUI
import Testing
@testable import ColaDeck

/// A device that answers at once. Limits and polling never run out.
@MainActor
private final class FakeD200 {
    var refusal: DeckGuardError?
    var session = ConsoleSession.unlocked
    /// The helper's answer about its permission.
    var access: @MainActor () async -> D200Access = { .granted }
    private(set) var queries = 0
    private(set) var log: [String] = []
    private var shown: [Data] = []
    private var emit: (@Sendable (D200Transport.Event) -> Void)?
    private var notify: (@MainActor (D200Controller.Notice) -> Void)?
    private(set) var controller: D200Controller!

    static let black = String(repeating: "-", count: D200Controller.keyCount)

    static func editor() -> EditorModel {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)/board.json")
        return EditorModel(store: BoardStore(url: url, grid: .d200), clipboardSession: { .unknown },
                           load: { Board(first: [], grid: .d200) })
    }

    init() {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        controller = D200Controller(environment: environment(), diagnostics: D200Diagnostics(base: directory))
        var page: [DeviceFace?] = Array(repeating: nil, count: D200Controller.keyCount)
        page[0] = DeviceFace(tile: Tile(title: "A", symbol: "", colorIndex: 0))
        controller.configure(editor: Self.editor()) { page }
    }

    /// The titles of the page sent last, with a dash for every empty key.
    var screen: String { shown.last.map { String(decoding: $0, as: UTF8.self) } ?? "" }

    func unplug() { emit?(.closed(0xE000_02C0)) }
    func key(_ key: Int, _ down: Bool) { emit?(.key(key, down)) }
    func change(to session: ConsoleSession, _ notice: D200Controller.Notice) {
        self.session = session
        notify?(notice)
    }

    private func environment() -> D200Controller.Environment {
        D200Controller.Environment(
            now: { 1000 },
            session: { self.session },
            officialApp: { false },
            access: D200Monitoring(appStatus: { .unknown },
                                   guardStatus: {
                                       self.queries += 1
                                       return await self.access()
                                   },
                                   request: { Issue.record("A connection must never request permission") }),
            serviceStatus: { .enabled },
            register: {},
            unregister: { self.log.append("unregister") },
            // With two devices, the search for the only one fails.
            discover: { throw DeckGuardError.deviceAmbiguous },
            makeLease: { _ in
                D200Controller.Lease(
                    acquire: { parentID in
                        self.log.append("acquire \(parentID)")
                        if let refusal = self.refusal { throw refusal }
                    },
                    renew: {},
                    release: { self.log.append("release") })
            },
            makeLink: { consumerID, event in
                self.emit = event
                return D200Controller.Link(
                    start: {
                        self.log.append("open \(consumerID)")
                        event(.open)
                        event(.info)
                    },
                    submit: {
                        self.shown.append($0)
                        event(.ready)
                    },
                    stop: { event(.closed(0)) },
                    authorize: { _ in })
            },
            render: { faces in faces.map { Data(($0?.tile.title ?? "-").utf8) } },
            archive: { $0.reduce(Data(), +) },
            pause: { _ in try await Task.sleep(for: .seconds(3600)) },
            observe: { handler in
                self.notify = handler
                return { self.notify = nil }
            },
            find: { D200Controller.Found(parentID: $0, consumerID: $0 + 100, identity: DeckIdentity("TEST-\($0)")) })
    }
}

/// Three pages, named by key 3. On each, key 3 goes on when pressed. Key 4 does so when released, because it
/// also has a long press.
@MainActor
private final class SharedPages {
    private let board: Board
    private var follower = DeckFollower()
    private var clock: TimeInterval = 100
    private(set) var moves = 0
    private(set) var denials = 0

    init() throws {
        var board = Board(first: [])
        _ = try board.addPage()
        _ = try board.addPage()
        let folder = try board.createFolder(name: "폴더")
        for (index, page) in board.pages.enumerated() {
            var next = Entry(tile: Tile(title: "\(index + 1)", symbol: "star", colorIndex: 0))
            next.action = .nextPage
            try board.set(next, at: 3, on: page)
            next.tile = Tile(title: "L", symbol: "star", colorIndex: 0)
            next.longAction = .folder(folder)
            try board.set(next, at: 4, on: page)
        }
        self.board = board
    }

    func connect(to together: D200Together) {
        together.configure(editor: FakeD200.editor(), faces: { [self] in
            update()
            return follower.screen.entries.prefix(D200Controller.keyCount).map { $0.map { DeviceFace(tile: $0.tile) } }
        }, token: { [self] in
            update()
            return follower.token
        }, press: { [self, weak together] key, down, held in
            update()
            clock += 0.01
            guard let next = follower.input(key, down: down, held: held, board: board, now: clock) else { return }
            moves += 1
            follower.move(to: next)
            together?.refresh()
        }, onPermissionDenied: { [self] in denials += 1 })
    }

    private func update() { follower.update(.d200, board: board) }
}

@MainActor
private final class KeyLog {
    var keys: [String] = []
}

@MainActor
private final class Gate {
    var isOpen = false
}

@MainActor
@Suite(.serialized)
struct D200TogetherTests {
    private let one = FakeD200(), two = FakeD200()

    private func make(_ ids: [UInt64] = [11, 22]) -> D200Together {
        D200Together(first: one.controller, second: two.controller, find: { ids })
    }

    private func until(_ condition: () -> Bool, _ location: SourceLocation = #_sourceLocation) async {
        for _ in 0..<3000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("The condition was never met.", sourceLocation: location)
    }

    private func isReady(_ device: FakeD200) -> Bool { device.controller.connected && !device.controller.busy }
    private var isIdle: Bool { !one.controller.isActive && !two.controller.isActive }

    private func start(_ together: D200Together) async {
        together.connect()
        await until { isReady(one) && isReady(two) }
        // Lets the pair see that both are in use.
        try? await Task.sleep(for: .milliseconds(30))
    }

    @Test func settingsUseThePairTheyAreGiven() {
        let together = make()
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let settings = D200Settings(controller: one.controller, together: together,
                                    workspace: EditorWorkspace(root: root), facts: EmptyView())
        #expect(settings.together === together)
        // Showing the settings connects nothing.
        #expect(isIdle && !together.isActive && one.log.isEmpty && two.log.isEmpty)
    }

    @Test func eachDeviceHasItsOwnLease() async {
        let together = make()
        await start(together)
        #expect(one.log == ["acquire 11", "open 111"] && two.log == ["acquire 22", "open 122"])
        together.disconnect()
        await until { isIdle && !together.isActive }
        #expect(one.log.last == "release" && two.log.last == "release")
        #expect(together.canConnect)
    }

    @Test(arguments: [[], [11], [11, 11], [11, 22, 33]] as [[UInt64]])
    func anythingButTwoIsRefused(_ ids: [UInt64]) async {
        let together = make(ids)
        together.connect()
        await until { together.notice != nil }
        #expect(together.notice == SameModel.d200Missing && isIdle && !together.isActive)
        #expect(one.log.isEmpty && two.log.isEmpty)
    }

    @Test func oneRefusalReturnsBoth() async {
        two.refusal = .busy
        let together = make()
        together.connect()
        await until { isIdle && !together.isActive }
        #expect(!one.controller.connected && !two.log.contains { $0.hasPrefix("open") })
        if one.log.contains("acquire 11") { #expect(one.log.last == "release") }
    }

    // MARK: Without a profile

    @Test func losingTheProfileReturnsBothForGood() async {
        let together = make()
        await start(together)
        together.setAssigned(false)
        // Too early for a new connection, and no reason to start one.
        together.setAssigned(true)
        await until { isIdle && !together.isActive }
        await settle()
        #expect(isIdle && one.log == ["acquire 11", "open 111", "release"])
        #expect(two.log == ["acquire 22", "open 122", "release"])

        together.setAssigned(false)
        #expect(!together.canConnect)
        together.connectNormally()
        one.controller.connectNormally()
        two.controller.connectNormally()
        await settle()
        #expect(isIdle && !together.isActive && one.log.count == 3 && two.log.count == 3)
        together.setAssigned(true)
        #expect(together.canConnect)
    }

    @Test func searchDoesNotOutliveTheProfile() async {
        let together = make()
        together.connect()
        #expect(together.isActive)
        together.setAssigned(false)
        together.setAssigned(true)
        await settle()
        #expect(isIdle && !together.isActive && together.notice == nil && one.log.isEmpty && two.log.isEmpty)
    }

    // MARK: Permission before the leases

    /// Holds back the helper's answer to one device until the returned gate is opened. Like the helper, refuses
    /// to answer once there is a lease.
    private func delayAnswer(to device: FakeD200, _ answer: D200Access = .granted) -> Gate {
        let gate = Gate()
        device.access = { [one, two] in
            while !gate.isOpen { try? await Task.sleep(for: .milliseconds(1)) }
            return one.log.isEmpty && two.log.isEmpty ? answer : .unavailable
        }
        return gate
    }

    @Test(arguments: [true, false])
    func noLeaseIsTakenBeforeBothQueriesAreAnswered(_ firstIsSlow: Bool) async {
        let gate = delayAnswer(to: firstIsSlow ? one : two)
        let together = make()
        together.connect()
        await until { one.queries == 1 && two.queries == 1 }
        await settle()
        #expect(one.log.isEmpty && two.log.isEmpty)
        gate.isOpen = true
        await until { isReady(one) && isReady(two) }
        #expect(one.log == ["acquire 11", "open 111"] && two.log == ["acquire 22", "open 122"])
        together.disconnect()
        await until { isIdle && !together.isActive }
    }

    @Test(arguments: [D200Access.denied, .unknown, .unavailable])
    func oneFailedQueryTakesNoLeaseAtAll(_ answer: D200Access) async {
        let gate = delayAnswer(to: two, answer)
        let together = make()
        together.connect()
        await until { one.queries == 1 && two.queries == 1 }
        await settle()
        gate.isOpen = true
        await until { isIdle && !together.isActive }
        #expect(one.log.isEmpty && two.log.isEmpty)
        let end: D200Controller.End = answer == .unavailable ? .monitoringUnavailable : .monitoringRequired
        #expect(together.notice?.hasSuffix(end.text) == true)
    }

    @Test func disconnectingEndsTheWaitForTheOtherQuery() async {
        let gate = delayAnswer(to: two)
        let together = make()
        together.connect()
        await until { one.queries == 1 && two.queries == 1 }
        await settle()
        together.disconnect()
        // Does not depend on the answer to the other one.
        await until { !one.controller.isActive }
        gate.isOpen = true
        await until { isIdle && !together.isActive }
        await settle()
        #expect(one.log.isEmpty && two.log.isEmpty)

        await start(together)
        #expect(one.log == ["acquire 11", "open 111"] && two.log == ["acquire 22", "open 122"])
        together.disconnect()
        await until { isIdle }
    }

    @Test(arguments: [true, false])
    func losingTheProfileEndsTheWaitForTheOtherQuery(_ firstIsSlow: Bool) async {
        let gate = delayAnswer(to: firstIsSlow ? one : two)
        let together = make()
        together.connectNormally()
        await until { one.queries == 1 && two.queries == 1 }
        await settle()
        together.setAssigned(false)
        // The late answer belongs to the old attempt, even if there is a profile again.
        together.setAssigned(true)
        gate.isOpen = true
        await until { isIdle && !together.isActive }
        await settle()
        #expect(isIdle && one.log.isEmpty && two.log.isEmpty && together.notice == nil)
        #expect(one.queries == 1 && two.queries == 1)
    }

    @Test func losingOneKeepsTheOther() async {
        let together = make()
        await start(together)
        one.unplug()
        await until { !one.controller.isActive }
        try? await Task.sleep(for: .milliseconds(30))
        #expect(isReady(two) && together.isActive)
        // The remaining one must not be opened a second time.
        one.controller.connect()
        #expect(!one.controller.isActive && one.log.filter { $0.hasPrefix("acquire") }.count == 1)
        together.disconnect()
        await until { isIdle }
        #expect(two.log.last == "release")
    }

    @Test func disconnectingOrRemovingTheHelperReturnsBoth() async {
        let together = make()
        await start(together)
        one.controller.removeHelper()
        await until { one.log.contains("unregister") }
        #expect(isIdle && two.log.last == "release")
        await until { !one.controller.busy }
        await start(together)
        one.controller.disconnect()
        await until { isIdle }
        await start(together)
        await one.controller.shutdown()
        #expect(isIdle)
    }

    // MARK: One page on both

    private func settle() async { try? await Task.sleep(for: .milliseconds(40)) }

    private func startShared() async throws -> (D200Together, SharedPages) {
        let together = make(), pages = try SharedPages()
        pages.connect(to: together)
        await start(together)
        await until { shows("1") }
        await settle()
        return (together, pages)
    }

    private func shows(_ page: String) -> Bool { one.screen.contains(page) && two.screen.contains(page) }

    @Test func eitherDeviceMovesBoth() async throws {
        let (together, pages) = try await startShared()
        two.key(3, true)
        await until { shows("2") }
        two.key(3, false)
        await settle()
        one.key(3, true)
        await until { shows("3") }
        one.key(3, false)
        await settle()
        #expect(pages.moves == 2)
        together.disconnect()
        await until { isIdle }
    }

    @Test func simultaneousPressesMoveOnce() async throws {
        let (together, pages) = try await startShared()
        one.key(3, true)
        two.key(3, true)
        await until { shows("2") }
        await settle()
        #expect(pages.moves == 1)
        one.key(3, false)
        await settle()
        // Its press began while the other device was in use, so it counts only after a release.
        two.key(3, false)
        await settle()
        #expect(pages.moves == 1)
        two.key(3, true)
        await until { shows("3") }
        #expect(pages.moves == 2)
        together.disconnect()
        await until { isIdle }
    }

    @Test func releaseNeverDecidesAPressOfTheOtherDevice() async throws {
        let (together, pages) = try await startShared()
        one.key(4, true)
        two.key(4, true)
        two.key(4, false)
        await settle()
        #expect(pages.moves == 0 && shows("1"))
        two.key(4, true)
        one.key(4, false)
        await until { shows("2") }
        await settle()
        two.key(4, false)
        await settle()
        #expect(pages.moves == 1 && shows("2"))
        together.disconnect()
        await until { isIdle }
    }

    @Test func remainingDeviceGoesOnAndIsShownByTheFirstController() async throws {
        let (together, pages) = try await startShared()
        // Its release will never come, and must not keep the input.
        one.key(4, true)
        await settle()
        one.unplug()
        await until { !one.controller.isActive }
        await settle()
        #expect(!one.controller.isOwnConnected && one.controller.connected && together.isConnected)
        #expect(one.controller.status.hasPrefix(D200Controller.End.unplugged.text))
        #expect(one.controller.status.contains("계속 사용 중"))
        #expect(D200Link(one.controller).command == .disconnect)

        two.key(3, true)
        await until { two.screen.contains("2") }
        #expect(pages.moves == 1 && one.screen.contains("1"))

        // The settings return the second one through the first controller.
        one.controller.disconnect()
        await until { isIdle }
        #expect(two.log.last == "release" && !one.controller.connected && !together.isConnected)
        #expect(!one.controller.status.contains("계속 사용 중"))
        #expect(D200Link(one.controller).command == .connect)
    }

    @Test func changesOfTheSecondDeviceReachViewsOfTheFirst() async {
        let together = make()
        await start(together)
        one.unplug()
        await until { !one.controller.isActive }
        await settle()
        var changes = 0
        let observation = one.controller.objectWillChange.sink { changes += 1 }
        two.unplug()
        await until { isIdle }
        #expect(changes > 0 && !one.controller.connected)
        observation.cancel()
    }

    @Test func lockBlanksBothAndDropsHeldKeys() async throws {
        let (together, pages) = try await startShared()
        var hidden = 0
        together.onHidden = { hidden += 1 }
        one.key(4, true)
        await settle()
        one.change(to: .locked, .locked)
        // The other one has not noticed the lock yet.
        #expect(hidden == 0)
        two.change(to: .locked, .locked)
        #expect(hidden == 1)
        await until { one.screen == FakeD200.black && two.screen == FakeD200.black }
        one.key(4, false)
        two.key(3, true)
        two.key(3, false)
        await settle()
        #expect(pages.moves == 0 && together.isConnected)

        one.change(to: .unlocked, .unlocked)
        two.change(to: .unlocked, .unlocked)
        await until { shows("1") }
        await settle()
        two.key(3, true)
        await until { shows("2") }
        #expect(pages.moves == 1)
        together.disconnect()
        await until { isIdle }
    }

    @Test func sleepReturnsBothLeases() async throws {
        let (together, _) = try await startShared()
        one.change(to: .unlocked, .sleeping)
        two.change(to: .unlocked, .sleeping)
        await until { isIdle && !together.isActive }
        #expect(one.log.last == "release" && two.log.last == "release" && !together.isConnected)
    }

    @Test func denialOfTheSecondDeviceIsExplained() async throws {
        two.refusal = .notPermitted
        let together = make(), pages = try SharedPages()
        pages.connect(to: together)
        together.connect()
        await until { isIdle && !together.isActive }
        #expect(pages.denials == 1)
    }

    @Test func normalUseReportsOverlappingPressesOfBoth() async throws {
        let together = make(), pages = try SharedPages()
        pages.connect(to: together)
        let log = KeyLog()
        for (name, device) in [("one", one), ("two", two)] {
            device.controller.onNormalInput = { key, down, _, _ in log.keys.append("\(name) \(key) \(down)") }
        }
        together.connectNormally()
        await until { isReady(one) && isReady(two) }
        await settle()
        #expect(one.controller.normalMode && two.controller.normalMode)
        one.key(4, true)
        await until { log.keys.count == 1 }
        two.key(4, true)
        await until { log.keys.count == 2 }
        one.key(4, false)
        await until { log.keys.count == 3 }
        two.key(4, false)
        await until { log.keys.count == 4 }
        #expect(log.keys == ["one 4 true", "two 4 true", "one 4 false", "two 4 false"])
        #expect(pages.moves == 0)
        together.disconnect()
        await until { isIdle }
        #expect(!one.controller.normalMode && !two.controller.normalMode)
    }

    @Test func onlyOneDeviceOwnsTheInput() {
        var owner = D200InputOwner()
        let first = owner.claim(0, held: [1])
        let overlapping = owner.claim(1, held: [2])
        let release = owner.claim(0, held: [])
        // Still the press that began during the other one, even with another key.
        let extended = owner.claim(1, held: [2, 3])
        let late = owner.claim(1, held: [])
        #expect(first && !overlapping && release && !extended && !late)
        let fresh = owner.claim(1, held: [2])
        let refused = owner.claim(0, held: [1])
        #expect(fresh && !refused)
    }
}
