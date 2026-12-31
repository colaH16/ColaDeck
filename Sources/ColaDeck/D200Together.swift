import Combine
import DeckGuardShared
import Foundation

/// Decides which of two D200 may use its keys. From its first key-down to its last key-up, one device owns the
/// input. A press that overlaps on the other one is dropped as a whole, until all of its keys are up.
/// Only for diagnosis. In normal use, each device reports its keys on its own.
struct D200InputOwner {
    private var active: Int?
    private var blocked = Set<Int>()

    /// Takes the keys that are down after each report. The last key-up still belongs to the owner.
    mutating func claim(_ device: Int, held: Set<Int>) -> Bool {
        if active == device {
            if held.isEmpty { active = nil }
            return true
        }
        guard !held.isEmpty else {
            blocked.remove(device)
            return false
        }
        if active != nil { blocked.insert(device) }
        guard !blocked.contains(device) else { return false }
        active = device
        return true
    }
}

/// Lets two devices that are opened together take their leases only after the helper has granted both queries.
/// If one of them fails, the other keeps waiting until it is stopped, and so never takes a lease.
@MainActor
final class D200Preflight {
    private var waiting: (device: AnyObject, continuation: CheckedContinuation<Void, Never>)?

    /// Call once per device, after its query was granted. Also returns after `leave`, so check for that.
    func pass(_ device: AnyObject) async {
        if let other = waiting {
            waiting = nil
            other.continuation.resume()
            return
        }
        await withCheckedContinuation { waiting = (device, $0) }
    }

    /// A device that was stopped no longer waits, and does not count for the other one.
    func leave(_ device: AnyObject) {
        guard let waiting, waiting.device === device else { return }
        self.waiting = nil
        waiting.continuation.resume()
    }
}

/// Connects two D200 at once, each with its own controller, helper client and lease. Only on request, and only
/// if both can be opened. Once both are in use, losing one leaves the other connected.
/// Both show the same page, whether one or two are connected.
@MainActor
final class D200Together: ObservableObject {
    private enum Phase { case idle, finding, opening, running }

    let second: D200Controller
    private let first: D200Controller
    private let find: @Sendable () throws -> [UInt64]
    @Published private var phase = Phase.idle
    /// Why the last attempt failed.
    @Published private(set) var notice: String?
    private var attempt = 0
    private var changes: AnyCancellable?
    private var owner = D200InputOwner()
    /// Called when a device stops showing its page and the other one shows none either.
    var onHidden: (() -> Void)?

    convenience init(first: D200Controller) {
        self.init(first: first, second: D200Controller(environment: .live(), diagnostics: first.diagnostics),
                  find: { try D200Pair.discoverAll().map(\.parentID) })
    }

    init(first: D200Controller, second: D200Controller, find: @escaping @Sendable () throws -> [UInt64]) {
        self.first = first
        self.second = second
        self.find = find
        first.companion = second
        for (index, device, other) in [(0, first, second), (1, second, first)] {
            device.claim = { [weak self] held in self?.owner.claim(index, held: held) ?? true }
            device.onHidden = { [weak self, weak other] in
                if other?.isShowing != true { self?.onHidden?() }
            }
        }
        // Sent before the change, so read it one turn later.
        changes = Publishers.Merge(first.objectWillChange, second.objectWillChange)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.check() }
    }

    // MARK: What both have in common

    /// Each device compares `token` with that of the frame it shows itself.
    func configure(editor: EditorModel, faces: @escaping @MainActor () -> [DeviceFace?],
                   token: @escaping @MainActor () -> Int, press: @escaping @MainActor (Int, Bool, Set<Int>) -> Void,
                   onPermissionDenied: @escaping () -> Void) {
        for device in [first, second] {
            device.onPermissionDenied = onPermissionDenied
            device.configure(editor: editor, faces: faces, token: token, press: press)
        }
    }

    func use(_ editor: EditorModel) { [first, second].forEach { $0.use(editor) } }
    func refresh() { [first, second].forEach { $0.refresh() } }

    /// Both share one assignment. Without a profile, both are returned and a search on its way is worthless,
    /// even if a profile is assigned again before it ends.
    func setAssigned(_ isAssigned: Bool) {
        if !isAssigned {
            phase = .idle
            notice = nil
        }
        [first, second].forEach { $0.isAssigned = isAssigned }
    }

    /// At least one of them.
    var isConnected: Bool { first.isOwnConnected || second.isOwnConnected }
    /// Sends the new value before it is stored, starting with the current one.
    var connectedChanges: AnyPublisher<Bool, Never> {
        first.$isOwnConnected.combineLatest(second.$isOwnConnected) { $0 || $1 }.eraseToAnyPublisher()
    }

    // MARK: Connecting both

    var isActive: Bool { phase != .idle || second.isActive }
    var canConnect: Bool {
        phase == .idle && [first, second].allSatisfy { $0.isAssigned && !$0.isActive && !$0.busy }
            && first.serviceStatus == .enabled
    }
    /// For the menu, next to the status of the first device.
    var status: String? { second.isActive ? second.status : notice }

    /// For diagnosis: both show their page and recognize keys.
    func connect() { search(normal: false) }

    /// For normal use. Each device reports its keys through its own `onNormalInput`.
    func connectNormally() { search(normal: true) }

    private func search(normal: Bool) {
        guard canConnect else { return }
        attempt += 1
        let current = attempt, find = self.find
        notice = nil
        phase = .finding
        Task {
            let found = await Task.detached { try? find() }.value
            guard phase == .finding, attempt == current else { return }
            phase = .idle
            // Anything may have started while USB was searched.
            guard canConnect else { return }
            guard let ids = found.flatMap(SameModel.exactlyTwo) else {
                notice = SameModel.d200Missing
                return
            }
            phase = .opening
            let preflight = D200Preflight()
            for (device, id) in [(first, ids[0]), (second, ids[1])] {
                if normal {
                    device.connectNormally(parentID: id, preflight: preflight)
                } else {
                    device.connect(parentID: id, preflight: preflight)
                }
            }
            check()
        }
    }

    /// Returns both, or whichever is left.
    func disconnect() {
        phase = .idle
        notice = nil
        // Includes the second one.
        first.disconnect()
    }

    private func check() {
        let ended = [first, second].filter { !$0.isActive }
        switch phase {
        case .idle, .finding: break
        case .opening:
            if !ended.isEmpty {
                let reason = ended[0].ownStatus
                // Nothing is left to return if the user has already disconnected both.
                let isPartial = first.canDisconnect || second.canDisconnect
                disconnect()
                if isPartial { notice = "D200 두 대 연결 취소 · \(reason)" }
            } else if [first, second].allSatisfy({ $0.connected && !$0.busy }) {
                phase = .running
            }
        case .running:
            if ended.count == 2 { phase = .idle }
        }
    }
}
