import DeckCore
import Foundation
import XCTest
@testable import ColaDeck

private struct Write: Equatable {
    let bytes: [UInt8]
    let feature: Bool
}

private struct Input: Equatable {
    let generation: UInt64
    let revision: UInt64
    let down: Set<Int>
    let highlighted: Set<Int>
}

private struct UnknownError: Error {}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events = [DeckEvent]()

    func append(_ event: DeckEvent) { lock.withLock { events.append(event) } }
    var times: [TimeInterval] {
        lock.withLock { events }.compactMap {
            guard case let .input(_, _, _, _, _, _, time) = $0 else { return nil }
            return time
        }
    }
    var inputs: [Input] {
        lock.withLock { events }.compactMap {
            guard case let .input(generation, revision, down, highlighted, _, _, _) = $0 else { return nil }
            return Input(generation: generation, revision: revision, down: down, highlighted: highlighted)
        }
    }
    /// Inputs as "keys" and confirmations as "holding", in delivery order.
    var order: [String] {
        lock.withLock { events }.compactMap { event -> String? in
            switch event {
            case let .input(_, _, _, _, physical, _, _): return "\(physical.sorted())"
            case let .holding(hold): return "holding \(hold.key)"
            case .session, .physical, .brightnessFailed, .ended: return nil
            }
        }
    }
    var brightnessFailures: [Bool] {
        lock.withLock { events }.compactMap {
            guard case let .brightnessFailed(failed) = $0 else { return nil }
            return failed
        }
    }
    /// Reports that were not input.
    var ignored: [Set<Int>] {
        lock.withLock { events }.compactMap {
            guard case let .physical(keys, _) = $0 else { return nil }
            return keys
        }
    }
    var generations: [UInt64] {
        lock.withLock { events }.compactMap {
            guard case let .session(_, generation) = $0 else { return nil }
            return generation
        }
    }
}

private final class FakeTransport: DeckTransport {
    var console = ConsoleSession.unlocked
    var openError: Error?
    var readError: Error?
    var onRead: () -> Void = {}
    var writeError: ([UInt8]) -> Error? = { _ in nil }
    var afterWrite: (Write) -> Void = { _ in }
    var closeResult = true
    private var reports = [HIDReport]()
    private(set) var writes = [Write]()
    private(set) var closeCount = 0

    func press(_ keys: Set<Int>, at time: TimeInterval = HIDReport.now) {
        let bytes: [UInt8] = [1, 0, 15, 0] + (0..<15).map { keys.contains($0) ? 1 : 0 }
        reports.append(HIDReport(bytes: bytes, time: time))
    }
    func open() throws { if let openError { throw openError } }
    func read() throws -> HIDReport? {
        onRead()
        if let readError { throw readError }
        return reports.isEmpty ? nil : reports.removeFirst()
    }
    func write(_ bytes: [UInt8], feature: Bool) throws {
        let write = Write(bytes: bytes, feature: feature)
        writes.append(write)
        if let error = writeError(bytes) { throw error }
        afterWrite(write)
    }
    func close() -> Bool { closeCount += 1; return closeResult }
}

final class DeckWorkerTests: XCTestCase {
    private let wipe = Write(bytes: [3, 5] + [UInt8](repeating: 0, count: 30), feature: true)
    private let reset = Write(bytes: [3, 2] + [UInt8](repeating: 0, count: 30), feature: true)

    private func image(_ byte: UInt8) -> Data {
        Data([0xFF, 0xD8]) + Data(repeating: byte, count: 2_996) + Data([0xFF, 0xD9])
    }
    private func frame(_ generation: UInt64, _ revision: UInt64, key: Int = 0, byte: UInt8 = 1) -> DeckFrame {
        var keys = [KeyBitmaps?](repeating: nil, count: 15)
        keys[key] = KeyBitmaps(up: image(byte), down: image(byte + 100))
        return DeckFrame(generation: generation, revision: revision, keys: keys)
    }
    private func imageWrites(key: Int, byte: UInt8) throws -> [Write] {
        try XCTUnwrap(MK2Codec.packets(key: key, jpeg: image(byte))).map { Write(bytes: $0, feature: false) }
    }

    /// The pump always stops the worker once `steps` is reached.
    private func run(_ worker: DeckWorker, _ device: FakeTransport, steps: Int = 3,
                     onStep: (Int) -> Void = { _ in }) -> USBError? {
        var step = 0
        return worker.run(device, session: { device.console }) {
            step += 1
            if step >= steps { worker.stop() } else { onStep(step) }
        }
    }

    // AC-001: an occupied device is never written to, and errors are returned.
    func testOccupiedDeviceIsNeverWritten() {
        let device = FakeTransport(), log = EventLog()
        device.openError = USBError.occupied
        let worker = DeckWorker(notify: log.append)
        worker.present(frame(1, 1))
        XCTAssertEqual(run(worker, device), .occupied)
        XCTAssertTrue(device.writes.isEmpty)
        XCTAssertEqual(device.closeCount, 0)
        XCTAssertTrue(log.generations.isEmpty)
    }

