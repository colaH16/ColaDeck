import ImageIO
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

// AC-056 · D-046-2. Synthetic, local fixtures only.
extension ElgatoSourceTests {
    private var imageRoot: Data {
        Data(#"{"Version":"3.0","Pages":{"Pages":["6f9619ff-8b86-d011-b42d-00c04fc964ff"]}}"#.utf8)
    }

    private func imagePanel(_ names: [String]) throws -> Data {
        var actions: [String: Any] = [:]
        for (index, name) in names.enumerated() {
            actions["\(index % 5),\(index / 5)"] = [
                "UUID": "com.elgato.streamdeck.system.multimedia", "State": 1,
                "States": [["Image": "Images/unused.png"], ["Title": "Selected", "Image": name]]
            ]
        }
        return try JSONSerialization.data(withJSONObject: ["Controllers": [["Type": "Keypad", "Actions": actions]]])
    }

    private func artwork(jpeg: Bool = false, width: Int = 48, height: Int = 24, orientation: Int = 1) throws -> Data {
        let canvas = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(red: 1, green: 0, blue: 0, alpha: jpeg ? 1 : 0.5)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = NSMutableData()
        let type = jpeg ? "public.jpeg" : "public.png"
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(bytes, type as CFString, 1, nil))
        let properties: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "private-artist"],
            kCGImagePropertyOrientation: orientation
        ]
        CGImageDestinationAddImage(destination, try XCTUnwrap(canvas.makeImage()), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return bytes as Data
    }

    func testSelectedImagePersistsAsPixelsAndChangesFingerprint() throws {
        let path = page.replacingOccurrences(of: "manifest.json", with: "Images/private.png")
        try put(imageRoot, "manifest.json")
        try put(imagePanel(["Images/private.png"]), page)
        try put(artwork(), path)
        try put(artwork(jpeg: true), "Images/unused.png")
        let files = try ElgatoSource.read(folder)
        XCTAssertEqual(Set(files.keys), ["manifest.json", page, path])
        let preview = try ElgatoImport(manifests: files)
        let row = try XCTUnwrap(preview.rows.first)
        let icon = try XCTUnwrap(row.icon)
        XCTAssertEqual(row.title, "Selected")
        XCTAssertFalse(row.difference.isEmpty)
        XCTAssertEqual(icon.width, 48, "A small picture is neither padded nor enlarged")
        XCTAssertEqual(icon.height, 24)
        let pixels = icon.rgba
        for pixel in [0, 12 * 48 + 24, 24 * 48 - 1] {
            XCTAssertEqual(Int(pixels[pixel * 4 + 3]), 128, accuracy: 1)
        }
        let board = try preview.applying(to: Board(first: []), approved: [])
        let saved = try JSONEncoder().encode(board)
        XCTAssertFalse(String(decoding: saved, as: UTF8.self).contains("private"))
        let restored = try JSONDecoder().decode(Board.self, from: saved)
        let entry = try XCTUnwrap(restored.slots(restored.pages[1])[0])
        XCTAssertEqual(entry.tile.appIcon, icon)
        XCTAssertNil(entry.action)
        try put(artwork(jpeg: true), path)
        let changed = try ElgatoImport(manifests: ElgatoSource.read(folder))
        XCTAssertNotEqual(preview.fingerprint, changed.fingerprint)
        XCTAssertNotEqual(icon, try XCTUnwrap(changed.rows.first?.icon))
    }

    func testPicturesFitTheKeyOfTheModel() throws {
        try put(imageRoot, "manifest.json")
        try put(imagePanel(Array(repeating: "Images/large.png", count: 15)), page)
        try put(artwork(width: 1000, height: 500), "Images/large.png")
        let files = try ElgatoSource.read(folder)
        func sizes(_ value: ElgatoImport) -> [[Int]] { value.rows.map { [$0.icon?.width ?? 0, $0.icon?.height ?? 0] } }
        let small = try ElgatoImport(manifests: files)
        XCTAssertEqual(sizes(small), Array(repeating: [144, 72], count: 15))
        let large = try ElgatoImport(manifests: files, grid: .d200)
        var expected = Array(repeating: [392, 196], count: 15)
        // All keys share one file, but the wide key has room for more of it.
        expected[13] = [784, 392]
        XCTAssertEqual(sizes(large), expected)

        let board = try large.applying(to: Board(first: [], grid: .d200), approved: [])
        XCTAssertEqual(board.slots(board.pages[1])[13]?.tile.appIcon, large.rows[13].icon)
        XCTAssertThrowsError(try large.applying(to: Board(first: []), approved: []))
        XCTAssertNoThrow(try small.applying(to: Board(first: [], grid: .d200), approved: []))
    }

    func testTurnedPictureKeepsItsUprightShape() throws {
        try put(imageRoot, "manifest.json")
        try put(imagePanel(["Images/small.jpg", "Images/large.jpg"]), page)
        try put(artwork(jpeg: true, orientation: 6), "Images/small.jpg")
        try put(artwork(jpeg: true, width: 1000, height: 500, orientation: 6), "Images/large.jpg")
        let rows = try ElgatoImport(manifests: ElgatoSource.read(folder)).rows
        XCTAssertEqual(rows.map { [$0.icon?.width, $0.icon?.height] }, [[24, 48], [72, 144]])
    }

    func testUnsafeLinksPathsCorruptAndOversizedPicturesOnlyLoseTheirIcons() throws {
        try put(imageRoot, "manifest.json")
        let names = ["Images/link.png", "Images/hard.png", "../secret.png", "Images/../secret.png",
                     "Images/\u{301}../secret.png", "/secret.png", "file:///secret.png", "https://secret.png",
                     "Images/broken.png", "Images/huge.png", "Images/wide.png", "Images/ok.png"]
        try put(imagePanel(names), page)
        let png = try artwork()
        try put(png, "secret.png")
        try put(png, "Images/ok.png")
        try put(png.dropLast(), "Images/broken.png")
        try put(Data(count: ElgatoSourceBudget.manifestLimit + 1), "Images/huge.png")
        try put(artwork(width: 2049), "Images/wide.png")
        let source = folder.appending(path: "secret.png")
        try FileManager.default.createSymbolicLink(at: folder.appending(path: "Images/link.png"),
                                                   withDestinationURL: source)
        try FileManager.default.linkItem(at: source, to: folder.appending(path: "Images/hard.png"))
        let files = try ElgatoSource.read(folder)
        XCTAssertEqual(files.count, 5)
        let preview = try ElgatoImport(manifests: files)
        XCTAssertTrue(preview.rows.dropLast().allSatisfy { $0.icon == nil && !$0.missing.isEmpty })
        XCTAssertNotNil(preview.rows.last?.icon)
        let board = try preview.applying(to: Board(first: []), approved: [0], edits: [0: .media(.volumeUp)])
        XCTAssertEqual(board.slots(board.pages[1])[0]?.action, .local(.media(.volumeUp)))
    }

    func testBlockedPanelItemDoesNotFallBackToSharedImage() throws {
        let name = "Images/key.png"
        let panelImage = page.replacingOccurrences(of: "manifest.json", with: name)
        try put(imageRoot, "manifest.json")
        try put(imagePanel([name]), page)
        try put(artwork(), name)
        let link = folder.appending(path: panelImage).deletingLastPathComponent()
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder.appending(path: "Images"))
        let files = try ElgatoSource.read(folder)
        XCTAssertEqual(Set(files.keys), ["manifest.json", page])
        XCTAssertNil(try ElgatoImport(manifests: files).rows.first?.icon)
    }

    func testArchiveImageFailureDoesNotHideValidJPEG() throws {
        let prefix = "Profiles/A.sdProfile/"
        let names = ["Images/good.jpg", "Images/bad.jpg", "Images/oversized.png", "Images/vector.svg"]
        let jpeg = try artwork(jpeg: true)
        let archive = try zip([
            Item(name: prefix + "manifest.json", data: imageRoot),
            Item(name: prefix + page, data: imagePanel(names)),
            Item(name: prefix + names[0], data: jpeg, deflated: true),
            Item(name: prefix + names[1], data: jpeg, crc: 1),
            Item(name: prefix + names[2], claimedSize: ElgatoSourceBudget.manifestLimit + 1),
            Item(name: prefix + names[3], data: Data("<svg/>".utf8)),
            Item(name: prefix + "Images/unused.png", data: jpeg)
        ])
        let files = try readArchive(archive)
        XCTAssertEqual(files.count, 4)
        let preview = try ElgatoImport(manifests: files)
        XCTAssertNotNil(preview.rows.first?.icon)
        XCTAssertTrue(preview.rows.dropFirst().allSatisfy { $0.icon == nil && !$0.missing.isEmpty })
        XCTAssertTrue(preview.rows.last?.missing.contains("SVG") == true)
    }
}
