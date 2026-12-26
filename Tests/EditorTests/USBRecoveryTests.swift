import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-050. A synthetic clock, console and device. Nothing here touches USB or waits for real.

@MainActor
private final class World {
    static let serial = "TESTDECK0001"

    let start: TimeInterval = 100
    var time: TimeInterval = 100
    var session = ConsoleSession.unlocked
    var obstacle: USBRecovery.Reason?
    /// What a probe reports. Nil means that the expected device is there.
    var found: USBError? = .missing
    var onProbe: () -> Void = {}
    var onOpen: () -> Void = {}
    private(set) var probes: [TimeInterval] = []
    private(set) var opens: [TimeInterval] = []
    private(set) var stops: [USBRecovery.Reason] = []
    private var script: [(due: TimeInterval, action: () -> Void)] = []

    private(set) lazy var recovery: USBRecovery = makeRecovery()

    private func makeRecovery() -> USBRecovery {
        let recovery = USBRecovery(environment: USBRecovery.Environment(
            now: { self.time },
            date: { Date(timeIntervalSince1970: self.time) },
            console: { self.session },
            obstacle: { self.obstacle },
            probe: { _ in
                self.probes.append(self.time)
                self.onProbe()
                return self.found
            },
            pause: { seconds in
                try Task.checkCancellation()
                await Task.yield()
                self.advance(seconds)
            },
            open: { _ in
                self.opens.append(self.time)
                self.onOpen()
            }
        ))
        recovery.onStop = { self.stops.append($0) }
        return recovery
    }

    /// Runs `action` once this many seconds have passed since the start.
    func at(_ seconds: TimeInterval, _ action: @escaping () -> Void) {
        script.append((start + seconds, action))
    }

    private func advance(_ seconds: TimeInterval) {
        time += seconds
        let due = script.filter { $0.due <= time }
        script.removeAll { $0.due <= time }
        for item in due { item.action() }
    }

    func begin(_ error: USBError? = .disconnected, identified: Bool = true, didConnect: Bool = true,
               removed: Bool = true) throws -> Bool {
        let identity = try #require(DeckIdentity(Self.serial))
        return recovery.begin(after: error, identity: identified ? identity : nil, didConnect: didConnect,
                              removed: removed)
    }

    /// Lets the recovery go on until the condition holds.
    func run(until condition: () -> Bool) async throws {
        for _ in 0..<20_000 {
            if condition() { return }
            await Task.yield()
        }
        let isMet = condition()
        try #require(isMet, "The recovery never got there")
    }