    func testStopBeforeTheThreadRunsOpensNothing() {
        let device = FakeTransport(), log = EventLog()
        device.openError = USBError.occupied // Would be returned by any attempt to open.
        let worker = DeckWorker(notify: log.append)
        worker.present(frame(1, 1))
        worker.stop()
        XCTAssertNil(run(worker, device))
        XCTAssertTrue(device.writes.isEmpty && log.generations.isEmpty)
        XCTAssertEqual(device.closeCount, 0)
        XCTAssertFalse(worker.didConnect)
    }

    func testErrorsAreReturnedAndDeviceIsReleased() {
        let resetBytes = reset.bytes, wipeBytes = wipe.bytes
        let cases: [(USBError?, (FakeTransport) -> Void)] = [
            (nil, { _ in }),
            (.disconnected, { $0.readError = USBError.disconnected }),
            (.output, { $0.writeError = { $0 == wipeBytes ? UnknownError() : nil } }),
            (.output, { $0.writeError = { $0 == resetBytes ? UnknownError() : nil } }),
            (.close, { $0.closeResult = false }),
        ]
        for (index, (expected, configure)) in cases.enumerated() {
            let device = FakeTransport()
            configure(device)
            XCTAssertEqual(run(DeckWorker(notify: { _ in }), device), expected, "case \(index)")
            XCTAssertEqual(device.writes.last, reset, "case \(index)")
            XCTAssertEqual(device.closeCount, 1, "case \(index)")
        }
    }

    // AC-002: only current content is displayed.
    func testProfileChangeWipesRemovedKey() throws {
        let device = FakeTransport(), worker = DeckWorker(notify: { _ in })
        worker.present(frame(1, 1, key: 0, byte: 1))
        let next = frame(1, 2, key: 1, byte: 2)
        XCTAssertNil(run(worker, device) { if $0 == 1 { worker.present(next) } })
        let black = Write(bytes: try XCTUnwrap(MK2Codec.fill(key: 0)), feature: true)
        let expected = try [wipe] + imageWrites(key: 0, byte: 1) + [black]
            + imageWrites(key: 1, byte: 2) + [reset]
        XCTAssertEqual(device.writes, expected)
    }

    func testObsoleteFrameIsRejectedAfterConsoleChange() throws {
        let device = FakeTransport(), log = EventLog()
        let worker = DeckWorker(notify: log.append)
        worker.present(frame(1, 1))
        XCTAssertNil(run(worker, device) { step in
            guard step == 1 else { return }
            device.console = .locked
            device.press([0]) // A report forces an immediate console probe.
        })
        XCTAssertEqual(device.writes, try [wipe] + imageWrites(key: 0, byte: 1) + [wipe, reset])
        XCTAssertEqual(log.generations, [1, 2])
        XCTAssertTrue(log.inputs.isEmpty)
    }

    func testLockMidImageInterruptsRemainingPackets() throws {
        let packets = try imageWrites(key: 0, byte: 1)
        XCTAssertGreaterThan(packets.count, 1)
        let device = FakeTransport(), worker = DeckWorker(notify: { _ in })
        device.afterWrite = { [unowned device] in if !$0.feature { device.console = .locked } }
        worker.present(frame(1, 1))
        XCTAssertNil(run(worker, device))
        XCTAssertEqual(device.writes, [wipe, packets[0], wipe, reset])
    }

    // AC-003: a held key needs a release before it can trigger on a new display.
    func testHeldKeyDoesNotRetriggerAcrossDisplayBoundary() {
        for locks in [false, true] {
            let device = FakeTransport(), log = EventLog()
            let worker = DeckWorker(notify: log.append)
            let generation: UInt64 = locks ? 2 : 1
            let next = frame(generation, 2, byte: 2)
            worker.present(frame(1, 1))
            XCTAssertNil(run(worker, device, steps: 6) { step in
                if step == 2 {
                    if locks { device.console = .locked }
                    worker.present(next)
                }
                device.press(step == 4 ? [] : [0]) // Held, released, pressed again.
            })
            XCTAssertEqual(log.inputs, [
                Input(generation: 1, revision: 1, down: [0], highlighted: [0]),
                Input(generation: generation, revision: 2, down: [], highlighted: []),
                Input(generation: generation, revision: 2, down: [], highlighted: []),
                Input(generation: generation, revision: 2, down: [0], highlighted: [0]),
            ], "locks: \(locks)")
        }
    }

    func testPreviouslyQueuedPressIsNotAnActionOnANewPage() {
        let device = FakeTransport(), log = EventLog()
        let worker = DeckWorker(notify: log.append)
        worker.present(frame(1, 1))
        device.press([0])
        XCTAssertNil(run(worker, device, steps: 5) { step in
            switch step {
            case 1: device.press([])
            case 2:
                device.press([0])
                worker.present(self.frame(1, 2))
            case 3: device.press([])
            default: device.press([0])
            }
        })
        XCTAssertEqual(log.inputs.filter { !$0.down.isEmpty }, [
            Input(generation: 1, revision: 2, down: [0], highlighted: [0])
        ])
    }
}

