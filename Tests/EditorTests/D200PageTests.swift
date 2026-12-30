import AppKit
import DeckCore
import Foundation
import ImageIO
import Testing
@testable import ColaDeck

/// RGBA8 pixels from the top left.
private struct Picture {
    let width, height: Int
    let bytes: [UInt8]

    init(_ png: Data) throws {
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        width = image.width
        height = image.height
        let data = try #require(context.data)
        bytes = [UInt8](UnsafeRawBufferPointer(start: data, count: width * height * 4))
    }

    func pixel(_ x: Int, _ y: Int) -> [UInt8] { Array(bytes[((y * width + x) * 4)..<((y * width + x) * 4 + 4)]) }
    var isOpaque: Bool { stride(from: 3, to: bytes.count, by: 4).allSatisfy { bytes[$0] == 255 } }
}

/// A strict reader for stored archives, which checks that both kinds of header agree.
private struct StoredZip {
    var files: [(name: String, data: Data)] = []

    init(_ archive: Data) throws {
        let bytes = [UInt8](archive)
        func number(_ at: Int, _ count: Int) -> Int {
            (0..<count).reduce(0) { $0 | Int(bytes[at + $1]) << (8 * $1) }
        }
        let end = bytes.count - 22
        try #require(end > 0 && number(end, 4) == 0x0605_4b50)
        let count = number(end + 10, 2), directory = number(end + 16, 4)
        #expect(number(end + 4, 4) == 0 && number(end + 8, 2) == count && number(end + 20, 2) == 0)
        #expect(directory + number(end + 12, 4) == end)

        var central = directory, local = 0
        for _ in 0..<count {
            try #require(number(central, 4) == 0x0201_4b50 && number(local, 4) == 0x0403_4b50)
            // Version, flags, method, date, checksum, sizes and lengths.
            #expect(bytes[(central + 6)..<(central + 32)] == bytes[(local + 4)..<(local + 30)])
            #expect(number(local + 6, 2) == 0 && number(local + 8, 2) == 0 && number(local + 28, 2) == 0)
            #expect(number(central + 42, 4) == local)
            let size = number(local + 18, 4), length = number(local + 26, 2)
            #expect(number(local + 22, 4) == size)
            let start = local + 30 + length
            let name = bytes[(local + 30)..<start]
            #expect(bytes[(central + 46)..<(central + 46 + length)] == name)
            let content = bytes[start..<(start + size)]
            #expect(Int(D200Page.crc32(content)) == number(local + 14, 4))
            files.append((String(decoding: name, as: UTF8.self), Data(content)))
            local = start + size
            central += 46 + length
        }
        #expect(local == directory && central == end)
    }
}

/// Checks what the device relies on, and returns the images.
@discardableResult private func checkArchive(_ archive: Data) throws -> [Data] {
    #expect(archive.count < 131_072)
    let bytes = [UInt8](archive)
    #expect(stride(from: 1016, to: bytes.count, by: 1024).allSatisfy { bytes[$0] != 0 && bytes[$0] != 0x7c })
    let files = try StoredZip(archive).files
    let names = (1...14).map { String(format: "Images/%02d.png", $0) }
    try #require(files.map(\.name) == ["pad.txt", "manifest.json"] + names + ["sentinel.txt"])
    #expect((1...1024).contains(files[0].data.count) && files[0].data.allSatisfy { $0 == 0x2e })
    #expect(files[16].data.isEmpty)
    let images = files[2..<16].map(\.data)
    for (key, image) in images.enumerated() {
        let picture = try Picture(image)
        #expect(picture.width == (key == 13 ? 402 : 196) && picture.height == 196 && picture.isOpaque)
    }
    return images
}

private func bigEndian(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian) { Array($0) } }

