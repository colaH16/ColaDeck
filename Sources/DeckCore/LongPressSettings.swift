/// When a held key counts as a long press, and when holding it even longer cancels it.
/// Times are whole centiseconds from key down, so stored values compare exactly.
/// Out-of-range values are kept as they are; `Board.validated()` rejects them.
public struct LongPressSettings: Codable, Equatable, Sendable {
    public var recognition: Int
    /// Must stay valid even while cancellation is off, since single keys can turn it on.
    public var cancellation: Int
    /// The default for keys without an `Entry.cancelOverride`.
    public var cancellationEnabled: Bool

    public init(recognition: Int = 70, cancellation: Int = 200, cancellationEnabled: Bool = true) {
        self.recognition = recognition
        self.cancellation = cancellation
        self.cancellationEnabled = cancellationEnabled
    }

    public var isValid: Bool {
        // The ranges come first, so the addition cannot overflow.
        (20...150).contains(recognition) && (50...300).contains(cancellation) && cancellation >= recognition + 1
    }

    /// `override` is the key's own choice; nil inherits the common setting.
    public func allowsCancellation(_ override: Bool?) -> Bool {
        return override ?? cancellationEnabled
    }
}
