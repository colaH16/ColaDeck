import CoreGraphics
import Foundation

extension AppIcon {
    /// Keep only aspect-fitted, premultiplied sRGB pixels, independent of source metadata.
    public init?(rendering snapshot: CGImage) {
        let side = Self.side
        let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                     bytesPerRow: 4 * side, space: space, bitmapInfo: format),
              let pixels = canvas.data else { return nil }
        canvas.clear(CGRect(x: 0, y: 0, width: side, height: side))
        canvas.interpolationQuality = .high
        let factor = CGFloat(side) / CGFloat(max(snapshot.width, snapshot.height))
        let w = CGFloat(snapshot.width) * factor, h = CGFloat(snapshot.height) * factor
        canvas.draw(snapshot, in: CGRect(x: (CGFloat(side) - w) / 2, y: (CGFloat(side) - h) / 2, width: w, height: h))
        self.init(rgba: Data(bytes: pixels, count: side * side * 4))
    }
}
