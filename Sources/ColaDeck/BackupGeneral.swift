import CryptoKit
import DeckCore
import Foundation

extension DeckGrid {
    /// Part of stored labels and folder names, so it never changes. Not the name of a profile.
    var backupName: String { self == .mk2 ? "MK.2" : "D200" }
    func backupKey(_ key: String) -> String { self == .mk2 ? key : key + ".d200" }
}

/// The entire allowlist. No defaults dump, server, account mapping, keychain item or access token.
struct BackupGeneral: Codable, Equatable, Sendable {
    var brightness: BrightnessSettings
    var feedback: FeedbackStrength
    var usbRecovery: Bool
    var usb: Bool
    var home: Bool
    var discord: Bool
    var obs: Bool

    init(_ defaults: UserDefaults, grid: DeckGrid = .mk2) {
        brightness = .load(from: defaults)
        feedback = .load(from: defaults)
        usbRecovery = defaults.object(forKey: USBRecovery.enabledKey) as? Bool ?? true
        usb = defaults.bool(forKey: StartupPolicy.usbKey)
        home = defaults.bool(forKey: StartupPolicy.haKey)
        discord = defaults.bool(forKey: StartupPolicy.discordKey)
        obs = defaults.bool(forKey: StartupPolicy.obsKey)
        // Keep v1 decoding compatible, without copying live MK.2 device
        // preferences into a D200 snapshot or triggering D200 autosaves.
        if grid == .d200 {
            brightness = BrightnessSettings()
            usbRecovery = false
            usb = false
        }
    }

    enum Group: String, CaseIterable, Hashable {
        case brightness = "일반·잠금 밝기"
        case feedback = "누름 표시 세기"
        case startup = "시작 시 서비스 연결"
        case usb = "시작 시 MK.2 USB 연결"
        case recovery = "USB 자동 복구"

        static func compatible(from source: DeckGrid, to target: DeckGrid) -> [Group] {
            source == .mk2 && target == .mk2 ? allCases : [.feedback, .startup]
        }
    }

    func label(_ group: Group) -> String {
        switch group {
        case .brightness: return brightness.enabled ? "\(brightness.normal)% · 잠금 \(brightness.locked)%" : "관리 안 함"
        case .feedback: return feedback.title
        case .recovery: return usbRecovery ? "켬" : "끔"
        case .usb: return usb ? "켬" : "끔"
        case .startup:
            let items = [(home, "HA"), (discord, "Discord"), (obs, "OBS")].filter(\.0)
            return items.isEmpty ? "연결 안 함" : items.map(\.1).joined(separator: ", ")
        }
    }

    func replacing(_ groups: Set<Group>, from other: Self) -> Self {
        var next = self
        if groups.contains(.brightness) { next.brightness = other.brightness }
        if groups.contains(.feedback) { next.feedback = other.feedback }
        if groups.contains(.recovery) { next.usbRecovery = other.usbRecovery }
        if groups.contains(.usb) { next.usb = other.usb }
        if groups.contains(.startup) {
            next.home = other.home
            next.discord = other.discord
            next.obs = other.obs
        }
        return next
    }

    /// Takes each field from `current` that differs from `baseline`.
    fileprivate func keepingChanges(in current: Self, since baseline: Self) -> Self {
        var next = self
        func keep<Value: Equatable>(_ field: WritableKeyPath<Self, Value>) {
            if current[keyPath: field] != baseline[keyPath: field] { next[keyPath: field] = current[keyPath: field] }
        }
        keep(\.brightness.enabled)
        keep(\.brightness.normal)
        keep(\.brightness.locked)
        keep(\.feedback)
        keep(\.usbRecovery)
        keep(\.usb)
        keep(\.home)
        keep(\.discord)
        keep(\.obs)
        return next
    }

    fileprivate func install(_ defaults: UserDefaults) throws {
        let old = Self(defaults)
        guard brightness.isValid else { throw BackupProblem.invalid }
        let flags = [(StartupPolicy.usbKey, usb, old.usb), (StartupPolicy.haKey, home, old.home),
                     (StartupPolicy.discordKey, discord, old.discord), (StartupPolicy.obsKey, obs, old.obs),
                     (USBRecovery.enabledKey, usbRecovery, old.usbRecovery)]
        if brightness != old.brightness, !brightness.save(to: defaults) { throw BackupProblem.settings }
        if feedback != old.feedback { defaults.set(feedback.rawValue, forKey: FeedbackStrength.key) }
        for (key, enabled, wasEnabled) in flags where enabled != wasEnabled { defaults.set(enabled, forKey: key) }
        guard defaults.synchronize(), Self(defaults) == self else { throw BackupProblem.settings }
    }
}

