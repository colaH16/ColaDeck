import Foundation
import XCTest
@testable import DeckCore

final class ElgatoSourceTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory
        .appending(path: "ElgatoSourceTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    private let page = "Profiles/6F9619FF-8B86-D011-B42D-00C04FC964FF/manifest.json"
    private let root = Data(#"{"Name":"합성"}"#.utf8)
    private let child = Data(String(repeating: #"{"Actions":{}}"#, count: 200).utf8)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: - Helpers

    private struct Item {
        var name: String
        var data = Data("{}".utf8)
        var deflated = false
        var flags = 0
        var method: Int?
        var mode = 0
        var localName: String?
        var claimedSize: Int?
        var crc: UInt32?
    }

    private func little(_ value: Int, _ count: Int) -> Data {
        Data((0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
    }

    private func join(_ parts: Data...) -> Data {
        var result = Data()
        for part in parts { result.append(part) }
        return result
    }

    private func zip(_ items: [Item], comment: Data = Data()) throws -> Data {
        var body = Data(), directory = Data()
        for item in items {
            var payload = item.data
            if item.deflated { payload = try (item.data as NSData).compressed(using: .zlib) as Data }
            let method = item.method ?? (item.deflated ? 8 : 0)
            let crc = item.crc ?? ElgatoSourceArchive.crc32([UInt8](item.data))
            let common = join(
                little(item.flags, 2), little(method, 2), little(0, 4), little(Int(crc), 4),
                little(payload.count, 4), little(item.claimedSize ?? item.data.count, 4)
            )
            let localName = Data((item.localName ?? item.name).utf8), name = Data(item.name.utf8)
            let offset = body.count
            body.append(join(
                little(0x0403_4B50, 4), little(20, 2), common,
                little(localName.count, 2), little(0, 2), localName, payload
            ))
            directory.append(join(
                little(0x0201_4B50, 4), little(0x0314, 2), little(20, 2), common,
                little(name.count, 2), little(0, 8), little(item.mode << 16, 4), little(offset, 4), name
            ))
        }
        return join(
            body, directory, little(0x0605_4B50, 4), little(0, 4),
            little(items.count, 2), little(items.count, 2),
            little(directory.count, 4), little(body.count, 4), little(comment.count, 2), comment
        )
    }

    private func readArchive(_ data: Data) throws -> [String: Data] {
        let url = folder.appending(path: "\(UUID().uuidString).streamDeckProfile")
        try data.write(to: url)
        return try ElgatoSource.read(url)
    }

    private func put(_ data: Data, _ path: String, in base: URL? = nil) throws {
        let url = (base ?? folder).appending(path: path)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try data.write(to: url)
    }

    private func assertFails<T>(
        _ expected: ElgatoSourceError, _ body: @autoclosure () throws -> T,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertThrowsError(try body(), file: file, line: line) {
            XCTAssertEqual($0 as? ElgatoSourceError, expected, file: file, line: line)
        }
    }

    private func assertArchive(
        _ expected: ElgatoSourceError, _ items: [Item], file: StaticString = #filePath, line: UInt = #line
    ) {
        assertFails(expected, try readArchive(zip(items)), file: file, line: line)
    }

    // MARK: - Folders

    func testReadsOnlyManifestsFromFolder() throws {
        let profile = folder.appending(path: "A.sdProfile", directoryHint: .isDirectory)
        try put(root, "manifest.json", in: profile)
        try put(child, page, in: profile)
        try put(Data("x".utf8), "Images/a.png", in: profile)
        try put(Data("x".utf8), "Profiles/.DS_Store", in: profile)
        let expected = ["manifest.json": root, page: child]
        XCTAssertEqual(try ElgatoSource.read(profile), expected)
        // A folder that holds just this profile gives the same paths.
        XCTAssertEqual(try ElgatoSource.read(folder), expected)
    }

    func testRejectsAmbiguousMissingAndOldFolders() throws {
        assertFails(.notFound, try ElgatoSource.read(folder))
        assertFails(.notFound, try ElgatoSource.read(folder.appending(path: "none")))
        try put(root, "A.sdProfile/manifest.json")
        try put(root, "A.sdProfile/Profiles/OLDNAME/manifest.json")
        assertFails(.unsupported, try ElgatoSource.read(folder.appending(path: "A.sdProfile")))
        try put(root, "B.sdProfile/manifest.json")
        assertFails(.multipleProfiles, try ElgatoSource.read(folder))
    }

    func testNeverFollowsLinks() throws {
        let files = FileManager.default
        try put(root, "Real.sdProfile/manifest.json")
        let real = folder.appending(path: "Real.sdProfile", directoryHint: .isDirectory)

        let link = folder.appending(path: "Link.sdProfile", directoryHint: .isDirectory)
        try files.createSymbolicLink(at: folder.appending(path: "Link.sdProfile"), withDestinationURL: real)
        assertFails(.unsafeItem, try ElgatoSource.read(link))

        let linkedFile = folder.appending(path: "C", directoryHint: .isDirectory)
        try files.createDirectory(at: linkedFile, withIntermediateDirectories: true)
        try files.createSymbolicLink(
            at: linkedFile.appending(path: "manifest.json"),
            withDestinationURL: real.appending(path: "manifest.json")
        )
        assertFails(.unsafeItem, try ElgatoSource.read(linkedFile))

        try put(root, "D/manifest.json")
        try files.createDirectory(at: folder.appending(path: "D/Profiles"), withIntermediateDirectories: true)
        try files.createSymbolicLink(
            at: folder.appending(path: "D/Profiles/\(UUID().uuidString)"), withDestinationURL: real
        )
        assertFails(.unsafeItem, try ElgatoSource.read(folder.appending(path: "D")))
    }

    func testRejectsOversizedManifest() throws {
        try put(Data(count: ElgatoSourceBudget.manifestLimit + 1), "manifest.json")
        assertFails(.tooLarge, try ElgatoSource.read(folder))
    }

    func testBudgetLimitsTotalAndCount() throws {
        var total = ElgatoSourceBudget()
        for _ in 0..<(ElgatoSourceBudget.totalLimit / ElgatoSourceBudget.manifestLimit) {
            try total.take(ElgatoSourceBudget.manifestLimit)
        }
        assertFails(.tooLarge, try total.take(1))
        var count = ElgatoSourceBudget()
        for _ in 0..<ElgatoSourceBudget.countLimit { try count.take(0) }
        assertFails(.tooLarge, try count.take(0))
    }

    func testListsLocalProfiles() throws {
        XCTAssertEqual(try ElgatoSource.localProfiles(in: folder), [])
        let base = "com.elgato.StreamDeck/ProfilesV3"
        try put(root, "\(base)/B.sdProfile/manifest.json")
        try put(root, "\(base)/A.sdProfile/manifest.json")
        try put(root, "\(base)/Other/manifest.json")
        try put(root, "\(base)/Empty.sdProfile/note.txt")
        try FileManager.default.createSymbolicLink(
            at: folder.appending(path: "\(base)/Link.sdProfile"),
            withDestinationURL: folder.appending(path: "\(base)/A.sdProfile")
        )
        let profiles = try ElgatoSource.localProfiles(in: folder)
        XCTAssertEqual(profiles.map(\.lastPathComponent), ["A.sdProfile", "B.sdProfile"])
        XCTAssertEqual(try ElgatoSource.read(XCTUnwrap(profiles.first)), ["manifest.json": root])
    }

    // MARK: - Archives

    func testChecksumMatchesStandardVector() {
        XCTAssertEqual(ElgatoSourceArchive.crc32([UInt8]("123456789".utf8)), 0xCBF4_3926)
    }

    func testReadsArchivesWithAndWithoutPrefix() throws {
        for prefix in ["", "A.sdProfile/", "Profiles/A.sdProfile/"] {
            let data = try zip([
                Item(name: "package.json"),
                Item(name: prefix + "manifest.json", data: root),
                Item(name: prefix + page, data: child, deflated: true, mode: 0o100644),
                // Irrelevant files are not even decoded.
                Item(name: prefix + "Images/a.png", method: 99),
                Item(name: "Plugins/x/manifest.json", method: 99)
            ], comment: Data("comment".utf8))
            XCTAssertEqual(try readArchive(data), ["manifest.json": root, page: child], prefix)
        }
    }

    func testRejectsAmbiguousArchives() throws {
        assertArchive(.multipleProfiles, [
            Item(name: "A.sdProfile/manifest.json"), Item(name: "B.sdProfile/manifest.json")
        ])
        assertArchive(.multipleProfiles, [Item(name: "manifest.json"), Item(name: "A.sdProfile/manifest.json")])
        assertArchive(.corrupt, [Item(name: "manifest.json"), Item(name: "manifest.json")])
        assertArchive(.corrupt, [Item(name: "manifest.json"), Item(name: "MANIFEST.json")])
        assertArchive(.corrupt, [Item(name: "A.sdProfile"), Item(name: "A.sdProfile/manifest.json")])
        assertArchive(.corrupt, [Item(name: "manifest.json", localName: "manifest.jsoN")])
        assertArchive(.notFound, [Item(name: page)])
        assertArchive(.notFound, [])
    }

    func testRejectsUnsafeArchiveItems() throws {
        for name in ["../a", "/a", "a/../b", "a//b", "./a", "a\\b", "a\0b", "a/../\u{301}b"] {
            assertArchive(.unsafeItem, [Item(name: "manifest.json"), Item(name: name)])
        }
        assertArchive(.unsafeItem, [Item(name: "manifest.json", mode: 0o120777)])
        assertArchive(.unsafeItem, [Item(name: "manifest.json"), Item(name: "link", mode: 0o120777)])
        assertArchive(.unsafeItem, [Item(name: "manifest.json"), Item(name: "pipe", mode: 0o010644)])
        assertArchive(.unsafeItem, [Item(name: "manifest.json/", data: Data())])
    }

    func testRejectsUnsupportedArchives() throws {
        assertArchive(.unsupported, [Item(name: "manifest.json", flags: 1)])
        assertArchive(.unsupported, [Item(name: "manifest.json", method: 12)])
        assertArchive(.unsupported, [Item(name: "manifest.json"), Item(name: "Profiles/OLD/manifest.json")])
    }

    func testRejectsFalseSizesAndChecksums() throws {
        let limit = ElgatoSourceBudget.manifestLimit
        // Rejected before the checksum matters, so none is computed for these large inputs.
        assertArchive(.tooLarge, [Item(name: "manifest.json", data: Data(count: limit + 1), deflated: true, crc: 0)])
        // Expands far beyond, or stays below, what it claims.
        let bomb = Item(name: "manifest.json", data: Data(count: limit), deflated: true, claimedSize: 10, crc: 0)
        assertArchive(.corrupt, [bomb])
        assertArchive(.corrupt, [Item(name: "manifest.json", data: child, deflated: true, claimedSize: 9999)])
        assertArchive(.corrupt, [Item(name: "manifest.json", claimedSize: 1)])
        assertArchive(.corrupt, [Item(name: "manifest.json", crc: 1)])
    }

    func testRejectsDamagedArchives() throws {
        let valid = try zip([Item(name: "manifest.json", data: root)])
        assertFails(.corrupt, try readArchive(Data()))
        assertFails(.corrupt, try readArchive(Data("not a zip file at all, really".utf8)))
        assertFails(.corrupt, try readArchive(valid.dropLast()))
        assertFails(.corrupt, try readArchive(join(Data([0]), valid)))
        // A whole archive in the comment makes the end record ambiguous.
        assertFails(.corrupt, try readArchive(zip([Item(name: "manifest.json")], comment: valid)))
    }

    func testErrorsAreKoreanAndGeneric() {
        let all: [ElgatoSourceError] = [
            .notFound, .unreadable, .unsafeItem, .corrupt, .tooLarge, .unsupported, .multipleProfiles, .changed
        ]
        for error in all { XCTAssertTrue(error.localizedDescription.contains("프로필")) }
    }
}