// Feedback changes pixels without changing the input layout.
extension DeckWorkerTests {
    func testFeedbackPaintsAndClearsWithoutInputOrRevisionChange() throws {
        let device = FakeTransport(), log = EventLog()
        let worker = DeckWorker(notify: log.append)
        let base = frame(1, 1)
        var overlay = base
        overlay.feedback = [1: image(42)]
        worker.present(base)
        XCTAssertNil(run(worker, device, steps: 4) { step in
            worker.present(step == 3 ? base : overlay)
        })
        let black = Write(bytes: try XCTUnwrap(MK2Codec.fill(key: 1)), feature: true)
        let expected = try [wipe] + imageWrites(key: 0, byte: 1)
            + imageWrites(key: 1, byte: 42) + [black, reset]
        XCTAssertEqual(device.writes, expected)
        XCTAssertTrue(log.inputs.isEmpty)
    }

    func testFeedbackDoesNotTurnAnEmptySlotIntoAnInput() {
        let device = FakeTransport(), log = EventLog()
        let worker = DeckWorker(notify: log.append)
        var overlay = frame(1, 1)
        overlay.feedback = [0: image(41), 1: image(42)]
        worker.present(overlay)
        XCTAssertNil(run(worker, device, steps: 5) { step in
            switch step {
            case 1: device.press([1])
            case 3: device.press([0])
            default: device.press([])
            }
        })
        let empty = Input(generation: 1, revision: 1, down: [], highlighted: [])
        let active = Input(generation: 1, revision: 1, down: [0], highlighted: [0])
        XCTAssertEqual(log.inputs, [empty, empty, active, empty])
    }

    func testFeedbackPreservesHeldKeyReleaseAndRestoresLatestImage() throws {
        let device = FakeTransport(), log = EventLog()
        let worker = DeckWorker(notify: log.append)
        let initial = frame(1, 1)
        let latest = frame(1, 1, byte: 2)
        var overlay = initial
        overlay.feedback = [0: image(42)]
        var updated = latest
        updated.feedback = overlay.feedback
        worker.present(initial)
        XCTAssertNil(run(worker, device, steps: 6) { step in
            switch step {
            case 1: device.press([0])
            case 2: worker.present(overlay)
            case 3: worker.present(updated)
            case 4: device.press([])
            case 5: worker.present(latest)
            default: break
            }
        })
        XCTAssertEqual(log.inputs, [
            Input(generation: 1, revision: 1, down: [0], highlighted: [0]),
            Input(generation: 1, revision: 1, down: [], highlighted: []),
        ])
        var expected = [wipe]
        for byte: UInt8 in [1, 101, 42, 2] {
            expected += try imageWrites(key: 0, byte: byte)
        }
        XCTAssertEqual(device.writes, expected + [reset])
    }
}

// The pressed key itself carries feedback, tied to one physical press.
extension DeckWorkerTests {
    func testOnlyTheOverlayOfTheSamePressReplacesAHeldKey() throws {
        let device = FakeTransport(), log = EventLog()
        let worker = DeckWorker(notify: log.append)
        let base = frame(1, 1)
        var started: TimeInterval = 0
        worker.present(base)
        XCTAssertNil(run(worker, device, steps: 7) { step in
            var overlay = base
            switch step {
            case 1:
                started = HIDReport.now
                device.press([0], at: started)
            case 2: // Left over from an earlier press of the same key.
                overlay.pressed = [0: PressedOverlay(started: started - 1, image: self.image(42))]
                worker.present(overlay)
            case 3:
                overlay.pressed = [0: PressedOverlay(started: started, image: self.image(43))]
                overlay.feedback = [0: self.image(44)]
                worker.present(overlay)
            case 4: device.press([])
            case 5: worker.present(base)
            default: break
            }
        })
        var expected = [wipe]
        for byte: UInt8 in [1, 101, 43, 1] { expected += try imageWrites(key: 0, byte: byte) }
        XCTAssertEqual(device.writes, expected + [reset])
        XCTAssertEqual(log.inputs.map(\.down), [[0], []])
    }

    func testQuickTapStaysPressedUntilAFrameKnowsAboutIt() throws {
        let device = FakeTransport(), worker = DeckWorker(notify: { _ in })
        var base = frame(1, 1)
        base.seen = 0
        var started: TimeInterval = 0
        worker.present(base)
        XCTAssertNil(run(worker, device, steps: 5) { step in
            var next = base
            next.seen = started
            switch step {
            case 1: // Both reports arrive before anything can be painted.
                started = HIDReport.now
                device.press([0], at: started)
                device.press([])
            case 2:
                next.pressed = [0: PressedOverlay(started: started, image: self.image(43))]
                worker.present(next)
            case 3: worker.present(next)
            default: break
            }
        })
        var expected = [wipe]
        for byte: UInt8 in [1, 101, 43, 1] { expected += try imageWrites(key: 0, byte: byte) }
        XCTAssertEqual(device.writes, expected + [reset])
    }

    func testLockedHiddenKeyStaysBlackUnderAnyOverlay() throws {
        let device = FakeTransport(), log = EventLog()
        device.console = .locked
        let worker = DeckWorker(notify: log.append)
        var overlay = frame(1, 1)
        overlay.feedback = [1: image(42)]
        overlay.pressed = [1: PressedOverlay(started: 1, image: image(43))]
        worker.present(overlay)
        XCTAssertNil(run(worker, device) { step in if step == 1 { device.press([1]) } })
        XCTAssertEqual(device.writes, try [wipe] + imageWrites(key: 0, byte: 1) + [reset])
        XCTAssertTrue(log.inputs.allSatisfy(\.down.isEmpty))
    }

