import DeckCore
import Foundation

/// Finds two devices of the same model. Anything but exactly two is refused, never guessed.
enum SameModel {
    static let mk2Missing = "MK.2 두 대를 확인하지 못했습니다. 정확히 두 대를 연결한 뒤 다시 시도하세요."
    static let d200Missing = "D200 두 대를 확인하지 못했습니다. 정확히 두 대를 연결한 뒤 다시 시도하세요."

    static func exactlyTwo(_ ids: [UInt64]) -> [UInt64]? {
        ids.count == 2 && ids[0] != ids[1] && !ids.contains(0) ? ids : nil
    }

    static func mk2() -> [UInt64]? { (try? USBTransport.deviceIDs()).flatMap(exactlyTwo) }
}

/// What `DeckController` needs from its connection, whether that is one MK.2 or two.
protocol DeckDevice: AnyObject, Sendable {
    var identity: DeckIdentity? { get }
    var removed: Bool { get }
    var didConnect: Bool { get }
    var acceptingInput: Bool { get }
    func present(_ frame: DeckFrame)
    func suspend(_ value: Bool)
    func setBrightness(_ settings: BrightnessSettings)
    func confirm(_ hold: HoldQuery)
    func start()
    func stop()
    func shutdown()
    /// The owner has cancelled everything that a lost device had started.
    func settle()
}

extension DeckDevice {
    func settle() {}
}

extension DeckWorker: DeckDevice {}

/// What a pair reports besides its normal input while hold keys are down on both devices.
enum SharedHold: Equatable, Sendable {
    /// A snapshot of the device that does not own the input. For held actions only.
    case input(generation: UInt64, revision: UInt64, down: Set<Int>, held: Set<Int>, time: TimeInterval)
    /// Another key went down during the overlap. It runs nothing and ends every held action.
    case cancel
}

/// Two workers behind the interface of one. Both show the same frame, but their reports are never merged:
/// from its first key-down to its last key-up, one device owns the input. A press on the other one is dropped
/// as a whole and counts again only after all of its keys have been released.
///
/// The exception are the hold keys of a frame. If only such keys are down, the other device may add its own,
/// which are reported through `shared`. The owner stays the same until all keys of both are up.
///
/// Both have to open. After that, losing one cancels what is in progress and the other goes on.
/// Never recovers by itself, because two devices have no single identity to wait for.
final class DeckWorkerPair: DeckDevice, @unchecked Sendable {
    typealias Make = (Int, _ interrupted: @escaping @Sendable () -> Void,
                      _ notify: @escaping @Sendable (DeckEvent) -> Void) -> any DeckDevice

    private struct Member {
        let device: any DeckDevice
        /// The last session it reported, with its own number for it.
        var session: ConsoleSession?
        var generation: UInt64 = 0
        /// Its session is the one the owner knows, so it may show frames and give input.
        var joined = false
        /// Went down while the other device was in use. Ignored until all keys are up.
        var blocked = false
        /// All keys down in its accepted press. Empty without one.
        var keys = Set<Int>()
        /// That press has consisted of nothing but hold keys so far.
        var isHold = false
        var lost = false
        var settled = false
        var ended = false
    }

    // Callbacks run while this is held, which keeps the events of both threads in order. They must not call back
    // synchronously. Workers never hold their own lock during a callback, so taking theirs inside is safe.
    private let lock = NSLock()
    private var members: [Member] = []
    private var session: ConsoleSession?
    private var generation: UInt64 = 0
    private var frame: DeckFrame?
    /// The owner of the input. Set exactly while a device has an accepted press.
    private var active: Int?
    private var last: (member: Int, time: TimeInterval, isHold: Bool)?
    private var brightnessFailures = Set<Int>()
    private var stopped = false
    private var unclosed = false
    private var failure: USBError?
    private let interrupted: @Sendable () -> Void
    private let detached: @Sendable () -> Void
    private let shared: @Sendable (SharedHold) -> Void
    private let notify: @Sendable (DeckEvent) -> Void

    /// `detached` is called once a lost device has ended while the other one goes on.
    /// `shared` and `notify` are called in the order of the reports.
    init(interrupted: @escaping @Sendable () -> Void, detached: @escaping @Sendable () -> Void,
         shared: @escaping @Sendable (SharedHold) -> Void = { _ in },
         notify: @escaping @Sendable (DeckEvent) -> Void, make: Make) {
        self.interrupted = interrupted
        self.detached = detached
        self.shared = shared
        self.notify = notify
        members = (0..<2).map { index in
            Member(device: make(index, { [weak self] in self?.interrupt(index) },
                                { [weak self] in self?.receive($0, from: index) }))
        }
    }

