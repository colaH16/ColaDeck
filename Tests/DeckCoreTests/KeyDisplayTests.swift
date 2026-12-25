import Foundation
import XCTest
@testable import DeckCore

/// What a `KeyDisplay` accepts and shows. All entities are synthetic.
final class KeyDisplayTests: XCTestCase {
    private let server = UUID()
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Helpers

    private func display(
        _ kind: DisplayKind, _ id: String = "sensor.a", attribute: String? = nil, threshold: Int? = nil
    ) -> KeyDisplay {
        KeyDisplay(kind: kind, serverID: server, entityID: id, attribute: attribute, thresholdHours: threshold)
    }

    private func entity(
        _ state: String, _ unit: String? = nil, _ deviceClass: String? = nil, id: String = "sensor.a",
        age: Double? = 0, reported: Double? = nil
    ) -> HAEntity {
        HAEntity(id: id, name: "Test", state: state, updated: age.map { now.addingTimeInterval(-$0) },
                 unit: unit, deviceClass: deviceClass, reported: reported.map { now.addingTimeInterval(-$0) })
    }

    private func climate(
        _ state: String = "cool", temperature: Double? = nil, humidity: Double? = nil, unit: String? = nil,
        age: Double = 0, reported: Double? = nil
    ) -> HAEntity {
        HAEntity(id: "climate.a", name: "Test", state: state, updated: now.addingTimeInterval(-age),
                 currentTemperature: temperature, currentHumidity: humidity, temperatureUnit: unit,
                 reported: reported.map { now.addingTimeInterval(-$0) })
    }

    private func assertText(
        _ display: KeyDisplay, _ entity: HAEntity?, _ expected: String, line: UInt = #line
    ) {
        XCTAssertEqual(display.text(entity: entity, connected: true, now: now), expected, line: line)
    }

    // MARK: - Contract

    func testDefaultsAndStoredForm() throws {
        let value = display(.filterAlert, threshold: 300)
        XCTAssertFalse(value.showLocked)
        XCTAssertEqual(try JSONDecoder().decode(KeyDisplay.self, from: JSONEncoder().encode(value)), value)
        XCTAssertEqual(DisplayKind.allCases.map(\.rawValue),
                       ["sensor", "temperature", "humidity", "filterHours", "filterAlert"])

        // Only the source is stored, never a value read from it.
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
        let fields = try XCTUnwrap(object as? [String: Any]).keys.sorted()
        XCTAssertEqual(fields, ["entityID", "kind", "serverID", "showLocked", "thresholdHours"])
    }

    func testEverySourceChangeResetsLockedPermission() {
        var start = display(.filterAlert, threshold: 300)
        start.showLocked = true
        let changes: [(inout KeyDisplay) -> Void] = [
            { $0.kind = .sensor }, { $0.serverID = UUID() }, { $0.entityID = "sensor.b" },
            { $0.attribute = "current_humidity" }, { $0.thresholdHours = 301 }, { $0.thresholdHours = nil },
        ]
        for (index, change) in changes.enumerated() {
            var value = start
            change(&value)
            XCTAssertFalse(value.showLocked, "\(index)")
            value.showLocked = true
            XCTAssertTrue(value.showLocked, "\(index): opting in again must work")
        }
        var same = start
        same.entityID = start.entityID
        same.thresholdHours = start.thresholdHours
        XCTAssertEqual(same, start)
    }

    // MARK: - Source compatibility

    func testAcceptsOnlySourcesThatMeasureTheKind() {
        let cases: [(KeyDisplay, HAEntity, Bool)] = [
            (display(.temperature), entity("20", "°C", "temperature"), true),
            (display(.temperature), entity("68", "°F"), true),
            (display(.temperature), entity("293", "K", "temperature"), false),
            (display(.temperature), entity("20", nil, "temperature"), false),
            (display(.temperature), entity("20", "°C", "temperature_delta"), false),
            (display(.humidity), entity("45", "%", "humidity"), true),
            (display(.humidity), entity("45", "%", "battery"), false),
            (display(.humidity), entity("45", "%"), false),
            (display(.filterHours), entity("45", "h", "duration"), true),
            (display(.filterHours), entity("45", "min"), true),
            (display(.filterHours), entity("45", "kWh"), false),
            (display(.filterHours), entity("45", "h", "energy"), false),
            (display(.filterHours), entity("45"), false),
            (display(.filterAlert, threshold: 10), entity("45", "h"), true),
            (display(.filterAlert), entity("45", "h"), true),
            (display(.filterAlert), entity("45", "%"), false),
            (display(.sensor), entity("anything"), true),
        ]
        for (index, item) in cases.enumerated() {
            XCTAssertEqual(item.0.accepts(item.1), item.2, "\(index)")
        }
        // Availability is a matter of the current state, not of the source.
        XCTAssertTrue(display(.temperature).accepts(entity("unavailable", "°C", "temperature", age: 1e9)))
        XCTAssertFalse(display(.sensor, "sensor.b").accepts(entity("1")), "Another entity")
    }

