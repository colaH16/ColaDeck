import Foundation
import DeckCore

struct KeyBitmaps: Equatable, Sendable {
    let up: Data
    let down: Data
}

/// The image of a pressed key, valid only for the press that went down at `started`.
struct PressedOverlay: Equatable, Sendable {
    let started: TimeInterval
    let image: Data
}

struct DeckFrame: Sendable {
    let generation: UInt64
    let revision: UInt64
    let keys: [KeyBitmaps?]
    /// Decorations around a pressed key. Any real press outranks them.
    var feedback: [Int: Data] = [:]
    /// Pressed keys, including those released a moment ago.
    var pressed: [Int: PressedOverlay] = [:]
    /// The latest key-down this frame knows about. A newer one keeps its pressed image after the
    /// key-up until a frame catches up, so a quick tap does not blink.
    var seen: TimeInterval = .infinity
    /// Keys whose action lasts only while they are held. Only these may overlap across two devices.
    var holds: Set<Int> = []
}

/// Asks whether the press reported at `started` is still down, alone, on the same layout.
struct HoldQuery: Equatable, Sendable {
    var generation: UInt64
    var revision: UInt64
    var key: Int
    var started: TimeInterval
}

enum DeckEvent: Sendable {
    /// Sent after every input read before it. There is no event for a press that is not confirmed.
    case holding(HoldQuery)
    case session(ConsoleSession, UInt64)
    case input(UInt64, UInt64, Set<Int>, Set<Int>, physical: Set<Int>, wasClear: Bool, TimeInterval)
    /// All keys down in a report that is not input, for example during a repaint. For feedback only.
    case physical(Set<Int>, TimeInterval)
    /// Only the backlight is affected. Sent when the state changes, possibly just before `.ended`.
    case brightnessFailed(Bool)
    case ended(USBError?)
}

/// USB and its callbacks live on a single CFRunLoop. Only the latest frame crosses
/// the thread boundary. The owner never blocks waiting for the editor to draw.
final class DeckWorker: @unchecked Sendable {
    private struct Request {
        var stop = false
        var suspended = false
        /// Stays set after waking, so that a recovery cannot miss a short sleep.
        var slept = false
        var frame: DeckFrame?
        var hold: HoldQuery?
        var brightness = BrightnessRequest()
    }

    private struct Status {
        var identity: DeckIdentity?
        var removed = false
        var didConnect = false
        var failed = false
    }

    private let lock = NSLock()
    private var pending = Request()
    private var status: Status
    private let expected: DeckIdentity?
    private let transport: @Sendable () -> DeckTransport
    private let ready: @Sendable (Bool) -> Void
    private let interrupted: @Sendable () -> Void
    private let notify: @Sendable (DeckEvent) -> Void
    private let done = DispatchSemaphore(value: 0)

    /// With `expected`, only that device is opened, and nothing is input until all keys have been released
    /// on the finished screen. `ready` is called for such a recovery only, on the worker thread: with false
    /// once a session's screen is painted and waits for that release, with true when keys work again.
    /// `transport` is called once, on the worker thread.
    init(recovering expected: DeckIdentity? = nil,
         transport: @escaping @Sendable () -> DeckTransport = { USBTransport() },
         ready: @escaping @Sendable (Bool) -> Void = { _ in },
         interrupted: @escaping @Sendable () -> Void = {},
         notify: @escaping @Sendable (DeckEvent) -> Void) {
        self.expected = expected
        self.transport = transport
        self.ready = ready
        self.interrupted = interrupted
        self.notify = notify
        status = Status(identity: expected)
    }

    /// The device that was opened, or that a recovery is looking for.
    var identity: DeckIdentity? { lock.withLock { status.identity } }
    /// The system confirmed that the opened device was unplugged. Final once `.ended` is sent.
    var removed: Bool { lock.withLock { status.removed } }
    /// The device was opened for use. Stays true after the end.
    var didConnect: Bool { lock.withLock { status.didConnect } }
    /// False from the first failure or `stop()` on. Events still queued at that point must be dropped.
    var acceptingInput: Bool { lock.withLock { !pending.stop && !status.failed } }

