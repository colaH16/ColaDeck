import AppKit
import Combine
import CryptoKit
import DeckCore

/// A key left incomplete by a restore. Only its place and hashes are stored.
struct RestoreKeyRecord: Codable, Equatable {
    private var page: UUID
    private var index: Int
    let retained: Bool
    /// What the key does. A change means that the user dealt with it; a new caption does not.
    private let function: Data
    /// The whole key as last seen unresolved, which brings the issue back after undo.
    private var entry: Data
    /// Not stored: what was lost can name servers and addresses.
    private(set) var fields: [String] = []
    private(set) var isActive = true

    private enum CodingKeys: String, CodingKey { case page, index, retained, function, entry }

    var slot: EditorSlot { EditorSlot(page: page, index: index) }

    init?(_ result: RestoreKeyResult, in board: Board) {
        // A kept slot can also be empty.
        let saved = Self.entry(at: result.slot, in: board)
        guard board.contains(result.slot.page), saved != nil || result.retained else { return nil }
        page = result.slot.page
        index = result.slot.index
        retained = result.retained
        function = Self.function(of: saved)
        entry = Self.hash(saved)
        fields = result.fields
    }

    mutating func follow(from old: Board?, to new: Board) {
        let current = Self.entry(at: slot, in: new)
        guard isActive else {
            isActive = new.contains(page) && Self.hash(current) == entry
            return
        }
        if let old, let previous = Self.entry(at: slot, in: old), previous != current,
           let moved = Self.destination(of: previous, from: old, to: new) {
            page = moved.page
            index = moved.index
            entry = Self.hash(Self.entry(at: moved, in: new))
            return
        }
        guard new.contains(page), Self.function(of: current) == function else {
            isActive = false
            return
        }
        entry = Self.hash(current)
    }

    static func entry(at slot: EditorSlot, in board: Board) -> Entry? {
        let slots = board.slots(slot.page)
        return slots.indices.contains(slot.index) ? slots[slot.index] : nil
    }

    /// Where a key went that is gone from its slot.
    private static func destination(of entry: Entry, from old: Board, to new: Board) -> EditorSlot? {
        func isSame(_ other: Entry?) -> Bool {
            guard let other, other.tile == entry.tile else { return false }
            return function(of: other) == function(of: entry)
        }
        for page in new.pages + new.folderIDs {
            for (index, other) in new.slots(page).enumerated() where isSame(other) {
                let slot = EditorSlot(page: page, index: index)
                if !isSame(Self.entry(at: slot, in: old)) { return slot }
            }
        }
        return nil
    }

    /// Without the face and the settings that are independent of any target.
    private static func function(of entry: Entry?) -> Data {
        guard var entry else { return hash(nil) }
        entry.tile = Tile(title: "-", symbol: "", colorIndex: 0)
        entry.visible = false
        entry.homeStatusLocked = false
        entry.longHomeStatusLocked = false
        entry.serviceLocked = nil
        entry.showStatus = nil
        entry.cancelOverride = nil
        return hash(entry)
    }

    private static func hash(_ entry: Entry?) -> Data {
        guard let entry else { return Data() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(entry)).map { Data(SHA256.hash(data: $0)) } ?? Data()
    }
}

struct RestoreIssueItem: Identifiable, Equatable {
    enum Subject: Hashable { case target(Data), key(EditorSlot) }

    let id: Subject
    let title: String
    let outcome: String
    let detail: String
    let locations: [RestoreLocation]
}

/// What restores on this device model left to check, until it is solved, reassigned or dismissed.
/// Targets are found by hash in the current board, so they follow every move, copy and undo.
@MainActor
final class RestoreIssueTracker: ObservableObject {
    static let key = "ColaDeck.restoreIssues.v1"

    private struct Saved: Codable, Equatable {
        var targets: [Data] = []
        var keys: [RestoreKeyRecord] = []
    }

    private(set) var slots = Set<EditorSlot>()
    @Published private(set) var items: [RestoreIssueItem] = []
    /// The latest check of the listed targets.
    private(set) var check: Task<Void, Never>?

    private let defaults: UserDefaults
    private let storageKey: String
    private let inspect: @Sendable (LocalAction) -> RestoreCause?
    /// Also holds those that are not on the board right now. Only listed ones are stored.
    private var targets: Set<Data>
    private var causes: [Data: RestoreCause] = [:]
    private var keys: [RestoreKeyRecord]
    private var board: Board?
    private weak var model: EditorModel?
    private var changes: Set<AnyCancellable> = []

    init(defaults: UserDefaults, grid: DeckGrid, inspect: (@Sendable (LocalAction) -> RestoreCause?)? = nil) {
        self.defaults = defaults
        // A probe of its own: a path that is still being checked here must not fail a restore preview.
        let prober = PathProbe()
        self.inspect = inspect ?? { BackupTargetCheck.cause(of: $0, using: prober) }
        storageKey = grid.backupKey(Self.key)
        let saved = defaults.data(forKey: storageKey).flatMap { try? JSONDecoder().decode(Saved.self, from: $0) } ?? Saved()
        targets = Set(saved.targets)
        keys = saved.keys
    }