struct BackupPayload: Codable, Sendable, Equatable {
    let board: Board
    let settings: BackupGeneral

    func validate() throws {
        guard settings.brightness.isValid, try board.validated() == board else { throw BackupProblem.invalid }
    }
}

enum BackupProblem: LocalizedError {
    case invalid, settings, busy, changed, noFolder, password, noChange, draft, locked, protection, source
    var errorDescription: String? {
        switch self {
        case .invalid: "백업 내용이 올바르지 않습니다. 다른 파일을 선택하세요."
        case .settings: "설정을 적용할 수 없습니다. 이 Mac의 관리 설정과 저장 공간을 확인하세요."
        case .busy: "진행 중인 작업이나 키 입력이 끝난 뒤 다시 시도하세요."
        case .changed: "배치·설정 또는 백업이 바뀌었습니다. 다시 비교하세요."
        case .noFolder: "선택한 폴더에 접근할 수 없습니다. 위치와 쓰기 권한을 확인하세요."
        case .password: "백업 암호가 필요합니다. 암호를 입력하거나 키체인을 확인하세요."
        case .noChange: "복원할 변경 사항이 없습니다."
        case .draft: "현재 편집 중인 내용을 먼저 확인하세요."
        case .locked: "잠금을 해제한 뒤 다시 확인하세요."
        case .protection: "현재 배치를 안전하게 보관하지 못해 복원을 중단했습니다."
        case .source: "복구할 백업 키와 덮어쓸 위치를 확인하세요."
        }
    }
}

/// A restore can span two stores. The atomic board replacement is the commit point.
/// Keep a small durable intent, never another plaintext copy of the board in preferences.
struct BackupTransaction: Codable {
    private static let key = "ColaDeck.pendingRestore.v1"
    // Missing source/target fields are a legacy MK.2 journal.
    private let source: DeckGrid?
    private let target: DeckGrid?
    private let before: BackupGeneral
    private let after: BackupGeneral
    private let nextBoard: Data

