import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-095: each gesture independently turns the device on, off or toggles it.
// Synthetic home only: nothing reaches a network, keychain or device.

@MainActor private final class KeySocket: HASocket {
    private var callback: (@MainActor @Sendable (HAIncoming?) -> Void)?
    private var sent: [[String: Any]] = []

    func start(_ callback: @escaping @MainActor @Sendable (HAIncoming?) -> Void) { self.callback = callback }
    func send(_ text: String) {
        sent.append((try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]) ?? [:])
    }
    func cancel() {}
    func emit(_ frame: HAIncoming?) { callback?(frame) }

    /// Each request as "domain.service entity".
    var calls: [String] {
        sent.filter { $0["type"] as? String == "call_service" }.map { call in
            let target = (call["target"] as? [String: String])?["entity_id"] ?? "?"
            return "\(call["domain"] as? String ?? "?").\(call["service"] as? String ?? "?") \(target)"
        }
    }
}

@MainActor private final class KeyWorld {
    var session: ConsoleSession = .unlocked
    var time: TimeInterval = 1_000
}

@MainActor private final class KeyRig {
    let world: KeyWorld
    let socket: KeySocket
    let home: HomeAssistant
    let server: UUID

    init(_ rows: [HAEntity]) throws {
        let world = KeyWorld(), socket = KeySocket()
        self.world = world
        self.socket = socket
        let credentials = try HACredentials(address: "https://home.invalid", token: "synthetic")
        server = credentials.id
        home = HomeAssistant(makeSocket: { _ in socket }, console: { world.session }, now: { world.time },
                             automaticTimer: false)
        home.connect(credentials)
        socket.emit(.challenge)
        socket.emit(.authorized)
        socket.emit(.result(1, true))
        socket.emit(.snapshot(2, rows))
    }

    func binding(_ id: String, _ power: HAPower, locked: Bool = false) -> HABinding {
        HABinding(serverID: server, entityID: id, controlLocked: locked, power: power)
    }

    func press(_ binding: HABinding, visible: Bool = true, preset: Int? = nil) -> Bool {
        home.invoke(binding, visible: visible, preset: preset, session: world.session)
    }
}

private func entity(_ id: String, _ state: String, at seconds: TimeInterval = 100) -> HAEntity {
    HAEntity(id: id, name: "Test", state: state, updated: Date(timeIntervalSince1970: seconds))
}

private let light = "light.a"

@MainActor
struct HAPowerKeyTests {
    // MARK: Requests

    @Test(arguments: [("light.a", "on"), ("switch.a", "on"), ("fan.a", "on"), ("climate.a", "cool")])
    func eachDirectionSendsItsServiceOrNothing(id: String, on: String) throws {
        let domain = String(id.prefix { $0 != "." })
        let cases: [(HAPower, String, String?)] = [
            (.on, "off", "turn_on"), (.on, on, nil), (.off, on, "turn_off"), (.off, "off", nil),
            (.toggle, "off", "turn_on"), (.toggle, on, "turn_off")
        ]
        for (power, state, service) in cases {
            let rig = try KeyRig([entity(id, state)])
            #expect(rig.press(rig.binding(id, power)) == (service != nil), "\(power) \(state)")
            #expect(rig.socket.calls == (service.map { ["\(domain).\($0) \(id)"] } ?? []))
        }
    }