    func testBinarySignalsAndClimateAttributes() {
        let signal = display(.filterAlert, "binary_sensor.a")
        for (deviceClass, expected) in [(nil, true), ("problem", true), ("door", false)] as [(String?, Bool)] {
            XCTAssertEqual(signal.accepts(entity("off", nil, deviceClass, id: "binary_sensor.a")), expected)
        }
        let temperature = display(.temperature, "climate.a", attribute: "current_temperature")
        XCTAssertTrue(temperature.accepts(climate(unit: "°C")))
        XCTAssertFalse(temperature.accepts(climate(temperature: 20)), "The unit is never guessed")
        XCTAssertTrue(display(.humidity, "climate.a", attribute: "current_humidity").accepts(climate()))
    }

    func testFieldsMustFitTogether() {
        let valid = [
            display(.sensor), display(.sensor, "binary_sensor.a"), display(.temperature), display(.humidity),
            display(.temperature, "climate.a", attribute: "current_temperature"),
            display(.humidity, "climate.a", attribute: "current_humidity"),
            display(.filterHours), display(.filterAlert), display(.filterAlert, "binary_sensor.a"),
            display(.filterAlert, threshold: 1), display(.filterAlert, threshold: .max),
        ]
        for item in valid { XCTAssertTrue(item.isValid, "\(item)") }
        let invalid = [
            display(.sensor, "light.a"), display(.sensor, "climate.a"), display(.sensor, "sensor.A"),
            display(.sensor, "sensor"), display(.sensor, ""), display(.sensor, attribute: "x"),
            display(.sensor, threshold: 1),
            display(.temperature, "climate.a"), display(.temperature, "climate.a", attribute: "temperature"),
            display(.temperature, "climate.a", attribute: "current_humidity"),
            display(.temperature, attribute: "current_temperature"), display(.temperature, threshold: 1),
            display(.temperature, "binary_sensor.a"), display(.temperature, "number.a"),
            display(.humidity, "climate.a", attribute: "current_temperature"),
            display(.filterHours, "binary_sensor.a"), display(.filterHours, threshold: 1),
            display(.filterAlert, "binary_sensor.a", threshold: 1),
            display(.filterAlert, threshold: 0), display(.filterAlert, threshold: -1),
            display(.filterAlert, attribute: "x"),
        ]
        for item in invalid { XCTAssertFalse(item.isValid, "\(item)") }
    }

    // MARK: - Text

    func testMeasuredValues() {
        for (state, text) in [("23.44", "23.4°C"), ("23.0", "23°C"), ("0", "0°C"), ("-0.04", "0°C"), ("-5.5", "-5.5°C")] {
            assertText(display(.temperature), entity(state, "°C", "temperature"), text)
        }
        assertText(display(.temperature), entity("73.4", "°F"), "73.4°F")
        assertText(display(.humidity), entity("0", "%", "humidity"), "0%")
        assertText(display(.humidity), entity("45.25", "%", "humidity"), "45.3%")
        assertText(display(.filterHours), entity("0", "h"), "0시간")
        assertText(display(.filterHours), entity("1234.5", "h"), "1234.5시간")
        assertText(display(.filterHours), entity("90", "min"), "1.5시간")

        let temperature = display(.temperature, "climate.a", attribute: "current_temperature")
        assertText(temperature, climate(temperature: 22.5, unit: "°C"), "22.5°C")
        assertText(temperature, climate("off", temperature: 0, unit: "°F"), "0°F")
        assertText(temperature, climate(unit: "°C"), "확인 불가")
        let humidity = display(.humidity, "climate.a", attribute: "current_humidity")
        assertText(humidity, climate(humidity: 51), "51%")
        assertText(humidity, climate(humidity: 101), "확인 불가")
        assertText(humidity, climate("unavailable", humidity: 51), "확인 불가")
    }