    func present(_ frame: DeckFrame) { lock.withLock { pending.frame = frame } }
    func suspend(_ value: Bool) {
        lock.withLock {
            pending.suspended = value
            if value { pending.slept = true } else { pending.brightness.wake() }
        }
    }
    /// Call before `start()` and for committed changes only.
    func setBrightness(_ settings: BrightnessSettings) { lock.withLock { pending.brightness.commit(settings) } }
    /// Answered at most once, with `.holding`. Never blocks.
    func confirm(_ hold: HoldQuery) { lock.withLock { pending.hold = hold } }
    func stop() { lock.withLock { pending.stop = true } }
    func shutdown() {
        stop()
        _ = done.wait(timeout: .now() + 2)
    }

    func start() {
        Thread.detachNewThread { [self] in
            let device = transport()
            let result = run(device, session: ConsoleSession.current, drain: {
                // Allows for a report still on its way. The limit keeps a busy device from stalling the loop.
                for _ in 0..<16 {
                    if CFRunLoopRunInMode(.defaultMode, 0.005, true) != .handledSource { return true }
                }
                return false
            }, poll: {
                // Together with `drain` this stays below the 32 reports the transport can hold.
                for _ in 0..<8 {
                    if CFRunLoopRunInMode(.defaultMode, 0, true) != .handledSource { return }
                }
            }, pump: {
                CFRunLoopRunInMode(.defaultMode, 0.04, true)
            })
            done.signal()
            notify(.ended(result))
        }
    }

    // Tests supply a synthetic transport, console and deterministic run loop.
    // `drain` delivers all waiting reports and returns false if there may be more.
    // `poll` delivers reports that are already there, without waiting. It replaces `pump` while
    // images are left to paint.
    func run(_ device: DeckTransport, session: () -> ConsoleSession, drain: () -> Bool = { true },
             poll: () -> Void = {}, pump: () -> Void) -> USBError? {
        do {
            if let expected {
                guard try permitted(session) != nil else { return nil }
                try device.open(matching: expected)
            } else {
                // The other one of two devices may have failed before this thread got here.
                if lock.withLock({ pending.stop }) { return nil }
                try device.open()
            }
        } catch {
            markFailed()
            return error as? USBError ?? .connection
        }
        /// Until a recovery is ready, it may be cut off at any point.
        var launching = expected != nil
        /// Set just before the first wipe. A device that was never wiped is closed without a write.
        var touched = false
        var failure: USBError?
        do {
            if launching, device.identity != expected {
                throw device.identity == nil ? USBError.unidentified : USBError.replacement
            }
            // Opening can take long enough for a stop, sleep or lock.
            if try !launching || permitted(session) != nil {
                let identity = device.identity
                lock.withLock {
                    status.identity = identity
                    status.didConnect = true
                }
                try drive(device, launching: &launching, touched: &touched, session: session,
                          drain: drain, poll: poll, pump: pump)
            }
        } catch {
            markFailed()
            failure = error as? USBError ?? .output
        }
        // Even a recovery that was cut off must not leave its images behind for another user, sleep or app.
        // The reset carries no content, so it is sent once whatever the stop or console state is.
        if !launching || touched {
            do { try device.write(Self.feature(2), feature: true) }
            catch {
                markFailed()
                // An interruption alone would hide that the screen may still show old content.
                if failure == nil || failure == .interrupted { failure = .output }
            }
        }
        if failure != nil { checkRemoval(device, waiting: failure != .interrupted, drain: drain) }
        if !device.close() { return .close }
        return failure
    }

    // Cancel held actions before waiting for the removal callback and device close.
    private func markFailed() {
        let first = lock.withLock {
            defer { status.failed = true }
            return status.didConnect && !status.failed
        }
        if first { interrupted() }
    }

