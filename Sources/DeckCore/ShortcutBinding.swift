/// The app that receives a shortcut. The case and label names are stored in board files.
public enum ShortcutTarget: Codable, Hashable, Sendable {
    /// Whichever app is frontmost when the key is pressed.
    case current
    /// Only this app, and only while it runs. Never a reason to launch or activate it.
    case application(bundleID: String, path: String)

    /// Syntax only, so an app that is missing or not running stays valid.
    var isValid: Bool {
        switch self {
        case .current: true
        case .application(let bundleID, let path):
            Self.validBundleID(bundleID) && LocalAction.app(path).isValid
        }
    }

    /// Dots are not required, and underscores are allowed, because real apps have such identifiers.
    private static func validBundleID(_ text: String) -> Bool {
        guard text.utf8.count <= 255 else { return false }
        return text.utf8.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && part.allSatisfy { byte in
                (48...57).contains(byte) || (97...122).contains(byte | 0x20)
                    || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
            }
        }
    }
}

/// One keyboard shortcut and the app it is meant for. Never holds text to type or a sequence of keys.
public struct ShortcutBinding: Codable, Hashable, Sendable {
    public let chord: ShortcutChord
    public let target: ShortcutTarget

    public init(chord: ShortcutChord, target: ShortcutTarget = .current) {
        self.chord = chord
        self.target = target
    }

    /// Whether the binding may be stored. Says nothing about whether it can be sent right now.
    public var isValid: Bool { chord.isSupportedKey && target.isValid }
}
