import Foundation
import Testing
@testable import DeckCore

struct HAPowerTests {
    private let server = UUID()

    private func binding(_ id: String = "light.desk", power: HAPower, controlLocked: Bool = false) -> HABinding {
        HABinding(serverID: server, entityID: id, controlLocked: controlLocked, power: power)
    }

    private func key(tap: HAPower, hold: HAPower, controlLocked: Bool = false) -> Entry {
        var entry = Entry(tile: Tile(title: "조명", symbol: "star", colorIndex: 0), visible: true)
        entry.action = .ha(binding(power: tap, controlLocked: controlLocked))
        entry.longAction = .ha(binding("fan.room", power: hold))
        return entry
    }

    private func board(tap: HAPower = .on, hold: HAPower = .off, controlLocked: Bool = false) throws -> Board {
        var board = Board(first: [])
        try board.set(key(tap: tap, hold: hold, controlLocked: controlLocked), at: 0, on: board.pages[0])
        return board
    }

    private func powers(_ entry: Entry?) -> [HAPower?] {
        [entry?.action, entry?.longAction].map { if case .ha(let binding)? = $0 { binding.power } else { nil } }
    }

    // MARK: - Invocation

    @Test(arguments: [("light.a", "on"), ("switch.a", "on"), ("fan.a", "on"), ("climate.a", "cool")])
    func directionsNeverReverse(id: String, active: String) throws {
        let on = HAEntity(id: id, name: "", state: active), off = HAEntity(id: id, name: "", state: "off")
        let turnOn = try #require(HAInvocation(entity: off, power: .on))
        #expect(turnOn.service == "turn_on" && turnOn.confirmed(by: on))
        let turnOff = try #require(HAInvocation(entity: on, power: .off))
        #expect(turnOff.service == "turn_off" && turnOff.confirmed(by: off))
        #expect(HAInvocation(entity: on, power: .on) == nil)
        #expect(HAInvocation(entity: off, power: .off) == nil)
        for entity in [on, off] { #expect(HAInvocation(entity: entity, power: .toggle) == HAInvocation(entity: entity)) }
        for state in ["unknown", "unavailable", ""] {
            for power in HAPower.allCases {
                #expect(HAInvocation(entity: HAEntity(id: id, name: "", state: state), power: power) == nil)
            }
        }
    }

    @Test func scenesAndScriptsHaveNoDirection() {
        for id in ["scene.a", "script.a"] {
            let entity = HAEntity(id: id, name: "", state: "off")
            #expect(HAInvocation(entity: entity, power: .toggle) != nil)
            #expect(HAInvocation(entity: entity, power: .on) == nil && HAInvocation(entity: entity, power: .off) == nil)
        }
    }

    @Test func readOnlyEntitiesRefuseDirections() throws {
        try binding("sensor.power", power: .toggle).validate(visible: true)
        for power in [HAPower.on, .off] {
            #expect(throws: HABindingError.invalidEntity) {
                try binding("sensor.power", power: power).validate(visible: true)
            }
            try binding(power: power).validate(visible: true)
        }
    }

    // MARK: - Storage

    /// What versions without directions decode.
    private struct OldBinding: Decodable {
        let serverID: UUID
        let entityID: String
        let controlLocked: Bool
        let presets: [HAPreset?]
        let presetPositions: [Int]?
    }

    @Test func olderVersionsReadOnlyToggles() throws {
        for power in HAPower.allCases {
            let data = try JSONEncoder().encode(binding(power: power, controlLocked: true))
            #expect(try JSONDecoder().decode(HABinding.self, from: data) == binding(power: power, controlLocked: true))
            if power == .toggle {
                #expect(try JSONDecoder().decode(OldBinding.self, from: data).entityID == "light.desk")
                let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                #expect(Set(object.keys) == ["serverID", "entityID", "controlLocked", "presets"])
            } else {
                #expect(throws: DecodingError.self) { try JSONDecoder().decode(OldBinding.self, from: data) }
            }
        }
    }

