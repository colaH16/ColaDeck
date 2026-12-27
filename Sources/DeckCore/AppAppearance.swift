import Foundation

/// AC-061. Inline pixels only. Restoring an icon never requires reading the original application.
public struct AppIcon: Codable, Hashable, Sendable {
    public static let side = 64
    /// RGBA8 with premultiplied alpha, no row padding.
    public let rgba: Data

    public init?(rgba: Data) {
        guard rgba.count == Self.side * Self.side * 4 else { return nil }
        let premultiplied = rgba.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            for offset in stride(from: 0, to: bytes.count, by: 4) {
                let alpha = bytes[offset + 3]
                if bytes[offset] > alpha || bytes[offset + 1] > alpha || bytes[offset + 2] > alpha {
                    return false
                }
            }
            return true
        }
        guard premultiplied else { return nil }
        self.rgba = rgba
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let icon = try AppIcon(rgba: container.decode(Data.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid app icon pixels")
        }
        self = icon
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rgba)
    }
}

/// AC-062. Independent of input actions and of any live value shown on the key.
public struct AppBackground: Codable, Hashable, Sendable {
    public var target: AppTarget {
        didSet {
            if oldValue != target { showLocked = false }
        }
    }
    public var running: Int
    public var stopped: Int
    public var showLocked: Bool

    public init(target: AppTarget, running: Int = 0x167549, stopped: Int = 0x28282B, showLocked: Bool = false) {
        self.target = target
        self.running = running
        self.stopped = stopped
        self.showLocked = showLocked
    }

    public var isValid: Bool {
        // AppTarget checks the UUID for web apps. A stored flag must not let
        // a Safari web app bypass that check as an ordinary application.
        target.isValid && target.isWebApp == target.bundleID.hasPrefix(AppTarget.webPrefix)
            && (0...0xFFFFFF).contains(running) && (0...0xFFFFFF).contains(stopped)
    }
}