    @Test(arguments: HAPower.allCases) func unavailableDevicesGetNoRequest(power: HAPower) throws {
        let rig = try KeyRig([entity(light, "unavailable"), entity("climate.a", "unknown")])
        for id in [light, "climate.a", "fan.missing"] { #expect(!rig.press(rig.binding(id, power))) }
        rig.socket.emit(nil)
        #expect(!rig.press(rig.binding(light, power)) && rig.socket.calls.isEmpty)
    }

    @Test(arguments: HAPower.allCases) func theLockAppliesToEveryDirection(power: HAPower) throws {
        let rig = try KeyRig([entity(light, power == .off ? "on" : "off")])
        rig.world.session = .locked
        #expect(!rig.press(rig.binding(light, power)))
        #expect(!rig.press(rig.binding(light, power, locked: true), visible: false))
        #expect(rig.socket.calls.isEmpty)
        #expect(rig.press(rig.binding(light, power, locked: true)))
        #expect(rig.socket.calls.count == 1)
    }

    @Test func oppositeDirectionsShareThePendingRequestAndTheCooldown() throws {
        let rig = try KeyRig([entity(light, "off")])
        let on = rig.binding(light, .on), off = rig.binding(light, .off)
        #expect(rig.press(on))
        rig.world.time += 1
        #expect(!rig.press(on) && !rig.press(off)) // Not confirmed yet.
        rig.socket.emit(.result(3, true))
        rig.socket.emit(.changed(1, light, entity(light, "on", at: 101)))
        #expect(!rig.press(on)) // Already on.
        #expect(rig.press(off))
        rig.socket.emit(.changed(1, light, entity(light, "off", at: 102)))
        #expect(!rig.press(on)) // Too soon.
        rig.world.time += 1
        #expect(rig.press(on))
        #expect(rig.socket.calls == ["light.turn_on light.a", "light.turn_off light.a", "light.turn_on light.a"])
    }

    @Test(arguments: HAPower.allCases) func presetsRunWhateverTheDirectionOfTheClimate(power: HAPower) throws {
        let rig = try KeyRig([entity("climate.a", "off"), entity("scene.cool", "unknown")])
        var climate = rig.binding("climate.a", power)
        climate.presets[0] = HAPreset(entityID: "scene.cool", title: "냉방")
        #expect(rig.press(climate, preset: 0))
        #expect(rig.socket.calls == ["scene.turn_on scene.cool"])
    }

    @Test(arguments: [false, true]) func tapAndLongPressRunTheirOwnDirection(longPress: Bool) throws {
        for state in ["off", "on"] {
            let rig = try KeyRig([entity(light, state)])
            var entry = Entry(tile: Tile(title: "방", symbol: "star", colorIndex: 1), visible: true)
            entry.action = .ha(rig.binding(light, .on))
            entry.longAction = .ha(rig.binding(light, .off))
            var board = Board(first: []), screen = DeviceScreen()
            try board.set(entry, at: 0, on: board.normalStart)
            screen.transition(to: .unlocked, board: board)
            let press = HAKeys.Press(key: 0, entry: try #require(screen.entries[0]), started: 100, timing: .common,
                                     generation: rig.home.generation, outputs: OBSKeys.Targets())
            let feedback = FeedbackLifecycle(clock: { 100 }, pause: { _ in throw CancellationError() })
            screen.runHome(press, longPress: longPress, board: board, home: rig.home, feedback: feedback)
            let isNeeded = longPress == (state == "on")
            #expect(rig.socket.calls == (isNeeded ? ["light.turn_\(longPress ? "off" : "on") light.a"] : []))
        }
    }

    // MARK: Editing

    private let server = UUID()

    private func device(_ id: String = light, _ power: HAPower = .toggle, locked: Bool = false) -> KeyAction {
        .ha(HABinding(serverID: server, entityID: id, controlLocked: locked, power: power))
    }

    private func usingStore(_ check: (EditorModel, BoardStore) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = BoardStore(url: folder.appending(path: "board.json"))
        var board = Board(first: [])
        var entry = Entry(tile: Tile(title: "방", symbol: "star", colorIndex: 1), visible: true)
        entry.action = device()
        entry.longAction = device()
        try board.set(entry, at: 0, on: board.normalStart)
        board.usesCommonTiming = true
        try store.save(board)
        let model = EditorModel(store: store)
        model.select(0)
        try check(model, store)
    }

    @Test func longPressOffPreservesMultiTapThroughStorageAndRestore() throws {
        let start = MultiAction(name: "Start", steps: [
            MultiStep(command: .ha(server, "script.start", .run)),
            MultiStep(command: .delay(10))
        ])
        var board = Board(first: [])
        try board.saveMulti(start)
        var draft = TileDraft.blank
        draft.bind(.multi(start.id), longPress: false)
        draft.bind(device("switch.workstation"), longPress: true)
        draft.setPower(.off, longPress: true)
        var entry = Entry(tile: Tile(title: "Start", symbol: "star", colorIndex: 1))
        entry.action = draft.action
        entry.longAction = draft.longAction
        try board.set(entry, at: 14, on: board.normalStart)

        for grid in [DeckGrid.d200, .mk2] {
            board = try BoardRestore.plan(current: Board(first: [], grid: grid),
                                          backup: board, pages: nil, trusted: true).board
            let saved = try #require(board.slots(board.normalStart)[14])
            #expect(saved.action == .multi(start.id))
            #expect(saved.longAction == device("switch.workstation", .off))
        }
    }

    @Test func bothDirectionsAreEditedAndSavedSeparately() throws {
        try usingStore { model, store in
            model.draft.setPower(.on, longPress: false)
            #expect(model.isDirty)
            #expect(model.draft.action == device(light, .on) && model.draft.longAction == device())
            model.draft.setPower(.off, longPress: true)
            #expect(model.draft.action == device(light, .on) && model.draft.longAction == device(light, .off))
            model.saveDraft()
            #expect(!model.isDirty)
            let saved = try #require(try store.load().slots(model.page)[0])
            #expect(saved.action == device(light, .on) && saved.longAction == device(light, .off))

            let reopened = EditorModel(store: store)
            reopened.select(0)
            #expect(reopened.draft.action == saved.action && reopened.draft.longAction == saved.longAction)
            reopened.draft.setPower(.toggle, longPress: false)
            #expect(reopened.draft.action == device() && reopened.draft.longAction == saved.longAction)
        }
    }

    @Test(arguments: [false, true]) func directionAndLockPermissionStayIndependent(longPress: Bool) throws {
        try usingStore { model, _ in
            @MainActor func action() -> KeyAction? { model.draft.boundAction(longPress: longPress) }
            model.draft.setPower(.off, longPress: longPress)
            var draft = model.draft
            draft.bind(device(light, .off, locked: true), longPress: longPress)
            model.draft = draft
            #expect(action() == device(light, .off, locked: true))
            model.draft.setPower(.on, longPress: longPress)
            #expect(action() == device(light, .on, locked: true))
            // Hiding the key withdraws the permission and nothing else.
            model.draft.visible = false
            #expect(action() == device(light, .on))
            #expect(model.draft.boundAction(longPress: !longPress) == device())
        }
    }

    @Test func aNewTargetKeepsTheDirectionButNoPermission() throws {
        let old = HABinding(serverID: server, entityID: light, controlLocked: true, power: .off)
        let other = UUID()
        #expect(HABinding.picked("fan.b", on: server, replacing: old)
            == HABinding(serverID: server, entityID: "fan.b", power: .off))
        #expect(HABinding.picked(light, on: other, replacing: old)
            == HABinding(serverID: other, entityID: light, power: .off))
        #expect(HABinding.picked(light, on: server, replacing: nil).power == .toggle)
        // What only shows its state cannot have a direction.
        let sensor = HABinding.picked("sensor.a", on: server, replacing: old)
        #expect(sensor.power == .toggle)
        try sensor.validate(visible: false)
    }

    @Test func onlyDevicesWithPowerTakeADirection() {
        for action in [device("sensor.a"), .nextPage, nil] as [KeyAction?] {
            for longPress in [false, true] {
                var draft = TileDraft.blank
                draft.bind(action, longPress: longPress)
                let before = draft
                draft.setPower(.on, longPress: longPress)
                #expect(draft == before)
            }
        }
    }

    // MARK: Names

    @Test func namesAndOrderMatchTheStepsOfAMultiAction() {
        #expect(HAPower.allCases.map(\.multiPower) == MultiPower.choices(for: light))
        #expect(HAPower.allCases.map(\.title) == ["켜기", "끄기", "켜기·끄기 전환"])
    }

    @Test(arguments: [false, true]) func summariesNameTheCommand(longPress: Bool) throws {
        try usingStore { model, _ in
            for power in HAPower.allCases {
                model.draft.setPower(power, longPress: longPress)
                #expect(model.gestureSummary(longPress: longPress)
                    == "Home Assistant · 조명 \(power.title) (light.a)")
                #expect(model.summary(of: device(light, power))
                    == (power == .toggle ? "Home Assistant" : "Home Assistant \(power.title)"))
            }
        }
    }

    @Test func aCopiedKeyBecomesAStepWithItsDirection() throws {
        try usingStore { seed, store in
            seed.draft.setPower(.on, longPress: false)
            seed.draft.setPower(.off, longPress: true)
            seed.saveDraft()
            let model = EditorModel(store: store, clipboardSession: { .unlocked })
            let entry = try #require(model.layout.slots(model.page)[0])
            let clip = EditorClip.key(EditorSlot(page: model.page, index: 0), entry, cut: false)
            #expect(model.pasteOptions(for: clip).map(\.command) == [.ha(server, light, .on), .ha(server, light, .off)])
        }
    }
}