    deinit { check?.cancel() }

    func follow(_ model: EditorModel) {
        guard self.model !== model else { return }
        self.model = model
        board = nil
        changes = []
        // An unreadable board is empty and protected. It must not count as solving anything.
        model.$layout.combineLatest(model.$isProtected).sink { [weak self] board, isProtected in
            if !isProtected { self?.update(board) }
        }.store(in: &changes)
        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                MainActor.assumeIsolated { self?.revalidate() }
            }.store(in: &changes)
    }

    /// Call after the restored board was saved.
    func record(targets results: [RestoreTargetResult], keys keyResults: [RestoreKeyResult]) {
        guard let board else { return }
        check?.cancel()
        for result in results {
            targets.insert(result.target.fingerprint)
            causes[result.target.fingerprint] = result.cause
        }
        for result in keyResults {
            guard let record = RestoreKeyRecord(result, in: board) else { continue }
            keys.removeAll { $0.slot == record.slot }
            keys.append(record)
        }
        refresh()
    }

    /// The user accepts the item as it is. No key changes.
    func dismiss(_ item: RestoreIssueItem) {
        switch item.id {
        case .target(let fingerprint): targets.remove(fingerprint)
        case .key(let slot): keys.removeAll { $0.slot == slot }
        }
        refresh()
    }

    /// Checks the listed targets again without blocking the main thread.
    func revalidate() {
        let prior = check
        prior?.cancel()
        check = nil
        guard let board, !targets.isEmpty else { return }
        let listed = BackupTargetCheck.uses(in: board).map { ($0.target.fingerprint, $0.action) }
            .filter { targets.contains($0.0) }
        guard !listed.isEmpty else { return }
        let inspect = self.inspect
        check = Task { [weak self] in
            // The same path is never checked twice at once, which would report it as unanswered.
            await prior?.value
            guard !Task.isCancelled else { return }
            let results = await Task.detached(priority: .utility) {
                let deadline = DispatchTime.now() + .seconds(3)
                var results: [Data: RestoreCause?] = [:]
                for (fingerprint, action) in listed where DispatchTime.now() < deadline {
                    results.updateValue(inspect(action), forKey: fingerprint)
                }
                return results
            }.value
            guard let self, !Task.isCancelled else { return }
            for (fingerprint, cause) in results {
                causes[fingerprint] = cause
                if cause == nil { targets.remove(fingerprint) }
            }
            refresh()
        }
    }

    private func update(_ next: Board) {
        guard next != board else { return }
        for index in keys.indices { keys[index].follow(from: board, to: next) }
        board = next
        refresh()
        revalidate()
    }

    private func refresh() {
        guard let board else { return }
        let uses = targets.isEmpty ? [] : BackupTargetCheck.uses(in: board).filter { targets.contains($0.target.fingerprint) }
        let active = keys.filter(\.isActive)
        var next = uses.map { use -> RestoreIssueItem in
            let fingerprint = use.target.fingerprint
            return RestoreIssueItem(id: .target(fingerprint), title: use.target.title, outcome: RestoreOutcome.unverified,
                                    detail: "동작은 복원했습니다. " + (causes[fingerprint] ?? .unchecked).text,
                                    locations: use.locations)
        }
        let places = active.isEmpty ? nil : RestorePlaces(board)
        next += active.map { record -> RestoreIssueItem in
            let slot = record.slot
            let note = record.retained ? "백업 키를 온전히 복원할 수 없어 기존 키를 그대로 두었습니다."
                : "일부 연결을 복원하지 못했습니다. 동작과 표시를 다시 지정하세요."
            let lost = record.fields.isEmpty ? "" : " (\(record.fields.joined(separator: ", ")))"
            let place = places?.location(slot) ?? "위치 미확인"
            return RestoreIssueItem(id: .key(slot), title: RestoreKeyRecord.entry(at: slot, in: board)?.tile.listName ?? "빈 칸",
                                    outcome: RestoreKeyResult.outcome(retained: record.retained), detail: note + lost,
                                    locations: [RestoreLocation(text: place, slots: [slot])])
        }
        if items != next {
            slots = Set(next.flatMap { $0.locations.flatMap(\.slots) })
            items = next
        }
        store(Saved(targets: uses.map(\.target.fingerprint), keys: active))
    }

    private func store(_ saved: Saved) {
        guard !saved.targets.isEmpty || !saved.keys.isEmpty else {
            if defaults.object(forKey: storageKey) != nil { defaults.removeObject(forKey: storageKey) }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(saved), data != defaults.data(forKey: storageKey) else { return }
        defaults.set(data, forKey: storageKey)
    }
}
