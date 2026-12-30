import Foundation
import ImageIO

/// AC-056. Resolve the selected state's picture relative to its panel. Some exports
/// keep a shared Images folder at the profile root. Only absence permits that fallback.
extension ElgatoSource {
    static func includingImages(
        in manifests: [String: Data], budget: ElgatoSourceBudget,
        read: ([String], inout ElgatoSourceBudget) throws -> Data?
    ) -> [String: Data] {
        // The manifest-only reader also accepts incomplete profiles. Leave reporting
        // malformed graphs to the importer and never visit their image references.
        guard let source = try? ElgatoImport.Source(manifests, resolveImages: false) else { return manifests }
        var result = manifests
        var remaining = budget
        let directories = panelDirectories(manifests)
        var attempted = Set<String>()
        for id in source.pages + source.folders {
            guard let directory = directories[id] else { continue }
            for key in source.panels[id]?.keys ?? [] {
                guard let name = key.image, let parts = imageComponents(name) else { continue }
                let local = [pagesName, directory] + parts
                let path = local.joined(separator: "/")
                guard attempted.insert(path).inserted else { continue }
                // Store shared artwork by the panel that actually resolved it.
                // An unsafe local item must not pick up another panel's fallback.
                result[path] = try? read(local, &remaining) ?? read(parts, &remaining)
            }
        }
        return result
    }

    static func panelDirectories(_ files: [String: Data]) -> [UUID: String] {
        var result: [UUID: String] = [:]
        for path in files.keys {
            let parts = path.split(separator: "/")
            guard parts.count == 3, parts[0] == pagesName, parts[2] == manifestName,
                  let id = UUID(uuidString: String(parts[1])), parts[1].lowercased() == id.uuidString.lowercased()
            else { continue }
            result[id] = String(parts[1])
        }
        return result
    }

    /// Never interpret a URL or give openat a path. Check raw bytes because Swift
    /// grapheme clusters can otherwise conceal a slash next to a combining mark.
    static func imageComponents(_ name: String) -> [String]? {
        guard name.utf8.count <= 1024, !name.utf8.contains(where: { $0 < 32 || $0 == 58 || $0 == 92 }) else {
            return nil
        }
        let parts = name.utf8.split(separator: 47, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        guard (2...8).contains(parts.count), parts.first == "Images",
              parts.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 255 && $0 != "." && $0 != ".." })
        else { return nil }
        return parts
    }
}

struct ElgatoImageRenderer {
    struct Result {
        let icon: AppIcon?
        let issue: String?

        init(_ issue: String) {
            icon = nil
            self.issue = issue + " 기본 아이콘을 사용합니다."
        }

        init(icon: AppIcon) {
            self.icon = icon
            issue = nil
        }
    }

    private var remainingPixels = 64 * 1024 * 1024
    /// By size as well, since a wide key may share its picture with a normal one.
    private var cache: [String: Result] = [:]
    private let directories: [UUID: String]

    init(_ files: [String: Data]) {
        directories = ElgatoSource.panelDirectories(files)
    }

    mutating func render(_ name: String, page: UUID, limit: AppIconLimit, in files: [String: Data]) -> Result {
        guard let directory = directories[page], ElgatoSource.imageComponents(name) != nil else {
            return Result("프로필 내부의 안전한 이미지 경로만 지원합니다.")
        }
        let local = "Profiles/\(directory)/\(name)"
        let path = files[local] == nil ? name : local
        guard let bytes = files[path], !bytes.isEmpty else {
            return Result("이미지를 읽을 수 없거나 파일 크기 한도를 넘었습니다.")
        }
        let key = "\(limit.width)x\(limit.height)/\(path)"
        if let result = cache[key] { return result }
        let result = autoreleasepool { decode(bytes, limit: limit) }
        cache[key] = result
        return result
    }

    private mutating func decode(_ data: Data, limit: AppIconLimit) -> Result {
        let unsupported = Result("애니메이션과 SVG는 지원하지 않습니다. 정적 PNG·JPEG만 가져옵니다.")
        let corrupt = Result("이미지 파일이 손상되었습니다.")
        let png = data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
        if png {
            // ImageIO can report a single image for APNG. Inspect the chunk stream
            // explicitly, including checksums that a tolerant decoder may ignore.
            let bytes = Array(data)
            var offset = 8
            var ended = false
            var chunks = 0
            while offset + 12 <= bytes.count {
                chunks += 1
                guard chunks <= 4096 else { return corrupt }
                let length = Self.read32(bytes, offset)
                let end = offset + 8 + length
                guard end + 4 <= bytes.count else { return corrupt }
                let type = Self.read32(bytes, offset + 4)
                if type == 0x6163544C { return unsupported } // acTL
                guard Int(ElgatoSourceArchive.crc32(Array(bytes[(offset + 4)..<end]))) == Self.read32(bytes, end)
                else { return corrupt }
                offset = end + 4
                if type == 0x49454E44 { // IEND
                    ended = length == 0 && offset == bytes.count
                    break
                }
            }
            guard ended else { return corrupt }
        } else {
            guard data.starts(with: [255, 216, 255]) else { return unsupported }
            guard data.suffix(2).elementsEqual([255, 217]) else { return corrupt }
        }

        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetType(source) as String? == (png ? "public.png" : "public.jpeg"),
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int else { return corrupt }
        guard (1...2048).contains(width), (1...2048).contains(height),
              width * height <= remainingPixels else { return Result("이미지 해상도 한도를 넘었습니다.") }
        remainingPixels -= width * height
        // Orientations from 5 on lie on their side.
        let orientation = info[kCGImagePropertyOrientation] as? Int ?? 1
        let turned = (5...8).contains(orientation)
        let upright = (width: turned ? height : width, height: turned ? width : height)
        let size = limit.fitting(width: upright.width, height: upright.height)
        let image: CGImage?
        if orientation == 1, size == upright {
            // The original pixels, without a pass through the thumbnail scaler.
            image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        } else {
            let thumbnail: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(size.width, size.height),
                kCGImageSourceShouldCacheImmediately: true
            ]
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnail as CFDictionary)
        }
        guard let image, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let icon = AppIcon(rendering: image, limit: limit) else { return corrupt }
        return Result(icon: icon)
    }

    private static func read32(_ bytes: [UInt8], _ offset: Int) -> Int {
        bytes[offset..<(offset + 4)].reduce(0) { ($0 << 8) | Int($1) }
    }
}
