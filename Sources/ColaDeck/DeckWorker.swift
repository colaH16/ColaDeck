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
        var frame: DeckFrame?
        var hold: HoldQuery?
        var brightness = BrightnessRequest()
    }

    private let lock = NSLock()
    private var pending = Request()
    private let notify: @Sendable (DeckEvent) -> Void
    private let done = DispatchSemaphore(value: 0)

    init(notify: @escaping @Sendable (DeckEvent) -> Void) { self.notify = notify }
    func present(_ frame: DeckFrame) { lock.withLock { pending.frame = frame } }
    func suspend(_ value: Bool) {
        lock.withLock {
            pending.suspended = value
            if !value { pending.brightness.wake() }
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
            let device = USBTransport()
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
        do { try device.open() }
        catch { return error as? USBError ?? .connection }
        var failure: USBError?
        do {
            try drive(device, session: session, drain: drain, poll: poll, pump: pump)
        } catch {
            failure = error as? USBError ?? .output
        }
        do { try device.write(Self.feature(2), feature: true) }
        catch { if failure == nil { failure = .output } }
        if !device.close() { return .close }
        return failure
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
    private func drive(_ device: DeckTransport, session: () -> ConsoleSession, drain: () -> Bool,
                       poll: () -> Void, pump: () -> Void) throws {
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
                return (latest, latest.suspended ? .unknown : verified)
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

        func tick() throws {
            defer { if unfinished { poll() } else { pump() } }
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
            if current != observed {
                observed = current
                generation &+= 1
                gate.transition()
                revision = nil
                try device.write(Self.feature(5), feature: true)
                painted = Array(repeating: nil, count: 15)
                faces = painted
                backlight.sessionChanged(to: current)
                notify(.session(current, generation))
            }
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

            /// Returns false if the frame or the console changed before the image was complete.
            func paint(_ index: Int, _ image: Data?) throws -> Bool {
                let packets: [[UInt8]]
                if let image {
                    guard let chunks = MK2Codec.packets(key: index, jpeg: image) else { throw USBError.output }
                    packets = chunks
                } else {
                    guard let black = MK2Codec.fill(key: index) else { throw USBError.output }
                    packets = [black]
                }
                for packet in packets {
                    let latest = lock.withLock { pending }
                    guard !latest.stop, latest.frame?.revision == frame.revision, console() == current else {
                        return false
                    }
                    try device.write(packet, feature: image == nil)
                }
                painted[index] = image
                faces[index] = frame.keys[index]?.up
                return true
            }

            // Stays set if painting is interrupted, so the next tick starts over at once.
            unfinished = true
            let targets = (0..<15).map(target)
            var stale = targets.indices.filter { painted[$0] != targets[$0].image }
            if replacing {
                // A changed key gets its final image right away, even if that is a decoration.
                for index in stale where faces[index] != frame.keys[index]?.up {
                    guard try paint(index, targets[index].image) else { return }
                }
                stale.removeAll { painted[$0] == targets[$0].image }
                paintedAt = HIDReport.now
                revision = frame.revision
            }
            func rank(_ index: Int) -> Int {
                targets[index].pressed ? 0 : faces[index] != frame.keys[index]?.up ? 1 : 2
            }
            if let next = stale.min(by: { rank($0) < rank($1) }) {
                guard try paint(next, targets[next].image) else { return }
            }
            paintedFeedback = frame.feedback
            paintedPressed = frame.pressed
            unfinished = stale.count > 1
        }

        while !lock.withLock({ pending.stop }) {
            try autoreleasepool { try tick() }
        }
        // Reached only by a normal stop, never after a USB error.
        updateBacklight(releasing: true)
    }
}