/// Adds a text chunk right after the header of a PNG.
private func tagged(_ png: Data, _ text: String) -> Data {
    let chunk = [UInt8]("tEXtComment\0\(text)".utf8)
    var addition = bigEndian(UInt32(chunk.count - 4))
    addition += chunk
    addition += bigEndian(D200Page.crc32(chunk))
    var bytes = [UInt8](png)
    bytes.insert(contentsOf: addition, at: 33)
    return Data(bytes)
}

/// Incompressible true color, the worst case for the size of the archive.
private func noise(_ key: Int) throws -> Data {
    let width = key == 13 ? 402 : 196
    let rep = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 196, bitsPerSample: 8, samplesPerPixel: 3,
        hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: width * 3, bitsPerPixel: 24))
    let data = try #require(rep.bitmapData)
    var state = UInt64(key + 1) &* 0x9e37_79b9_7f4a_7c15
    for index in 0..<(width * 196 * 3) {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        data[index] = UInt8(truncatingIfNeeded: state >> 32)
    }
    return try #require(rep.representation(using: .png, properties: [:]))
}

@Suite(.serialized) struct D200PageTests: Sendable {
    private let face = DeviceFace(tile: Tile(title: "거실", symbol: "square.fill", colorIndex: 2))

    @MainActor private func page(_ faces: [Int: DeviceFace]) throws -> [Data] {
        try #require(D200Page.render((0..<14).map { faces[$0] }))
    }

    // MARK: Images

    @Test func rendersFourteenOpaqueImages() async throws {
        let images = try await page([0: face, 13: face])
        #expect(images.count == 14)
        for (key, image) in images.enumerated() {
            #expect(image[25] == 2)
            let picture = try Picture(image)
            #expect(picture.width == (key == 13 ? 402 : 196) && picture.height == 196 && picture.isOpaque)
            let isBlack = picture.bytes.enumerated().allSatisfy { $0.offset % 4 == 3 || $0.element == 0 }
            #expect(isBlack == (key != 0 && key != 13))
        }
    }

    @MainActor @Test func needsExactlyFourteenFaces() {
        for count in [0, 13, 15] {
            #expect(D200Page.render(Array(repeating: nil, count: count)) == nil)
        }
    }

    @Test func keysAreUpright() async throws {
        let picture = try await Picture(page([0: face])[0])
        // The yellow icon is above the caption, in the upper 45 of 72 points.
        let rows = (0..<196).filter { y in
            (0..<196).contains { x in
                let color = picture.pixel(x, y)
                return color[0] > 200 && color[1] > 150 && color[2] < 100
            }
        }
        #expect(!rows.isEmpty && rows.allSatisfy { $0 < 125 })
        // The white caption is below it.
        let caption = (130..<196).contains { y in (0..<196).contains { picture.pixel($0, y)[2] > 200 } }
        #expect(caption)
    }

    @Test func wideKeyIsCenteredAndNotStretched() async throws {
        var colored = face
        colored.backgroundRGB = 0x204060
        let images = try await page([0: colored, 13: colored])
        let square = try Picture(images[0]), wide = try Picture(images[13])
        let background = square.pixel(0, 0)
        #expect(background == [0x20, 0x40, 0x60, 255])
        var isSolid = true, difference = 0
        for y in 0..<196 {
            for x in 0..<402 {
                let color = wide.pixel(x, y)
                guard (103..<299).contains(x) else {
                    isSolid = isSolid && color == background
                    continue
                }
                for (a, b) in zip(color, square.pixel(x - 103, y)) { difference += abs(Int(a) - Int(b)) }
            }
        }
        #expect(isSolid)
        // Allow small rounding differences from positioning the centered key.
        #expect(Double(difference) / Double(196 * 196 * 3) < 1)
    }

    @Test func drawsProgressInsteadOfTheState() async throws {
        var state = face, progress = face
        state.state = "2/5"
        progress.state = "켜짐"
        progress.progress = "2/5"
        let images = try await page([0: state, 1: progress, 2: face])
        #expect(images[0] == images[1] && images[0] != images[2])
    }

    // MARK: Archive

