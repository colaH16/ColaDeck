// Tests/DeckCoreTests/HAWireTests.swift
import DeckCore
import Foundation
import XCTest

final class HAWireTests: XCTestCase {
    private func parse(_ json: String) throws -> HAIncoming {
        try HAIncoming.parse(Data(json.utf8))
    }

    private func assertMalformed(_ json: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try parse(json), file: file, line: line) {
            XCTAssertEqual($0 as? HAWireError, .malformedFrame, file: file, line: line)
        }
    }

    private func updated(_ timestamp: String) throws -> Date? {
        let message = try parse("""
        {"id":1,"type":"result","success":true,"result":[
          {"entity_id":"sensor.a","state":"1","last_updated":"\(timestamp)"}]}
        """)
        guard case .snapshot(_, let rows) = message else {
            XCTFail("Expected snapshot")
            return nil
        }
        return try XCTUnwrap(rows.first).updated
    }

    // MARK: AC-006 typed messages and entity state

    func testAC006_AuthPongAndUnknown() throws {
        XCTAssertEqual(try parse(#"{"type":"auth_required","ha_version":"2024.1.0"}"#), .challenge)
        XCTAssertEqual(try parse(#"{"type":"auth_ok"}"#), .authorized)
        XCTAssertEqual(try parse(#"{"type":"auth_invalid","message":"no"}"#), .denied)
        XCTAssertEqual(try parse(#"{"type":"pong","id":4}"#), .pong(4))
        XCTAssertEqual(try parse(#"{"type":"future","id":true}"#), .ignored)
        XCTAssertEqual(try parse(#"{"type":"event","id":1,"event":{"event_type":"other"}}"#), .ignored)
        XCTAssertEqual(try parse(#"{"type":"event","id":1,"event":null}"#), .ignored)
    }

    func testAC006_Results() throws {
        XCTAssertEqual(try parse(#"{"id":1,"type":"result","success":true}"#), .result(1, true))
        XCTAssertEqual(try parse(#"{"id":2,"type":"result","success":true,"result":null}"#), .result(2, true))
        XCTAssertEqual(try parse(#"{"id":3,"type":"result","success":true,"result":{"a":1}}"#), .result(3, true))
        XCTAssertEqual(try parse(#"{"id":4,"type":"result","success":false,"error":{"code":"x"}}"#),
                       .result(4, false))
        XCTAssertEqual(try parse(#"{"id":5,"type":"result","success":true,"result":[]}"#), .snapshot(5, []))
    }

    func testAC006_HeterogeneousSnapshot() throws {
        let message = try parse(#"""
        {"id":7,"type":"result","success":true,"result":[
          {"entity_id":"climate.demo","state":"heat","attributes":{
            "friendly_name":"Demo","hvac_modes":["off",null,3,"heat"],"nested":{"x":[1,null,true]}}},
          {"entity_id":"sun.sun","state":"below_horizon","attributes":null},
          {"entity_id":"light.demo","state":"on","attributes":{"friendly_name":42,"hvac_modes":"bad"}},
          {"entity_id":"switch.demo","state":"off","attributes":{"friendly_name":"  "}},
          null, 9, {"entity_id":"sensor.bad","state":null}, {"entity_id":"bad","state":"on"}
        ]}
        """#)
        XCTAssertEqual(message, .snapshot(7, [
            HAEntity(id: "climate.demo", name: "Demo", state: "heat", modes: ["off", "heat"]),
            HAEntity(id: "sun.sun", name: "sun.sun", state: "below_horizon"),
            HAEntity(id: "light.demo", name: "light.demo", state: "on"),
            HAEntity(id: "switch.demo", name: "switch.demo", state: "off"),
        ]))
    }

    func testAC006_ChangedAndRemoved() throws {
        XCTAssertEqual(try parse(#"""
        {"id":8,"type":"event","event":{"event_type":"state_changed","data":{
          "entity_id":"light.demo","old_state":null,"new_state":{"entity_id":"light.demo","state":"on"}}}}
        """#), .changed(8, "light.demo", HAEntity(id: "light.demo", name: "light.demo", state: "on")))
        XCTAssertEqual(try parse(#"""
        {"id":8,"type":"event","event":{"event_type":"state_changed","data":{
          "entity_id":"light.demo","new_state":null}}}
        """#), .changed(8, "light.demo", nil))
    }

    func testAC006_Timestamps() throws {
        let base = 1_704_164_645.0
        for text in ["2024-01-02T03:04:05Z", "2024-01-02T05:04:05+02:00", "2024-01-01T21:34:05-05:30"] {
            XCTAssertEqual(try updated(text), Date(timeIntervalSince1970: base), text)
        }
        let fractional = try XCTUnwrap(try updated("2024-01-02T03:04:05.123456+00:00"))
        XCTAssertEqual(fractional.timeIntervalSince1970, base + 0.123456, accuracy: 0.00001)
        XCTAssertEqual(try updated("2024-02-29T00:00:00Z"), Date(timeIntervalSince1970: 1_709_164_800))
        for text in ["", "2023-02-29T00:00:00Z", "2024-01-02T03:04:05", "2024-01-02T03:04:05.Z",
                     "2024-01-02T03:04:05.123456", "2024-01-02T25:04:05Z", "2024-01-02T03:04:05Zjunk"] {
            XCTAssertNil(try updated(text), text)
        }
    }

    // MARK: AC-014 malformed input and sanitized errors

    func testAC014_BogusIDs() {
        for id in ["true", "false", "null", "\"1\"", "1.5", "0", "-1", "99999999999999999999", "[]"] {
            assertMalformed("{\"id\":\(id),\"type\":\"result\",\"success\":true}")
            assertMalformed("{\"id\":\(id),\"type\":\"pong\"}")
            assertMalformed("""
            {"id":\(id),"type":"event","event":{"event_type":"state_changed",
             "data":{"entity_id":"light.a","new_state":null}}}
            """)
        }
        assertMalformed(#"{"type":"pong"}"#)
    }

    func testAC014_MalformedFrames() {
        for json in ["", "{", "[]", "null", "{}", #"{"type":1}"#,
                     #"{"id":1,"type":"result"}"#, #"{"id":1,"type":"result","success":1}"#] {
            assertMalformed(json)
        }
    }

    func testAC014_MalformedChanges() {
        for data in [
            #"{"entity_id":"light.a"}"#,
            #"{"new_state":null}"#,
            #"{"entity_id":"bad","new_state":null}"#,
            #"{"entity_id":"light.a","new_state":{"entity_id":"light.b","state":"on"}}"#,
            #"{"entity_id":"light.a","new_state":{"entity_id":"light.a"}}"#,
            #"{"entity_id":"light.a","new_state":false}"#,
        ] {
            assertMalformed("""
            {"id":1,"type":"event","event":{"event_type":"state_changed","data":\(data)}}
            """)
        }
    }

    func testAC014_ErrorsDoNotExposeInput() {
        XCTAssertThrowsError(try parse(#"{"type":"pong","id":"PRIVATE_MARKER"}"#)) {
            XCTAssertFalse(String(reflecting: $0).contains("PRIVATE_MARKER"))
            XCTAssertFalse($0.localizedDescription.contains("PRIVATE_MARKER"))
        }
    }

    func testAC014_OversizedFrame() {
        XCTAssertThrowsError(try HAIncoming.parse(Data(count: HAIncoming.maxFrameBytes + 1))) {
            XCTAssertEqual($0 as? HAWireError, .frameTooLarge)
        }
    }
}

// AC-006: keep units in both snapshot and live event paths.
extension HAWireTests {
    func testDisplayUnit() throws {
        let row = #"{"entity_id":"sensor.watt","state":"23.4","attributes":{"unit_of_measurement":"W"}}"#
        let snapshot = try parse(#"{"id":2,"type":"result","success":true,"result":[\#(row)]}"#)
        let event = try parse(#"{"id":1,"type":"event","event":{"event_type":"state_changed","data":{"entity_id":"sensor.watt","new_state":\#(row)}}}"#)
        guard case .snapshot(_, let rows) = snapshot, case .changed(_, _, let item) = event else {
            return XCTFail("Expected valid sensor rows")
        }
        XCTAssertEqual(rows.first?.displayState, "23.4 W")
        XCTAssertEqual(rows.first, item)
    }
}

// The server's settings supply the unit that climates leave out. Nothing else in them is kept.
extension HAWireTests {
    func testServerTemperatureUnit() throws {
        for unit in ["°C", "°F"] {
            let message = try parse(#"""
            {"id":3,"type":"result","success":true,"result":{"latitude":1.5,"location_name":"PRIVATE_MARKER",
             "unit_system":{"length":"km","temperature":"\#(unit)"}}}
            """#)
            XCTAssertEqual(message, .temperatureUnit(3, unit))
        }
        for units in ["null", "{}", "[]", #""°C""#, #"{"temperature":null}"#, #"{"temperature":1}"#,
                      #"{"temperature":"K"}"#, #"{"temperature":""}"#] {
            XCTAssertEqual(try parse(#"{"id":3,"type":"result","success":true,"result":{"unit_system":\#(units)}}"#),
                           .result(3, true), units)
        }
        XCTAssertEqual(try parse(#"""
        {"id":3,"type":"result","success":false,"result":{"unit_system":{"temperature":"°C"}}}
        """#), .result(3, false))
    }
}

// AC-015: sensitive states must be masked before they enter the entity catalog.
extension HAWireTests {
    func testPasswordModesAreRedactedInSnapshotAndEvent() throws {
        for domain in ["text", "input_text"] {
            for mode in [#""password""#, "null", "42", #""text""#] {
                let row = #"{"entity_id":"\#(domain).test","state":"synthetic-value","attributes":{"mode":\#(mode),"unit_of_measurement":"unit","friendly_name":"Entry"}}"#
                let a = try parse(#"{"id":2,"type":"result","success":true,"result":[\#(row)]}"#)
                let b = try parse(#"{"id":1,"type":"event","event":{"event_type":"state_changed","data":{"entity_id":"\#(domain).test","new_state":\#(row)}}}"#)
                guard case .snapshot(_, let rows) = a, case .changed(_, _, let item) = b else {
                    return XCTFail("Expected valid rows")
                }
                XCTAssertEqual(rows.first, item)
                XCTAssertTrue(item?.matches("entry") == true)
                XCTAssertEqual(item?.displayState, mode == #""text""# ? "synthetic-value unit" : "••••")
                if mode != #""text""# {
                    XCTAssertFalse(String(reflecting: a).contains("synthetic-value"))
                    XCTAssertNil(item?.unit)
                }
            }
        }
    }
}