    func testReleaseDuringATransitionIsReportedWithoutBecomingInput() {
        for locks in [false, true] {
            let device = FakeTransport(), log = EventLog()
            let worker = DeckWorker(notify: log.append)
            worker.present(frame(1, 1))
            XCTAssertNil(run(worker, device, steps: 5) { step in
                if step == 1 { device.press([0]) }
                if step == 2 {
                    if locks { device.console = .locked } else { worker.present(self.frame(1, 2, byte: 2)) }
                    device.press([])
                }
            })
            XCTAssertEqual(log.inputs.map(\.down), [[0]], "locks: \(locks)")
            XCTAssertEqual(log.ignored, [[]], "locks: \(locks)")
        }
    }

    func testOverlaySurvivesANewRevisionWhileHeld() throws {
        let device = FakeTransport(), log = EventLog()
        let worker = DeckWorker(notify: log.append)
        worker.present(frame(1, 1))
        XCTAssertNil(run(worker, device, steps: 5) { step in
            if step == 1 { device.press([0]) }
            if step == 2 {
                var next = self.frame(1, 2, byte: 2)
                next.pressed = [0: PressedOverlay(started: 1, image: self.image(43))]
                worker.present(next)
            }
            if step == 3 { worker.present(self.frame(1, 2, byte: 2)) }
        })
        var expected = [wipe]
        for byte: UInt8 in [1, 101, 43, 2] { expected += try imageWrites(key: 0, byte: byte) }
        XCTAssertEqual(device.writes, expected + [reset])
        XCTAssertEqual(log.inputs.map(\.down), [[0]])
    }
}

// A held key may act only after every waiting report has been read.
extension DeckWorkerTests {
    /// Presses key 0, asks about it after `change`, and gives the worker two more ticks.
    private func holdOrder(drain: @escaping (FakeTransport) -> Bool = { _ in true },
                           change: (DeckWorker, FakeTransport, inout HoldQuery) -> Void = { _, _, _ in })
        -> (order: [String], drains: Int) {
        let device = FakeTransport(), log = EventLog()
        let worker = DeckWorker(notify: log.append)
        worker.present(frame(1, 1))
        var query = HoldQuery(generation: 1, revision: 1, key: 0, started: 0)
        var step = 0, drains = 0
        XCTAssertNil(worker.run(device, session: { device.console }, drain: {
            drains += 1
            return drain(device)
        }, pump: {
            step += 1
            switch step {
            case 1:
                query.started = HIDReport.now
                device.press([0], at: query.started)
            case 2:
                change(worker, device, &query)
                worker.confirm(query)
            case 3: break
            default: worker.stop()
            }
        }))
        return (log.order, drains)
    }

    func testHoldIsConfirmedOnceWithoutAnotherReport() {
        let result = holdOrder()
        XCTAssertEqual(result.order, ["[0]", "holding 0"])
        XCTAssertEqual(result.drains, 1)
    }

    func testReleaseStillInTheRunLoopIsDeliveredInsteadOfAConfirmation() {
        let result = holdOrder(drain: { $0.press([]); return true })
        XCTAssertEqual(result.order, ["[0]", "[]"])
        // More reports may be waiting, so nothing is confirmed.
        XCTAssertEqual(holdOrder(drain: { _ in false }).order, ["[0]"])
    }

    func testHoldIsNotConfirmedForAnythingButTheSamePress() {
        let next = frame(1, 2, byte: 2)
        typealias Change = (DeckWorker, FakeTransport, inout HoldQuery) -> Void
        let queryCases: [(String, Change)] = [
            ("key", { _, _, query in query.key = 1 }),
            ("press", { _, _, query in query.started -= 0.001 }),
            ("generation", { _, _, query in query.generation = 2 }),
            ("revision", { _, _, query in query.revision = 2 }),
        ]
        let deviceCases: [(String, Change)] = [
            ("released", { _, device, _ in device.press([]) }),
            ("pressed again", { _, device, _ in device.press([]); device.press([0]) }),
            ("chord", { _, device, _ in device.press([0, 1]) }),
            ("after chord", { _, device, _ in device.press([0, 5]); device.press([0]) }),
            ("locked", { _, device, _ in device.console = .locked }),
        ]
        let workerCases: [(String, Change)] = [
            ("suspended", { worker, _, _ in worker.suspend(true) }),
            ("stopped", { worker, _, _ in worker.stop() }),
            ("new layout", { worker, _, _ in worker.present(next) }),
            ("asked for new layout", { worker, _, query in worker.present(next); query.revision = 2 }),
        ]
        for (name, change) in queryCases + deviceCases + workerCases {
            let order = holdOrder(change: change).order
            XCTAssertEqual(order.first, "[0]", name)
            XCTAssertFalse(order.contains { $0.hasPrefix("holding") }, name)
        }
    }
}

// AC-024: decorations never hold up input, but a new layout still does.
extension DeckWorkerTests {
    /// Keys 0 and 14 with faces that depend on `byte`, and decorations on the empty slots 1 to 8.
    private func decorated(_ revision: UInt64, byte: UInt8 = 1, feedback: Bool = true) -> DeckFrame {
        var keys = [KeyBitmaps?](repeating: nil, count: 15)
        keys[0] = KeyBitmaps(up: image(byte), down: image(byte + 100))
        keys[14] = KeyBitmaps(up: image(byte + 10), down: image(byte + 110))
        var frame = DeckFrame(generation: 1, revision: revision, keys: keys)
        if feedback { for key in 1...8 { frame.feedback[key] = image(UInt8(40 + key)) } }
        return frame
    }

