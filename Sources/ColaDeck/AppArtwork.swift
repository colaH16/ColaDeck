import AppKit
import DeckCore
import Darwin
import ImageIO

extension AppIcon {
    /// Resolve only the explicitly chosen local bundle. Never visit its website or run its executable.
    static func load(from target: AppTarget, limit: AppIconLimit) async -> AppIcon? {
        await localLookup {
            guard target.matchesDisk() else { return nil }
            let icon = NSWorkspace.shared.icon(forFile: target.resolvedPath)
            guard let captured = capture(icon, limit: limit, native: nativeSide(ofBundle: target.resolvedPath)),
                  target.matchesDisk() else { return nil }
            return captured
        }
    }

    /// Takes the smallest representation that fills the limit, or else the largest there is, and never more
    /// pixels than it has. `native` is the side of the largest original, if the system may have enlarged it.
    static func capture(_ icon: NSImage, limit: AppIconLimit, native: Int? = nil) -> AppIcon? {
        let bound = AppIconLimit(width: min(limit.width, native ?? limit.width),
                                 height: min(limit.height, native ?? limit.height))
        let sized = icon.representations.filter { $0.pixelsWide > 0 && $0.pixelsHigh > 0 }
            .sorted { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }
        let filling = sized.first { $0.pixelsWide >= bound.width || $0.pixelsHigh >= bound.height }
        if let source = filling ?? sized.last {
            var rect = NSRect(x: 0, y: 0, width: source.pixelsWide, height: source.pixelsHigh)
            guard let picture = source.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
            // The system may draw for a Retina screen, with more pixels than the representation has.
            return AppIcon(rendering: picture, limit: AppIconLimit(width: min(bound.width, source.pixelsWide),
                                                                   height: min(bound.height, source.pixelsHigh)))
        }
        // Without pixels of its own, a vector image is drawn at the size that is needed.
        guard icon.size.width > 0, icon.size.height > 0 else { return nil }
        let factor = min(CGFloat(bound.width) / icon.size.width, CGFloat(bound.height) / icon.size.height)
        var rect = NSRect(x: 0, y: 0, width: icon.size.width * factor, height: icon.size.height * factor)
        guard let picture = icon.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        return AppIcon(rendering: picture, limit: bound)
    }

    /// The largest picture in the icon file of a bundle. The system offers every size, even if it has to
    /// enlarge a small original. Nil if the icon comes from an asset catalog or cannot be read.
    static func nativeSide(ofBundle path: String) -> Int? {
        let contents = URL(filePath: path, directoryHint: .isDirectory).appending(path: "Contents")
        guard let data = bundleFile(contents.appending(path: "Info.plist"), maximum: 4 * 1024 * 1024),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIconName"] == nil, let name = info["CFBundleIconFile"] as? String,
              !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.utf8.contains(0) else { return nil }
        let file = contents.appending(path: "Resources").appending(path: name.contains(".") ? name : name + ".icns")
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let bytes = bundleFile(file, maximum: 16 * 1024 * 1024),
              let source = CGImageSourceCreateWithData(bytes as CFData, options) else { return nil }
        return (0..<min(CGImageSourceGetCount(source), 64)).compactMap { index -> Int? in
            let info = CGImageSourceCopyPropertiesAtIndex(source, index, options) as? [CFString: Any]
            guard let width = info?[kCGImagePropertyPixelWidth] as? Int,
                  let height = info?[kCGImagePropertyPixelHeight] as? Int else { return nil }
            return max(width, height)
        }.filter { $0 > 0 }.max()
    }

    // Treat bundle metadata as untrusted. Refuse links, streams and unbounded reads
    // even if the target is replaced while the icon is being captured.
    private static func bundleFile(_ url: URL, maximum: Int) -> Data? {
        let path = url.path(percentEncoded: false)
        let local = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        let fd = Darwin.open(local, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size > 0, info.st_size <= maximum,
              let data = try? handle.read(upToCount: maximum + 1), data.count == info.st_size else { return nil }
        return data
    }

    private static let pixelFormat = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    private final class BitmapKey: NSObject {
        let icon: AppIcon

        init(_ icon: AppIcon) { self.icon = icon }

        override var hash: Int { icon.hashValue }
        override func isEqual(_ object: Any?) -> Bool { (object as? BitmapKey)?.icon == icon }
    }

    /// Icons hold compressed pixels, and the editor draws them again with every change. Bounded, and emptied
    /// by the system when memory is short. NSCache is safe to use from any thread.
    private nonisolated(unsafe) static let bitmaps: NSCache<BitmapKey, CGImage> = {
        let cache = NSCache<BitmapKey, CGImage>()
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()

    var bitmap: CGImage? {
        let key = BitmapKey(self)
        if let cached = Self.bitmaps.object(forKey: key) { return cached }
        let pixels = rgba
        guard pixels.count == width * height * 4, let provider = CGDataProvider(data: pixels as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: Self.pixelFormat), provider: provider,
                                  decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        Self.bitmaps.setObject(image, forKey: key, cost: pixels.count)
        return image
    }

    /// As large as its pixels. Views have to scale it to fit, since it need not be square.
    var image: NSImage {
        let size = NSSize(width: width, height: height)
        guard let bitmap else { return NSImage(size: size) }
        return NSImage(cgImage: bitmap, size: size)
    }
}

extension Tile {
    /// Lock and service warnings can temporarily replace the app symbol.
    var staticArtwork: AppIcon? { symbol == "app.fill" ? appIcon : nil }
}
