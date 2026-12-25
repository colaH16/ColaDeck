import Foundation
import Testing
@testable import DeckCore

struct ShortcutChordTests {
    /// Unassigned, modifier, volume, context menu and power codes.
    private static let excluded: Set<UInt16> = [
        52, 54, 55, 56, 57, 58, 59, 60, 61, 62, 63, 66, 68, 70, 72, 73, 74, 77, 108, 110, 112, 127
    ]

    private static let functionCodes: [UInt16] = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90
    ]

    @Test func supportsExactlyTheKnownKeys() {
        let expected = Set(UInt16(0)...127).subtracting(Self.excluded)
        #expect(Set(ShortcutChord.keys) == expected)
        #expect(ShortcutChord.keys.count == expected.count)
        let supported = (UInt16.min...UInt16.max).filter {
            ShortcutChord(keyCode: $0, modifiers: []).isSupportedKey
        }
        #expect(Set(supported) == expected)
    }

    @Test func namesAreUniqueAndComplete() {
        let names = ShortcutChord.keys.compactMap(ShortcutChord.name(for:))
        #expect(names.count == ShortcutChord.keys.count)
        #expect(Set(names).count == names.count)
        let hasBlank = names.contains { $0.trimmingCharacters(in: .whitespaces).isEmpty }
        #expect(!hasBlank)
    }

    @Test func listStartsWithLettersThenDigits() {
        let names = ShortcutChord.keys.prefix(36).compactMap(ShortcutChord.name(for:))
        #expect(names.joined() == "ABCDEFGHIJKLMNOPQRSTUVWXYZ1234567890")
    }

    @Test(arguments: [
        (0, "A"), (6, "Z"), (22, "6"), (23, "5"), (29, "0"), (50, "`"), (42, "\\"), (10, "§"), (93, "¥"),
        (94, "_"), (95, "키패드 ,"), (102, "英数"), (104, "かな"), (49, "Space"), (36, "↩"), (76, "키패드 ↩"),
        (51, "⌫"), (117, "⌦"), (53, "Esc"), (123, "←"), (124, "→"), (125, "↓"), (126, "↑"),
        (116, "PgUp"), (121, "PgDn"), (82, "키패드 0"), (89, "키패드 7"), (91, "키패드 8")
    ] as [(UInt16, String)])
    func namesKeys(_ code: UInt16, _ name: String) {
        #expect(ShortcutChord.name(for: code) == name)
        #expect(ShortcutChord(keyCode: code, modifiers: []).label == name)
    }

    @Test func functionKeysRunFromF1ToF20() {
        #expect(Self.functionCodes.map { ShortcutChord.name(for: $0) } == (1...20).map { "F\($0)" })
        let found = ShortcutChord.keys.filter { ShortcutChord(keyCode: $0, modifiers: .shift).isFunctionKey }
        #expect(found == Self.functionCodes)
        #expect(!ShortcutChord(keyCode: 3, modifiers: []).isFunctionKey)
        #expect(!ShortcutChord(keyCode: 63, modifiers: []).isFunctionKey)
    }

    @Test(arguments: [52, 55, 57, 63, 72, 74, 127, 128, 256, .max] as [UInt16])
    func rejectsOtherCodes(_ code: UInt16) {
        let chord = ShortcutChord(keyCode: code, modifiers: .command)
        #expect(!chord.isSupportedKey)
        #expect(ShortcutChord.name(for: code) == nil)
        #expect(chord.label == "⌘키 \(code)")
    }

    @Test func acceptsOnlyKnownModifierBits() {
        for bits in UInt8.min...UInt8.max {
            let chord = ShortcutChord(keyCode: 0, modifiers: ShortcutModifiers(rawValue: bits))
            #expect(chord.isSupportedKey == (bits < 16), "bits \(bits)")
        }
    }

    @Test func labelsUseMenuOrder() {
        #expect(ShortcutChord(keyCode: 40, modifiers: [.command, .shift, .option, .control]).label == "⌃⌥⇧⌘K")
        #expect(ShortcutChord(keyCode: 40, modifiers: [.shift, .command]).label == "⇧⌘K")
        #expect(ShortcutChord(keyCode: 96, modifiers: .option).label == "⌥F5")
    }

    /// This shape is stored in board files.
    @Test func encodingIsStable() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let expected: [(ShortcutModifiers, Int)] = [
            ([], 0), (.command, 1), (.option, 2), (.control, 4), (.shift, 8), ([.command, .control], 5)
        ]
        for (modifiers, bits) in expected {
            let data = try encoder.encode(ShortcutChord(keyCode: 40, modifiers: modifiers))
            #expect(String(decoding: data, as: UTF8.self) == #"{"keyCode":40,"modifiers":\#(bits)}"#)
        }
    }

    @Test func roundTrips() throws {
        let chords = ShortcutChord.keys.flatMap { code in
            (UInt8(0)..<16).map { ShortcutChord(keyCode: code, modifiers: ShortcutModifiers(rawValue: $0)) }
        }
        let data = try JSONEncoder().encode(chords)
        #expect(try JSONDecoder().decode([ShortcutChord].self, from: data) == chords)
        #expect(Set(chords).count == chords.count)
    }

    @Test func keepsUnknownValuesButMarksThemUnsupported() throws {
        let json = Data(#"[{"keyCode":500,"modifiers":0},{"keyCode":0,"modifiers":17}]"#.utf8)
        let chords = try JSONDecoder().decode([ShortcutChord].self, from: json)
        #expect(chords.map(\.keyCode) == [500, 0])
        #expect(chords.map(\.modifiers.rawValue) == [0, 17])
        #expect(chords.map(\.isSupportedKey) == [false, false])
    }

    @Test(arguments: [#"{"keyCode":-1,"modifiers":0}"#, #"{"keyCode":65536,"modifiers":0}"#,
                      #"{"keyCode":0,"modifiers":256}"#, #"{"keyCode":"A","modifiers":0}"#,
                      #"{"keyCode":0}"#, #"{"modifiers":0}"#])
    func rejectsMalformedData(_ json: String) {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(ShortcutChord.self, from: Data(json.utf8))
        }
    }
}
