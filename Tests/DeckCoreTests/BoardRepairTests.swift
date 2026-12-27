import Foundation
import XCTest
@testable import DeckCore

/// AC-033, AC-059. All files, including the evidence of the last successful save, are synthetic.
final class BoardRepairTests: XCTestCase {
    private typealias Object = [String: Any]
    private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private var url: URL { folder.appending(path: "board.json") }
    private var store: BoardStore { BoardStore(url: url) }
    private let board = Board(first: [Tile(title: "첫째", symbol: "star", colorIndex: 0),
                                     Tile(title: "둘째", symbol: "circle", colorIndex: 1)])

    override func setUpWithError() throws { try store.save(board) }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    @discardableResult
    private func damage(_ change: (inout Object) throws -> Void) throws -> Data {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? Object)
        var body = try XCTUnwrap(root["board"] as? Object)
        try change(&body)
        root["board"] = body
        let bytes = try JSONSerialization.data(withJSONObject: root)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: bytes)
        return bytes
    }

    private func damageKey(changingNeighbor: Bool = false) throws -> Data {
        try damage { body in
            var panels = try XCTUnwrap(body["panels"] as? [Object])
            var slots = try XCTUnwrap(panels[0]["slots"] as? [Any])
            slots[0] = "damaged"
            if changingNeighbor { slots[1] = NSNull() }
            panels[0]["slots"] = slots
            body["panels"] = panels
        }
    }

    func testProposalIsReadOnlyAndApprovalKeepsVerbatimOriginal() throws {
        let bytes = try damageKey()
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.save(board))
        let plan = try store.planRepair(from: board, trusted: true)
        XCTAssertEqual(plan.source, .init(panel: board.normalStart, index: 0))
        XCTAssertEqual(plan.destination, plan.source)
        XCTAssertFalse(plan.isFull)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["board.json"])
        let result = try store.applyRepair(plan, check: {})
        XCTAssertEqual(result, try board.validated())
        XCTAssertEqual(try store.load(), result)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let copy = try XCTUnwrap(files.first { $0.pathExtension == "backup" })
        XCTAssertEqual(try Data(contentsOf: copy), bytes)
        XCTAssertThrowsError(try store.applyRepair(plan, check: {}))
    }

    func testOldBackupAfterSwapRequiresChoiceAndKeepsNewPage() throws {
        var newer = board
        try newer.swapSlots(0, 1, on: newer.normalStart)
        _ = try newer.addPage()
        try store.save(newer)
        _ = try damageKey()
        let pending = try store.planRepair(from: board, trusted: true)
        XCTAssertTrue(pending.requiresSource)
        XCTAssertThrowsError(try store.applyRepair(pending, check: {}))
        let source = BoardRepair.Source(panel: board.normalStart, index: 1)
        let choice = try store.planRepair(from: board, trusted: true, source: source)
        XCTAssertFalse(choice.requiresSource)
        XCTAssertEqual(try store.applyRepair(choice, check: {}), newer)
    }

    func testNoRecommendationWithoutProofTrustOrUnchangedRemainder() throws {
        _ = try damageKey(changingNeighbor: true)
        XCTAssertTrue(try store.planRepair(from: board, trusted: true).requiresSource)
        try boardBytes().write(to: url, options: .atomic)
        _ = try damageKey()
        XCTAssertTrue(try store.planRepair(from: board, trusted: true).requiresSource)
        try boardBytes().write(to: url)
        try store.save(board)
        _ = try damageKey()
        XCTAssertTrue(try store.planRepair(from: board, trusted: false).requiresSource)
    }

    private func boardBytes() throws -> Data { try StoredBoard.encode(board.validated()) }

    func testSettingAndPanelStayNarrow() throws {
        try damage { $0["timing"] = "damaged" }
        let timing = try store.planRepair(from: board, trusted: true)
        XCTAssertFalse(timing.isFull)
        _ = try store.applyRepair(timing, check: {})
        var current = board
        let extra = try current.addPage()
        try store.save(current)
        try damage { body in
            var panels = try XCTUnwrap(body["panels"] as? [Object])
            panels[0]["slots"] = []
            body["panels"] = panels
        }
        let plan = try store.planRepair(from: board, trusted: true)
        XCTAssertFalse(plan.isFull)
        XCTAssertTrue(plan.requiresExpandedConsent)
        XCTAssertEqual(plan.board?.pages.last, extra)
    }

    func testDuplicateIDRequiresFullAndNewerOrHealthyFileIsRefused() throws {
        XCTAssertThrowsError(try store.planRepair(from: board, trusted: true, full: true))
        try damage { $0["pages"] = [self.board.normalStart.uuidString, self.board.normalStart.uuidString] }
        let plan = try store.planRepair(from: board, trusted: true)
        XCTAssertTrue(plan.isFull)
        XCTAssertTrue(plan.requiresExpandedConsent)
        for raw in [#"{"version":7,"board":{}}"#, #"{"board":{}}"#, "{"] {
            let bytes = Data(raw.utf8)
            try bytes.write(to: url)
            XCTAssertThrowsError(try store.planRepair(from: board, trusted: true, full: true))
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    func testLockConflictAndUnverifiedCopyStopBeforeRename() throws {
        let bytes = try damageKey()
        let plan = try store.planRepair(from: board, trusted: true)
        var checks = 0
        XCTAssertThrowsError(try store.applyRepair(plan) {
            checks += 1
            if checks == 2 { throw CancellationError() }
        })
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let folder = self.folder, url = self.url
        let broken = BoardStore(url: url) {
            let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            let copy = try XCTUnwrap(files.first { $0.pathExtension == "backup" })
            try Data().write(to: copy)
        }
        XCTAssertThrowsError(try broken.applyRepair(plan, check: {}))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let changed = Data("other".utf8)
        try changed.write(to: url)
        XCTAssertThrowsError(try store.applyRepair(plan, check: {}))
        XCTAssertEqual(try Data(contentsOf: url), changed)
    }
}

extension BoardRepairTests {
    func testLockImmediatelyAfterExchangeRestoresOriginalAndProof() throws {
        let bytes = try damageKey()
        let plan = try store.planRepair(from: board, trusted: true)
        var checks = 0
        XCTAssertThrowsError(try store.applyRepair(plan) {
            checks += 1
            if checks == 3 {
                XCTAssertNotEqual(try Data(contentsOf: self.url), bytes)
                throw CancellationError()
            }
        })
        XCTAssertEqual(checks, 3)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertEqual(try store.planRepair(from: board, trusted: true), plan)
    }

    func testSharedFolderDamageShowsUsersAndPreservesBothLinks() throws {
        var current = board
        let other = try current.addPage()
        let folder = try current.createFolder(name: "공용")
        var key = Entry(tile: Tile(title: "폴더", symbol: "folder", colorIndex: 0), kind: .folder)
        key.child = folder
        try current.set(key, at: 2, on: current.normalStart)
        try current.set(key, at: 3, on: other)
        try store.save(current)
        try damage { body in
            var panels = try XCTUnwrap(body["panels"] as? [Object])
            let offset = try XCTUnwrap(panels.firstIndex { $0["id"] as? String == folder.uuidString })
            panels[offset]["slots"] = []
            body["panels"] = panels
        }
        let plan = try store.planRepair(from: current, trusted: true)
        XCTAssertFalse(plan.isFull)
        XCTAssertTrue(plan.requiresExpandedConsent)
        XCTAssertTrue(plan.summary.contains("3번"))
        XCTAssertTrue(plan.summary.contains("4번"))
        XCTAssertEqual(try store.applyRepair(plan, check: {}), current)
    }

    func testUnknownBackupCannotGrantExecutionOrLockAccess() throws {
        var current = board
        var entry = try XCTUnwrap(current.slots(current.normalStart)[0])
        entry.visible = true
        entry.action = .obs(.record)
        try current.set(entry, at: 0, on: current.normalStart)
        try store.save(current)
        _ = try damageKey()
        let source = BoardRepair.Source(panel: current.normalStart, index: 0)
        let plan = try store.planRepair(from: current, trusted: false, source: source)
        let result = try XCTUnwrap(plan.board?.slots(current.normalStart)[0])
        XCTAssertFalse(result.visible)
        XCTAssertNil(result.action)
        let trusted = try store.planRepair(from: current, trusted: true)
        XCTAssertEqual(trusted.board, current)
    }
}

extension BoardRepairTests {
    func testDamagedLegacyFileRemainsUntouchedEvenWhenRestoringFullBoard() throws {
        let legacy = folder.appending(path: "layout.json")
        try FileManager.default.moveItem(at: url, to: legacy)
        let bytes = Data(#"{"layout":null,"version":1}"#.utf8)
        try bytes.write(to: legacy)
        let plan = try store.planRepair(from: board, trusted: false)
        XCTAssertTrue(plan.isFull)
        XCTAssertTrue(plan.requiresExpandedConsent)
        _ = try store.applyRepair(plan, check: {})
        XCTAssertEqual(try store.load(), plan.board)
        XCTAssertEqual(try Data(contentsOf: legacy), bytes)
    }

    func testMatchingFolderIDWithDifferentContentsIsNotTheSameKey() throws {
        var old = board
        let folder = try old.createFolder(name: "폴더")
        var key = Entry(tile: Tile(title: "열기", symbol: "folder", colorIndex: 0))
        key.action = .folder(folder)
        try old.set(key, at: 0, on: old.normalStart)
        var newer = old
        try newer.set(old.slots(old.normalStart)[1], at: 1, on: folder)
        try store.save(newer)
        _ = try damageKey()
        XCTAssertTrue(try store.planRepair(from: old, trusted: true).requiresSource)
        let source = BoardRepair.Source(panel: old.normalStart, index: 0)
        XCTAssertThrowsError(try store.planRepair(from: old, trusted: true, source: source))
        XCTAssertEqual(try store.planRepair(from: newer, trusted: true).source, source)
    }
}
