import Foundation
import Testing
@testable import ColaDeck

/// AC-059. Isolated preferences only. No device, service, account or real backup.
final class BackupPreferenceRepairTests {
    private let name = "BackupPreferenceRepairTests." + UUID().uuidString
    private let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private let defaults: UserDefaults
    private let source: BackupGeneral

    init() throws {
        let suite = try #require(UserDefaults(suiteName: name))
        defaults = suite
        source = BackupGeneral(suite)
    }

    deinit {
        defaults.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(at: folder)
    }

    private func plans() throws -> [BackupPreferenceRepair] {
        try BackupPreferenceRepair.plans(defaults: defaults, from: source)
    }

    @Test func absentOrValidIsNotDamage() throws {
        #expect(try plans().isEmpty)
        defaults.set(true, forKey: StartupPolicy.usbKey)
        defaults.set(false, forKey: USBRecovery.enabledKey)
        defaults.set("strong", forKey: FeedbackStrength.key)
        #expect(BrightnessSettings(enabled: true, normal: 1, locked: 100).save(to: defaults))
        #expect(BackupPreferenceRepair.damagedGroups(in: defaults).isEmpty)
    }

    @Test func repairsOnlyMalformedBrightnessMemberAndProtectsOnlyItsRecord() throws {
        let key = BrightnessSettings.key
        defaults.set(["enabled": true, "normal": 72, "locked": 101, "extra": 42], forKey: key)
        defaults.set("private", forKey: "unrelated")
        let plan = try #require(plans().first)
        #expect(plan.group == .brightness)
        #expect(try plans().contains(plan))
        #expect(plan.after.brightness == BrightnessSettings(enabled: true, normal: 72, locked: 10))
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(defaults.dictionary(forKey: key)?["locked"] as? Int == 101)
        let copy = try plan.apply(defaults: defaults, folder: folder, check: {})
        let contents = try PropertyListSerialization.propertyList(from: Data(contentsOf: copy), format: nil)
        let raw = try #require(contents as? [String: Any])
        #expect(Array(raw.keys) == [key])
        #expect((raw[key] as? [String: Any])?["locked"] as? Int == 101)
        let attributes = try FileManager.default.attributesOfItem(atPath: copy.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        #expect(BackupGeneral(defaults) == plan.after)
        #expect(defaults.dictionary(forKey: key)?["extra"] as? Int == 42)
        #expect(defaults.string(forKey: "unrelated") == "private")
        #expect(try plans().isEmpty)
    }

    @Test func rejectNumericBooleansAndFloatingPointLevels() throws {
        defaults.set(["enabled": 1, "normal": true, "locked": 43.0] as [String: Any], forKey: BrightnessSettings.key)
        defaults.set(1, forKey: StartupPolicy.usbKey)
        defaults.set("on", forKey: StartupPolicy.obsKey)
        defaults.set(true, forKey: StartupPolicy.haKey)
        defaults.set(0, forKey: USBRecovery.enabledKey)
        defaults.set("invalid", forKey: FeedbackStrength.key)
        let damage = BackupPreferenceRepair.damagedGroups(in: defaults)
        #expect(damage == Set(BackupGeneral.Group.allCases))
        let items = try plans()
        #expect(items.count == 5)
        #expect(items.first { $0.group == .brightness }?.after.brightness == source.brightness)
        let plan = try #require(items.first { $0.id == StartupPolicy.usbKey })
        try plan.apply(defaults: defaults, folder: folder, check: {})
        #expect(defaults.bool(forKey: StartupPolicy.haKey))
        #expect(defaults.string(forKey: StartupPolicy.obsKey) == "on")
        #expect(try plans().count == 4)
    }

    @Test func fallbackEqualityCannotHideDamageOrStaleSource() throws {
        defaults.set("bad", forKey: FeedbackStrength.key)
        let plan = try #require(plans().first)
        #expect(plan.before == plan.after)
        defaults.set("also bad", forKey: FeedbackStrength.key)
        #expect(throws: BackupProblem.self) { try plan.apply(defaults: defaults, folder: folder, check: {}) }
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        let fresh = try #require(plans().first)
        try fresh.apply(defaults: defaults, folder: folder, check: {})
        #expect(defaults.string(forKey: FeedbackStrength.key) == FeedbackStrength.standard.rawValue)
    }

    @Test func protectionFailureAndLockKeepMalformedOriginal() throws {
        let key = FeedbackStrength.key
        defaults.set("invalid", forKey: key)
        let plan = try #require(plans().first)
        try Data().write(to: folder)
        #expect(throws: BackupProblem.self) { try plan.apply(defaults: defaults, folder: folder, check: {}) }
        #expect(defaults.string(forKey: key) == "invalid")
        try FileManager.default.removeItem(at: folder)
        for boundary in 1...3 {
            var checks = 0
            #expect(throws: CancellationError.self) {
                try plan.apply(defaults: defaults, folder: folder) {
                    checks += 1
                    if checks == boundary { throw CancellationError() }
                }
            }
            #expect(defaults.string(forKey: key) == "invalid")
        }
    }
}

extension BackupPreferenceRepairTests {
    @Test func missingCopyStopsWriteAndChangedSettingIsNotRolledBack() throws {
        defaults.set("bad", forKey: FeedbackStrength.key)
        let plan = try #require(plans().first)
        var checks = 0
        #expect(throws: BackupProblem.self) {
            try plan.apply(defaults: defaults, folder: folder) {
                checks += 1
                if checks == 2 {
                    let copies = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                    try FileManager.default.removeItem(at: #require(copies.first))
                }
            }
        }
        #expect(defaults.string(forKey: FeedbackStrength.key) == "bad")
        checks = 0
        #expect(throws: CancellationError.self) {
            try plan.apply(defaults: defaults, folder: folder) {
                checks += 1
                if checks == 3 {
                    defaults.set("strong", forKey: FeedbackStrength.key)
                    throw CancellationError()
                }
            }
        }
        #expect(defaults.string(forKey: FeedbackStrength.key) == "strong")
    }
}
