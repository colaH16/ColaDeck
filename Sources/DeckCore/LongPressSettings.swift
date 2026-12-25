/// When a held key counts as a long press, and when holding it even longer cancels it.
/// Times are whole centiseconds from key down, so stored values compare exactly.
/// Out-of-range values are kept as they are; `Board.validated()` rejects them.
public struct LongPressSettings: Codable, Equatable, Sendable {
    public var recognition: Int
    /// Must stay valid even while cancellation is off, since single keys can turn it on.
    public var cancellation: Int
    /// The default for keys without an `Entry.cancelOverride`.
    public var cancellationEnabled: Bool

    public static let recognitionRange = 10...150
    public static let cancellationRange = 50...300

    /// The first defaults. Boards with common timing were stored without them, so a missing
    /// value still means these there. Never change them along with the current defaults.
    static let omittedDefaults = LongPressSettings(recognition: 70, cancellation: 200, cancellationEnabled: true)

    public init(recognition: Int = 30, cancellation: Int = 100, cancellationEnabled: Bool = true) {
        self.recognition = recognition
        self.cancellation = cancellation
        self.cancellationEnabled = cancellationEnabled
    }

    public var isValid: Bool {
        // The ranges come first, so the addition cannot overflow.
        Self.recognitionRange.contains(recognition) && Self.cancellationRange.contains(cancellation)
            && cancellation >= recognition + 1
    }

    /// `override` is the key's own choice; nil inherits the common setting.
    public func allowsCancellation(_ override: Bool?) -> Bool {
        return override ?? cancellationEnabled
    }
}
