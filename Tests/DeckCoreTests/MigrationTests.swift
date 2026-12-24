import XCTest
import Foundation
import DeckCore

/// AC-022: v2 boards upgrade to v3 only when needed, with a backup and no downgrade.
final class MigrationTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "MigrationTests-\(UUID().uuidString)")
    private var url: URL { folder.appending(path: "board.json") }
    private var store: BoardStore { BoardStore(url: url) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: - Helpers

    private func board(_ title: String = "A", action: OBSAction? = nil) throws -> Board {
        let tile = Tile(title: title, symbol: "star", colorIndex: 0)
        var board = Board(first: [tile])
        var entry = Entry(tile: tile)
        entry.obs = action
        let page = board.normalStart
        try board.set(entry, at: 0, on: page)
        return board
    }

    private func action(_ board: Board) -> OBSAction? {
        board.slots(board.normalStart)[0]?.obs
    }

    private func object(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func storedVersion() throws -> Int? {
        try object(Data(contentsOf: url))["version"] as? Int
    }

    private func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path(percentEncoded: false))
    }

    private func backups() throws -> [URL] {
        try names().filter { $0.hasSuffix(".backup") }.map { folder.appending(path: $0) }
    }

    /// Builds a file from a real saved board, with extra fields on its first key and root.
    private func fixture(
        _ source: Board, entry extra: [String: Any] = [:], root rootExtra: [String: Any] = [:]
    ) throws -> Data {
        let scratch = folder.appending(path: "fixture.json")
        defer { try? FileManager.default.removeItem(at: scratch) }
        try BoardStore(url: scratch).save(source)
        var root = try object(Data(contentsOf: scratch))
        var board = try XCTUnwrap(root["board"] as? [String: Any])
        var panels = try XCTUnwrap(board["panels"] as? [[String: Any]])
        var slots = try XCTUnwrap(panels[0]["slots"] as? [Any])
        var entry = try XCTUnwrap(slots[0] as? [String: Any])
        entry.merge(extra) { $1 }
        slots[0] = entry
        panels[0]["slots"] = slots
        board["panels"] = panels
        root["board"] = board
        root.merge(rootExtra) { $1 }
        return try JSONSerialization.data(withJSONObject: root)
    }

    // MARK: - Migration

    func testUpgradeHappensOnceWithExactPrivateBackupAndNoDowngrade() throws {
        try fixture(board(), entry: ["launchOBS": true]).write(to: url)
        let loaded = try store.load()
        XCTAssertEqual(action(loaded), .launch)

        try store.save(loaded, replacing: loaded)
        XCTAssertEqual(try storedVersion(), 2)
        XCTAssertEqual(try backups(), [])

        // Formatting differs from encoder output, so only a byte copy can match.
        let original = try JSONSerialization.data(
            withJSONObject: object(Data(contentsOf: url)), options: [.prettyPrinted, .sortedKeys]
        )
        try original.write(to: url)
        let recording = try board(action: .record)
        try store.save(recording, replacing: loaded)
        XCTAssertEqual(try storedVersion(), 3)
        XCTAssertEqual(try store.load(), recording)
        let backup = try XCTUnwrap(backups().first)
        XCTAssertEqual(try Data(contentsOf: backup), original)
        let attributes = try FileManager.default.attributesOfItem(atPath: backup.path(percentEncoded: false))
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)

        let cleared = try board()
        try store.save(cleared, replacing: recording)
        XCTAssertEqual(try storedVersion(), 3)
        XCTAssertEqual(try store.load(), cleared)
        XCTAssertEqual(try backups(), [backup])
        XCTAssertEqual(try names().count, 2, "Staging files must be removed")
    }

    func testEveryActionRoundTrips() throws {
        for value in OBSAction.allCases {
            let expected = try board(action: value)
            try store.save(expected)
            XCTAssertEqual(try store.load(), expected)
        }
    }

    func testLegacyFalseAndNullFieldsAreAccepted() throws {
        try fixture(board(), entry: ["launchOBS": false, "ha": NSNull(), "discord": NSNull()]).write(to: url)
        XCTAssertEqual(try store.load(), try board())
    }

    /// Without a board file, the LayoutStore fallback is the expected starting point.
    func testMissingBoardUsesFallbackAndCreatesNoBackup() throws {
        let start = try store.load()
        XCTAssertThrowsError(try store.save(board("Edited"), replacing: board("Other"))) {
            XCTAssertEqual($0 as? BoardStoreError, .conflict)
        }
        XCTAssertEqual(try names(), [])

        try store.save(board("Edited"), replacing: start)
        XCTAssertEqual(try storedVersion(), 2)
        try FileManager.default.removeItem(at: url)

        try store.save(board(action: .buffer), replacing: start)
        XCTAssertEqual(try storedVersion(), 3)
        XCTAssertEqual(try backups(), [])
    }

    // MARK: - Rejection

    func testInvalidFilesAreRejectedAndNeverOverwritten() throws {
        let plain = try board(), recording = try board(action: .record)
        let invalid: [(String, Data)] = [
            ("corrupt", Data("{".utf8)),
            ("future version", try fixture(plain, root: ["version": 4])),
            ("unknown root field", try fixture(plain, root: ["extra": 1])),
            ("unknown v2 field", try fixture(plain, entry: ["extra": "x"])),
            ("unknown v2 false field", try fixture(plain, entry: ["extra": false])),
            ("unknown v3 field", try fixture(recording, entry: ["extra": "x"])),
            ("v2 field in v3", try fixture(recording, entry: ["launchOBS": true])),
            ("oversized", try fixture(plain) + Data(repeating: 0x20, count: 512 * 1024)),
        ]
        for (name, data) in invalid {
            try data.write(to: url)
            XCTAssertThrowsError(try store.load(), name)
            XCTAssertThrowsError(try store.save(recording), name)
            XCTAssertThrowsError(try store.save(recording, replacing: plain), name)
            XCTAssertEqual(try Data(contentsOf: url), data, name)
            XCTAssertEqual(try names(), ["board.json"], name)
        }
    }

    func testFutureVersionIsReportedBeforeDecodingItsContents() throws {
        try Data(#"{"version":4,"board":"new format"}"#.utf8).write(to: url)
        XCTAssertThrowsError(try store.load()) { error in
            guard case DeckError.unsupportedVersion(4) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    func testStaleSaveIsRejected() throws {
        let first = try board("A"), second = try board("B")
        try store.save(first)
        try store.save(second, replacing: first)
        let data = try Data(contentsOf: url)
        XCTAssertThrowsError(try store.save(board(action: .saveReplay), replacing: first)) {
            XCTAssertEqual($0 as? BoardStoreError, .conflict)
        }
        XCTAssertEqual(try Data(contentsOf: url), data)
        XCTAssertEqual(try names(), ["board.json"])
    }

    func testSymbolicLinkIsRejected() throws {
        let target = folder.appending(path: "target.json")
        let data = try fixture(board())
        try data.write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        XCTAssertThrowsError(try store.load())
        XCTAssertThrowsError(try store.save(board("B")))
        XCTAssertEqual(try Data(contentsOf: target), data)
        XCTAssertEqual(try names().sorted(), ["board.json", "target.json"])
    }
}