    /// Nil unless there are exactly two different devices. Each worker opens only its own.
    convenience init?(deviceIDs: [UInt64], interrupted: @escaping @Sendable () -> Void,
                      detached: @escaping @Sendable () -> Void,
                      shared: @escaping @Sendable (SharedHold) -> Void = { _ in },
                      notify: @escaping @Sendable (DeckEvent) -> Void) {
        guard let ids = SameModel.exactlyTwo(deviceIDs) else { return nil }
        self.init(interrupted: interrupted, detached: detached, shared: shared,
                  notify: notify) { index, interrupted, notify in
            let id = ids[index]
            return DeckWorker(transport: { USBTransport(deviceID: id) }, interrupted: interrupted, notify: notify)
        }
    }

    // MARK: DeckDevice

    var identity: DeckIdentity? { nil }
    var removed: Bool { lock.withLock { members.allSatisfy { $0.device.removed } } }
    var didConnect: Bool { lock.withLock { members.contains { $0.device.didConnect } } }
    /// Also false from the loss of one device until `settle()`, so that its queued events are dropped.
    var acceptingInput: Bool {
        lock.withLock {
            !stopped && members.contains { !$0.lost }
                && members.allSatisfy { $0.settled || (!$0.lost && $0.device.acceptingInput) }
        }
    }

    func present(_ frame: DeckFrame) {
        lock.withLock {
            guard frame.generation == generation else { return }
            self.frame = frame
            for index in members.indices { show(on: index) }
        }
    }

    func suspend(_ value: Bool) { lock.withLock { members.forEach { $0.device.suspend(value) } } }
    func setBrightness(_ settings: BrightnessSettings) {
        lock.withLock { members.forEach { $0.device.setBrightness(settings) } }
    }

    /// Only the device in use can hold the key.
    func confirm(_ hold: HoldQuery) {
        lock.withLock {
            guard hold.generation == generation, let active, members[active].joined else { return }
            var own = hold
            own.generation = members[active].generation
            members[active].device.confirm(own)
        }
    }

    func start() { lock.withLock { members.forEach { $0.device.start() } } }
    func stop() { lock.withLock { stopAll() } }

    func shutdown() {
        stop()
        // Not under the lock, because the workers still have to report.
        let devices = lock.withLock { members.map(\.device) }
        devices.forEach { $0.shutdown() }
    }

    func settle() {
        lock.withLock { for index in members.indices where members[index].lost { members[index].settled = true } }
    }

    // MARK: Events of one worker. All of the following run with the lock held.

    private func interrupt(_ index: Int) { lock.withLock { lose(index) } }

    private func receive(_ event: DeckEvent, from index: Int) {
        lock.withLock {
            guard !members[index].ended else { return }
            if case .ended(let error) = event { return end(index, error) }
            guard !members[index].lost else { return }
            switch event {
            case .session(let state, let own): change(index, to: state, own)
            case .input(let own, let revision, let down, let held, let physical, let wasClear, let time):
                let isCurrent = members[index].joined && own == members[index].generation
                let isHold = isCurrent && session == .unlocked && revision == frame?.revision
                    && held == physical && physical.isSubset(of: frame?.holds ?? [])
                switch claim(index, physical, time, pressing: !down.isEmpty, isHold: isHold) {
                case .dropped: break
                case .owner where isCurrent:
                    notify(.input(generation, revision, down, held, physical: physical, wasClear: wasClear, time))
                case .owner: notify(.physical(physical, time))
                case .guest:
                    guard isCurrent else { return }
                    shared(.input(generation: generation, revision: revision, down: down, held: held, time: time))
                case .cancel:
                    shared(.cancel)
                    if active == index { notify(.physical(physical, time)) }
                }
            case .physical(let physical, let time):
                if claim(index, physical, time) == .owner { notify(event) }
            case .holding(let hold):
                guard active == index, members[index].joined, hold.generation == members[index].generation else { return }
                var shared = hold
                shared.generation = generation
                notify(.holding(shared))
            case .brightnessFailed(let failed):
                if failed { brightnessFailures.insert(index) } else { brightnessFailures.remove(index) }
                notify(.brightnessFailed(!brightnessFailures.isEmpty))
            case .ended: break
            }
        }
    }