    func testUnusableStatesAreNeverShownAsValues() {
        for state in ["", "unknown", "unavailable", "nan", "inf", "0x10", "1,5", " 5", "warm", "1e999"] {
            assertText(display(.temperature), entity(state, "°C"), "확인 불가")
            assertText(display(.humidity), entity(state, "%", "humidity"), "확인 불가")
            assertText(display(.filterHours), entity(state, "h"), "확인 불가")
            assertText(display(.filterAlert, threshold: 1), entity(state, "h"), "확인 불가")
            assertText(display(.filterAlert), entity(state, "h"), "확인 불가")
            assertText(display(.filterAlert, "binary_sensor.a"), entity(state, id: "binary_sensor.a"), "확인 불가")
            assertText(display(.sensor), entity(state, "W"), "확인 불가")
        }
        assertText(display(.temperature), entity("-274", "°C"), "확인 불가")
        assertText(display(.humidity), entity("-1", "%", "humidity"), "확인 불가")
        assertText(display(.filterHours), entity("-1", "h"), "확인 불가")
        assertText(display(.filterHours), entity("1e300", "h"), "확인 불가")
        for kind in DisplayKind.allCases {
            assertText(display(kind), nil, "확인 불가")
            assertText(display(kind), entity("5", "°C", id: "sensor.b"), "확인 불가")
            XCTAssertEqual(display(kind).text(entity: entity("5", "h"), connected: false, now: now), "미연결")
            XCTAssertEqual(display(kind).text(entity: nil, connected: false, now: now), "미연결")
        }
        assertText(display(.temperature), entity("5", "%"), "확인 불가")
    }

    // MARK: - Freshness

    private let day = 86_400.0

    private struct Reading {
        let display: KeyDisplay
        let state: String
        var unit: String? = nil
        var deviceClass: String? = nil
        /// Shown while the state is fresh.
        let text: String
    }

    /// Every kind of entity state, with zeros that must stay distinct from a missing value.
    private var readings: [Reading] {
        let signal = "binary_sensor.a"
        return [
            Reading(display: display(.sensor), state: "0", unit: "W", text: "0 W"),
            Reading(display: display(.sensor), state: "idle", text: "idle"),
            Reading(display: display(.sensor, signal), state: "off", text: "꺼짐"),
            Reading(display: display(.temperature), state: "0", unit: "°C", text: "0°C"),
            Reading(display: display(.humidity), state: "0", unit: "%", deviceClass: "humidity", text: "0%"),
            Reading(display: display(.filterHours), state: "0", unit: "h", text: "0시간"),
            Reading(display: display(.filterAlert, threshold: 300), state: "0", unit: "h", text: "정상"),
            Reading(display: display(.filterAlert, threshold: 300), state: "300", unit: "h", text: "교체 필요"),
            Reading(display: display(.filterAlert), state: "0", unit: "h", text: "기준 미설정"),
            Reading(display: display(.filterAlert, signal), state: "off", text: "정상"),
            Reading(display: display(.filterAlert, signal), state: "on", text: "교체 필요"),
        ]
    }

    private func assertReadings(age: Double?, reported: Double? = nil, fresh: Bool, line: UInt = #line) {
        for item in readings {
            let source = entity(item.state, item.unit, item.deviceClass, id: item.display.entityID,
                                age: age, reported: reported)
            XCTAssertEqual(item.display.text(entity: source, connected: true, now: now),
                           fresh ? item.text : "확인 불가", "\(item.display.kind) \(item.state)", line: line)
            XCTAssertEqual(item.display.text(entity: source, connected: false, now: now), "미연결", line: line)
        }
    }

    func testEveryKindGoesStaleAfterADay() {
        for age in [0, day, -day] { assertReadings(age: age, fresh: true) }
        for age in [day + 1, 100 * day, -day - 1] { assertReadings(age: age, fresh: false) }
        assertReadings(age: nil, fresh: true) // Nothing shows that an undated state is old.
    }

    func testLastReportDecidesFreshness() {
        // An unused filter keeps its state for months while its sensor still reports.
        assertReadings(age: 100 * day, reported: 60, fresh: true)
        assertReadings(age: 100 * day, reported: day, fresh: true)
        assertReadings(age: 100 * day, reported: day + 1, fresh: false)
        assertReadings(age: 0, reported: -day - 1, fresh: false)
        assertReadings(age: nil, reported: 0, fresh: true)
        assertReadings(age: nil, reported: day + 1, fresh: false)
    }