    private static func fingerprint(_ board: Board) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Data(SHA256.hash(data: try encoder.encode(board)))
    }

    static func pending(_ defaults: UserDefaults, grid: DeckGrid) -> Bool {
        defaults.object(forKey: grid.backupKey(key)) != nil
    }

    private static func requireSingleIntent(_ defaults: UserDefaults, excluding: DeckGrid? = nil) throws {
        guard !DeckGrid.allCases.contains(where: { $0 != excluding && pending(defaults, grid: $0) }) else {
            throw BackupProblem.settings
        }
    }

    /// The settings when recovery was first postponed. Later differences are the user's own choices.
    /// Kept outside the journal, which stays exactly as `commit` wrote it.
    private struct Baseline: Codable {
        static let key = "ColaDeck.pendingRestoreBaseline.v1"
        let intent: Data
        let settings: BackupGeneral

        /// Nil unless it belongs to exactly this journal.
        static func read(_ defaults: UserDefaults, grid: DeckGrid, journal: Data) -> BackupGeneral? {
            guard let data = defaults.data(forKey: grid.backupKey(key)),
                  let saved = try? JSONDecoder().decode(Self.self, from: data),
                  saved.intent == Data(SHA256.hash(data: journal)) else { return nil }
            return saved.settings
        }

        static func discard(_ defaults: UserDefaults, grid: DeckGrid) {
            let key = grid.backupKey(Self.key)
            if defaults.object(forKey: key) != nil { defaults.removeObject(forKey: key) }
        }
    }

    private static func decode(_ data: Data, grid: DeckGrid) throws -> (intent: Self, compatible: [BackupGeneral.Group]) {
        let intent = try JSONDecoder().decode(Self.self, from: data)
        guard (intent.target ?? .mk2) == grid, (intent.source == nil) == (intent.target == nil),
              intent.nextBoard.count == SHA256.byteCount else { throw BackupProblem.settings }
        // `commit` never records a change outside the compatible groups. Such a journal is damaged.
        let compatible = BackupGeneral.Group.compatible(from: intent.source ?? .mk2, to: grid)
        guard intent.before.brightness.isValid, intent.after.brightness.isValid,
              intent.before.replacing(Set(compatible), from: intent.after) == intent.after else {
            throw BackupProblem.settings
        }
        return (intent, compatible)
    }

    /// Call while the board is unreadable. Only the first call for a journal records the settings,
    /// so choices made since then survive relaunches. A damaged journal is left alone.
    static func postpone(_ defaults: UserDefaults, grid: DeckGrid) {
        guard let journal = defaults.data(forKey: grid.backupKey(key)),
              (try? decode(journal, grid: grid)) != nil,
              Baseline.read(defaults, grid: grid, journal: journal) == nil else { return }
        let baseline = Baseline(intent: Data(SHA256.hash(data: journal)), settings: BackupGeneral(defaults, grid: grid))
        guard let data = try? JSONEncoder().encode(baseline) else { return }
        defaults.set(data, forKey: grid.backupKey(Baseline.key))
        _ = defaults.synchronize()
    }

    static func resume(_ defaults: UserDefaults, board: Board) throws {
        let key = board.grid.backupKey(Self.key)
        guard pending(defaults, grid: board.grid) else { return Baseline.discard(defaults, grid: board.grid) }
        try requireSingleIntent(defaults, excluding: board.grid)
        guard let data = defaults.data(forKey: key) else { throw BackupProblem.settings }
        let (intent, compatible) = try decode(data, grid: board.grid)
        let desired = try fingerprint(board) == intent.nextBoard ? intent.after : intent.before
        let groups = compatible.filter {
            intent.before.replacing([$0], from: intent.after) != intent.before
        }
        let current = BackupGeneral(defaults)
        var next = current.replacing(Set(groups), from: desired)
        // A service group is one user choice but three separate writes.
        // Only recover keys this transaction could have changed.
        if intent.before.home == intent.after.home { next.home = current.home }
        if intent.before.discord == intent.after.discord { next.discord = current.discord }
        if intent.before.obs == intent.after.obs { next.obs = current.obs }
        // Fields outside `groups` already equal `current`, so this only ever keeps live values.
        if let baseline = Baseline.read(defaults, grid: board.grid, journal: data) {
            next = next.keepingChanges(in: current, since: baseline)
        }
        try next.install(defaults)
        // Journal first: without its baseline it could still undo the user's choices.
        defaults.removeObject(forKey: key)
        Baseline.discard(defaults, grid: board.grid)
        _ = defaults.synchronize()
    }

    static func commit(defaults: UserDefaults, before: BackupPayload, after: BackupPayload,
                       source: DeckGrid? = nil, replaceBoard: () throws -> Void) throws {
        let target = before.board.grid, source = source ?? before.board.grid
        let key = target.backupKey(Self.key)
        let groups = Set(BackupGeneral.Group.compatible(from: source, to: target))
        guard after.board.grid == target,
              before.settings.replacing(groups, from: after.settings) == after.settings,
              before.settings == BackupGeneral(defaults, grid: target) else { throw BackupProblem.changed }
        guard after.settings != before.settings else { return try replaceBoard() }
        try requireSingleIntent(defaults)
        let original = BackupGeneral(defaults)
        let intent = try Self(source: source, target: target, before: before.settings, after: after.settings, nextBoard: fingerprint(after.board))
        let encoded = try JSONEncoder().encode(intent)
        // An identical earlier restore could have left a baseline that matches this journal.
        Baseline.discard(defaults, grid: target)
        defaults.set(encoded, forKey: key)
        guard defaults.synchronize(), defaults.data(forKey: key) == encoded else {
            defaults.removeObject(forKey: key)
            throw BackupProblem.settings
        }
        do {
            try original.replacing(groups, from: after.settings).install(defaults)
            try replaceBoard()
        } catch {
            try original.install(defaults)
            defaults.removeObject(forKey: key)
            throw error
        }
        defaults.removeObject(forKey: key)
        _ = defaults.synchronize()
    }
}
