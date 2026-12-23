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
}