    @Test func checksumMatchesTheStandard() {
        #expect(D200Page.crc32("123456789".utf8) == 0xcbf4_3926)
        #expect(D200Page.crc32([UInt8]()) == 0)
    }

    @Test func archiveKeepsTheRenderedImages() async throws {
        let images = try await page([0: face, 6: face, 13: face])
        let archive = try #require(D200Page.archive(images))
        let packed = try checkArchive(archive)
        #expect(packed == images)
    }

    @Test func manifestIsExact() async throws {
        let images = try await page([:])
        let archive = try #require(D200Page.archive(images))
        let manifest = try StoredZip(archive).files[1].data
        // Sorted by column, then by row.
        let slots = (0..<14).sorted { ($0 % 5, $0 / 5) < ($1 % 5, $1 / 5) }.map { key in
            let wide = key == 13 ? #""SmallViewMode":2,"# : ""
            let icon = String(format: "Images/%02d.png", key + 1)
            return #""\#(key % 5)_\#(key / 5)":{\#(wide)"State":0,"ViewParam":[{"Font":{"Align":"bottom","#
                + #""Color":16777215,"FontName":"Source Han Sans SC","ShowTitle":false,"Size":10,"Weight":80},"#
                + #""Icon":"\#(icon)","Text":""}]}"#
        }
        #expect(String(decoding: manifest, as: UTF8.self) == "{" + slots.joined(separator: ",") + "}")
    }

    @Test func paddingWorksForManyPages() async throws {
        for index in 0..<12 {
            var varied = face
            varied.tile.title = "키 \(index)"
            varied.backgroundRGB = 0x102030 &* (index + 1) & 0xffffff
            let images = try await page(Dictionary(uniqueKeysWithValues: (0...index).map { ($0, varied) }))
            let archive = try #require(D200Page.archive(images))
            try checkArchive(archive)
        }
    }

    @Test func detailedImagesAreReducedToFit() async throws {
        let images = try (0..<14).map(noise)
        let total = images.reduce(0) { $0 + $1.count }
        #expect(total > 131_072)
        let archive = try #require(D200Page.archive(images))
        try checkArchive(archive)
    }

    @Test func plainKeysStayExactNextToDetailedOnes() async throws {
        var images = try await page([0: face, 13: face])
        for key in 1..<13 { images[key] = try noise(key) }
        let archive = try #require(D200Page.archive(images))
        let packed = try checkArchive(archive)
        #expect(packed[0] == images[0] && packed[13] == images[13])
    }

    @Test func metadataIsRemoved() async throws {
        var images = try await page([0: face])
        let original = try Picture(images[0])
        images[0] = tagged(images[0], "private note")
        #expect(images[0].range(of: Data("private note".utf8)) != nil)
        let archive = try #require(D200Page.archive(images))
        #expect(archive.range(of: Data("private note".utf8)) == nil && archive.range(of: Data("tEXt".utf8)) == nil)
        let cleaned = try Picture(checkArchive(archive)[0])
        #expect(cleaned.bytes == original.bytes)
    }

    @Test func rejectsWrongImages() async throws {
        let images = try await page([0: face])
        #expect(D200Page.archive([]) == nil)
        #expect(D200Page.archive(Array(images.dropLast())) == nil)
        #expect(D200Page.archive(images + [images[0]]) == nil)
        // The wide image in the place of a square one.
        #expect(D200Page.archive(images.reversed()) == nil)

        var damaged = [UInt8](images[0])
        damaged[damaged.count / 2] ^= 0xff
        for bad in [Data(), Data("not an image".utf8), images[0].dropLast(20), Data(damaged)] {
            #expect(D200Page.archive([bad] + images.dropFirst()) == nil)
        }
    }

    @Test func archivesOffTheMainActor() async throws {
        let images = try await page([3: face])
        let archive = await Task.detached { D200Page.archive(images) }.value
        #expect(archive != nil && archive == D200Page.archive(images))
    }
}
