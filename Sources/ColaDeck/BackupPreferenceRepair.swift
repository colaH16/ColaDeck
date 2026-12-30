import DeckCore
import Foundation

/// AC-059. One defaults key per confirmation. Even if the damaged value currently
/// falls back to the proposed value, its stored type and contents still need repair.
struct BackupPreferenceRepair: Identifiable, Equatable, Sendable {
    let id: String
    let group: BackupGeneral.Group
    let summary: String
    let before: BackupGeneral
    let after: BackupGeneral
    private let original: Data
    private let replacement: Data

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.id == rhs.id, lhs.group == rhs.group, lhs.before == rhs.before, lhs.after == rhs.after,
              lhs.summary == rhs.summary else { return false }
        func equal(_ a: Data, _ b: Data) -> Bool {
            if a == b { return true }
            guard let left = try? lhs.value(a), let right = try? rhs.value(b) else { return false }
            return sameValue(left, right)
        }
        return equal(lhs.original, rhs.original) && equal(lhs.replacement, rhs.replacement)
    }

    static func damagedGroups(in defaults: UserDefaults, grid: DeckGrid = .mk2) -> Set<BackupGeneral.Group> {
        let supported = BackupGeneral.Group.compatible(from: grid, to: grid)
        return Set(changes(in: defaults, using: BackupGeneral(defaults)).map(\.group)).intersection(supported)
    }

    static func plans(defaults: UserDefaults, from source: BackupGeneral,
                      sourceGrid: DeckGrid = .mk2, target: DeckGrid = .mk2) throws -> [Self] {
        guard source.brightness.isValid else { throw BackupProblem.invalid }
        let supported = BackupGeneral.Group.compatible(from: sourceGrid, to: target)
        return try changes(in: defaults, using: source).filter { supported.contains($0.group) }.map { change in
            try Self(id: change.key, group: change.group, summary: change.summary,
                     before: change.before, after: change.after,
                     original: encode(change.key, change.original),
                     replacement: encode(change.key, change.replacement))
        }
    }

    /// No domain dump. Only the damaged allowlisted key ever reaches the protection file.
    private static func encode(_ key: String, _ value: Any) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: [key: value], format: .binary, options: 0)
    }

    private func value(_ data: Data) throws -> Any {
        guard let object = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let value = object[id] else { throw BackupProblem.invalid }
        return value
    }

    private func matches(_ data: Data, in defaults: UserDefaults) throws -> Bool {
        guard !defaults.objectIsForced(forKey: id), let raw = defaults.object(forKey: id) else { return false }
        return try Self.sameValue(raw, value(data))
    }

    // Property-list dictionaries have no ordering and can serialize to different bytes.
    // Ordinary NSDictionary equality also equates true, 1 and 1.0, which are different here.
    private static func sameValue(_ left: Any, _ right: Any) -> Bool {
        switch (left, right) {
        case let (a as [String: Any], b as [String: Any]):
            return a.count == b.count && a.allSatisfy { key, item in
                guard let other = b[key] else { return false }
                return sameValue(item, other)
            }
        case let (a as [Any], b as [Any]):
            return a.count == b.count && zip(a, b).allSatisfy { sameValue($0, $1) }
        case let (a as NSNumber, b as NSNumber):
            guard CFGetTypeID(a) == CFGetTypeID(b), a == b else { return false }
            return isFlag(a) || CFNumberIsFloatType(a as CFNumber) == CFNumberIsFloatType(b as CFNumber)
        default:
            return (left as? NSObject)?.isEqual(right) == true
        }
    }

    /// The caller verifies the backup again after approval. No notifications, service
    /// connections or login item registration are performed by this operation.
    @discardableResult
    func apply(defaults: UserDefaults, folder: URL, check: () throws -> Void) throws -> URL {
        func requireCurrent() throws {
            try check()
            guard BackupGeneral(defaults) == before, try matches(original, in: defaults) else {
                throw BackupProblem.changed
            }
        }
        try requireCurrent()
        let name = "damaged-preference-\(UUID().uuidString).plist"
        let directory: BackupDirectory
        do {
            directory = try BackupDirectory(folder, create: true)
            try directory.lock()
            try directory.write(original, name: name)
        } catch {
            throw BackupProblem.protection
        }
        defer { withExtendedLifetime(directory) {} }
        try requireCurrent()
        guard try directory.bytes(name) == original else { throw BackupProblem.protection }
        defaults.set(try value(replacement), forKey: id)
        do {
            guard defaults.synchronize(), try matches(replacement, in: defaults),
                  BackupGeneral(defaults) == after else { throw BackupProblem.settings }
            try check()
            return folder.appending(path: name)
        } catch {
            // If another writer superseded the repair, keep its edit and the protected original.
            if try matches(replacement, in: defaults) {
                defaults.set(try value(original), forKey: id)
                guard defaults.synchronize(), try matches(original, in: defaults) else { throw BackupProblem.settings }
            }
            throw error
        }
    }

    private struct Change {
        let key: String
        let group: BackupGeneral.Group
        let summary: String
        let before: BackupGeneral
        let after: BackupGeneral
        let original: Any
        let replacement: Any
    }

    private static func changes(in defaults: UserDefaults, using source: BackupGeneral) -> [Change] {
        let before = BackupGeneral(defaults)
        var result: [Change] = []
        func existing(_ key: String) -> Any? {
            defaults.objectIsForced(forKey: key) ? nil : defaults.object(forKey: key)
        }
        if let raw = existing(BrightnessSettings.key) {
            // One invalid member disables the entire record at load. Keep all valid siblings
            // and any additional fields when reconstructing the record.
            var fields = raw as? [String: Any] ?? [:]
            var repaired: [String] = []
            if !isFlag(fields["enabled"]) {
                fields["enabled"] = source.brightness.enabled
                repaired.append("밝기 관리")
            }
            for (name, label, level) in [("normal", "일반 밝기", source.brightness.normal),
                                          ("locked", "잠금 밝기", source.brightness.locked)] {
                if !isLevel(fields[name]) {
                    fields[name] = level
                    repaired.append(label)
                }
            }
            if !repaired.isEmpty, let enabled = fields["enabled"] as? Bool,
               let normal = fields["normal"] as? Int, let locked = fields["locked"] as? Int {
                var after = before
                after.brightness = BrightnessSettings(enabled: enabled, normal: normal, locked: locked)
                let summary = repaired.joined(separator: ", ") + " 손상 · 복구 후 관리 \(enabled ? "켬" : "끔"), 일반 \(normal)%, 잠금 \(locked)%"
                result.append(Change(key: BrightnessSettings.key, group: .brightness, summary: summary,
                                     before: before, after: after, original: raw, replacement: fields))
            }
        }
        if let raw = existing(FeedbackStrength.key), (raw as? String).flatMap(FeedbackStrength.init(rawValue:)) == nil {
            var after = before
            after.feedback = source.feedback
            result.append(Change(key: FeedbackStrength.key, group: .feedback,
                                 summary: "누름 표시 세기 손상 · \(source.feedback.title)로 복구",
                                 before: before, after: after, original: raw, replacement: source.feedback.rawValue))
        }
        let flags: [(String, String, WritableKeyPath<BackupGeneral, Bool>)] = [
            (USBRecovery.enabledKey, "USB 자동 복구", \.usbRecovery),
            (StartupPolicy.usbKey, "시작 시 MK.2 연결", \.usb),
            (StartupPolicy.haKey, "시작 시 HA 연결", \.home),
            (StartupPolicy.discordKey, "시작 시 Discord 연결", \.discord),
            (StartupPolicy.obsKey, "시작 시 OBS 연결", \.obs)
        ]
        for (key, name, path) in flags {
            guard let raw = existing(key), !isFlag(raw) else { continue }
            var after = before
            let enabled = source[keyPath: path]
            after[keyPath: path] = enabled
            result.append(Change(key: key, group: key == USBRecovery.enabledKey ? .recovery : key == StartupPolicy.usbKey ? .usb : .startup,
                                 summary: "\(name) 손상 · \(enabled ? "켬" : "끔")으로 복구",
                                 before: before, after: after, original: raw, replacement: enabled))
        }
        return result
    }

    private static func isFlag(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) == CFBooleanGetTypeID()
    }

    private static func isLevel(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFNumberGetTypeID(),
              !CFNumberIsFloatType(number as CFNumber), let level = Int(exactly: number) else { return false }
        return BrightnessSettings.range.contains(level)
    }
}