    private enum Claim { case dropped, owner, guest, cancel }

    /// How a report may be passed on. The last key-up passes, too, and gives the input free.
    private func claim(_ index: Int, _ physical: Set<Int>, _ time: TimeInterval,
                       pressing: Bool = false, isHold: Bool = false) -> Claim {
        let other = 1 - index
        if !members[index].keys.isEmpty {
            // Once another key was involved, only a full release makes this a hold again.
            if !physical.isEmpty { members[index].isHold = members[index].isHold && isHold }
        } else {
            guard !physical.isEmpty else {
                members[index].blocked = false
                return .dropped
            }
            if active == nil, let last, last.member == other, time <= last.time {
                // Made before the key-up of the other device, although it arrives after it.
                if !isHold || !last.isHold { members[index].blocked = true }
                if !members[index].blocked { active = other }
            } else if active != nil, !isHold || !members[other].isHold {
                members[index].blocked = true
            }
            guard !members[index].blocked else { return .dropped }
            if active == nil { active = index }
            members[index].isHold = isHold
        }
        members[index].keys = physical
        last = (index, time, members[index].isHold)

        let isOwner = active == index
        let overlaps = !members[other].keys.isEmpty
        if physical.isEmpty && !overlaps { active = nil }
        if pressing, overlaps || !isOwner, !members[index].isHold || (overlaps && !members[other].isHold) {
            return .cancel
        }
        return isOwner ? .owner : .guest
    }

    /// The workers notice a change of the session one after the other. The first one starts a new shared
    /// session, the other one joins it. Until then it gets no frame and its keys do nothing.
    private func change(_ index: Int, to state: ConsoleSession, _ own: UInt64) {
        members[index].session = state
        members[index].generation = own
        if session == state {
            members[index].joined = true
            show(on: index)
            return
        }
        session = state
        generation &+= 1
        frame = nil
        // A worker may have missed a short change and still be in the session that is now current again.
        for other in members.indices {
            members[other].joined = !members[other].lost && members[other].session == state
            // Keys still down do nothing anymore, so nothing may join them.
            members[other].isHold = false
        }
        last?.isHold = false
        notify(.session(state, generation))
    }

    private func show(on index: Int) {
        guard members[index].joined, let frame else { return }
        members[index].device.present(DeckFrame(generation: members[index].generation, revision: frame.revision,
                                                keys: frame.keys, feedback: frame.feedback, pressed: frame.pressed,
                                                seen: frame.seen))
    }

    private func lose(_ index: Int) {
        guard !members[index].lost, !members[index].ended else { return }
        members[index].lost = true
        members[index].joined = false
        // Must not count against the other device from now on.
        let hadBrightnessFailure = brightnessFailures.remove(index) != nil
        interrupted()
        // Its key-up will never come. The other device may still have keys down, which were cancelled, too.
        members[index].keys = []
        last?.isHold = false
        if active == index { notify(.physical([], HIDReport.now)) }
        if members.allSatisfy(\.keys.isEmpty) { active = nil }
        if !members.allSatisfy({ $0.device.didConnect }) { stopAll() }

        let other = 1 - index
        guard !stopped, !members[other].lost, !members[other].ended else { return }
        // Its worker reports only changes, so nothing else would clear a warning of the lost device.
        if hadBrightnessFailure, brightnessFailures.isEmpty { notify(.brightnessFailed(false)) }
        // The lost device may have reported a short change that this one missed. It would never report its own
        // session again and stay unused. Its worker still checks the console before every image and input.
        if !members[other].joined, let state = members[other].session {
            change(other, to: state, members[other].generation)
        }
    }

    private func end(_ index: Int, _ error: USBError?) {
        if error != nil || !stopped { lose(index) }
        members[index].ended = true
        // Stays known until the end, even if the other device is returned without a problem.
        if error == .close { unclosed = true }
        let isLast = members.allSatisfy(\.ended)
        if stopped || isLast { failure = failure ?? error }
        if isLast {
            notify(.ended(unclosed ? .close : failure))
        } else if !stopped {
            detached()
        }
    }

    private func stopAll() {
        stopped = true
        members.forEach { $0.device.stop() }
    }
}