    /// The slot of each completed image, in order.
    private func slots(_ device: FakeTransport) -> [Int] {
        device.writes.filter { !$0.feature && $0.bytes[3] == 1 }.map { Int($0.bytes[2]) }
    }

    /// `onImage` gets the number of completed images. The keys it returns are reported at that moment,
    /// but only `poll` delivers them, like a report waiting in the run loop.
    private func paint(_ worker: DeckWorker, _ device: FakeTransport,
                       onImage: @escaping (Int) -> Set<Int>?, onPump: (Int) -> Void) {
        var waiting = [(keys: Set<Int>, time: TimeInterval)]()
        var images = 0, step = 0
        device.afterWrite = { write in
            guard !write.feature, write.bytes[3] == 1 else { return }
            images += 1
            if let keys = onImage(images) { waiting.append((keys, HIDReport.now)) }
        }
        XCTAssertNil(worker.run(device, session: { device.console }, poll: {
            for report in waiting { device.press(report.keys, at: report.time) }
            waiting.removeAll()
        }, pump: {
            step += 1
            if step >= 4 { worker.stop() } else { onPump(step) }
        }))
        XCTAssertTrue(waiting.isEmpty)
    }

    func testPressDuringDecorationsOfANewRevisionIsInput() {
        let device = FakeTransport(), log = EventLog()
        let worker = DeckWorker(notify: log.append)
        worker.present(decorated(1, feedback: false))
        var beforeWaiting = [Int]()
        paint(worker, device, onImage: { $0 == 5 ? [14] : nil }, onPump: { step in
            if step == 1 { worker.present(self.decorated(2, byte: 2)) }
            if step == 2 { beforeWaiting = self.slots(device) }
        })
        // Changed faces, one decoration, the new press, then the rest without a single wait.
        XCTAssertEqual(beforeWaiting, [0, 14, 0, 14, 1, 14, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(slots(device), beforeWaiting)
        XCTAssertEqual(log.inputs, [Input(generation: 1, revision: 2, down: [14], highlighted: [14])])
        XCTAssertTrue(log.ignored.isEmpty)
        // No brightness or other feature report.
        XCTAssertEqual(device.writes.filter(\.feature), [wipe, reset])
    }

    func testReleaseIsReportedBeforeTheRemainingDecorations() {
        let device = FakeTransport(), log = EventLog()
        let worker = DeckWorker(notify: log.append)
        worker.present(decorated(1, feedback: false))
        var orderAfterRelease = [String]()
        paint(worker, device, onImage: { count in
            if count == 7 { orderAfterRelease = log.order }
            return count == 6 ? [] : nil
        }, onPump: { step in
            if step == 1 { device.press([0]) }
            if step == 2 { worker.present(self.decorated(1)) }
        })
        XCTAssertEqual(orderAfterRelease, ["[0]", "[]"])
        XCTAssertEqual(slots(device), [0, 14, 0, 1, 2, 3, 0, 4, 5, 6, 7, 8])
        XCTAssertTrue(log.ignored.isEmpty)
    }

    func testPressBeforeEveryChangedFaceIsPaintedIsNotInput() {
        let device = FakeTransport(), log = EventLog()
        let worker = DeckWorker(notify: log.append)
        worker.present(decorated(1, feedback: false))
        paint(worker, device, onImage: { $0 == 3 ? [14] : nil }, onPump: { step in
            guard step == 1 else { return }
            var next = self.decorated(2, byte: 2)
            next.feedback[14] = self.image(60) // A decorated key with a new face is still a new face.
            worker.present(next)
        })
        XCTAssertEqual(slots(device), [0, 14, 0, 14, 1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertTrue(log.inputs.isEmpty)
        XCTAssertEqual(log.ignored, [[14]])
    }

    func testClearedFeedbackStopsTheRemainingDecorations() throws {
        let device = FakeTransport(), worker = DeckWorker(notify: { _ in })
        worker.present(decorated(1, feedback: false))
        paint(worker, device, onImage: { count in
            if count == 5 { worker.present(self.decorated(1, feedback: false)) }
            return nil
        }, onPump: { step in
            if step == 1 { worker.present(self.decorated(1)) }
        })
        XCTAssertEqual(slots(device), [0, 14, 1, 2, 3])
        let black = try (1...3).map { Write(bytes: try XCTUnwrap(MK2Codec.fill(key: $0)), feature: true) }
        XCTAssertEqual(device.writes.filter(\.feature), [wipe] + black + [reset])
    }
}

// AC-027: the backlight follows the verified console and never affects anything else.
extension DeckWorkerTests {
    private func settings(_ normal: Int = 50, locked: Int = 10, enabled: Bool = true) -> BrightnessSettings {
        BrightnessSettings(enabled: enabled, normal: normal, locked: locked)
    }
    private func backlight(_ percent: UInt8) -> Write {
        Write(bytes: [3, 8, percent] + [UInt8](repeating: 0, count: 29), feature: true)
    }
    private func levels(_ device: FakeTransport) -> [UInt8] {
        device.writes.filter { $0.feature && $0.bytes[1] == 8 }.map { $0.bytes[2] }
    }
    /// A report forces an immediate console probe.
    private func move(_ device: FakeTransport, to console: ConsoleSession) {
        device.console = console
        device.press([])
    }
    private func managed(_ log: EventLog = EventLog()) -> DeckWorker {
        let worker = DeckWorker(notify: log.append)
        worker.setBrightness(settings())
        worker.present(frame(1, 1))
        return worker
    }

    func testBacklightIsNeverWrittenByDefault() {
        let device = FakeTransport(), log = EventLog()
        let worker = DeckWorker(notify: log.append)
        worker.present(frame(1, 1))
        XCTAssertNil(run(worker, device, steps: 6) { step in
            switch step {
            case 1: self.move(device, to: .locked)
            case 2: self.move(device, to: .unlocked)
            case 3: worker.suspend(true)
            case 4: worker.suspend(false)
            default: worker.setBrightness(self.settings(70, enabled: false))
            }
        })
        XCTAssertEqual(levels(device), [])
        XCTAssertEqual(log.brightnessFailures, [])
    }

    func testInvalidLevelsAreNeverWritten() {
        for invalid in [settings(0), settings(101), settings(locked: 0), settings(-1, locked: 300)] {
            let device = FakeTransport(), worker = DeckWorker(notify: { _ in })
            worker.setBrightness(invalid)
            XCTAssertNil(run(worker, device, steps: 4) { step in
                worker.setBrightness(step == 1 ? self.settings() : invalid)
            })
            XCTAssertEqual(levels(device), [50])
        }
    }

    func testBacklightChangesBetweenTheWipeAndTheNewKeys() throws {
        let device = FakeTransport(), worker = managed()
        XCTAssertNil(run(worker, device) { step in
            if step == 1 { worker.present(self.frame(2, 1, byte: 2)) }
            self.move(device, to: step == 1 ? .locked : .unlocked)
        })
        let expected = try [wipe, backlight(50)] + imageWrites(key: 0, byte: 1)
            + [wipe, backlight(10)] + imageWrites(key: 0, byte: 2) + [wipe, backlight(50), reset]
        XCTAssertEqual(device.writes, expected)
    }

    func testInputAndFeedbackDoNotWriteTheBacklight() {
        let device = FakeTransport(), log = EventLog()
        let worker = managed(log)
        var overlay = frame(1, 1)
        overlay.feedback = [1: image(42)]
        XCTAssertNil(run(worker, device, steps: 7) { step in
            switch step {
            case 1: device.press([0])
            case 2: worker.present(overlay)
            case 3: device.press([])
            case 4: worker.present(self.frame(1, 2, byte: 2))
            default: worker.setBrightness(self.settings()) // Already applied.
            }
        })
        XCTAssertEqual(levels(device), [50])
        XCTAssertEqual(log.inputs.map(\.down), [[0], []])
    }

    func testChangedLevelKeepsAHeldKey() throws {
        let device = FakeTransport(), log = EventLog()
        let worker = managed(log)
        XCTAssertNil(run(worker, device, steps: 5) { step in
            switch step {
            case 1: device.press([0])
            case 2: worker.setBrightness(self.settings(60))
            case 3: device.press([])
            default: break
            }
        })
        let expected = try [wipe, backlight(50)] + imageWrites(key: 0, byte: 1) + imageWrites(key: 0, byte: 101)
            + [backlight(60)] + imageWrites(key: 0, byte: 1) + [reset]
        XCTAssertEqual(device.writes, expected)
        XCTAssertEqual(log.inputs.map(\.down), [[0], []])
        XCTAssertEqual(log.generations, [1])
        XCTAssertEqual(log.ignored, [])
    }

    func testChangedLevelDoesNotLoseAHoldConfirmation() throws {
        var used: FakeTransport?
        let result = holdOrder(change: { worker, device, _ in
            used = device
            worker.setBrightness(self.settings())
        })
        XCTAssertEqual(result.order, ["[0]", "holding 0"])
        XCTAssertEqual(levels(try XCTUnwrap(used)), [50])
    }

    func testFinalCheckUsesTheNewestState() {
        let cases: [(String, [UInt8], (DeckWorker) -> ConsoleSession)] = [
            ("locked", [10], { _ in .locked }),
            ("unknown", [], { _ in .unknown }),
            ("suspended", [], { $0.suspend(true); return .unlocked }),
            ("settings", [70], { $0.setBrightness(self.settings(70)); return .unlocked }),
            ("disabled", [], { $0.setBrightness(self.settings(enabled: false)); return .unlocked }),
            ("stopped", [], { $0.stop(); return .unlocked }),
        ]
        for (name, expected, check) in cases {
            let device = FakeTransport(), worker = managed()
            var calls = 0, steps = 0
            var console = ConsoleSession.unlocked
            // The first call opens the session, the second is the check right before the write.
            XCTAssertNil(worker.run(device, session: {
                calls += 1
                if calls == 2 { console = check(worker) }
                return console
            }, pump: {
                steps += 1
                if steps == 3 { worker.stop() }
            }), name)
            XCTAssertEqual(levels(device), expected, name)
        }
    }

    func testStopRestoresNormalOnlyWhenVerifiedUnlocked() {
        let cases: [(String, [UInt8], (DeckWorker, FakeTransport) -> Void)] = [
            ("unlocked", [50, 70], { _, _ in }),
            ("disabled too", [50, 70], { worker, _ in worker.setBrightness(self.settings(70, enabled: false)) }),
            ("locked", [50], { _, device in device.console = .locked }),
            ("unknown", [50], { _, device in device.console = .unknown }),
            ("suspended", [50], { worker, _ in worker.suspend(true) }),
            ("disconnected", [50], { _, device in device.readError = USBError.disconnected }),
        ]
        for (name, expected, change) in cases {
            let device = FakeTransport(), log = EventLog()
            let worker = managed(log)
            XCTAssertNil(run(worker, device) { _ in
                worker.setBrightness(self.settings(70))
                change(worker, device)
                worker.stop()
            }, name)
            XCTAssertEqual(levels(device), expected, name)
            XCTAssertEqual(device.writes.last, reset, name)
            XCTAssertEqual(log.brightnessFailures, [], name)
        }
    }

    func testStopAfterLockedLevel() {
        for unlocks in [false, true] {
            let device = FakeTransport(), worker = managed()
            XCTAssertNil(run(worker, device) { step in
                if step == 1 { return self.move(device, to: .locked) }
                if unlocks { device.console = .unlocked }
                worker.stop()
            })
            XCTAssertEqual(levels(device), unlocks ? [50, 10, 50] : [50, 10])
        }
    }

    func testStopAfterAQuickWakeRestoresAgain() {
        let device = FakeTransport(), worker = managed()
        XCTAssertNil(run(worker, device) { _ in
            worker.suspend(true)
            worker.suspend(false)
            worker.stop()
        })
        XCTAssertEqual(levels(device), [50, 50])
    }

    func testDisableRestoresNormalOnceAndEndsManagement() {
        let device = FakeTransport(), worker = managed()
        XCTAssertNil(run(worker, device, steps: 5) { step in
            switch step {
            case 1: worker.setBrightness(self.settings(70, enabled: false))
            case 2: self.move(device, to: .locked)
            case 3: self.move(device, to: .unlocked)
            default: break
            }
        })
        XCTAssertEqual(levels(device), [50, 70])
    }

    func testDisableWithoutAnUnlockedConsoleNeverRaisesLater() {
        for state in [ConsoleSession.locked, .unknown] {
            let device = FakeTransport(), worker = managed()
            XCTAssertNil(run(worker, device, steps: 5) { step in
                switch step {
                case 1: self.move(device, to: state)
                case 2: worker.setBrightness(self.settings(70, enabled: false))
                case 3: self.move(device, to: .unlocked)
                default: break
                }
            })
            XCTAssertEqual(levels(device), state == .locked ? [50, 10] : [50])
        }
    }

    func testWakeAppliesTheNewestLevelOnce() {
        let device = FakeTransport(), worker = managed()
        var asleep = [UInt8]()
        XCTAssertNil(run(worker, device, steps: 6) { step in
            switch step {
            case 1: worker.suspend(true)
            case 2: worker.setBrightness(self.settings(70))
            case 3:
                asleep = self.levels(device)
                worker.suspend(false)
            default: break
            }
        })
        XCTAssertEqual(asleep, [50])
        XCTAssertEqual(levels(device), [50, 70])
    }

    func testQuickSleepAndWakeReappliesInTheSameSession() {
        let device = FakeTransport(), log = EventLog()
        let worker = managed(log)
        XCTAssertNil(run(worker, device, steps: 5) { step in
            guard step == 1 else { return }
            worker.suspend(true)
            worker.suspend(false)
        })
        XCTAssertEqual(levels(device), [50, 50])
        XCTAssertEqual(log.generations, [1])
    }

    func testFailureIsReportedOnceAndRecoversOnTheNextTrigger() throws {
        let device = FakeTransport(), log = EventLog()
        let worker = managed(log)
        var failing = true
        device.writeError = { failing && $0[1] == 8 ? UnknownError() : nil }
        var beforeRetry = [UInt8]()
        XCTAssertNil(run(worker, device, steps: 7) { step in
            switch step {
            case 1: device.press([0])
            case 2: device.press([])
            case 4:
                beforeRetry = self.levels(device)
                worker.setBrightness(self.settings(60)) // Fails again, without a second event.
            case 5:
                failing = false
                worker.setBrightness(self.settings(60))
            default: break
            }
        })
        XCTAssertEqual(beforeRetry, [50])
        XCTAssertEqual(levels(device), [50, 60, 60])
        XCTAssertEqual(log.brightnessFailures, [true, false])
        XCTAssertEqual(log.inputs.map(\.down), [[0], []])
        XCTAssertEqual(log.generations, [1])
        var images = [Write]()
        for byte: UInt8 in [1, 101, 1] { images += try imageWrites(key: 0, byte: byte) }
        XCTAssertEqual(device.writes.filter { !$0.feature }, images)
    }

    func testFailedRestoreStillReturnsTheDevice() {
        let device = FakeTransport(), log = EventLog()
        let worker = managed(log)
        var failing = false
        device.writeError = { failing && $0[1] == 8 ? UnknownError() : nil }
        XCTAssertNil(run(worker, device) { _ in
            failing = true
            worker.setBrightness(self.settings(70))
            worker.stop()
        })
        XCTAssertEqual(levels(device), [50, 70])
        XCTAssertEqual(log.brightnessFailures, [true])
        XCTAssertEqual(device.writes.last, reset)
        XCTAssertEqual(device.closeCount, 1)
    }

    func testFailedDisableIsNeverRetried() {
        typealias Action = (DeckWorker, FakeTransport) -> Void
        let cases: [(String, [Action])] = [
            ("stop", []),
            ("quick wake", [{ worker, _ in worker.suspend(true); worker.suspend(false) }]),
            ("sleep and wake", [{ worker, _ in worker.suspend(true) }, { worker, _ in worker.suspend(false) }]),
            ("wake while stopping", [{ worker, _ in
                worker.suspend(true)
                worker.suspend(false)
                worker.stop()
            }]),
            ("lock and unlock", [{ _, device in self.move(device, to: .locked) },
                                 { _, device in self.move(device, to: .unlocked) }]),
            ("settings", [{ worker, _ in worker.setBrightness(self.settings(80, enabled: false)) }]),
        ]
        for (name, actions) in cases {
            let device = FakeTransport(), log = EventLog()
            let worker = managed(log)
            var failing = false
            device.writeError = { failing && $0[1] == 8 ? UnknownError() : nil }
            XCTAssertNil(run(worker, device, steps: actions.count + 3) { step in
                failing = step == 1 // Any later write would succeed.
                if step == 1 { worker.setBrightness(self.settings(70, enabled: false)) }
                if actions.indices.contains(step - 2) { actions[step - 2](worker, device) }
            }, name)
            XCTAssertEqual(levels(device), [50, 70], name)
            XCTAssertEqual(log.brightnessFailures, [true], name)
        }
    }

    func testChangeDuringTheFinalProbeIsRespected() {
        let cases: [(String, [UInt8], (DeckWorker, FakeTransport) -> Void)] = [
            ("unchanged", [50, 70], { _, _ in }),
            ("locked", [50], { _, device in device.console = .locked }),
            ("unknown", [50], { _, device in device.console = .unknown }),
            ("suspended", [50], { worker, _ in worker.suspend(true) }),
            ("settings", [50, 80], { worker, _ in worker.setBrightness(self.settings(80)) }),
            ("disconnected", [50], { _, device in device.readError = USBError.disconnected }),
        ]
        for (name, expected, change) in cases {
            let device = FakeTransport(), log = EventLog()
            let worker = managed(log)
            var probes = 0
            XCTAssertNil(run(worker, device) { _ in
                worker.setBrightness(self.settings(70))
                // The worker stops before its next tick, so the only read left is the final probe.
                device.onRead = { [unowned device] in
                    probes += 1
                    change(worker, device)
                }
                worker.stop()
            }, name)
            XCTAssertEqual(probes, 1, name)
            XCTAssertEqual(levels(device), expected, name)
            XCTAssertEqual(device.writes.last, reset, name)
            XCTAssertEqual(log.brightnessFailures, [], name)
        }
    }

    func testUSBErrorsNeverWriteTheBacklight() {
        let occupied = FakeTransport()
        occupied.openError = USBError.occupied
        XCTAssertEqual(run(managed(), occupied), .occupied)
        XCTAssertTrue(occupied.writes.isEmpty)

        let device = FakeTransport(), log = EventLog()
        let worker = managed(log)
        XCTAssertEqual(run(worker, device) { _ in
            worker.setBrightness(self.settings(70))
            device.readError = USBError.disconnected
        }, .disconnected)
        XCTAssertEqual(levels(device), [50])
        XCTAssertEqual(log.brightnessFailures, [])
    }
}

// AC-003, AC-006: delivery order alone cannot establish a gesture's duration.
extension DeckWorkerTests {
    func testInputDuringRepaintIsSuppressedUntilRelease() {
        let device = FakeTransport(), log = EventLog()
        let worker = DeckWorker(notify: log.append)
        worker.present(frame(1, 1))
        var queued = false
        device.afterWrite = { [unowned device] write in
            if !write.feature && !queued {
                queued = true
                device.press([0])
            }
        }
        XCTAssertNil(run(worker, device, steps: 5) { step in
            if step == 2 { device.press([0]) }
            if step == 3 { device.press([]) }
            if step == 4 { device.press([0]) }
        })
        XCTAssertEqual(log.inputs.filter { !$0.down.isEmpty }.count, 1)
        XCTAssertEqual(log.inputs.last?.down, [0])
    }

    func testBatchPreservesOriginalReportTimes() {
        let device = FakeTransport(), log = EventLog()
        let worker = DeckWorker(notify: log.append)
        worker.present(frame(1, 1))
        var times = [TimeInterval]()
        XCTAssertNil(run(worker, device) { step in
            if step == 1 {
                times.append(HIDReport.now)
                device.press([0], at: times[0])
                Thread.sleep(forTimeInterval: 0.66)
                times.append(HIDReport.now)
                device.press([], at: times[1])
            }
        })
        XCTAssertEqual(log.times, times)
        XCTAssertGreaterThanOrEqual(times[1] - times[0], HAKeys.threshold)
    }
}
