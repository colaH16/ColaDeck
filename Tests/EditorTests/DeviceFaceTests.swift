import DeckCore
import Foundation
import Testing
@testable import ColaDeck

@MainActor private final class QuietSocket: HASocket {
    private(set) var sent: [String] = []
    private var callback: (@MainActor @Sendable (HAIncoming?) -> Void)?
    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) { self.callback = callback }
    func send(_ text: String) { sent.append(text) }
    func cancel() {}
    func emit(_ frame: HAIncoming?) { callback?(frame) }
    var hasServiceCall: Bool { sent.contains { $0.contains("call_service") } }
}

/// Every pause ends at once, with the clock moved on.
@MainActor private final class SkippingClock {
    var time: TimeInterval = 100
    var pauses: [TimeInterval] = []
    var ticks = 0

    func makeRefresh() -> DisplayRefresh {
        DisplayRefresh(clock: { self.time }, pause: { delay in
            self.pauses.append(delay)
            self.time += delay
        })
    }
}

/// A synthetic home with fixed time. Nothing reaches a network, keychain or device.
@MainActor private final class Rig {
    let socket: QuietSocket
    let home: HomeAssistant
    let server: UUID
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    init() throws {
        let socket = QuietSocket()
        self.socket = socket
        home = HomeAssistant(makeSocket: { _ in socket }, console: { .unlocked }, now: { 1_000 }, automaticTimer: false)
        let credentials = try HACredentials(address: "https://home.invalid", token: "synthetic")
        server = credentials.id
        home.connect(credentials)
        socket.emit(.challenge)
        socket.emit(.authorized)
        socket.emit(.result(1, true))
        socket.emit(.snapshot(2, [sensor("23.5"), entity("switch.fan", "on")]))
    }

    func entity(_ id: String, _ state: String, unit: String? = nil, age: TimeInterval = 1) -> HAEntity {
        HAEntity(id: id, name: "Test", state: state, updated: now.addingTimeInterval(-age), unit: unit)
    }
    func sensor(_ state: String, age: TimeInterval = 1) -> HAEntity {
        entity("sensor.room", state, unit: "°C", age: age)
    }
    func display(_ kind: DisplayKind = .sensor, showLocked: Bool = false) -> KeyDisplay {
        KeyDisplay(kind: kind, serverID: server, entityID: "sensor.room", showLocked: showLocked)
    }
    func binding(_ id: String, locked: Bool = false) -> HABinding {
        HABinding(serverID: server, entityID: id, controlLocked: locked)
    }
    func face(_ screen: DeviceScreen, _ board: Board, _ index: Int = 0,
              service: (KeyAction) -> (Tile, String?)? = { _ in nil }) throws -> DeviceFace {
        let entry = try #require(screen.entries[index])
        return DeviceFace(entry, at: index, screen: screen, board: board, home: home, now: now, service: service)
    }
}

private let tile = Tile(title: "거실", symbol: "thermometer", colorIndex: 2)

/// `status` permits the state of the action's own device while locked.
private func key(_ display: KeyDisplay?, _ action: KeyAction? = nil, visible: Bool = true,
                 status: Bool = false) -> Entry {
    var entry = Entry(tile: tile, visible: visible)
    entry.action = action
    entry.display = display
    entry.homeStatusLocked = status
    return entry
}

/// One page that is switched on for the lock screen, which takes at least one visible key.
private func makeBoard(_ entries: Entry...) throws -> Board {
    var board = Board(first: [])
    for (index, entry) in entries.enumerated() { try board.set(entry, at: index, on: board.normalStart) }
    try board.setPageLocked(board.normalStart, enabled: true)
    return board
}

private func makeScreen(_ session: ConsoleSession, _ board: Board) -> DeviceScreen {
    var screen = DeviceScreen()
    screen.transition(to: session, board: board)
    return screen
}

@MainActor struct DeviceFaceTests {
    // MARK: Source

    @Test func textComesOnlyFromTheBoundReadyServer() throws {
        let rig = try Rig()
        let display = rig.display()
        #expect(rig.home.displayText(display, now: rig.now).contains("23.5"))

        var foreign = display
        foreign.serverID = UUID()
        #expect(!rig.home.displayText(foreign, now: rig.now).contains("23.5"))
        #expect(rig.home.displayText(foreign, now: rig.now)
                == foreign.text(entity: nil, connected: false, now: rig.now))