    func finish() async throws {
        try await run { !self.recovery.isActive }
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct USBRecoveryTests {
    // MARK: Start

    @Test func onlyAConfirmedRemovalOfAUsedDeviceStarts() async throws {
        let world = World()
        let attempts = [
            try world.begin(nil),
            try world.begin(.disconnected, didConnect: false),
            try world.begin(.disconnected, removed: false),
            try world.begin(.output, removed: false),
            try world.begin(.close),
            try world.begin(.disconnected, identified: false),
        ]
        #expect(attempts.allSatisfy { !$0 } && !world.recovery.isActive)
        for reason in [USBRecovery.Reason.disabled, .protected, .officialApp, .quitting] {
            world.obstacle = reason
            #expect(try !world.begin())
        }
        for _ in 0..<50 { await Task.yield() }
        #expect(world.probes.isEmpty && world.opens.isEmpty && world.stops.isEmpty)

        world.obstacle = nil
        #expect(try world.begin(.output))
        #expect(try !world.begin(), "Never two at once")
        world.recovery.stop(.user)
    }

    @Test func obstaclesHaveAFixedPriority() {
        func reason(_ quitting: Bool, _ enabled: Bool, _ isProtected: Bool, _ official: Bool) -> USBRecovery.Reason? {
            USBRecovery.obstacle(quitting: quitting, enabled: enabled, isProtected: isProtected, officialApp: official)
        }
        #expect(reason(true, false, true, true) == .quitting)
        #expect(reason(false, false, true, true) == .disabled)
        #expect(reason(false, true, true, true) == .protected)
        #expect(reason(false, true, false, true) == .officialApp)
        #expect(reason(false, true, false, false) == nil)
    }

    @Test func settingIsOnUntilItIsTurnedOff() throws {
        let name = "ColaDeck.Tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(USBRecovery.isEnabled(in: defaults))
        defaults.set(false, forKey: USBRecovery.enabledKey)
        #expect(!USBRecovery.isEnabled(in: defaults))
        #expect(!defaults.bool(forKey: StartupPolicy.usbKey) && USBRecovery.enabledKey != StartupPolicy.usbKey)
    }

    // MARK: Return of the device

    @Test func stableDeviceIsOpenedOnceAndWaitsForTheKeys() async throws {
        let world = World()
        // Seen for a moment, gone again, then back for good.
        world.at(3) { world.found = nil }
        world.at(3.5) { world.found = .missing }
        world.at(6) { world.found = nil }
        #expect(try world.begin())
        #expect(world.recovery.progress == .waiting)
        try await world.run { !world.opens.isEmpty }
        #expect(world.opens[0] >= world.start + 6 + USBRecovery.stability)
        #expect(world.recovery.progress == .opening)

        // Taking long to release the keys is no failure.
        world.recovery.ready(false)
        let now = world.time
        try await world.run { world.time > now + 2 * USBRecovery.limit }
        #expect(world.recovery.progress == .settling && world.opens.count == 1 && world.stops.isEmpty)

        world.recovery.ready(true)
        #expect(!world.recovery.isActive && world.stops.isEmpty)
        let line = try #require(world.recovery.history.first)
        #expect(line.contains("재연결됨") && line.contains("시도 1회") && line.contains("원인 알 수 없음"))
    }

    @Test func missingDeviceEndsAfterTheTimeLimit() async throws {
        let world = World()
        #expect(try world.begin())
        try await world.finish()
        #expect(world.stops == [.timedOut] && world.opens.isEmpty)
        #expect(world.time == world.start + USBRecovery.limit)
    }

    @Test func openThatNeverReturnsIsGivenUp() async throws {
        let world = World()
        world.found = nil
        #expect(try world.begin())
        try await world.finish()
        #expect(world.stops == [.timedOut] && world.opens.count == 1)
    }

    @Test func missingOpensBackOffAndAreLimited() async throws {
        let world = World()
        world.found = nil
        world.onOpen = { world.recovery.ended(.missing, removed: false) }
        #expect(try world.begin())
        try await world.finish()
        #expect(world.stops == [.tooManyOpens] && world.opens.count == USBRecovery.maxOpens)
        let gaps = zip(world.opens.dropFirst(), world.opens).map { $0 - $1 }
        #expect(zip(gaps.dropFirst(), gaps).allSatisfy { $0 > $1 })
    }

    @Test func removalsWhileOpeningAreLimitedWithoutBackoff() async throws {
        let world = World()
        world.found = nil
        world.onOpen = { world.recovery.ended(.disconnected, removed: true) }
        #expect(try world.begin())
        try await world.finish()
        #expect(world.stops == [.tooManyOpens] && world.opens.count == USBRecovery.maxOpens)
        #expect(Set(zip(world.opens.dropFirst(), world.opens).map { $0 - $1 }).count == 1)
    }

    @Test func looseCableCannotStartOverForever() async throws {
        let world = World()
        world.found = nil
        world.onOpen = { world.recovery.ready(true) }
        for _ in 0..<USBRecovery.maxOpens {
            #expect(try world.begin())
            try await world.finish()
        }
        #expect(try !world.begin())
        #expect(world.opens.count == USBRecovery.maxOpens)

        // The refusal ended the series, so the next connection has new limits. So has one after stable use.
        #expect(try world.begin())
        try await world.finish()
        world.time += USBRecovery.stableUse
        for _ in 0..<USBRecovery.maxOpens {
            #expect(try world.begin())
            try await world.finish()
        }
        #expect(try !world.begin())
    }

    // MARK: Reasons to give up

    @Test(arguments: [USBError.multiple, .unidentified, .replacement, .connection, .occupied])
    func uncertainDeviceIsNeverOpened(_ error: USBError) async throws {
        let world = World()
        world.at(2) { world.found = error }
        #expect(try world.begin())
        try await world.finish()
        #expect(world.stops == [.failed(error)] && world.opens.isEmpty)
    }

    @Test(arguments: [(USBError.occupied, false), (.replacement, false), (.unidentified, true), (.multiple, false),
                      (.close, true), (.output, false), (.disconnected, false)])
    func failedOpenIsNotRepeated(_ error: USBError, removed: Bool) async throws {
        let world = World()
        world.found = nil
        world.onOpen = { world.recovery.ended(error, removed: removed) }
        #expect(try world.begin())
        try await world.finish()
        #expect(world.stops == [.failed(error)] && world.opens.count == 1)
    }

    @Test(arguments: [USBRecovery.Reason.officialApp, .protected, .disabled, .quitting])
    func obstacleDuringTheLastProbePreventsTheOpen(_ reason: USBRecovery.Reason) async throws {
        let world = World()
        world.found = nil
        world.onProbe = { if world.probes.count == 3 { world.obstacle = reason } }
        #expect(try world.begin())
        try await world.finish()
        // The obstacle going away again changes nothing.
        world.obstacle = nil
        for _ in 0..<50 { await Task.yield() }
        #expect(world.stops == [reason] && world.opens.isEmpty && world.probes.count == 3)
    }

    @Test func officialAppEndsAnOpenRecovery() async throws {
        let world = World()
        world.found = nil
        world.onOpen = {
            world.recovery.ready(false)
            world.obstacle = .officialApp
        }
        #expect(try world.begin())
        try await world.finish()
        #expect(world.stops == [.officialApp])
    }

    @Test func stopDuringAProbeOutdatesItsAnswer() async throws {
        let world = World()
        world.found = nil
        world.onProbe = { if world.probes.count == 3 { world.recovery.stop(.user) } }
        #expect(try world.begin())
        try await world.finish()
        for _ in 0..<50 { await Task.yield() }
        #expect(world.stops == [.user] && world.opens.isEmpty && world.probes.count == 3)

        // Reports of a worker that was stopped as well.
        world.recovery.ready(false)
        world.recovery.ready(true)
        world.recovery.ended(.disconnected, removed: true)
        #expect(!world.recovery.isActive && world.stops == [.user])
        #expect(world.recovery.history.first?.contains("중단") == true)
    }

    // MARK: Session

    @Test(arguments: [false, true])
    func unknownSessionAndSleepPauseEverything(sleeps: Bool) async throws {
        let world = World()
        func pause(_ value: Bool) {
            if sleeps { world.recovery.sleep(value) } else { world.session = value ? .unknown : .unlocked }
        }
        world.at(10) { pause(true) }
        world.at(500) {
            #expect(world.recovery.progress == .paused)
            pause(false)
        }
        world.at(520) { world.found = nil }
        #expect(try world.begin())
        try await world.run { !world.opens.isEmpty || !world.recovery.isActive }
        #expect(world.opens.count == 1 && world.stops.isEmpty)
        #expect(!world.probes.contains { $0 > world.start + 10 && $0 < world.start + 500 })
        world.recovery.stop(.user)
    }

    @Test func lockedSessionReconnectsAndInterruptedOpenIsRepeated() async throws {
        let world = World()
        world.session = .locked
        world.found = nil
        world.onOpen = {
            guard world.opens.count == 1 else { return }
            world.session = .unknown
            world.recovery.ended(.interrupted, removed: false)
        }
        world.at(100) { world.session = .locked }
        #expect(try world.begin())
        try await world.run { world.opens.count == 2 || !world.recovery.isActive }
        #expect(world.stops.isEmpty && world.recovery.progress == .opening)
        #expect(world.opens.last.map { $0 >= world.start + 100 } == true)
        world.recovery.stop(.user)
    }

    @Test func shortLockBreaksTheSession() {
        var watch = SessionWatch()
        #expect(!watch.isUnbroken)
        watch.begin(.unlocked)
        watch.observe(.unlocked)
        #expect(watch.isUnbroken)
        watch.observe(.locked)
        watch.observe(.unlocked)
        #expect(!watch.isUnbroken)

        // The notice of a lock may come after the worker has already seen it.
        watch.begin(.locked)
        watch.observe(.locked)
        #expect(watch.isUnbroken)
        watch.observe(.unknown)
        watch.observe(.locked)
        #expect(!watch.isUnbroken)
        watch.begin(.unknown)
        #expect(!watch.isUnbroken)
    }

    // MARK: History

    @Test func historyIsShortAndNamesNoDevice() throws {
        let world = World()
        for _ in 0..<8 {
            #expect(try world.begin())
            world.recovery.stop(.user)
        }
        #expect(try !world.begin(.disconnected, removed: false))
        let history = world.recovery.history
        #expect(history.count == USBRecovery.historyLimit)
        #expect(history[0].contains("연결 오류") && history[0].contains("재연결 안 함") && history[0].contains("알 수 없음"))
        #expect(history[1].contains("USB 분리") && history[1].contains("사용자가 중지함"))
        #expect(!history.contains { $0.contains(World.serial) })
    }
}

/// Returning to the page of before the removal.
struct RecoveredPlaceTests {
    private let tile = Tile(title: "예시", symbol: "star", colorIndex: 1)

    private func key(_ tap: KeyAction?, long: KeyAction? = nil) -> Entry {
        var entry = Entry(tile: tile, visible: true)
        entry.action = tap
        entry.longAction = long
        return entry
    }

    private func screen(_ session: ConsoleSession, _ board: Board) -> DeviceScreen {
        var screen = DeviceScreen()
        screen.transition(to: session, board: board)
        return screen
    }

    @Test func sharedFolderKeepsItsWayBack() throws {
        var board = Board(first: [])
        let first = board.normalStart
        let second = try board.addPage()
        let folder = try board.createFolder(name: "공유")
        try board.set(key(.folder(folder)), at: 1, on: first)
        try board.set(key(.nextPage), at: 14, on: first)
        try board.set(key(nil, long: .folder(folder)), at: 2, on: second)

        var before = screen(.unlocked, board)
        let steps = [before.press([14], board: board), before.open(2, longPress: true, board: board)]
        #expect(steps == [true, true])
        let place = try #require(before.place)

        // Other edits made while the device was away do not matter.
        try board.set(key(nil), at: 9, on: folder)
        var after = screen(.unlocked, board)
        #expect(after.page == first)
        let restored = after.restore(place, board: board)
        #expect(restored && after.page == folder && after.path == place.path && after.entries[9] != nil)
        let wentBack = after.press([0], board: board)
        #expect(wentBack && after.page == second)

        // The other key still opens the folder, but it is not the way that was taken.
        let edits: [(inout Board) throws -> Void] = [
            { try $0.set(nil, at: 2, on: second) },
            { try $0.swapSlots(2, 3, on: second) },
            { [self] in try $0.set(key(.folder(folder)), at: 2, on: second) },
            { try $0.deletePage(second) },
        ]
        for edit in edits {
            var changed = board
            try edit(&changed)
            var fresh = screen(.unlocked, changed)
            let isRestored = fresh.restore(place, board: changed)
            #expect(!isRestored && fresh.page == first && fresh.path.isEmpty)
        }
    }

    @Test func rootPageReturnsOnlyInTheSameSession() throws {
        var board = Board(first: [tile])
        let first = board.normalStart
        let second = try board.addPage()
        for page in [first, second] {
            try board.set(key(.nextPage), at: 14, on: page)
            try board.setPageLocked(page, enabled: true)
        }
        var before = screen(.unlocked, board)
        let moved = before.press([14], board: board)
        #expect(moved)
        let place = try #require(before.place)

        var same = screen(.unlocked, board), locked = screen(.locked, board), unknown = screen(.unknown, board)
        let results = [same.restore(place, board: board), locked.restore(place, board: board),
                       unknown.restore(place, board: board)]
        #expect(results == [true, false, false])
        #expect(same.page == second && locked.page == first && unknown.page == nil && unknown.place == nil)
    }

    @Test func lockedPlaceNeedsItsPermissions() throws {
        var board = Board(first: [])
        let home = board.normalStart
        let folder = try board.createFolder(name: "잠금")
        try board.set(key(nil), at: 5, on: folder)
        try board.set(key(.folder(folder)), at: 3, on: home)
        try board.set(key(nil), at: 4, on: home)
        try board.setPageLocked(home, enabled: true)
        var before = screen(.locked, board)
        let entered = before.press([3], board: board)
        #expect(entered)
        let place = try #require(before.place)
        var after = screen(.locked, board)
        let restored = after.restore(place, board: board)
        #expect(restored && after.page == folder)

        var hidden = key(.folder(folder))
        hidden.visible = false
        try board.set(hidden, at: 3, on: home)
        after = screen(.locked, board)
        let restoredHidden = after.restore(place, board: board)
        #expect(!restoredHidden && after.page == home)

        try board.setLockedStart(nil)
        after = screen(.locked, board)
        let restoredBlank = after.restore(place, board: board)
        #expect(!restoredBlank && after.page == nil && after.entries.allSatisfy { $0 == nil })
    }
}