    func testClimateAttributesFollowTheSameLimit() {
        let temperature = display(.temperature, "climate.a", attribute: "current_temperature")
        let humidity = display(.humidity, "climate.a", attribute: "current_humidity")
        for (age, reported, fresh) in [(day, nil, true), (day + 1, nil, false), (100 * day, 60, true),
                                       (100 * day, day + 1, false)] as [(Double, Double?, Bool)] {
            let source = climate(temperature: 0, humidity: 0, unit: "°C", age: age, reported: reported)
            assertText(temperature, source, fresh ? "0°C" : "확인 불가")
            assertText(humidity, source, fresh ? "0%" : "확인 불가")
        }
    }

    func testRecentReportDoesNotReviveAnUnusableState() {
        for state in ["unavailable", "unknown", ""] {
            assertText(display(.filterAlert, "binary_sensor.a"),
                       entity(state, id: "binary_sensor.a", age: 100 * day, reported: 0), "확인 불가")
            assertText(display(.filterHours), entity(state, "h", age: 100 * day, reported: 0), "확인 불가")
        }
    }

    func testIndexStillOrdersByUpdatedOnly() {
        let id = "binary_sensor.a"
        let signal = display(.filterAlert, id)
        var index = HAIndex()
        index.beginSnapshot()
        index.finishSnapshot([entity("off", id: id, age: 100 * day)])
        assertText(signal, index.rows[id], "확인 불가")
        XCTAssertTrue(index.update(id, entity: entity("off", id: id, age: 100 * day, reported: 0)))
        assertText(signal, index.rows[id], "정상")
        // A late report cannot bring back an older state.
        XCTAssertFalse(index.update(id, entity: entity("on", id: id, age: 101 * day, reported: 0)))
        assertText(signal, index.rows[id], "정상")
    }

    // MARK: - Alerts and generic sensors

    func testFilterAlert() {
        for (state, unit, text) in [("0", "h", "정상"), ("299.99", "h", "정상"), ("300", "h", "교체 필요"),
                                    ("17999", "min", "정상"), ("18000", "min", "교체 필요")] {
            assertText(display(.filterAlert, threshold: 300), entity(state, unit), text)
        }
        assertText(display(.filterAlert), entity("5000", "h"), "기준 미설정")
        let signal = display(.filterAlert, "binary_sensor.a")
        assertText(signal, entity("on", nil, "problem", id: "binary_sensor.a"), "교체 필요")
        assertText(signal, entity("off", id: "binary_sensor.a"), "정상")
        assertText(display(.filterAlert, "binary_sensor.a", threshold: 5), entity("on", id: "binary_sensor.a"), "확인 불가")
    }

    func testGenericSensorTextIsShortAndSingleLine() {
        assertText(display(.sensor), entity("0", "W"), "0 W")
        assertText(display(.sensor), entity("23.40", "W"), "23.40 W")
        assertText(display(.sensor), entity("45", "%"), "45%")
        assertText(display(.sensor), entity("23.456789012", "W"), "23.4568 W")
        assertText(display(.sensor), entity("0.00000000012", "W"), "1.2e-10 W")
        assertText(display(.sensor), entity("a\n\u{202E}b"), "a b")
        assertText(display(.sensor), entity("nan"), "확인 불가")
        assertText(display(.sensor), entity(" \n"), "확인 불가")
        assertText(display(.sensor), entity("abcdefghijklmnopqrst"), "abcdefghijklmno…")
        assertText(display(.sensor, "binary_sensor.a"), entity("on", id: "binary_sensor.a"), "켜짐")

        let marks = "a" + String(repeating: "\u{0301}", count: 5000)
        for item in [entity(marks), entity("1", marks), entity(String(repeating: "9", count: 300), marks)] {
            let text = display(.sensor).text(entity: item, connected: true, now: now)
            XCTAssertLessThanOrEqual(text.unicodeScalars.count, 24)
        }
    }

    // MARK: - Wire

