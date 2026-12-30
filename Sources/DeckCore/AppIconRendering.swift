import CoreGraphics
import Foundation

/// The most pixels a newly captured icon may have. Stored icons are never resized to fit another key.
public struct AppIconLimit: Equatable, Sendable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = min(max(width, 1), AppIcon.maxWidth)
        self.height = min(max(height, 1), AppIcon.maxHeight)
    }

    /// The size of a picture within the limit, with its proportions. Never larger than the picture itself.
    public func fitting(width: Int, height: Int) -> (width: Int, height: Int) {
        guard width > self.width || height > self.height else { return (width, height) }
        let factor = min(Double(self.width) / Double(width), Double(self.height) / Double(height))
        func scaled(_ length: Int, atMost limit: Int) -> Int {
            min(max(Int((Double(length) * factor).rounded()), 1), limit)
        }
        return (scaled(width, atMost: self.width), scaled(height, atMost: self.height))
    }
}

extension DeckGrid {
    /// For an icon that is chosen or imported for this slot. Storage behind the keys counts as a normal key.
    public func iconLimit(at index: Int) -> AppIconLimit {
        switch self {
        case .mk2: AppIconLimit(width: 144, height: 144)
        case .d200: AppIconLimit(width: index == keyCount - 1 ? 804 : 392, height: 392)
        }
    }
}

extension AppIcon {
    /// Keep only premultiplied sRGB pixels, independent of source metadata. Shrinks a picture that is
    /// larger than the limit, and never pads or enlarges one.
    public init?(rendering picture: CGImage, limit: AppIconLimit) {
        guard picture.width > 0, picture.height > 0 else { return nil }
        let size = limit.fitting(width: picture.width, height: picture.height)
        let bounds = CGRect(x: 0, y: 0, width: size.width, height: size.height)
        let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8,
                                     bytesPerRow: 4 * size.width, space: space, bitmapInfo: format),
              let pixels = canvas.data else { return nil }
        canvas.clear(bounds)
        let keepsSize = size.width == picture.width && size.height == picture.height
        canvas.interpolationQuality = keepsSize ? .none : .high
        canvas.draw(picture, in: bounds)
        self.init(width: size.width, height: size.height,
                  rgba: Data(bytes: pixels, count: size.width * size.height * 4))
    }
}
