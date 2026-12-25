import DeckCore
import Foundation
import XCTest

// AC-006, AC-014: snapshot/event merge and stale or invalid events.
final class HAIndexTests: XCTestCase {
    private func light(_ state: String, _ time: Double?, id: String = "light.a") -> HAEntity {
        HAEntity(id: id, name: id, state: state, updated: time.map(Date.init(timeIntervalSince1970:)))
    }

    func testAC006BuffersEventsUntilSnapshotFinishes() {
        var index = HAIndex()
        index.beginSnapshot()
        XCTAssertFalse(index.update("light.a", entity: light("on", 20)))
        index.update("light.b", entity: nil)
        XCTAssertFalse(index.ready)
        XCTAssertTrue(index.rows.isEmpty)
        index.finishSnapshot([light("off", 10), light("on", 10, id: "light.b")])
        XCTAssertTrue(index.ready)
        XCTAssertEqual(index.rows, ["light.a": light("on", 20)])
        XCTAssertFalse(index.update("light.b", entity: light("on", 30, id: "light.b")))
    }

    func testAC006NewerSnapshotBeatsBufferAndDuplicatesKeepNewest() {
        var index = HAIndex()
        index.beginSnapshot()
        index.update("light.a", entity: light("old", 5))
        index.finishSnapshot([light("new", 20), light("older", 10)])
        XCTAssertEqual(index.rows["light.a"]?.state, "new")
    }

    func testAC014RejectsStaleUndatedAndMismatchedEvents() {
        var index = HAIndex()
        index.finishSnapshot([light("on", 20)])
        XCTAssertFalse(index.update("light.a", entity: light("off", 10)))
        XCTAssertFalse(index.update("light.a", entity: light("off", nil)))
        XCTAssertFalse(index.update("light.b", entity: light("off", 30)))
        XCTAssertEqual(index.rows, ["light.a": light("on", 20)])
        XCTAssertTrue(index.update("light.a", entity: light("off", 30)))
    }

    func testAC014TombstoneLastsUntilNextSnapshot() {
        var index = HAIndex()
        index.finishSnapshot([light("on", 10)])
        XCTAssertTrue(index.update("light.a", entity: nil))
        XCTAssertFalse(index.update("light.a", entity: light("on", 30)))
        index.beginSnapshot()
        index.finishSnapshot([light("on", 40)])
        XCTAssertEqual(index.rows["light.a"], light("on", 40))
        XCTAssertTrue(index.update("light.a", entity: light("off", 50)))
    }

    // MARK: Background reads

    private func report(_ state: String = "on", updated: Double? = 10, reported: Double?) -> HAEntity {
        HAEntity(id: "light.a", name: "light.a", state: state, updated: updated.map(Date.init(timeIntervalSince1970:)),
                 reported: reported.map(Date.init(timeIntervalSince1970:)))
    }

    func testRefreshOnlyMovesDatesForward() {
        var index = HAIndex()
        XCTAssertEqual(index.refreshDates([light("on", 10)]), [], "No snapshot yet")
        index.finishSnapshot([report(reported: 20)])
        for ignored in [report(reported: 20), report(reported: 19), report(reported: nil), report("off", reported: 30),
                        report("off", updated: 30, reported: 30), report(updated: 9, reported: 30),
                        report(updated: nil, reported: 30), light("on", 30, id: "light.b")] {
            XCTAssertEqual(index.refreshDates([ignored]), [])
            XCTAssertEqual(index.rows, ["light.a": report(reported: 20)])
        }
        XCTAssertEqual(index.refreshDates([report(reported: 30)]), ["light.a"])
        XCTAssertEqual(index.refreshDates([report(updated: 40, reported: nil)]), ["light.a"])
        XCTAssertEqual(index.rows["light.a"], report(updated: 40, reported: nil))

        index.update("light.a", entity: nil)
        XCTAssertEqual(index.refreshDates([report(reported: 50)]), [])
        XCTAssertTrue(index.rows.isEmpty)
        index.beginSnapshot()
        XCTAssertEqual(index.refreshDates([report(reported: 60)]), [])
    }

    func testRefreshWaitsForARunningSnapshot() {
        var index = HAIndex()
        index.finishSnapshot([report(reported: 20)])
        index.beginSnapshot()
        // The row is still there, so only the missing snapshot can hold the newer date back.
        XCTAssertEqual(index.refreshDates([report(reported: 30)]), [])
        XCTAssertEqual(index.rows, ["light.a": report(reported: 20)])
        index.finishSnapshot([report(reported: 20)])
        XCTAssertEqual(index.refreshDates([report(reported: 30)]), ["light.a"])
    }

    // MARK: Temperature unit

    func testServerUnitFillsOnlyMissingOnes() {
        func climate(_ id: String, _ value: Double?, unit: String? = nil, at time: Double = 10) -> HAEntity {
            HAEntity(id: id, name: id, state: "cool", updated: Date(timeIntervalSince1970: time),
                     currentTemperature: value, temperatureUnit: unit)
        }
        var index = HAIndex()
        index.finishSnapshot([climate("climate.a", 20), climate("climate.b", 70, unit: "°F"), climate("climate.c", nil),
                              light("on", 10)])
        XCTAssertTrue(index.setTemperatureUnit("°C"))
        XCTAssertFalse(index.setTemperatureUnit("°C"))
        XCTAssertEqual(index.rows.compactMapValues(\.serverTemperatureUnit), ["climate.a": "°C"])
        XCTAssertEqual(index.rows["climate.b"]?.temperatureUnit, "°F")

        XCTAssertFalse(index.update("climate.a", entity: climate("climate.a", 20)), "Nothing changed")
        XCTAssertTrue(index.update("climate.c", entity: climate("climate.c", 21, at: 11)))
        XCTAssertEqual(index.rows["climate.c"]?.serverTemperatureUnit, "°C")
        XCTAssertEqual(index.refreshDates([climate("climate.a", 20, at: 12)]), ["climate.a"])
        XCTAssertEqual(index.rows["climate.a"]?.serverTemperatureUnit, "°C")

        index.beginSnapshot()
        index.update("climate.a", entity: climate("climate.a", 22, at: 21))
        index.finishSnapshot([climate("climate.a", 20, at: 20), climate("climate.c", 21, at: 20)])
        XCTAssertEqual(index.rows["climate.a"]?.currentTemperature, 22)
        XCTAssertEqual(index.rows.compactMapValues(\.serverTemperatureUnit), ["climate.a": "°C", "climate.c": "°C"])
        XCTAssertTrue(index.setTemperatureUnit("°F"))
        XCTAssertEqual(index.rows.compactMapValues(\.serverTemperatureUnit), ["climate.a": "°F", "climate.c": "°F"])
    }
}