    private func parse(_ row: String) throws -> HAEntity {
        let snapshot = try HAIncoming.parse(Data(#"{"id":1,"type":"result","success":true,"result":[\#(row)]}"#.utf8))
        guard case .snapshot(_, let rows) = snapshot else { throw HAWireError.malformedFrame }
        return try XCTUnwrap(rows.first)
    }

    func testWireDatesDecideFreshness() throws {
        // `now` is 2027-01-15T08:00:00Z.
        let recent = #""2027-01-15T07:00:00.123456+00:00""#
        let old = #""2026-10-07T08:00:00+00:00""#
        let future = #""2027-01-17T08:00:00+00:00""#
        var cases: [(updated: String?, reported: String?, fresh: Bool)] = [
            (recent, nil, true), (old, nil, false), (future, nil, false), (nil, nil, true),
            (old, recent, true), (old, old, false), (recent, old, false), (recent, future, false),
            (nil, recent, true), (nil, old, false),
        ]
        // A malformed date counts as missing: the other one decides, if there is one.
        for bad in ["\"\"", #""soon""#, #""2027-01-15T07:00:00""#, #""2027-02-30T07:00:00Z""#, "null", "5", "{}"] {
            cases += [(recent, bad, true), (old, bad, false), (bad, recent, true), (bad, old, false), (bad, bad, true)]
        }
        for item in cases {
            let dates = (item.updated.map { #","last_updated":\#($0)"# } ?? "")
                + (item.reported.map { #","last_reported":\#($0)"# } ?? "")
            let signal = try parse(#"{"entity_id":"binary_sensor.a","state":"off"\#(dates)}"#)
            XCTAssertEqual(display(.filterAlert, "binary_sensor.a").text(entity: signal, connected: true, now: now),
                           item.fresh ? "정상" : "확인 불가", dates)
            let hours = try parse(
                #"{"entity_id":"sensor.a","state":"0","attributes":{"unit_of_measurement":"h"}\#(dates)}"#)
            XCTAssertEqual(display(.filterHours).text(entity: hours, connected: true, now: now),
                           item.fresh ? "0시간" : "확인 불가", dates)
        }
    }

    func testWireKeepsBothDates() throws {
        let item = try parse(#"""
        {"entity_id":"sensor.a","state":"1","last_updated":"2027-01-14T08:00:00Z","last_reported":"2027-01-15T08:00:00Z"}
        """#)
        XCTAssertEqual(item.updated, now.addingTimeInterval(-day))
        XCTAssertEqual(item.reported, now)
    }

    func testWireKeepsOnlyMeasuredClimateAttributes() throws {
        let item = try parse(#"""
        {"entity_id":"climate.a","state":"cool","attributes":{"current_temperature":21.5,"current_humidity":40,
         "temperature":18,"humidity":55,"temperature_unit":"°C","device_class":"x"}}
        """#)
        XCTAssertEqual(item, HAEntity(id: "climate.a", name: "climate.a", state: "cool", currentTemperature: 21.5,
                                      currentHumidity: 40, temperatureUnit: "°C"))
        let targetsOnly = try parse(#"{"entity_id":"climate.a","state":"cool","attributes":{"temperature":18,"humidity":55}}"#)
        XCTAssertEqual(targetsOnly, HAEntity(id: "climate.a", name: "climate.a", state: "cool"))
    }

    func testWireDropsMalformedForeignAndPrivateAttributes() throws {
        for value in ["null", "true", #""21""#, "[21]"] {
            let item = try parse(#"""
            {"entity_id":"climate.a","state":"cool","attributes":{"current_temperature":\#(value),"current_humidity":\#(value)}}
            """#)
            XCTAssertEqual(item, HAEntity(id: "climate.a", name: "climate.a", state: "cool"), value)
        }
        let fields = #""device_class":"humidity","current_temperature":21,"current_humidity":40,"temperature_unit":"°C""#
        let sensor = try parse(#"{"entity_id":"sensor.a","state":"5","attributes":{\#(fields)}}"#)
        XCTAssertEqual(sensor, HAEntity(id: "sensor.a", name: "sensor.a", state: "5", deviceClass: "humidity"))
        let light = try parse(#"{"entity_id":"light.a","state":"on","attributes":{\#(fields)}}"#)
        XCTAssertEqual(light, HAEntity(id: "light.a", name: "light.a", state: "on"))
        for id in ["sensor.a", "climate.a"] {
            let hidden = try parse(#"{"entity_id":"\#(id)","state":"secret","attributes":{"mode":"password",\#(fields)}}"#)
            XCTAssertEqual(hidden, HAEntity(id: id, name: id, state: "••••"))
        }
    }
}
