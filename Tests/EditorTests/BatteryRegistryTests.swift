import CryptoKit
import DeckCore
import Foundation
import Testing
@testable import ColaDeck

struct BatteryRegistryTests {
    private typealias Service = [String: Any]

    private let battery: Service = [
        "BatteryPercent": 64, "HasBattery": true, "PrimaryUsagePage": 0xFF00, "PrimaryUsage": 1,
        "VendorID": 1234, "ProductID": 567, "DeviceAddress": "11:22:33:44:55:66",
        "SerialNumber": "FixtureSerial", "Product": "Fixture"
    ]
    private let keyboard: Service = [
        "PrimaryUsagePage": 1, "PrimaryUsage": 6, "VendorID": 1234, "ProductID": 567,
        "SerialNumber": " FixtureSerial\n", "Product": "Fixture"
    ]

    private func read(_ services: Service...) -> [BatteryDevice] {
        let result = BatteryRegistry.devices(host: "Mac", services: services)
        // The enumeration order must never matter.
        #expect(BatteryRegistry.devices(host: "Mac", services: services.reversed()) == result)
        return result
    }

    private func edit(_ service: Service, _ key: String, _ value: Any?) -> Service {
        var copy = service
        copy[key] = value
        return copy
    }

    private func pairs(_ values: (Int, Int)...) -> [[String: Int]] {
        values.map { ["DeviceUsagePage": $0.0, "DeviceUsage": $0.1] }
    }

