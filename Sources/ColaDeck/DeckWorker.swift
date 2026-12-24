import Foundation
import DeckCore

struct KeyBitmaps: Equatable, Sendable {
    let up: Data
    let down: Data
}

struct DeckFrame: Sendable {
    let generation: UInt64
    let revision: UInt64
    let keys: [KeyBitmaps?]
    var feedback: [Int: Data] = [:]
}

enum DeckEvent: Sendable {
    case session(ConsoleSession, UInt64)
    case input(UInt64, UInt64, Set<Int>, Set<Int>, physical: Set<Int>, wasClear: Bool, TimeInterval)
    case ended(USBError?)
}

/// USB and its callbacks live on a single CFRunLoop. Only the latest frame crosses
/// the thread boundary. The owner never blocks waiting for the editor to draw.
final class DeckWorker: @unchecked Sendable {
    private struct Request {
        var stop = false
        var suspended = false
        var frame: DeckFrame?
    }

    private let lock = NSLock()
    private var pending = Request()
    private let notify: @Sendable (DeckEvent) -> Void
    private let done = DispatchSemaphore(value: 0)

    init(notify: @escaping @Sendable (DeckEvent) -> Void) { self.notify = notify }
    func present(_ frame: DeckFrame) { lock.withLock { pending.frame = frame } }
    func suspend(_ value: Bool) { lock.withLock { pending.suspended = value } }
    func stop() { lock.withLock { pending.stop = true } }
    func shutdown() {
        stop()
        _ = done.wait(timeout: .now() + 2)
    }

    func start() {
        Thread.detachNewThread { [self] in
            let device = USBTransport()
            let result = run(device, session: ConsoleSession.current) {
                CFRunLoopRunInMode(.defaultMode, 0.04, true)
            }
            done.signal()
            notify(.ended(result))
        }
    }

    // Tests supply a synthetic transport, console and deterministic run loop.
    func run(_ device: DeckTransport, session: () -> ConsoleSession, pump: () -> Void) -> USBError? {
        do { try device.open() }
        catch { return error as? USBError ?? .connection }
        var failure: USBError?
        do {
            try drive(device, session: session, pump: pump)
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

    private func drive(_ device: DeckTransport, session: () -> ConsoleSession, pump: () -> Void) throws {
        var observed: ConsoleSession?
        var generation: UInt64 = 0
        var revision: UInt64?
        var gate = KeyGate()
        var painted = [Data?](repeating: nil, count: 15)
        var paintedFeedback = [Int: Data]()
        var paintedAt: TimeInterval = 0
        var lastProbe: TimeInterval = -1

        func console() -> ConsoleSession {
            lock.withLock { pending.suspended } ? .unknown : session()
        }

        func tick() throws {
            defer { pump() }
            let request = lock.withLock { pending }
            var reports = [(Set<Int>, TimeInterval)]()
            while let report = try device.read() {
                if let keys = MK2Codec.keys(report.bytes) { reports.append((keys, report.time)) }
            }
            let now = ProcessInfo.processInfo.systemUptime
            let frameChanged = observed != .unknown && request.frame?.generation == generation &&
                request.frame?.revision != revision
            let feedbackChanged = observed != .unknown && request.frame?.generation == generation &&
                request.frame?.feedback != paintedFeedback
            guard !reports.isEmpty || feedbackChanged || now - lastProbe >= 0.2 || frameChanged ||
                    (request.suspended && observed != .unknown) || observed == nil else { return }
            lastProbe = now
            let current = console()
            if current != observed {
                observed = current
                generation &+= 1
                gate.transition()
                revision = nil
                try device.write(Self.feature(5), feature: true)
                painted = Array(repeating: nil, count: 15)
                notify(.session(current, generation))
            }

            guard current != .unknown, let frame = request.frame, frame.generation == generation,
                  frame.keys.count == 15 else {
                for (keys, _) in reports { _ = gate.accept(keys, visible: []) }
                gate.transition()
                return
            }
            let visible = Set(frame.keys.indices.filter { frame.keys[$0] != nil })
            let replacing = revision != frame.revision
            if replacing {
                // Reports queued before the new layout was painted belong to the old page.
                for (keys, _) in reports { _ = gate.accept(keys, visible: []) }
                reports.removeAll()
                gate.transition()
            }
            for (keys, time) in reports {
                // An old report delivered after the paint still belongs to the previous layout.
                guard time > paintedAt, time <= HIDReport.now else {
                    _ = gate.accept(keys, visible: [])
                    gate.transition()
                    continue
                }
                let wasClear = gate.held.isEmpty
                let down = gate.accept(keys, visible: visible)
                notify(.input(generation, frame.revision, down, gate.highlighted.intersection(visible), physical: keys, wasClear: wasClear, time))
            }

            for index in 0..<15 {
                let key = frame.keys[index]
                // A real press takes precedence. Decorations never enter the input mask.
                let decorated = current == .locked && key == nil ? nil : frame.feedback[index]
                let image = gate.highlighted.contains(index) && key != nil ? key?.down : (decorated ?? key?.up)
                guard painted[index] != image else { continue }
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
                    guard !latest.stop else { return }
                    guard latest.frame?.revision == frame.revision, console() == current else {
                        lastProbe = -1
                        return
                    }
                    try device.write(packet, feature: image == nil)
                }
                painted[index] = image
            }
            paintedFeedback = frame.feedback
            if replacing {
                paintedAt = HIDReport.now
                revision = frame.revision
            }
        }

        while !lock.withLock({ pending.stop }) {
            try autoreleasepool { try tick() }
        }
    }
}