    /// A read or write can fail shortly before the run loop delivers the removal.
    private func checkRemoval(_ device: DeckTransport, waiting: Bool, drain: () -> Bool) {
        let deadline = HIDReport.now + 0.1
        var tries = waiting ? 20 : 0
        while !device.removed, tries > 0, HIDReport.now < deadline {
            _ = drain()
            tries -= 1
        }
        let removed = device.removed
        lock.withLock { status.removed = removed }
    }

    /// The verified console if a recovery may use the device right now, or nil once it is stopped.
    private func permitted(_ session: () -> ConsoleSession) throws -> ConsoleSession? {
        let state = session()
        // Read after the console, so a change made during that check counts too.
        let latest = lock.withLock { pending }
        if latest.stop { return nil }
        guard !latest.slept, state != .unknown else { throw USBError.interrupted }
        return state
    }

    private static func feature(_ command: UInt8) -> [UInt8] {
        [3, command] + [UInt8](repeating: 0, count: 30)
    }

    private func takeRequest() -> Request {
        lock.lock()
        defer { lock.unlock() }
        let request = pending
        pending.hold = nil
        return request
    }

    /// Each tick reads input, then paints. A new revision first paints every key whose own face changed.
    /// Only then does it accept input, so no press can act on a layout that was not visible yet.
    /// All other images are painted one per tick, pressed keys first, so a report waits for one image at most.
    private func drive(_ device: DeckTransport, launching: inout Bool, touched: inout Bool,
                       session: () -> ConsoleSession, drain: () -> Bool, poll: () -> Void,
                       pump: () -> Void) throws {
        var observed: ConsoleSession?
        var generation: UInt64 = 0
        var revision: UInt64?
        var gate = KeyGate()
        var accepted: (key: Int, time: TimeInterval)?
        var painted = [Data?](repeating: nil, count: 15)
        /// The plain face behind each painted image, to tell a new layout from a decoration.
        var faces = [Data?](repeating: nil, count: 15)
        /// Images are left to paint, so the next tick must not wait.
        var unfinished = false
        var paintedFeedback = [Int: Data]()
        var paintedPressed = [Int: PressedOverlay]()
        /// Key-downs accepted by the current frame.
        var downs = [Int: TimeInterval]()
        var paintedAt: TimeInterval = 0
        var lastProbe: TimeInterval = -1
        var backlight = BrightnessControl()
        /// When a recovery finished painting the current frame. Nil while anything is left to paint.
        var shownAt: TimeInterval?
        /// The generation whose finished screen was reported by a recovery.
        var announced: UInt64 = 0

        func ignore(_ keys: Set<Int>, _ time: TimeInterval) {
            _ = gate.accept(keys, visible: [])
            notify(.physical(keys, time))
        }

        func console() -> ConsoleSession {
            lock.withLock { pending.suspended } ? .unknown : session()
        }

        /// Never throws: a backlight error must not affect keys, input or the connection.
        func updateBacklight(releasing: Bool = false) {
            func newest() -> (Request, ConsoleSession) {
                let verified = console()
                // Read after the console, so a change made during that check counts too.
                let latest = lock.withLock { pending }
                let asleep = latest.suspended || (launching && latest.slept)
                return (latest, asleep ? .unknown : verified)
            }
            var (latest, state) = newest()
            let level: Int?
            if releasing {
                guard backlight.releaseLevel(for: latest.brightness, session: state) != nil else { return }
                // A lost device is not a backlight error. Input is no longer delivered at this point.
                do { _ = try device.read() } catch { return }
                // The console or the request may have changed during the read.
                (latest, state) = newest()
                level = backlight.releaseLevel(for: latest.brightness, session: state)
            } else {
                // The trigger stays due, and the next tick sees the new session.
                guard !latest.stop, state == observed else { return }
                level = backlight.level(for: latest.brightness, session: state)
            }
            guard let level, let report = MK2Codec.brightness(level) else { return }
            var success = true
            do { try device.write(report, feature: true) } catch { success = false }
            if let failed = backlight.wrote(level, success: success) { notify(.brightnessFailed(failed)) }
        }

        /// Wipes the screen of the previous session. Call right after verifying `current`.
        func begin(_ current: ConsoleSession) throws {
            observed = current
            generation &+= 1
            gate.transition()
            revision = nil
            // Set first, because a write that reports an error may still have reached the device.
            touched = true
            try device.write(Self.feature(5), feature: true)
            painted = Array(repeating: nil, count: 15)
            faces = painted
            backlight.sessionChanged(to: current)
            notify(.session(current, generation))
        }

        /// Returns false if the frame or the console changed before the image was complete.
        func paint(_ index: Int, _ image: Data?, of frame: DeckFrame, in current: ConsoleSession) throws -> Bool {
            let packets: [[UInt8]]
            if let image {
                guard let chunks = MK2Codec.packets(key: index, jpeg: image) else { throw USBError.output }
                packets = chunks
            } else {
                guard let black = MK2Codec.fill(key: index) else { throw USBError.output }
                packets = [black]
            }
            for packet in packets {
                let state: ConsoleSession? = try launching ? permitted(session) : console()
                let latest = lock.withLock { pending }
                guard !latest.stop, latest.frame?.revision == frame.revision, state == current else {
                    return false
                }
                try device.write(packet, feature: image == nil)
            }
            painted[index] = image
            faces[index] = frame.keys[index]?.up
            return true
        }

        /// One step of a recovery. Returns true if there is nothing left to do but wait.
        /// Reports, holds and decorations are dropped without an event: they may be meant for the screen
        /// before the removal. Only a release of all keys after the last image ends this phase.
        func recover() throws -> Bool {
            guard let current = try permitted(session) else { return false }
            if current != observed { try begin(current) }
            let request = takeRequest()
            if backlight.needsCheck(request.brightness) { updateBacklight() }

            let frame = request.frame.flatMap { $0.generation == generation && $0.keys.count == 15 ? $0 : nil }
            let wanted: [Data?]? = frame?.keys.map { $0?.up }
            if wanted != painted || frame?.revision != revision { shownAt = nil }
            while let report = try device.read() {
                // The time tells a fresh release from one that was buffered while painting.
                guard let shownAt, MK2Codec.keys(report.bytes)?.isEmpty == true,
                      report.time > shownAt, report.time <= HIDReport.now else { continue }
                guard try permitted(session) == current else { return false }
                // Later reports stay queued and are the first ones that count as input.
                paintedAt = report.time
                launching = false
                ready(true)
                return false
            }
            guard let frame, let wanted else { return true }
            if shownAt == nil {
                for index in wanted.indices where painted[index] != wanted[index] {
                    guard try paint(index, wanted[index], of: frame, in: current) else { return false }
                }
                guard try permitted(session) == current else { return false }
                revision = frame.revision
                shownAt = HIDReport.now
                if announced != generation {
                    announced = generation
                    ready(false)
                }
            }
            return true
        }

        func tick() throws {
            let request = takeRequest()
            // A release from before the threshold may still wait in the run loop, for example after a paint.
            let hold = request.hold.flatMap { drain() ? $0 : nil }
            var reports = [(Set<Int>, TimeInterval)]()
            while let report = try device.read() {
                if let keys = MK2Codec.keys(report.bytes) { reports.append((keys, report.time)) }
            }
            let now = ProcessInfo.processInfo.systemUptime
            let frameChanged = observed != .unknown && request.frame?.generation == generation &&
                request.frame?.revision != revision
            let feedbackChanged = observed != .unknown && request.frame?.generation == generation &&
                (request.frame?.feedback != paintedFeedback || request.frame?.pressed != paintedPressed)
            guard unfinished || !reports.isEmpty || hold != nil || feedbackChanged || now - lastProbe >= 0.2 || frameChanged ||
                    (request.suspended && observed != .unknown) || observed == nil ||
                    backlight.needsCheck(request.brightness) else { return }
            lastProbe = now
            let current = console()
            if current != observed { try begin(current) }
            // After the wipe and before any paint. A hold being confirmed goes first, because the
            // write would leave time for a release that `drain` has not seen.
            if backlight.needsCheck(request.brightness), hold?.generation != generation { updateBacklight() }

            guard current != .unknown, let frame = request.frame, frame.generation == generation,
                  frame.keys.count == 15 else {
                for (keys, time) in reports { ignore(keys, time) }
                gate.transition()
                unfinished = false
                return
            }
            let visible = Set(frame.keys.indices.filter { frame.keys[$0] != nil })
            let replacing = revision != frame.revision
            if replacing {
                // Reports queued before the new layout was painted belong to the old page.
                for (keys, time) in reports { ignore(keys, time) }
                reports.removeAll()
                gate.transition()
                downs.removeAll()
            }
            for (keys, time) in reports {
                // An old report delivered after the paint still belongs to the previous layout.
                guard time > paintedAt, time <= HIDReport.now else {
                    ignore(keys, time)
                    gate.transition()
                    continue
                }
                let wasClear = gate.held.isEmpty
                let down = gate.accept(keys, visible: visible)
                for key in down { downs[key] = time }
                if let key = down.first {
                    accepted = keys == [key] ? (key: key, time: time) : nil
                } else if let key = accepted?.key, keys != [key] {
                    accepted = nil
                }
                notify(.input(generation, frame.revision, down, gate.highlighted.intersection(visible), physical: keys, wasClear: wasClear, time))
            }
            if let hold, !replacing, hold.generation == generation, hold.revision == frame.revision,
               let accepted, accepted.key == hold.key, accepted.time == hold.started,
               gate.held == [hold.key], gate.highlighted == [hold.key], visible.contains(hold.key) {
                let latest = lock.withLock { pending }
                if !latest.stop, !latest.suspended, latest.frame?.revision == frame.revision {
                    notify(.holding(hold))
                }
            }

            // Decorations never enter the input mask.
            func target(_ index: Int) -> (image: Data?, pressed: Bool) {
                let key = frame.keys[index]
                let overlay = frame.pressed[index]
                if current == .locked && key == nil { return (nil, false) }
                if let key, let down = downs[index], down > frame.seen, HIDReport.now - down < 0.5 {
                    // The frame predates this press, so its overlays do too.
                    return (key.down, true)
                }
                if gate.highlighted.contains(index), let key {
                    if let overlay, overlay.started == downs[index] { return (overlay.image, true) }
                    return (key.down, true)
                }
                if let overlay { return (overlay.image, true) }
                return (frame.feedback[index] ?? key?.up, false)
            }

            // Stays set if painting is interrupted, so the next tick starts over at once.
            unfinished = true
            let targets = (0..<15).map(target)
            var stale = targets.indices.filter { painted[$0] != targets[$0].image }
            if replacing {
                // A changed key gets its final image right away, even if that is a decoration.
                for index in stale where faces[index] != frame.keys[index]?.up {
                    guard try paint(index, targets[index].image, of: frame, in: current) else { return }
                }
                stale.removeAll { painted[$0] == targets[$0].image }
                paintedAt = HIDReport.now
                revision = frame.revision
            }
            func rank(_ index: Int) -> Int {
                targets[index].pressed ? 0 : faces[index] != frame.keys[index]?.up ? 1 : 2
            }
            if let next = stale.min(by: { rank($0) < rank($1) }) {
                guard try paint(next, targets[next].image, of: frame, in: current) else { return }
            }
            paintedFeedback = frame.feedback
            paintedPressed = frame.pressed
            unfinished = stale.count > 1
        }

        func step() throws {
            // An error skips the wait, so the device is closed at once.
            if launching {
                if try recover() { pump() }
            } else {
                try tick()
                if unfinished { poll() } else { pump() }
            }
        }

        while !lock.withLock({ pending.stop }) {
            try autoreleasepool { try step() }
        }
        // Reached only by a normal stop, never after a USB error.
        if !launching { updateBacklight(releasing: true) }
    }
}
