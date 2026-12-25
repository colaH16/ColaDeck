/// Raw bits are stored in board files. Unknown bits survive decoding but make a chord unsupported.
public struct ShortcutModifiers: OptionSet, Codable, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let command = ShortcutModifiers(rawValue: 1 << 0)
    public static let option = ShortcutModifiers(rawValue: 1 << 1)
    public static let control = ShortcutModifiers(rawValue: 1 << 2)
    public static let shift = ShortcutModifiers(rawValue: 1 << 3)

    static let known: ShortcutModifiers = [.command, .option, .control, .shift]

    /// Symbols in the order macOS menus use.
    var symbols: String {
        let order: [(ShortcutModifiers, String)] = [
            (.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")
        ]
        return order.filter { contains($0.0) }.map { $0.1 }.joined()
    }
}

/// One key press with optional modifiers. The code is a macOS virtual key code, which names
/// a physical key position, so labels show the US legend whatever input source is active.
public struct ShortcutChord: Codable, Hashable, Sendable {
    public let keyCode: UInt16
    public let modifiers: ShortcutModifiers

    public init(keyCode: UInt16, modifiers: ShortcutModifiers) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    public var label: String {
        modifiers.symbols + (Self.name(for: keyCode) ?? "키 \(keyCode)")
    }

    /// A known key with known modifier bits. Says nothing about whether the chord is wise to send.
    public var isSupportedKey: Bool {
        Self.names[keyCode] != nil && modifiers.isSubset(of: .known)
    }

    /// F1 to F20, with or without modifiers.
    public var isFunctionKey: Bool {
        Self.functionKeys.contains { $0.code == keyCode }
    }

    /// Every supported key in the order a manual list shows them.
    public static let keys: [UInt16] = table.map { $0.code }

    public static func name(for keyCode: UInt16) -> String? { names[keyCode] }

    private typealias Key = (code: UInt16, name: String)

    private static let names = Dictionary(uniqueKeysWithValues: table.map { ($0.code, $0.name) })

    // Modifier, volume, power and unassigned codes are left out on purpose.
    private static let table: [Key] =
        letters + digits + punctuation + editing + navigation + functionKeys + keypad + international

    private static let letters: [Key] = [
        (0, "A"), (11, "B"), (8, "C"), (2, "D"), (14, "E"), (3, "F"), (5, "G"), (4, "H"), (34, "I"),
        (38, "J"), (40, "K"), (37, "L"), (46, "M"), (45, "N"), (31, "O"), (35, "P"), (12, "Q"), (15, "R"),
        (1, "S"), (17, "T"), (32, "U"), (9, "V"), (13, "W"), (7, "X"), (16, "Y"), (6, "Z")
    ]

    private static let digits: [Key] = [
        (18, "1"), (19, "2"), (20, "3"), (21, "4"), (23, "5"),
        (22, "6"), (26, "7"), (28, "8"), (25, "9"), (29, "0")
    ]

    private static let punctuation: [Key] = [
        (50, "`"), (27, "-"), (24, "="), (33, "["), (30, "]"), (42, "\\"),
        (41, ";"), (39, "'"), (43, ","), (47, "."), (44, "/")
    ]

    private static let editing: [Key] = [
        (49, "Space"), (36, "↩"), (48, "⇥"), (53, "Esc"), (51, "⌫"), (117, "⌦")
    ]

    private static let navigation: [Key] = [
        (123, "←"), (124, "→"), (126, "↑"), (125, "↓"),
        (115, "Home"), (119, "End"), (116, "PgUp"), (121, "PgDn"), (114, "Help")
    ]

    private static let functionKeys: [Key] = [
        (122, "F1"), (120, "F2"), (99, "F3"), (118, "F4"), (96, "F5"), (97, "F6"), (98, "F7"),
        (100, "F8"), (101, "F9"), (109, "F10"), (103, "F11"), (111, "F12"), (105, "F13"), (107, "F14"),
        (113, "F15"), (106, "F16"), (64, "F17"), (79, "F18"), (80, "F19"), (90, "F20")
    ]

    private static let keypad: [Key] = [
        (82, "키패드 0"), (83, "키패드 1"), (84, "키패드 2"), (85, "키패드 3"), (86, "키패드 4"),
        (87, "키패드 5"), (88, "키패드 6"), (89, "키패드 7"), (91, "키패드 8"), (92, "키패드 9"),
        (65, "키패드 ."), (69, "키패드 +"), (78, "키패드 -"), (67, "키패드 *"), (75, "키패드 /"),
        (81, "키패드 ="), (76, "키패드 ↩"), (71, "키패드 ⌧")
    ]

    /// The extra ISO key, then the JIS keys.
    private static let international: [Key] = [
        (10, "§"), (93, "¥"), (94, "_"), (95, "키패드 ,"), (102, "英数"), (104, "かな")
    ]
}
