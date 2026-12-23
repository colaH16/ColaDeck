// LayoutTests.swift
import Foundation
import XCTest
import DeckCore

// AC-004: separate layouts, editing and on-disk integrity.
final class LayoutTests: XCTestCase {
    private var directory: URL!
    private var fileURL: URL!

    private let validTile = Tile(title: "조명", symbol: "lightbulb.fill", colorIndex: 5)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DeckCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )
        fileURL = directory.appendingPathComponent("layout.json")
    }

    override func tearDownWithError() throws {
        if let directory {
            try FileManager.default.removeItem(at: directory)
        }
        directory = nil
        fileURL = nil
    }

    // MARK: - Sample

    func testSampleHasExpectedSlots() {
        let normal = Layout.sample.tiles(.normal)
        let locked = Layout.sample.tiles(.locked)

        XCTAssertEqual(normal.count, 15)
        XCTAssertEqual(locked.count, 15)
        XCTAssertEqual(normal.indices.filter { normal[$0] != nil }, [0, 1, 2, 5, 6])
        XCTAssertEqual(locked.indices.filter { locked[$0] != nil }, [0, 1])
        XCTAssertEqual(
            normal.compactMap { $0?.title },
            ["음소거", "녹화", "사용량", "에어컨", "선풍기"]
        )
        XCTAssertEqual(locked.compactMap { $0?.title }, ["에어컨", "선풍기"])
    }

    // MARK: - Set

    func testSetAndClearAffectOnlyRequestedSlotAndProfile() throws {
        for profile in Profile.allCases {
            let other: Profile = profile == .normal ? .locked : .normal
            var layout = Layout.sample
            var expected = layout.tiles(profile)

            try layout.set(validTile, at: 14, in: profile)
            expected[14] = validTile
            XCTAssertEqual(layout.tiles(profile), expected)

            try layout.set(nil, at: 0, in: profile)
            expected[0] = nil
            XCTAssertEqual(layout.tiles(profile), expected)
            XCTAssertEqual(layout.tiles(other), Layout.sample.tiles(other))
        }
    }

    func testSetTrimsTitleAndAcceptsLimits() throws {
        var layout = Layout.sample
        let longTitle = String(repeating: "가", count: 16)
        let longSymbol = String(repeating: "a", count: 64)

        try layout.set(
            Tile(title: " \n\(longTitle)\t ", symbol: longSymbol, colorIndex: 0),
            at: 3,
            in: .normal
        )
        XCTAssertEqual(
            layout.tiles(.normal)[3],
            Tile(title: longTitle, symbol: longSymbol, colorIndex: 0)
        )

        try layout.set(Tile(title: "A", symbol: "4k.tv", colorIndex: 5), at: 4, in: .normal)
        XCTAssertEqual(layout.tiles(.normal)[4]?.symbol, "4k.tv")
    }

    func testInvalidTilesAreRejectedWithoutChangingLayout() {
        let cases: [(Tile, DeckError)] = [
            (Tile(title: "", symbol: "fan", colorIndex: 0), .invalidTitle),
            (Tile(title: " \n\t ", symbol: "fan", colorIndex: 0), .invalidTitle),
            (Tile(title: String(repeating: "가", count: 17), symbol: "fan", colorIndex: 0),
             .invalidTitle),
            (Tile(title: "A", symbol: "", colorIndex: 0), .invalidSymbol),
            (Tile(title: "A", symbol: "fan fill", colorIndex: 0), .invalidSymbol),
            (Tile(title: "A", symbol: "../fan", colorIndex: 0), .invalidSymbol),
            (Tile(title: "A", symbol: "fan_fill", colorIndex: 0), .invalidSymbol),
            (Tile(title: "A", symbol: "선풍기", colorIndex: 0), .invalidSymbol),
            (Tile(title: "A", symbol: String(repeating: "a", count: 65), colorIndex: 0),
             .invalidSymbol),
            (Tile(title: "A", symbol: "fan", colorIndex: -1), .invalidColorIndex(-1)),
            (Tile(title: "A", symbol: "fan", colorIndex: 6), .invalidColorIndex(6))
        ]

        for (tile, expected) in cases {
            var layout = Layout.sample
            assertDeckError(expected) { try layout.set(tile, at: 0, in: .normal) }
            XCTAssertEqual(layout, .sample)
        }
    }

    // MARK: - Move

    func testMoveIsIsolatedToProfile() throws {
        for profile in Profile.allCases {
            let other: Profile = profile == .normal ? .locked : .normal
            var layout = Layout.sample
            var expected = layout.tiles(profile)
            expected[14] = expected[0]
            expected[0] = nil

            try layout.move(from: 0, to: 14, in: profile)

            XCTAssertEqual(layout.tiles(profile), expected)
            XCTAssertEqual(layout.tiles(other), Layout.sample.tiles(other))
        }
    }

    func testRejectedMovesLeaveLayoutUnchanged() {
        let cases: [(Int, Int, DeckError)] = [
            (3, 4, .emptySource(3)),
            (3, 0, .emptySource(3)),
            (3, 3, .emptySource(3)),
            (0, 1, .occupiedDestination(1)),
            (0, 0, .occupiedDestination(0))
        ]

        for (source, destination, expected) in cases {
            var layout = Layout.sample
            assertDeckError(expected) {
                try layout.move(from: source, to: destination, in: .normal)
            }
            XCTAssertEqual(layout, .sample)
        }
    }

    func testOutOfBoundsIndexesThrowWithoutChangingLayout() {
        for index in [Int.min, -1, 15, Int.max] {
            for profile in Profile.allCases {
                var layout = Layout.sample
                let expected = DeckError.indexOutOfBounds(index)

                assertDeckError(expected) { try layout.set(validTile, at: index, in: profile) }
                assertDeckError(expected) { try layout.set(nil, at: index, in: profile) }
                assertDeckError(expected) { try layout.move(from: index, to: 14, in: profile) }
                assertDeckError(expected) { try layout.move(from: 0, to: index, in: profile) }
                XCTAssertEqual(layout, .sample)
            }
        }
    }

    // MARK: - Persistence

    func testMissingFileReturnsSampleWithoutCreatingFile() throws {
        XCTAssertEqual(try LayoutStore(url: fileURL).load(), .sample)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testSaveCreatesParentAndRoundTripsBothProfiles() throws {
        let nestedURL = directory.appendingPathComponent("a/b/layout.json")
        var layout = Layout.sample
        try layout.set(validTile, at: 14, in: .normal)
        try layout.move(from: 1, to: 9, in: .locked)

        try LayoutStore(url: nestedURL).save(layout)

        XCTAssertEqual(try LayoutStore(url: nestedURL).load(), layout)
    }

    func testSaveReplacesPreviousLayout() throws {
        let store = LayoutStore(url: fileURL)
        try store.save(.sample)

        var updated = Layout.sample
        try updated.set(nil, at: 0, in: .locked)
        try store.save(updated)

        XCTAssertEqual(try store.load(), updated)
    }

    func testSavedJSONIsVersionedAndKeepsEmptySlots() throws {
        try LayoutStore(url: fileURL).save(.sample)

        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: fileURL))
        let root = try XCTUnwrap(object as? [String: Any])
        let layout = try XCTUnwrap(root["layout"] as? [String: Any])
        let normal = try XCTUnwrap(layout["normal"] as? [Any])
        let locked = try XCTUnwrap(layout["locked"] as? [Any])

        XCTAssertEqual(root["version"] as? Int, 1)
        XCTAssertEqual(normal.count, 15)
        XCTAssertEqual(locked.count, 15)
        XCTAssertTrue(normal[3] is NSNull)
    }

    func testLoadAcceptsValidDocumentAndNormalizesTitle() throws {
        try document(normal: slots(first: tile(title: "  조명  "))).write(to: fileURL)

        let layout = try LayoutStore(url: fileURL).load()

        XCTAssertEqual(
            layout.tiles(.normal)[0],
            Tile(title: "조명", symbol: "fan.fill", colorIndex: 1)
        )
        XCTAssertTrue(layout.tiles(.locked).allSatisfy { $0 == nil })
    }

    func testRejectedEditsLeaveSavedLayoutIntact() throws {
        let store = LayoutStore(url: fileURL)
        var layout = Layout.sample
        try layout.move(from: 0, to: 10, in: .normal)
        try store.save(layout)
        let saved = layout

        XCTAssertThrowsError(try layout.move(from: 1, to: 2, in: .normal))
        XCTAssertThrowsError(
            try layout.set(Tile(title: "", symbol: "fan", colorIndex: 0), at: 1, in: .normal)
        )
        try store.save(layout)

        XCTAssertEqual(try store.load(), saved)
    }

    func testFailedSavePreservesExistingDestination() throws {
        // A non-empty directory at the destination makes the final replace fail.
        try FileManager.default.createDirectory(at: fileURL, withIntermediateDirectories: false)
        let sentinelURL = fileURL.appendingPathComponent("sentinel")
        let sentinel = Data("keep".utf8)
        try sentinel.write(to: sentinelURL)

        XCTAssertThrowsError(try LayoutStore(url: fileURL).save(.sample))
        XCTAssertEqual(try Data(contentsOf: sentinelURL), sentinel)
    }

    func testUnreadableLocationThrowsInsteadOfReturningSample() throws {
        // The path exists but is a directory, so this is not a missing file.
        XCTAssertThrowsError(try LayoutStore(url: directory).load())
    }

    func testNonFileURLIsRejected() throws {
        let store = LayoutStore(url: try XCTUnwrap(URL(string: "https://example.invalid/a.json")))

        assertDeckError(.notAFileURL) { _ = try store.load() }
        assertDeckError(.notAFileURL) { try store.save(.sample) }
    }

    // MARK: - Malformed input

    func testMalformedFilesThrowCorruptDataAndAreNotOverwritten() throws {
        var missingTitle = tile()
        missingTitle["title"] = nil

        let cases: [(String, Data)] = [
            ("empty file", Data()),
            ("truncated JSON", Data(#"{"version":1,"layout":"#.utf8)),
            ("not JSON", Data([0xFF, 0x00, 0xFE])),
            ("wrong root", Data("[]".utf8)),
            ("missing version", Data(#"{"layout":{"normal":[],"locked":[]}}"#.utf8)),
            ("missing layout", Data(#"{"version":1}"#.utf8)),
            ("missing profile", Data(#"{"version":1,"layout":{"normal":[]}}"#.utf8)),
            ("missing title", try document(normal: slots(first: missingTitle))),
            ("wrong color type", try document(normal: slots(first: tile(color: "1"))))
        ]

        for (name, data) in cases {
            try data.write(to: fileURL)
            XCTAssertThrowsError(try LayoutStore(url: fileURL).load(), name) { error in
                guard case DeckError.corruptData = error else {
                    return XCTFail("\(name): unexpected error \(error)")
                }
            }
            XCTAssertEqual(try Data(contentsOf: fileURL), data, name)
        }
    }

    func testInvalidContentsThrowSpecificErrorsAndAreNotOverwritten() throws {
        let short = [Any](repeating: NSNull(), count: 14)
        let long = [Any](repeating: NSNull(), count: 16)
        let cases: [(Data, DeckError)] = [
            (try document(version: 0), .unsupportedVersion(0)),
            (try document(version: 2), .unsupportedVersion(2)),
            (Data(#"{"version":99,"future":true}"#.utf8), .unsupportedVersion(99)),
            (try document(normal: short), .invalidSlotCount(profile: .normal, count: 14)),
            (try document(locked: long), .invalidSlotCount(profile: .locked, count: 16)),
            (try document(normal: slots(first: tile(title: "   "))), .invalidTitle),
            (try document(locked: slots(first: tile(symbol: "fan/fill"))), .invalidSymbol),
            (try document(locked: slots(first: tile(color: 6))), .invalidColorIndex(6))
        ]

        for (data, expected) in cases {
            try data.write(to: fileURL)
            assertDeckError(expected) { _ = try LayoutStore(url: fileURL).load() }
            XCTAssertEqual(try Data(contentsOf: fileURL), data)
        }
    }

    func testDirectLayoutDecodingCannotBypassValidation() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "normal": slots(first: tile(color: -1)),
            "locked": slots()
        ])

        XCTAssertThrowsError(try JSONDecoder().decode(Layout.self, from: data))
    }

    // MARK: - Helpers

    private func assertDeckError(
        _ expected: DeckError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () throws -> Void
    ) {
        XCTAssertThrowsError(try operation(), file: file, line: line) { error in
            XCTAssertEqual(error as? DeckError, expected, file: file, line: line)
        }
    }

    private func tile(
        title: String = "선풍기",
        symbol: String = "fan.fill",
        color: Any = 1
    ) -> [String: Any] {
        ["title": title, "symbol": symbol, "colorIndex": color]
    }

    private func slots(first: [String: Any]? = nil) -> [Any] {
        var result = [Any](repeating: NSNull(), count: 15)
        if let first {
            result[0] = first
        }
        return result
    }

    private func document(
        version: Int = 1,
        normal: [Any]? = nil,
        locked: [Any]? = nil
    ) throws -> Data {
        let layout: [String: Any] = [
            "normal": normal ?? slots(),
            "locked": locked ?? slots()
        ]
        let root: [String: Any] = ["version": version, "layout": layout]
        return try JSONSerialization.data(withJSONObject: root)
    }
}
