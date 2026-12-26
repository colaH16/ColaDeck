import Foundation
import Testing
@testable import ColaDeck

/// Ignores every write except to the `accepted` keys, as if the settings could not be saved.
/// Used only on the main actor of a single test.
final class RefusingDefaults: UserDefaults, @unchecked Sendable {
    var accepted: Set<String> = []

    override func set(_ value: Any?, forKey defaultName: String) {
        if accepted.contains(defaultName) { super.set(value, forKey: defaultName) }
    }
}

// AC-027: isolated defaults and a recorded device, never the user's own.
@MainActor
struct BrightnessSettingsTests {
    @MainActor
    private final class Device {
        var isConnected = true
        private(set) var received: [BrightnessSettings] = []

        func send(_ settings: BrightnessSettings) -> Bool {
            guard isConnected else { return false }
            received.append(settings)
            return true
        }
    }

    private let custom = BrightnessSettings(enabled: true, normal: 70, locked: 5)

    private func using(_ check: (UserDefaults, Device) throws -> Void) throws {
        let name = "ColaDeck.Tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try check(defaults, Device())
    }

    private func makeSession(_ defaults: UserDefaults, _ device: Device) -> BrightnessSession {
        BrightnessSession(defaults: defaults) { device.send($0) }
    }

    private func isUntouched(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: BrightnessSettings.key) == nil
    }

    @Test func bothLevelsMustBeValid() {
        #expect(BrightnessSettings() == BrightnessSettings(enabled: false, normal: 50, locked: 10))
        for level in [1, 50, 100] {
            #expect(BrightnessSettings(enabled: true, normal: level, locked: level).isValid)
        }
        for level in [Int.min, -1, 0, 101, Int.max] {
            #expect(!BrightnessSettings(enabled: true, normal: level, locked: 10).isValid)
            #expect(!BrightnessSettings(enabled: false, normal: 50, locked: level).isValid)
        }
    }

    @Test func savesOnlyValidSettings() throws {
        try using { defaults, _ in
            #expect(BrightnessSettings.load(from: defaults) == BrightnessSettings())
            let rejected = BrightnessSettings(enabled: true, normal: 0, locked: 10).save(to: defaults)
            #expect(!rejected && isUntouched(defaults))
            for settings in [custom, BrightnessSettings(enabled: false, normal: 1, locked: 100)] {
                let saved = settings.save(to: defaults)
                #expect(saved && BrightnessSettings.load(from: defaults) == settings)
            }
        }
    }

    @Test func damagedValuesDisable() throws {
        let damaged: [Any] = [
            true, 50, "on", [1, 2],
            [String: Any](),
            ["enabled": true, "normal": 70] as [String: Any],
            ["normal": 70, "locked": 5] as [String: Any],
            ["enabled": 1, "normal": 70, "locked": 5] as [String: Any],
            ["enabled": "true", "normal": 70, "locked": 5] as [String: Any],
            ["enabled": true, "normal": 70.0, "locked": 5] as [String: Any],
            ["enabled": true, "normal": "70", "locked": 5] as [String: Any],
            ["enabled": true, "normal": 70, "locked": true] as [String: Any],
            ["enabled": true, "normal": 0, "locked": 5] as [String: Any],
            ["enabled": true, "normal": 70, "locked": 101] as [String: Any]
        ]
        try using { defaults, _ in
            for value in damaged {
                defaults.set(value, forKey: BrightnessSettings.key)
                #expect(BrightnessSettings.load(from: defaults) == BrightnessSettings(), "\(value)")
            }
        }
    }

    @Test func onlyApplyingSavesAndSends() throws {
        try using { defaults, device in
            let session = makeSession(defaults, device)
            #expect(!session.isDirty && !session.canApply)
            session.apply()
            session.draft = custom
            #expect(session.canApply)
            session.requestClose()
            #expect(session.isAskingToClose && !session.isFinished)
            session.close(.keepEditing)
            #expect(!session.isFinished && session.draft == custom)
            #expect(isUntouched(defaults) && device.received.isEmpty)

            session.apply()
            session.apply()
            #expect(device.received == [custom] && BrightnessSettings.load(from: defaults) == custom)
            #expect(session.notice?.kind == .success && !session.isDirty && !session.isFinished)

            session.draft.normal = 20
            #expect(session.notice == nil)
            session.requestClose()
            session.close(.discard)
            #expect(session.isFinished && session.draft == custom)
            #expect(device.received == [custom] && BrightnessSettings.load(from: defaults) == custom)
        }
    }

    @Test func closesDirectlyWithoutChanges() throws {
        try using { defaults, device in
            let session = makeSession(defaults, device)
            session.requestClose()
            #expect(session.isFinished && !session.isAskingToClose)
            #expect(isUntouched(defaults) && device.received.isEmpty)
        }
    }

    @Test func invalidDraftIsNeverApplied() throws {
        try using { defaults, device in
            let session = makeSession(defaults, device)
            session.draft = BrightnessSettings(enabled: true, normal: 50, locked: 0)
            session.requestClose()
            session.close(.apply)
            #expect(!session.canApply && !session.isFinished)
            #expect(isUntouched(defaults) && device.received.isEmpty)
        }
    }

    @Test func savesForTheNextConnection() throws {
        try using { defaults, device in
            device.isConnected = false
            let offline = makeSession(defaults, device)
            offline.draft = custom
            offline.requestClose()
            offline.close(.apply)
            #expect(offline.isFinished && device.received.isEmpty)
            #expect(offline.notice?.text.contains("다음에 연결할 때") == true)
            #expect(BrightnessSettings.load(from: defaults) == custom)

            device.isConnected = true
            let online = makeSession(defaults, device)
            #expect(online.draft == custom && !online.isDirty)
            online.draft.enabled = false
            online.apply()
            #expect(device.received == [BrightnessSettings(enabled: false, normal: 70, locked: 5)])
        }
    }

    // The session knows no board, so applying the strength cannot change any timing.
    @Test func strengthIsAppliedWithoutTheBrightness() throws {
        try using { defaults, device in
            let session = BrightnessSession(defaults: defaults, center: NotificationCenter()) { device.send($0) }
            session.strength = .strong
            #expect(session.canApply && !session.isBrightnessDirty)
            session.requestClose()
            #expect(session.isAskingToClose && FeedbackStrength.load(from: defaults) == .standard)
            session.close(.apply)
            #expect(session.isFinished && !session.isDirty && FeedbackStrength.load(from: defaults) == .strong)
            #expect(isUntouched(defaults) && device.received.isEmpty)
        }
        try using { defaults, device in
            let session = BrightnessSession(defaults: defaults, center: NotificationCenter()) { device.send($0) }
            session.strength = .subtle
            session.close(.discard)
            #expect(session.strength == .standard && defaults.object(forKey: FeedbackStrength.key) == nil)

            session.strength = .subtle
            session.draft = custom
            session.apply()
            #expect(FeedbackStrength.load(from: defaults) == .subtle && device.received == [custom])
            #expect(BrightnessSettings.load(from: defaults) == custom && session.notice?.kind == .success)
        }
    }

    // AC-051
    @Test func failedSaveKeepsTheInputAndTheSheet() throws {
        let name = "ColaDeck.Tests." + UUID().uuidString
        let defaults = try #require(RefusingDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let device = Device()
        let session = BrightnessSession(defaults: defaults, center: NotificationCenter()) { device.send($0) }

        session.strength = .strong
        session.requestClose()
        session.close(.apply)
        #expect(session.notice?.kind == .failure && !session.isFinished)
        #expect(session.strength == .strong && session.isStrengthDirty && session.canApply)

        session.draft = custom
        session.requestClose()
        session.close(.apply)
        #expect(session.notice?.kind == .failure && !session.isFinished)
        #expect(session.draft == custom && session.isBrightnessDirty && session.isStrengthDirty)
        #expect(device.received.isEmpty)

        // Only the brightness can be saved.
        defaults.accepted = [BrightnessSettings.key]
        session.apply(closing: true)
        #expect(session.notice?.kind == .failure && !session.isFinished)
        #expect(!session.isBrightnessDirty && session.isStrengthDirty && device.received == [custom])

        // The next attempt sends nothing twice.
        defaults.accepted.insert(FeedbackStrength.key)
        session.apply(closing: true)
        #expect(session.notice?.kind == .success && session.isFinished && !session.isDirty)
        #expect(FeedbackStrength.load(from: defaults) == .strong && device.received == [custom])
    }

    @Test func creatingTheSheetChangesNothing() throws {
        try using { defaults, device in
            _ = StreamDeckSettings(status: "USB 연결 안 됨", brightnessFailed: true, defaults: defaults) {
                device.send($0)
            }
            #expect(isUntouched(defaults) && device.received.isEmpty)
        }
    }
}
