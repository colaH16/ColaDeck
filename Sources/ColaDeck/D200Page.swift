import CoreGraphics
import DeckCore
import Foundation
import ImageIO

/// A whole D200 page: 14 upright images and the archive that carries them to the device. Nothing is stored.
enum D200Page {
    static let keyCount = DeckGrid.d200.keyCount
    /// The archive has to stay below this size.
    static let archiveLimit = 131_072

    static func size(of key: Int) -> (width: Int, height: Int) {
        (key == keyCount - 1 ? 402 : 196, 196)
    }

    /// Opaque PNG images in key order. A key without a face is black.
    @MainActor static func render(_ faces: [DeviceFace?]) -> [Data]? {
        guard faces.count == keyCount else { return nil }
        var blank: [Int: Data] = [:]
        var images: [Data] = []
        for (key, face) in faces.enumerated() {
            let size = Self.size(of: key)
            if face == nil, let cached = blank[size.width] {
                images.append(cached)
                continue
            }
            let pixels: Pixels
            if let face {
                guard let context = KeyRenderer.upright(face, width: size.width, height: size.height),
                      let drawn = Pixels(context) else { return nil }
                pixels = drawn
            } else {
                pixels = Pixels(width: size.width, height: size.height,
                                rgb: Array(repeating: 0, count: size.width * size.height))
            }
            guard let png = pixels.png(colors: 256) else { return nil }
            let data = Data(png)
            if face == nil { blank[size.width] = data }
            images.append(data)
        }
        return images
    }

    /// Safe on any thread. Nil unless there are 14 images of the right sizes. Images that take up more than
    /// their share lose colors, then detail, but only as far as the size of the archive requires.
    static func archive(_ images: [Data]) -> Data? {
        guard images.count == keyCount, let manifest = makeManifest() else { return nil }
        var files: [[UInt8]] = []
        for (key, image) in images.enumerated() {
            guard let file = cleaned(image, key: key) else { return nil }
            files.append(file)
        }
        if let archive = pack(files, manifest: manifest) { return archive }

        // If every image keeps to its share, the archive fits. The wide key counts twice.
        let share = 8_200
        let levels: [(colors: Int, block: Int)] = [(128, 1), (48, 1), (24, 1), (64, 2), (24, 2), (16, 4)]
        var originals: [Int: Pixels] = [:]
        for level in levels {
            let large = files.indices
                .filter { files[$0].count > ($0 == keyCount - 1 ? 2 * share : share) }
                .sorted { files[$0].count > files[$1].count }
            for key in large {
                guard let original = originals[key] ?? Pixels(png: images[key], size: size(of: key)) else { return nil }
                originals[key] = original
                guard let smaller = original.averaged(block: level.block).png(colors: level.colors) else { return nil }
                guard smaller.count < files[key].count else { continue }
                files[key] = smaller
                if let archive = pack(files, manifest: manifest) { return archive }
            }
        }
        return nil
    }

    // MARK: Manifest