        rig.socket.emit(nil)
        #expect(!rig.home.ready)
        #expect(!rig.home.displayText(display, now: rig.now).contains("23.5"))
    }

    @Test func textFollowsUpdatesAndTime() throws {
        let rig = try Rig()
        let display = rig.display(), next = rig.sensor("24.5", age: 0)
        rig.socket.emit(.changed(1, "sensor.room", next))
        // The clock is passed on, so a value can expire without an event.
        for age in [0, 60, 86_400 * 30] as [TimeInterval] {
            let later = rig.now.addingTimeInterval(age)
            #expect(rig.home.displayText(display, now: later) == display.text(entity: next, connected: true, now: later))
        }
        #expect(rig.home.displayText(display, now: rig.now).contains("24.5"))
    }

    // MARK: Lock

    @Test func lockedValueNeedsBothPermissions() throws {
        let rig = try Rig()
        #expect(key(rig.display()).shownDisplay(locked: false) != nil)
        #expect(key(rig.display()).shownDisplay(locked: true) == nil)
        #expect(key(rig.display(showLocked: true)).shownDisplay(locked: true) != nil)
        #expect(key(rig.display(showLocked: true), visible: false).shownDisplay(locked: true) == nil)
        #expect(key(nil).shownDisplay(locked: false) == nil)
    }

    @Test func lockingDropsTheValueAndLaterUpdatesStayHidden() throws {
        let rig = try Rig()
        let board = try makeBoard(key(rig.display()), key(rig.display(showLocked: true)))
        var live = makeScreen(.unlocked, board)
        #expect(try rig.face(live, board).value?.contains("23.5") == true)

        live.transition(to: .locked, board: board)
        let hidden = try rig.face(live, board)
        #expect(hidden == DeviceFace(tile: tile))
        #expect(try rig.face(live, board, 1).value?.contains("23.5") == true)

        rig.socket.emit(.changed(1, "sensor.room", rig.sensor("99.5", age: 0)))
        // An equal face means no new image, feedback or repaint that could hint at the change.
        #expect(try rig.face(live, board) == hidden)
        #expect(try rig.face(live, board, 1).value?.contains("99.5") == true)

        live.transition(to: .unknown, board: board)
        #expect(live.display(at: 0, board: board) == nil && live.display(at: 1, board: board) == nil)
        #expect(live.page == nil && live.entries.allSatisfy { $0 == nil })

        // The permission of a key is not enough on a page that is off for the lock screen.
        var closed = board
        try closed.setPageLocked(board.normalStart, enabled: false)
        live.transition(to: .locked, board: closed)
        #expect(live.page == nil && live.entries.allSatisfy { $0 == nil })
        #expect(live.display(at: 1, board: closed) == nil)
    }

    @Test func actionLabelDoesNotRevealTheHiddenEntity() throws {
        let rig = try Rig()
        let action = KeyAction.ha(rig.binding("sensor.room"))
        let board = try makeBoard(key(rig.display(), action, status: true), key(nil, action, status: true),
                                  key(nil, action), key(rig.display(showLocked: true), action))
        let locked = makeScreen(.locked, board)
        #expect(try rig.face(locked, board) == DeviceFace(tile: tile))
        #expect(try rig.face(locked, board, 1).state?.contains("23.5") == true)
        #expect(try rig.face(locked, board, 2) == DeviceFace(tile: tile))
        // The value has a permission of its own.
        #expect(try rig.face(locked, board, 3).value?.contains("23.5") == true)
    }

    @Test func lockedStatusNeedsItsOwnPermission() throws {
        let rig = try Rig()
        // Control without the permission to tell, and the other way round.
        let board = try makeBoard(key(nil, .ha(rig.binding("switch.fan", locked: true))),
                                  key(nil, .ha(rig.binding("switch.fan")), status: true))
        let locked = makeScreen(.locked, board), open = makeScreen(.unlocked, board)
        func faces(_ screen: DeviceScreen) throws -> [DeviceFace?] {
            [try rig.face(screen, board), try rig.face(screen, board, 1)]
        }
        let before = try faces(locked)
        #expect(before[0] == DeviceFace(tile: tile))
        #expect(before[1]?.state == "켜짐" && before[1]?.tile.colorIndex == 1)
        #expect(try faces(open).allSatisfy { $0?.state == "켜짐" && $0?.tile.colorIndex == 1 })

        // Neither a change, a failure nor a lost connection leaves a trace on the first key.
        let changes: [(HAIncoming?, String)] = [
            (.changed(1, "switch.fan", rig.entity("switch.fan", "off", age: 0.5)), "꺼짐"),
            (.changed(1, "switch.fan", rig.entity("switch.fan", "unavailable", age: 0)), "불명"), (nil, "미연결"),
        ]
        for (message, state) in changes {
            rig.socket.emit(message)
            let after = try faces(locked)
            #expect(after[0] == before[0] && after[1]?.state == state)
            #expect(try faces(open).allSatisfy { $0?.state == state })
            let plan = RepaintPlan(from: [before[0]], to: [after[0]], onlyIfChanged: true, holding: false,
                                   deferred: false, screen: locked)
            #expect(plan.valuesOnly && plan.keepsInput)
        }
    }

    @Test func longStatusHasItsOwnPermission() throws {
        let rig = try Rig()
        func long(_ permitted: Bool) -> Entry {
            var entry = key(nil)
            entry.longAction = .ha(rig.binding("switch.fan"))
            entry.homeStatusLocked = !permitted
            entry.longHomeStatusLocked = permitted
            return entry
        }
        let board = try makeBoard(long(true), long(false))
        let locked = makeScreen(.locked, board)
        #expect(try rig.face(locked, board).state == "켜짐")
        #expect(try rig.face(locked, board, 1) == DeviceFace(tile: tile))
        #expect(try rig.face(makeScreen(.unlocked, board), board, 1).state == "켜짐")
    }

    @Test func withdrawnStatusIsHiddenBeforeTheScreenRefreshes() throws {
        let rig = try Rig()
        let shown = key(nil, .ha(rig.binding("switch.fan")), status: true)
        var board = try makeBoard(shown, key(nil))
        let live = makeScreen(.locked, board)
        #expect(try rig.face(live, board).state == "켜짐")
        var closed = board
        try closed.setPageLocked(board.normalStart, enabled: false)
        #expect(try rig.face(live, closed) == DeviceFace(tile: tile))
        var withdrawn = shown
        withdrawn.homeStatusLocked = false
        try board.set(withdrawn, at: 0, on: board.normalStart)
        #expect(try rig.face(live, board) == DeviceFace(tile: tile))
    }

    @Test func presetTellsItsStateOnlyWithPermission() throws {
        let rig = try Rig()
        var binding = rig.binding("climate.room", locked: true)
        binding.presets[0] = HAPreset(entityID: "scene.cool", title: "냉방", visible: true, controlLocked: true)
        var board = Board(first: [])
        try board.setClimateKey(key(nil), binding: binding, at: 0, on: board.normalStart)
        guard case .folder(let folder)? = board.slots(board.normalStart)[0]?.longAction else {
            Issue.record("Missing preset folder")
            return
        }
        let silent = try #require(board.slots(folder)[1])
        var telling = silent
        telling.homeStatusLocked = true
        try board.set(telling, at: 2, on: folder)
        try board.setPageLocked(board.normalStart, enabled: true)

        var live = makeScreen(.locked, board)
        let opened = live.open(0, longPress: true, board: board)
        #expect(opened)
        // The scene is unknown to this home. Both keys may run it, so neither shows a lock.
        #expect(try rig.face(live, board, 1) == DeviceFace(tile: silent.tile))
        #expect(try rig.face(live, board, 2) == DeviceFace(tile: silent.tile, state: "미연결"))
    }

    @Test func captionSettingsNeverHideHomeLabels() throws {
        let rig = try Rig()
        let sensor = KeyAction.ha(rig.binding("sensor.room")), fan = KeyAction.ha(rig.binding("switch.fan"))
        for (subtitle, showStatus) in [("에어컨", nil), (nil, false), ("에어컨", false)] as [(String?, Bool?)] {
            func styled(_ display: KeyDisplay?, _ action: KeyAction) -> Entry {
                var entry = key(display, action, status: true)
                entry.tile.subtitle = subtitle
                entry.showStatus = showStatus
                return entry
            }
            let hidden = styled(rig.display(), sensor)
            let board = try makeBoard(styled(nil, sensor), styled(nil, fan), hidden)
            for session in [ConsoleSession.unlocked, .locked] {
                let live = makeScreen(session, board)
                let reading = try rig.face(live, board), power = try rig.face(live, board, 1)
                #expect(reading.state?.contains("23.5") == true && reading.tile.subtitle == subtitle)
                #expect(power.state == "켜짐" && power.tile.colorIndex == 1)
            }
            // A value still takes the place of the label, and hides it along with itself.
            #expect(try rig.face(makeScreen(.unlocked, board), board, 2).state == nil)
            #expect(try rig.face(makeScreen(.locked, board), board, 2) == DeviceFace(tile: hidden.tile))
        }
    }

    /// One climate as both the shown value and the controlled device, on an ordinary page.
    @Test func climateValueAndControlHaveSeparatePermissions() throws {
        let rig = try Rig()
        rig.socket.emit(.changed(1, "climate.room", HAEntity(
            id: "climate.room", name: "Test", state: "cool", updated: rig.now.addingTimeInterval(-1),
            currentTemperature: 24, temperatureUnit: "°C")))
        func display(showLocked: Bool) -> KeyDisplay {
            KeyDisplay(kind: .temperature, serverID: rig.server, entityID: "climate.room",
                       attribute: "current_temperature", showLocked: showLocked)
        }
        let control = rig.binding("climate.room")
        let board = try makeBoard(key(display(showLocked: false), .ha(control)),
                                  key(display(showLocked: true), .ha(control)))
        let open = makeScreen(.unlocked, board), locked = makeScreen(.locked, board)
        #expect(try rig.face(open, board).value == "24°C")
        #expect(try rig.face(open, board, 1).value == "24°C")
        // Neither the value nor the state of the same climate shows through.
        #expect(try rig.face(locked, board) == DeviceFace(tile: tile))
        #expect(try rig.face(locked, board, 1).value == "24°C")
        for index in [0, 1] {
            let entry = try #require(locked.entries[index])
            #expect(entry.ha?.target(preset: nil, locked: true, visible: entry.visible) == nil)
            #expect(entry.ha?.target(preset: nil, locked: false, visible: entry.visible) == "climate.room")
        }
    }

    @Test func climateFolderValueNeedsThePermittedRoute() throws {
        let rig = try Rig()
        var board = Board(first: [])
        let home = board.normalStart
        try board.setClimateKey(key(nil), binding: rig.binding("climate.room", locked: true), at: 0, on: home)
        let entry = try #require(board.slots(home)[0])
        guard case .folder(let folder)? = entry.longAction else {
            Issue.record("Missing preset folder")
            return
        }
        try board.set(key(rig.display(.temperature, showLocked: true)), at: 9, on: folder)
        try board.setPageLocked(home, enabled: true)

        var live = makeScreen(.locked, board)
        let opened = live.open(0, longPress: true, board: board)
        #expect(opened && live.page == folder)
        #expect(live.display(at: 9, board: board) != nil)

        // Revoked, but the screen has not been refreshed yet.
        var revoked = entry
        revoked.ha?.controlLocked = false
        try board.set(revoked, at: 0, on: home)
        #expect(live.display(at: 9, board: board) == nil)
    }

    // MARK: Priority

    @Test func serviceStateOutranksTheValue() throws {
        let rig = try Rig()
        let board = try makeBoard(key(rig.display(), .obs(.record)))
        let live = makeScreen(.unlocked, board)
        let recording = try rig.face(live, board) { _ in (tile, "녹화 중") }
        #expect(recording.state == "녹화 중" && recording.value != nil)

        // A title set by the service is part of its warning.
        var warning = tile
        warning.title = "유지 시 취소"
        let armed = try rig.face(live, board) { _ in (warning, "떼면 종료") }
        #expect(armed == DeviceFace(tile: warning, state: "떼면 종료"))
    }

    @Test func toggleKeepsItsColorNextToAValue() throws {
        let rig = try Rig()
        let board = try makeBoard(key(rig.display(), .ha(rig.binding("switch.fan"))))
        let live = makeScreen(.unlocked, board)
        let on = try rig.face(live, board)
        #expect(on.tile.colorIndex == 1 && on.state == nil && on.value?.contains("23.5") == true)
        rig.socket.emit(.changed(1, "switch.fan", rig.entity("switch.fan", "off", age: 0)))
        #expect(try rig.face(live, board).tile.colorIndex == 0)
    }

    @Test func displayOnlyKeyDoesNothing() throws {
        let rig = try Rig()
        let board = try makeBoard(key(rig.display()))
        var live = makeScreen(.unlocked, board)
        let tapped = live.press([0], board: board), held = live.open(0, longPress: true, board: board)
        #expect(!tapped && !held)
        var keys = HAKeys()
        for (down, held, time) in [([0], [0], 1), ([], [], 1.1)] as [(Set<Int>, Set<Int>, TimeInterval)] {
            let outcome = keys.input(down: down, held: held, physical: held, entries: live.entries, commonTiming: true,
                                     generation: rig.home.generation, outputs: OBSKeys.Targets(), now: time)
            #expect(outcome == .none)
        }
        #expect(keys.press == nil && !rig.socket.hasServiceCall)
    }

    // MARK: Repainting

    @Test func valueChangesKeepTheInputRevision() throws {
        let rig = try Rig()
        let live = makeScreen(.unlocked, try makeBoard(key(rig.display(), .ha(rig.binding("switch.fan")))))
        let old: [DeviceFace?] = [DeviceFace(tile: tile, value: "23 °C"), nil]
        let value: [DeviceFace?] = [DeviceFace(tile: tile, value: "24 °C"), nil]
        var toggled = tile
        toggled.colorIndex = 0
        let action: [DeviceFace?] = [DeviceFace(tile: toggled, value: "24 °C"), nil]

        func plan(_ new: [DeviceFace?], holding: Bool = false, deferred: Bool = false, full: Bool = false) -> RepaintPlan {
            RepaintPlan(from: old, to: new, onlyIfChanged: !full, holding: holding, deferred: deferred, screen: live)
        }
        #expect(plan(value).valuesOnly && plan(value).keepsInput)
        // Releasing the key must not be followed by a new revision just for a value.
        #expect(plan(value, holding: true).keepsInput && !plan(value, holding: true).isDeferred)
        #expect(!plan(action).valuesOnly && !plan(action).keepsInput)
        #expect(plan(action, holding: true).keepsInput && plan(action, holding: true).isDeferred)
        // A value must not cancel a change that is still waiting for the release.
        #expect(plan(value, holding: true, deferred: true).isDeferred)
        #expect(plan(value, deferred: true).flush && !plan(value, deferred: true).keepsInput)
        #expect(!plan(value, full: true).valuesOnly && !plan(value, full: true).keepsInput)
    }

    @Test(.timeLimit(.minutes(1))) func refreshTicksOnlyWhileValuesAreShown() async {
        let clock = SkippingClock(), refresh = clock.makeRefresh()
        refresh.drawn(hasValues: false)
        #expect(!refresh.isRunning)
        await withCheckedContinuation { done in
            refresh.onTick = {
                clock.ticks += 1
                guard clock.ticks == 2 else { return }
                refresh.stop()
                done.resume()
            }
            refresh.drawn(hasValues: true)
        }
        #expect(!refresh.isRunning)
        #expect(clock.pauses == [DisplayRefresh.interval, DisplayRefresh.interval])
    }

    @Test(.timeLimit(.minutes(1))) func fastChangesAreDrawnAtMostOncePerSecond() async {
        let clock = SkippingClock(), refresh = clock.makeRefresh()
        #expect(refresh.admits())
        await withCheckedContinuation { done in
            refresh.onTick = {
                #expect(refresh.admits())
                refresh.stop()
                done.resume()
            }
            refresh.drawn(hasValues: true)
            #expect(!refresh.admits() && !refresh.admits())
        }
        #expect(clock.pauses == [DisplayRefresh.spacing])
    }

    // MARK: Pixels

    @Test func valuesFitWithTheirUnits() {
        let box = KeyLayout.state.size
        for text in ["-12.5 °C", "100 %", "23.5 °C"] {
            #expect(KeyRenderer.valueSize(text, in: box, largest: 16) >= 12, "\(text)")
        }
        for text in ["1234.5 kWh", "사용할 수 없음", "연결 안 됨", "교체 필요"] {
            #expect(KeyRenderer.valueSize(text, in: box, largest: 16) >= 9, "\(text)")
        }
        #expect(KeyRenderer.valueSize(String(repeating: "9", count: 48), in: box, largest: 16)
                == KeyRenderer.smallestValue)
    }

    @Test func valueReplacesTheTitleButNeverTheState() throws {
        var other = tile
        other.title = "침실"
        func image(_ tile: Tile, _ state: String?, _ value: String?) throws -> Data {
            try #require(KeyRenderer.jpeg(tile, pressed: false, state: state, value: value))
        }
        #expect(try image(tile, "음소거", "23 °C") == image(other, "음소거", "23 °C"))
        #expect(try image(tile, "음소거", "23 °C") != image(tile, "마이크 켜짐", "23 °C"))
        #expect(try image(tile, "음소거", "23 °C") != image(tile, "음소거", nil))
        // Without a state, both the value and the title are drawn.
        #expect(try image(tile, nil, "23 °C") != image(other, nil, "23 °C"))
        #expect(try image(tile, nil, "23 °C") != image(tile, nil, "24 °C"))
    }
}
