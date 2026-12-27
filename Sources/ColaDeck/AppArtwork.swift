import AppKit
import DeckCore

extension AppIcon {
    /// Resolve only the explicitly chosen local bundle. Never visit its website or run its executable.
    static func load(from target: AppTarget) async -> AppIcon? {
        await localLookup {
            guard target.matchesDisk() else { return nil }
            let icon = NSWorkspace.shared.icon(forFile: target.resolvedPath)
            var bounds = NSRect(x: 0, y: 0, width: side, height: side)
            guard let artwork = icon.cgImage(forProposedRect: &bounds, context: nil, hints: nil),
                  let snapshot = AppIcon(snapshot: artwork), target.matchesDisk() else { return nil }
            return snapshot
        }
    }

    private static let pixelFormat = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

    init?(snapshot: CGImage) {
        let side = Self.side
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                     bytesPerRow: 4 * side, space: space, bitmapInfo: Self.pixelFormat),
              let pixels = canvas.data else { return nil }
        canvas.clear(CGRect(x: 0, y: 0, width: side, height: side))
        canvas.interpolationQuality = .high
        let factor = CGFloat(side) / CGFloat(max(snapshot.width, snapshot.height))
        let w = CGFloat(snapshot.width) * factor, h = CGFloat(snapshot.height) * factor
        canvas.draw(snapshot, in: CGRect(x: (CGFloat(side) - w) / 2, y: (CGFloat(side) - h) / 2, width: w, height: h))
        self.init(rgba: Data(bytes: pixels, count: side * side * 4))
    }

    var bitmap: CGImage? {
        guard let provider = CGDataProvider(data: rgba as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return CGImage(width: Self.side, height: Self.side, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: Self.side * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: Self.pixelFormat),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    var image: NSImage {
        let size = NSSize(width: Self.side, height: Self.side)
        guard let bitmap else { return NSImage(size: size) }
        return NSImage(cgImage: bitmap, size: size)
    }
}

extension Tile {
    /// Lock and service warnings can temporarily replace the app symbol.
    var staticArtwork: AppIcon? { symbol == "app.fill" ? appIcon : nil }
}