    @Test(arguments: [
        #""target":{"entityID":"light.desk","power":"toggle"}"#,
        #""target":{"entityID":"light.desk","power":"dim"}"#,
        #""target":{"entityID":"light.desk"}"#,
        #""target":null"#,
        #""entityID":"light.desk","target":{"entityID":"light.desk","power":"on"}"#
    ])
    func refusesAmbiguousTargets(fields: String) {
        let json = #"{"serverID":"\#(server.uuidString)","controlLocked":false,"presets":[null,null,null,null,null,null],\#(fields)}"#
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(HABinding.self, from: Data(json.utf8)) }
    }

    @Test func boardFileKeepsBothGestures() throws {
        let board = try board()
        let stored = try StoredBoard(board: StoredBoard.encode(board)).board
        #expect(powers(stored.slots(stored.pages[0])[0]) == [.on, .off])
    }

    @Test(arguments: [BoardFixtures.v2, BoardFixtures.v3, BoardFixtures.v4, BoardFixtures.v5])
    func filesBeforeV6CannotHoldDirections(fixture: String) throws {
        _ = try StoredBoard(board: Data(fixture.utf8))
        let changed = fixture.replacingOccurrences(
            of: #""entityID":"climate.example","controlLocked":true"#,
            with: #""target":{"entityID":"climate.example","power":"on"},"controlLocked":true"#)
        #expect(changed != fixture)
        do {
            _ = try StoredBoard(board: Data(changed.utf8))
            Issue.record("Accepted a direction")
        } catch let failure as BoardMigrationFailure {
            #expect(failure.code == "unknownField" && failure.location == "panels[0].slots[0]")
        }
    }

    // MARK: - Copies and backups

    @Test func copiesKeepDirections() throws {
        let source = try board(controlLocked: true)
        var same = source
        try same.transferKey(from: 0, on: same.pages[0], to: 1, on: same.pages[0], moving: false)
        #expect(same.slots(same.pages[0])[1] == source.slots(source.pages[0])[0])

        var other = Board(first: [], grid: .d200)
        try other.copyKey(from: source, panel: source.pages[0], index: 0, to: other.pages[0], at: 2)
        let copy = other.slots(other.pages[0])[2]
        #expect(powers(copy) == [.on, .off] && copy?.ha?.controlLocked == false)
    }

    @Test func appendedBackupKeepsDirectionsOnTheMappedServer() throws {
        let backup = try board(), mine = UUID()
        let plan = try BoardRestore.plan(current: Board(first: []), backup: backup, pages: Set(backup.pages),
                                         trusted: false, allowPersonalActions: true, homeMapping: [server: mine])
        let added = plan.board.slots(plan.board.pages[1])[0]
        #expect(powers(added) == [.on, .off] && added?.ha?.serverID == mine)
    }

    @Test func newDirectionNeedsLockedExecutionApprovalAgain() throws {
        let current = try board(tap: .off, controlLocked: true)
        var backup = current
        try backup.set(key(tap: .on, hold: .off, controlLocked: true), at: 0, on: backup.pages[0])
        for approved in [false, true] {
            let plan = try BoardRestore.plan(current: current, backup: backup, pages: nil, trusted: true,
                                             allowDisplay: true, allowDynamic: true, allowExecution: approved)
            let restored = plan.board.slots(plan.board.pages[0])[0]
            #expect(powers(restored) == [.on, .off] && restored?.ha?.controlLocked == approved)
            #expect(plan.executionChanges.contains { $0.contains("light.desk 켜기") })
        }
    }

    // MARK: - Sharing

    @Test(arguments: [false, true])
    func sharingKeepsDirectionsUnderATagOfTheirOwn(complete: Bool) throws {
        let source = try board(tap: .on, hold: .toggle)
        let data = try complete
            ? SharedLayoutPackage.encode(source, address: nil, server: nil, symbols: ["star"])
            : SharedLayout.encode(source, address: nil, server: nil, symbols: ["star"])

        let file = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let pages = try #require(file["pages"] as? [[String: Any]])
        let slot = try #require((pages[0]["slots"] as? [Any])?[0] as? [String: Any])
        // Older versions know only `home`, and refuse an unknown action.
        #expect((slot["tap"] as? [String: Any])?.keys.sorted() == ["power"])
        #expect((slot["hold"] as? [String: Any])?.keys.sorted() == ["home"])

        let layout = try SharedLayoutPackage.decode(data).layout
        #expect(powers(layout.board.slots(layout.board.pages[0])[0]) == [.on, .toggle])
        let preview = layout.disclosure.joined(separator: "\n")
        #expect(preview.contains("light.desk 켜기") && !preview.contains("fan.room 켜기"))
    }
}
