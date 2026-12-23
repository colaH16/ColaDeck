// Tests/DeckCoreTests/HomeAssistantTests.swift
import Foundation
import XCTest
import DeckCore

final class HomeAssistantTests: XCTestCase {
    private let bools = [false, true]

    private func binding(_ id: String = "climate.living_room", controlLocked: Bool = false) -> HABinding {
        HABinding(serverID: UUID(), entityID: id, controlLocked: controlLocked)
    }

    private func entity(_ id: String, _ state: String) -> HAEntity {
        HAEntity(id: id, name: "Test", state: state)
    }

    private func assertInvalid(
        _ binding: HABinding, visible: Bool = true, _ expected: HABindingError,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try binding.validate(visible: visible), file: file, line: line) {
            XCTAssertEqual($0 as? HABindingError, expected, file: file, line: line)
        }
        for locked in bools {
            XCTAssertNil(binding.target(preset: nil, locked: locked, visible: visible), file: file, line: line)
        }
    }

    // MARK: AC-006: permissions

    func testAC006MainPermissionMatrix() {
        for id in ["climate.living_room", "fan.bedroom"] {
            for locked in bools { for visible in bools { for control in bools {
                let valid = visible || !control
                let allowed = valid && (!locked || (visible && control))
                XCTAssertEqual(
                    binding(id, controlLocked: control).target(preset: nil, locked: locked, visible: visible),
                    allowed ? id : nil,
                    "\(id) locked=\(locked) visible=\(visible) control=\(control)"
                )
            } } }
        }
    }

    func testAC006PresetPermissionMatrix() {
        for locked in bools { for visible in bools { for control in bools {
            for presetVisible in bools { for presetControl in bools {
                var value = binding(controlLocked: control)
                value.presets[2] = HAPreset(
                    entityID: "scene.movie", title: "Movie",
                    visible: presetVisible, controlLocked: presetControl
                )
                let valid = (visible || !control) && (!presetControl || (visible && presetVisible))
                let unlockedOrPermitted = !locked || (visible && control && presetVisible && presetControl)
                XCTAssertEqual(
                    value.target(preset: 2, locked: locked, visible: visible),
                    valid && unlockedOrPermitted ? "scene.movie" : nil,
                    "locked=\(locked) flags=\(visible),\(control),\(presetVisible),\(presetControl)"
                )
            } }
        } } }
    }

    func testAC006LockedControlCannotOutliveVisibility() {
        assertInvalid(binding(controlLocked: true), visible: false, .lockedControlRequiresVisibility)

        var value = binding()
        value.presets[0] = HAPreset(entityID: "scene.a", title: "A", visible: false, controlLocked: true)
        assertInvalid(value, .presetLockedControlRequiresVisibility(slot: 0))

        value.presets[0]?.visible = true
        XCTAssertNoThrow(try value.validate(visible: true))
        assertInvalid(value, visible: false, .presetLockedControlRequiresVisibility(slot: 0))
    }

    // MARK: Entity and preset safety

    func testRejectsUnsafeMainEntities() {
        let ids = [
            "", "all", "*", "climate.*", "climate.all", "climate", "climate.", ".room", "climate.a.b",
            "Climate.room", "climate.Room", "climate.living room", "climate.café", "climate.room\n",
            "climate._room", "climate.room_", "climate.living__room", "climate.a,fan.b",
            "light.room", "switch.room", "lock.door", "scene.movie", "script.run"
        ]
        for id in ids { assertInvalid(binding(id), .invalidEntity) }
    }

    func testEntityLengthLimit() {
        let prefix = "climate."
        let longest = prefix + String(repeating: "a", count: 255 - prefix.count)
        XCTAssertNoThrow(try binding(longest).validate(visible: true))
        assertInvalid(binding(longest + "a"), .invalidEntity)
    }

    func testRejectsUnsafePresetEntities() {
        for id in ["all", "scene.*", "scene.all", "script.Run", "climate.other", "fan.other", "light.room"] {
            var value = binding()
            value.presets[3] = HAPreset(entityID: id, title: "Preset")
            assertInvalid(value, .invalidPresetEntity(slot: 3))
            XCTAssertNil(value.target(preset: 3, locked: false, visible: true))
        }
    }

    func testPresetsRequireClimate() {
        var value = binding("fan.bedroom")
        value.presets[0] = HAPreset(entityID: "scene.movie", title: "Movie")
        assertInvalid(value, .presetsRequireClimate)
    }

    func testPresetTitles() {
        var value = binding()
        for title in ["", " \n\t", String(repeating: "x", count: 17)] {
            value.presets[0] = HAPreset(entityID: "script.run", title: title)
            assertInvalid(value, .invalidPresetTitle(slot: 0))
        }
        for title in ["x", String(repeating: "é", count: 16)] {
            value.presets[0] = HAPreset(entityID: "script.run", title: title)
            XCTAssertNoThrow(try value.validate(visible: true))
        }
    }

    func testInvalidAndEmptySlotsFailClosed() {
        let value = binding()
        for slot in [Int.min, -1, 0, 5, 6, Int.max] {
            XCTAssertNil(value.target(preset: slot, locked: false, visible: true))
        }
    }

    func testPresetCountMustBeSix() {
        XCTAssertEqual(binding().presets.count, 6)
        for count in [0, 5, 7] {
            var value = binding()
            value.presets = Array(repeating: nil, count: count)
            assertInvalid(value, .invalidPresetCount)
        }
    }

    func testCodablePreservesSlots() throws {
        var value = binding(controlLocked: true)
        value.presets[5] = HAPreset(entityID: "script.run", title: "Run", visible: true, controlLocked: true)
        let decoded = try JSONDecoder().decode(HABinding.self, from: JSONEncoder().encode(value))
        XCTAssertEqual(decoded, value)
        XCTAssertEqual(decoded.target(preset: 5, locked: true, visible: true), "script.run")
    }

    // MARK: AC-015: explicit invocation

    func testAC015ExplicitToggleAndConfirmation() throws {
        let cases = [("fan.bedroom", ["on"]),
                     ("climate.room", ["cool", "heat", "heat_cool", "auto", "dry", "fan_only"])]
        for (id, activeStates) in cases {
            let off = entity(id, "off")
            let turnOn = try XCTUnwrap(HAInvocation(entity: off))
            XCTAssertEqual(turnOn.entityID, id)
            XCTAssertEqual(turnOn.domain, String(id.prefix { $0 != "." }))
            XCTAssertEqual(turnOn.service, "turn_on")
            XCTAssertEqual(turnOn.expectedOn, true)
            XCTAssertFalse(turnOn.confirmed(by: off))

            for state in activeStates {
                let active = entity(id, state)
                let turnOff = try XCTUnwrap(HAInvocation(entity: active))
                XCTAssertEqual(turnOff.service, "turn_off")
                XCTAssertEqual(turnOff.expectedOn, false)
                XCTAssertTrue(turnOn.confirmed(by: active))
                XCTAssertTrue(turnOff.confirmed(by: off))
                XCTAssertFalse(turnOff.confirmed(by: active))
            }
            for state in ["unknown", "unavailable", "", "invalid"] {
                XCTAssertNil(HAInvocation(entity: entity(id, state)))
                XCTAssertFalse(turnOn.confirmed(by: entity(id, state)))
            }
        }
    }

    func testAC015ConfirmationRequiresSameEntity() throws {
        let invocation = try XCTUnwrap(HAInvocation(entity: entity("fan.a", "off")))
        XCTAssertFalse(invocation.confirmed(by: entity("fan.b", "on")))
    }

    func testAC015SceneAndScriptAreRequestOnly() throws {
        let allowed = [("scene.movie", "unknown"), ("scene.movie", "2026-01-01T00:00:00+00:00"),
                       ("script.run", "off")]
        for (id, state) in allowed {
            let invocation = try XCTUnwrap(HAInvocation(entity: entity(id, state)))
            XCTAssertEqual(invocation.entityID, id)
            XCTAssertEqual(invocation.domain, String(id.prefix { $0 != "." }))
            XCTAssertEqual(invocation.service, "turn_on")
            XCTAssertNil(invocation.expectedOn)
            for result in ["on", "off", state] {
                XCTAssertFalse(invocation.confirmed(by: entity(id, result)))
            }
        }
        XCTAssertNil(HAInvocation(entity: entity("scene.movie", "unavailable")))
        for state in ["on", "unknown", "unavailable", ""] {
            XCTAssertNil(HAInvocation(entity: entity("script.run", state)))
        }
    }

    func testAC015RejectsUnsupportedInvocations() {
        for id in ["all", "fan.*", "fan.all", "Fan.room", "light.room", "switch.room", "lock.door"] {
            XCTAssertNil(HAInvocation(entity: entity(id, "off")), id)
        }
    }
}
