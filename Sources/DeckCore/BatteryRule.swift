/// A local, device-specific fingerprint. No name, address, serial or last reading in the board.
public struct BatteryTarget: Hashable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case keyboard, mouse, trackpad

        public var title: String {
            switch self {
            case .keyboard: "키보드"
            case .mouse: "마우스"
            case .trackpad: "트랙패드"
            }
        }
    }
    public let kind: Kind
    public let id: String

    public init(kind: Kind, id: String) {
        self.kind = kind
        self.id = id
    }

    public var isValid: Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

public enum BatteryLevel: Sendable {
    case normal, low, critical
    public init?(_ percent: Int?) {
        guard let percent, (0...100).contains(percent) else { return nil }
        self = percent <= 10 ? .critical : percent <= 20 ? .low : .normal
    }
}

public struct BatteryPalette: Hashable, Codable, Sendable {
    public var normal: Int
    public var low: Int
    public var critical: Int

    public init(normal: Int = 0x167549, low: Int = 0xBE5A0A, critical: Int = 0xB82535) {
        self.normal = normal
        self.low = low
        self.critical = critical
    }

    public func color(_ percent: Int?) -> Int? {
        switch BatteryLevel(percent) {
        case .normal: normal
        case .low: low
        case .critical: critical
        case nil: nil
        }
    }

    var isValid: Bool { [normal, low, critical].allSatisfy((0...0xFFFFFF).contains) }
}

/// One target and one permission for both representations. An incomplete rule is a draft only.
public struct BatteryRule: Hashable, Codable, Sendable {
    public var target: BatteryTarget? {
        didSet { if target != oldValue { showLocked = false } }
    }
    public var icon: Bool
    public var background: BatteryPalette?
    public var showLocked: Bool

    public init(target: BatteryTarget? = nil, icon: Bool = false, background: BatteryPalette? = nil,
                showLocked: Bool = false) {
        self.target = target
        self.icon = icon
        self.background = background
        self.showLocked = showLocked
    }

    public func isValid(service: ServiceDisplay?, hasDisplay: Bool, hasAppBackground: Bool) -> Bool {
        target?.isValid == true && (icon || background != nil)
            && (!icon || (!hasDisplay && service == .fixed))
            && (background == nil || (!hasAppBackground && background?.isValid == true))
    }
}