    private static func makeManifest() -> [UInt8]? {
        var root: [String: Any] = [:]
        for key in 0..<keyCount {
            let font: [String: Any] = [
                "Align": "bottom", "Color": 16_777_215, "FontName": "Source Han Sans SC",
                "ShowTitle": false, "Size": 10, "Weight": 80,
            ]
            var slot: [String: Any] = [
                "State": 0, "ViewParam": [["Icon": imageName(key), "Text": "", "Font": font] as [String: Any]],
            ]
            if key == keyCount - 1 { slot["SmallViewMode"] = 2 }
            root["\(key % 5)_\(key / 5)"] = slot
        }
        return (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys, .withoutEscapingSlashes]))
            .map { [UInt8]($0) }
    }

    private static func imageName(_ key: Int) -> String {
        "Images/" + (key < 9 ? "0" : "") + "\(key + 1).png"
    }

    // MARK: ZIP

    private struct Entry {
        let name: [UInt8]
        let crc: UInt32
        let size: Int
        /// Position of the local header. Counts from the end of the padding, except for the padding itself.
        let offset: Int
    }

    /// The device receives the file in packets of 1024 bytes, the first of which starts with an 8-byte
    /// header. It mistakes a later packet for a new command if it begins with one of these bytes.
    private static func isUnsafe(_ byte: UInt8) -> Bool { byte == 0 || byte == 0x7c }
    private static let packet = 1024
    private static let firstBoundary = 1016

    /// Nil if the files do not fit, or in the unlikely case that no padding makes them safe to send.
    private static func pack(_ images: [[UInt8]], manifest: [UInt8]) -> Data? {
        let padName = Array("pad.txt".utf8)
        var files: [(name: String, bytes: [UInt8])] = [("manifest.json", manifest)]
        for (key, image) in images.enumerated() { files.append((name: imageName(key), bytes: image)) }
        files.append((name: "sentinel.txt", bytes: []))

        // The padding only moves these bytes, so they are built and scanned once.
        var body: [UInt8] = []
        var entries: [Entry] = []
        for file in files {
            let entry = Entry(name: Array(file.name.utf8), crc: crc32(file.bytes), size: file.bytes.count,
                              offset: body.count)
            entries.append(entry)
            appendLocalHeader(entry, to: &body)
            body += file.bytes
        }
        let padStart = 30 + padName.count
        let directorySize = 46 + padName.count + entries.reduce(0) { $0 + 46 + $1.name.count }
        let room = archiveLimit - 1 - padStart - body.count - directorySize - 22
        guard room >= 1 else { return nil }

        // Exactly one padding length puts a given byte of the body at the start of a packet.
        var blocked = [Bool](repeating: false, count: packet)
        for (index, byte) in body.enumerated() where isUnsafe(byte) {
            blocked[modulo(firstBoundary - padStart - index)] = true
        }

        var state = crcStart
        for count in 1...min(packet, room) {
            state = crcStep(state, 0x2e)
            guard !blocked[count % packet] else { continue }
            let pad = Entry(name: padName, crc: ~state, size: count, offset: 0)
            let start = padStart + count + body.count
            let directory = makeDirectory(pad: pad, entries: entries, shift: padStart + count, start: start)
            let first = modulo(firstBoundary - start)
            guard !stride(from: first, to: directory.count, by: packet).contains(where: { isUnsafe(directory[$0]) })
            else { continue }

            var archive: [UInt8] = []
            archive.reserveCapacity(start + directory.count)
            appendLocalHeader(pad, to: &archive)
            archive += repeatElement(0x2e, count: count)
            archive += body
            archive += directory
            return Data(archive)
        }
        return nil
    }

    private static func modulo(_ value: Int) -> Int {
        let rest = value % packet
        return rest < 0 ? rest + packet : rest
    }

    /// Fields shared by local and central headers: version 2.0, no flags, stored, 1980-01-01 00:00.
    private static func appendCommon(_ entry: Entry, to bytes: inout [UInt8]) {
        for value in [20, 0, 0, 0, 0x21] as [UInt16] { bytes.append(little: value) }
        bytes.append(little: entry.crc)
        bytes.append(little: UInt32(entry.size))
        bytes.append(little: UInt32(entry.size))
        bytes.append(little: UInt16(entry.name.count))
        bytes.append(little: UInt16(0)) // no extra field
    }

    private static func appendLocalHeader(_ entry: Entry, to bytes: inout [UInt8]) {
        bytes.append(little: UInt32(0x0403_4b50))
        appendCommon(entry, to: &bytes)
        bytes += entry.name
    }

    /// The central directory and its end record. `start` is its position in the archive.
    private static func makeDirectory(pad: Entry, entries: [Entry], shift: Int, start: Int) -> [UInt8] {
        var bytes: [UInt8] = []
        func append(_ entry: Entry, at offset: Int) {
            bytes.append(little: UInt32(0x0201_4b50))
            bytes.append(little: UInt16(20))
            appendCommon(entry, to: &bytes)
            // No comment, first disk, no attributes.
            bytes += repeatElement(0, count: 10)
            bytes.append(little: UInt32(offset))
            bytes += entry.name
        }
        append(pad, at: 0)
        for entry in entries { append(entry, at: shift + entry.offset) }

        let size = bytes.count, count = UInt16(entries.count + 1)
        bytes.append(little: UInt32(0x0605_4b50))
        bytes += repeatElement(0, count: 4)
        bytes.append(little: count)
        bytes.append(little: count)
        bytes.append(little: UInt32(size))
        bytes.append(little: UInt32(start))
        bytes.append(little: UInt16(0))
        return bytes
    }

    // MARK: CRC

    private static let crcStart: UInt32 = 0xffff_ffff
    private static let crcTable: [UInt32] = (0..<256).map { index in
        (0..<8).reduce(UInt32(index)) { value, _ in value & 1 == 1 ? 0xedb8_8320 ^ (value >> 1) : value >> 1 }
    }

    private static func crcStep(_ state: UInt32, _ byte: UInt8) -> UInt32 {
        crcTable[Int((state ^ UInt32(byte)) & 0xff)] ^ (state >> 8)
    }

    /// The checksum of both ZIP and PNG.
    static func crc32(_ bytes: some Sequence<UInt8>) -> UInt32 {
        ~bytes.reduce(crcStart, crcStep)
    }

    // MARK: PNG

    fileprivate static let signature: [UInt8] = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]

    /// A PNG that holds nothing but opaque pixels. Anything else, such as text or transparency, makes the
    /// image be drawn anew. Nil for a damaged file or a wrong size.
    private static func cleaned(_ image: Data, key: Int) -> [UInt8]? {
        let bytes = [UInt8](image), size = Self.size(of: key)
        guard bytes.starts(with: signature) else { return nil }
        var position = signature.count
        var isPlain = true, isComplete = false
        while !isComplete {
            guard bytes.count - position >= 12 else { return nil }
            let length = Int(bytes.big32(at: position))
            guard length <= bytes.count - position - 12 else { return nil }
            let content = position + 8, end = content + length
            guard crc32(bytes[(position + 4)..<end]) == bytes.big32(at: end) else { return nil }
            let type = String(decoding: bytes[(position + 4)..<content], as: UTF8.self)
            if position == signature.count {
                guard type == "IHDR", length == 13, Int(bytes.big32(at: content)) == size.width,
                      Int(bytes.big32(at: content + 4)) == size.height else { return nil }
                // 8 bits, either RGB or a palette, not interlaced.
                isPlain = bytes[content + 8] == 8 && [2, 3].contains(bytes[content + 9]) && bytes[content + 12] == 0
            } else if !["PLTE", "IDAT", "IEND"].contains(type) {
                isPlain = false
            }
            isComplete = type == "IEND"
            position = end + 4
        }
        if isPlain, position == bytes.count { return bytes }
        return Pixels(png: image, size: size)?.png(colors: 256)
    }
}