    private func id(_ identity: String) -> String {
        SHA256.hash(data: Data("ColaDeck/battery/v1/Mac/1234/567/\(identity)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }

    @Test func splitKeyboardKeepsTheIdentityOfItsBatteryService() {
        #expect(read(battery).isEmpty)
        #expect(read(keyboard).isEmpty)
        let expected = BatteryDevice(target: BatteryTarget(kind: .keyboard, id: id("address:112233445566")),
                                     name: "Fixture", percent: 64)
        #expect(read(battery, keyboard) == [expected])
        #expect(read(edit(battery, "Accessory Category", "Keyboard")) == [expected])
        let serialOnly = read(edit(battery, "DeviceAddress", nil), keyboard)
        #expect(serialOnly.map(\.target.id) == [id("serial:FixtureSerial")])
    }

    @Test func acceptsConsistentSiblings() {
        let accepted: [(String, Any)] = [
            ("Built-In", false), ("Accessory Category", "Keyboard"), ("DeviceAddress", "11-22-33-44-55-66"),
            ("DeviceUsagePairs", pairs((1, 6), (12, 1), (0xFF00, 1)))
        ]
        for (key, value) in accepted {
            #expect(read(battery, edit(keyboard, key, value)).count == 1, "\(key)")
        }
        let consumer = edit(edit(keyboard, "PrimaryUsagePage", 12), "PrimaryUsage", 1)
        #expect(read(battery, keyboard, consumer).count == 1)
        #expect(read(battery, consumer).isEmpty)
    }

    @Test func rejectsConflictingOrMissingKeyboardEvidence() {
        let rejected: [(String, Any?)] = [
            ("VendorID", nil), ("VendorID", 1235), ("VendorID", true),
            ("ProductID", nil), ("ProductID", 568),
            ("SerialNumber", nil), ("SerialNumber", "OtherSerial"), ("SerialNumber", "fixtureserial"),
            ("DeviceAddress", "11:22:33:44:55:67"), ("DeviceAddress", "00:00:00:00:00:00"),
            ("Built-In", true), ("BatteryPercent", 101), ("BatteryPercent", true),
            ("PrimaryUsagePage", nil), ("PrimaryUsagePage", true), ("PrimaryUsage", 2),
            ("Accessory Category", "Mouse"), ("Accessory Category", "Headphones"), ("Accessory Category", 1),
            ("DeviceUsagePairs", pairs((1, 6), (1, 2))), ("DeviceUsagePairs", pairs((1, 6), (13, 5))),
            ("DeviceUsagePairs", "invalid"), ("DeviceUsagePairs", [["DeviceUsagePage": 1]])
        ]
        for (key, value) in rejected {
            #expect(read(battery, edit(keyboard, key, value)).isEmpty, "\(key)")
        }
        // Usage pairs alone never prove a keyboard.
        let pairsOnly = edit(edit(keyboard, "PrimaryUsagePage", 12), "DeviceUsagePairs", pairs((1, 6)))
        #expect(read(battery, pairsOnly).isEmpty)
    }

    @Test func rejectsUnsuitableBatteryServices() {
        let rejected: [(String, Any?)] = [
            ("VendorID", nil), ("ProductID", 0), ("SerialNumber", nil),
            ("DeviceAddress", "ff:ff:ff:ff:ff:ff"), ("Built-In", true), ("HasBattery", false),
            ("BatteryPercent", nil), ("BatteryPercent", 101), ("BatteryPercent", true),
            ("Accessory Category", "Headphones"), ("PrimaryUsagePage", nil), ("PrimaryUsagePage", 12),
            ("DeviceUsagePairs", pairs((0xFF00, 1), (1, 2)))
        ]
        for (key, value) in rejected {
            #expect(read(edit(battery, key, value), keyboard).isEmpty, "\(key)")
        }
        for placeholder in ["", "12345", "unknown", "123456789", "00000000"] {
            #expect(read(edit(battery, "SerialNumber", placeholder),
                         edit(keyboard, "SerialNumber", placeholder)).isEmpty, "\(placeholder)")
        }
    }

    @Test func rejectsDuplicatesAndCompetingServices() {
        #expect(read(battery, keyboard, keyboard).isEmpty)
        let conflicting = edit(edit(battery, "BatteryPercent", nil), "SerialNumber", "OtherSerial")
        #expect(read(battery, keyboard, conflicting).isEmpty)
        #expect(read(battery, battery, keyboard).isEmpty)
        // The same address without a serial number is still the same hardware.
        #expect(read(battery, edit(battery, "SerialNumber", nil), keyboard).isEmpty)
        for (page, usage) in [(1, 2), (13, 5)] {
            let pointer = edit(edit(keyboard, "PrimaryUsagePage", page), "PrimaryUsage", usage)
            #expect(read(battery, keyboard, pointer).isEmpty)
        }
    }

    @Test func siblingAddressAlsoIdentifiesConflictingEvidence() {
        let source = edit(battery, "DeviceAddress", nil)
        let keys = edit(keyboard, "DeviceAddress", "11-22-33-44-55-66")
        #expect(read(source, keys).count == 1)
        let extra = edit(battery, "SerialNumber", nil)
        #expect(read(source, keys, extra).isEmpty)
        let pointer = edit(edit(extra, "BatteryPercent", nil), "DeviceUsagePairs", pairs((1, 2)))
        #expect(read(source, keys, pointer).isEmpty)
    }

    @Test func directResultsWin() {
        for category in ["Keyboard", "Mouse", "Trackpad"] {
            let direct = edit(edit(battery, "Accessory Category", category), "BatteryPercent", 20)
            let expected = read(direct)
            #expect(expected.count == 1)
            #expect(read(direct, keyboard) == expected)
            #expect(read(direct, battery, keyboard) == expected)
        }
        // A keyboard service that reports its own battery needs no sibling.
        let direct = edit(keyboard, "BatteryPercent", 20)
        #expect(read(direct).count == 1)
        #expect(read(battery, direct) == read(direct))
    }

    @Test func separateKeyboardsStaySeparate() {
        let otherBattery = edit(edit(battery, "SerialNumber", "OtherSerial"), "DeviceAddress", "11:22:33:44:55:67")
        let otherKeyboard = edit(keyboard, "SerialNumber", "OtherSerial")
        #expect(Set(read(battery, keyboard, otherBattery, otherKeyboard).map(\.target.id))
            == [id("address:112233445566"), id("address:112233445567")])
        #expect(read(battery, keyboard, otherBattery).map(\.target.id) == [id("address:112233445566")])
    }
}