// MARK: - Pixels

/// Opaque sRGB pixels as 0xRRGGBB, from the top left.
private struct Pixels {
    let width, height: Int
    let rgb: [UInt32]

    init(width: Int, height: Int, rgb: [UInt32]) {
        self.width = width
        self.height = height
        self.rgb = rgb
    }

    /// Reads an opaque RGBA8 context.
    init?(_ context: CGContext) {
        guard let data = context.data else { return nil }
        let width = context.width, height = context.height, stride = context.bytesPerRow
        let bytes = data.assumingMemoryBound(to: UInt8.self)
        var rgb: [UInt32] = []
        rgb.reserveCapacity(width * height)
        for y in 0..<height {
            for x in 0..<width {
                let pixel = bytes + y * stride + x * 4
                rgb.append(UInt32(pixel[0]) << 16 | UInt32(pixel[1]) << 8 | UInt32(pixel[2]))
            }
        }
        self.init(width: width, height: height, rgb: rgb)
    }

    /// Decodes an image of exactly this size on black.
    init?(png: Data, size: (width: Int, height: Int)) {
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == size.width, image.height == size.height,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8,
                                      bytesPerRow: size.width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                        | CGBitmapInfo.byteOrder32Big.rawValue)
        else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: size.width, height: size.height)
        context.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
        context.fill(bounds)
        context.interpolationQuality = .none
        context.draw(image, in: bounds)
        self.init(context)
    }

    /// Less detail at the same size: every square of `block` pixels gets a single color.
    func averaged(block: Int) -> Pixels {
        guard block > 1 else { return self }
        var result = rgb
        for top in stride(from: 0, to: height, by: block) {
            for left in stride(from: 0, to: width, by: block) {
                let rows = top..<min(top + block, height), columns = left..<min(left + block, width)
                var red = 0, green = 0, blue = 0
                for y in rows {
                    for x in columns {
                        let color = rgb[y * width + x]
                        red += Int(color >> 16)
                        green += Int(color >> 8 & 0xff)
                        blue += Int(color & 0xff)
                    }
                }
                let count = rows.count * columns.count
                let color = UInt32(red / count) << 16 | UInt32(green / count) << 8 | UInt32(blue / count)
                for y in rows {
                    for x in columns { result[y * width + x] = color }
                }
            }
        }
        return Pixels(width: width, height: height, rgb: result)
    }

    // MARK: Palette

    private struct Shade {
        let color: UInt32
        let count: Int
        func channel(_ shift: UInt32) -> Int { Int(color >> shift & 0xff) }
    }

    /// A range of shades that share one palette entry.
    private struct Box {
        let range: Range<Int>
        /// The channel with the widest spread.
        let shift: UInt32
        let weight: Double

        init(_ range: Range<Int>, of shades: [Shade]) {
            var widest: (shift: UInt32, spread: Int) = (0, -1)
            for shift in [8, 16, 0] as [UInt32] {
                var low = 255, high = 0
                for shade in shades[range] {
                    low = min(low, shade.channel(shift))
                    high = max(high, shade.channel(shift))
                }
                if high - low > widest.spread { widest = (shift, high - low) }
            }
            self.range = range
            shift = widest.shift
            let count = shades[range].reduce(0) { $0 + $1.count }
            weight = Double(widest.spread) * Double(count).squareRoot()
        }
    }

    /// Exact if there are few enough colors, and otherwise a median cut.
    private func makePalette(limit: Int) -> (colors: [UInt32], indexes: [UInt32: UInt8]) {
        var shades: [Shade] = []
        let sorted = rgb.sorted()
        var start = 0
        while start < sorted.count {
            var end = start + 1
            while end < sorted.count, sorted[end] == sorted[start] { end += 1 }
            shades.append(Shade(color: sorted[start], count: end - start))
            start = end
        }

        var boxes: [Box]
        if shades.count <= limit {
            boxes = shades.indices.map { Box($0..<($0 + 1), of: shades) }
        } else {
            boxes = [Box(shades.indices, of: shades)]
            while boxes.count < limit,
                  let index = boxes.indices.max(by: { boxes[$0].weight < boxes[$1].weight }),
                  boxes[index].range.count > 1 {
                let box = boxes[index], range = box.range
                shades[range].sort { $0.channel(box.shift) < $1.channel(box.shift) }
                let total = shades[range].reduce(0) { $0 + $1.count }
                var cut = range.lowerBound, passed = 0
                while passed * 2 < total {
                    passed += shades[cut].count
                    cut += 1
                }
                cut = min(cut, range.upperBound - 1)
                boxes[index] = Box(range.lowerBound..<cut, of: shades)
                boxes.append(Box(cut..<range.upperBound, of: shades))
            }
        }

        var colors: [UInt32] = [], indexes: [UInt32: UInt8] = [:]
        for (index, box) in boxes.enumerated() {
            colors.append(Self.color(for: shades[box.range]))
            for shade in shades[box.range] { indexes[shade.color] = UInt8(index) }
        }
        return (colors, indexes)
    }

    /// A color that makes up most of a box, such as a background, stays exact.
    private static func color(for shades: ArraySlice<Shade>) -> UInt32 {
        let total = shades.reduce(0) { $0 + $1.count }
        if let main = shades.max(by: { $0.count < $1.count }), main.count * 2 > total { return main.color }
        func mean(_ shift: UInt32) -> UInt32 {
            let sum = shades.reduce(0) { $0 + $1.channel(shift) * $1.count }
            return UInt32((sum + total / 2) / total) << shift
        }
        return mean(16) | mean(8) | mean(0)
    }

    // MARK: Encoding

    /// Use RGB like the firmware test images. Quantization only reduces the number of distinct colors. `colors` is at most 256.
    func png(colors limit: Int) -> [UInt8]? {
        let palette = limit < 256 ? makePalette(limit: max(limit, 1)) : nil
        var rows: [UInt8] = []
        rows.reserveCapacity((width * 3 + 1) * height)
        // On pure black all PNG row filters produce exactly the same samples. Vary the
        // filter to avoid a long run of zero bytes in DEFLATE at every possible HID boundary.
        let black = rgb.allSatisfy { $0 == 0 }
        var seed: UInt32 = 7
        for y in 0..<height {
            seed = seed &* 1664525 &+ 1013904223
            rows.append(black ? UInt8((seed >> 16) % 5) : 0)
            for x in 0..<width {
                var color = rgb[y * width + x]
                if let palette, let index = palette.indexes[color] { color = palette.colors[Int(index)] }
                rows.append(UInt8(color >> 16))
                rows.append(UInt8(truncatingIfNeeded: color >> 8))
                rows.append(UInt8(truncatingIfNeeded: color))
            }
        }
        // Foundation's "zlib" is raw DEFLATE. PNG also needs the header and the checksum.
        guard let deflated = try? (Data(rows) as NSData).compressed(using: .zlib) else { return nil }
        var stream: [UInt8] = [0x78, 0x9c]
        stream += [UInt8](deflated as Data)
        stream.append(big: Self.adler32(rows))

        var header: [UInt8] = []
        header.append(big: UInt32(width))
        header.append(big: UInt32(height))
        header += [8, 2, 0, 0, 0] // 8-bit RGB, not interlaced
        var bytes = D200Page.signature
        Self.append("IHDR", header, to: &bytes)
        Self.append("IDAT", stream, to: &bytes)
        Self.append("IEND", [], to: &bytes)
        return bytes
    }

    private static func append(_ type: String, _ content: [UInt8], to bytes: inout [UInt8]) {
        let chunk = Array(type.utf8) + content
        bytes.append(big: UInt32(content.count))
        bytes += chunk
        bytes.append(big: D200Page.crc32(chunk))
    }

    private static func adler32(_ bytes: [UInt8]) -> UInt32 {
        var low: UInt32 = 1, high: UInt32 = 0
        for byte in bytes {
            low = (low + UInt32(byte)) % 65_521
            high = (high + low) % 65_521
        }
        return high << 16 | low
    }
}

private extension [UInt8] {
    mutating func append(little value: some FixedWidthInteger) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    mutating func append(big value: UInt32) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }

    func big32(at index: Int) -> UInt32 {
        self[index..<(index + 4)].reduce(0) { $0 << 8 | UInt32($1) }
    }
}
