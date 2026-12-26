import DeckCore
import Foundation
import XCTest
@testable import ColaDeck

private struct Write: Equatable {
    let bytes: [UInt8]
    let feature: Bool

    static func command(_ command: UInt8, _ value: UInt8 = 0) -> Write {
        Write(bytes: [3, command, value] + [UInt8](repeating: 0, count: 29), feature: true)
    }
    static let wipe = command(5)
    static let reset = command(2)
    static func backlight(_ percent: UInt8) -> Write { command(8, percent) }
}

/// Events and `ready` calls in the order the worker made them.
private final class Log: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = [String]()

    var entries: [String] { lock.withLock { stored } }
    func interrupted() { add("interrupted") }
    func ready(_ value: Bool) { add("ready \(value)") }
    func event(_ event: DeckEvent) {
        switch event {
        case .holding: add("holding")
        case .session(let session, let generation): add("\(session) \(generation)")
        case .input(_, _, let down, _, _, _, _): add("input \(down.sorted())")
        case .physical: add("physical")
        case .brightnessFailed: add("brightness")
        case .ended: add("ended")
        }
    }
    private func add(_ entry: String) { lock.withLock { stored.append(entry) } }
}

private final class FakeDevice: DeckTransport {
    var console = ConsoleSession.unlocked
    var identity: DeckIdentity?
    var removed = false
    /// The identity reported after a matching open. Nil means the expected one.
    var found: DeckIdentity??
    var onOpen: () throws -> Void = {}
    var onClose: () -> Void = {}
    var readError: Error?
    var writeError: (Write) -> Error? = { _ in nil }
    /// Gets the number of writes so far.
    var afterWrite: (Int) -> Void = { _ in }
    private var reports = [HIDReport]()
    private(set) var writes = [Write]()
    private(set) var opens = [String]()
    private(set) var closeCount = 0

    func press(_ keys: Set<Int>, at time: TimeInterval = HIDReport.now) {
        let bytes: [UInt8] = [1, 0, 15, 0] + (0..<15).map { keys.contains($0) ? 1 : 0 }
        reports.append(HIDReport(bytes: bytes, time: time))
    }
    func open() throws {
        opens.append("any")
        try onOpen()
    }
    func open(matching expected: DeckIdentity) throws {
        opens.append("matching")
        try onOpen()
        if let found { identity = found } else { identity = expected }
    }
    func read() throws -> HIDReport? {
        if let readError { throw readError }
        return reports.isEmpty ? nil : reports.removeFirst()
    }
    func write(_ bytes: [UInt8], feature: Bool) throws {
        let write = Write(bytes: bytes, feature: feature)
        writes.append(write)
        if let error = writeError(write) { throw error }
        afterWrite(writes.count)
    }
    func close() -> Bool {
        closeCount += 1
        onClose()
        return true
    }
}

// AC-050: a recovery opens only the same device, and nothing is input before a fresh release.
final class RecoveryWorkerTests: XCTestCase {
    private func identity(_ serial: String = "TEST00000001") throws -> DeckIdentity {
        try XCTUnwrap(DeckIdentity(serial))
    }
    private func image(_ byte: UInt8) -> Data {
        Data([0xFF, 0xD8]) + Data(repeating: byte, count: 2_996) + Data([0xFF, 0xD9])
    }
    private func frame(_ generation: UInt64, _ revision: UInt64, key: Int = 0, byte: UInt8 = 1) -> DeckFrame {
        var keys = [KeyBitmaps?](repeating: nil, count: 15)
        keys[key] = KeyBitmaps(up: image(byte), down: image(byte + 100))
        return DeckFrame(generation: generation, revision: revision, keys: keys)
    }
    private func imageWrites(key: Int = 0, byte: UInt8 = 1) throws -> [Write] {
        try XCTUnwrap(MK2Codec.packets(key: key, jpeg: image(byte))).map { Write(bytes: $0, feature: false) }
    }
    private func recovering(_ log: Log = Log()) throws -> DeckWorker {
        let worker = DeckWorker(recovering: try identity(), ready: log.ready, interrupted: log.interrupted,
                                notify: log.event)
        worker.setBrightness(BrightnessSettings(enabled: true, normal: 50, locked: 10))
        worker.present(frame(1, 1))
        return worker
    }
    /// The pump always stops the worker once `steps` is reached.
    private func run(_ worker: DeckWorker, _ device: FakeDevice, steps: Int = 5,
                     onStep: (Int) -> Void = { _ in }, drain: () -> Bool = { true }) -> USBError? {
        var step = 0
        return worker.run(device, session: { device.console }, drain: drain, pump: {
            step += 1
            if step >= steps { worker.stop() } else { onStep(step) }
        })
    }

    // MARK: Input

    func testOnlyAFreshReleaseOfAllKeysStartsInput() throws {
        let device = FakeDevice(), log = Log()
        let worker = try recovering(log)
        var decorated = frame(1, 1)
        decorated.feedback = [1: image(42)]
        decorated.pressed = [0: PressedOverlay(started: 1, image: image(43))]
        worker.present(decorated)
        // A release while painting is delivered only afterwards.
        device.afterWrite = { [unowned device] in if $0 == 3 { device.press([]) } }
        var gated = [[String]](), gatedWrites = [Write]()
        XCTAssertNil(run(worker, device, steps: 6) { step in
            switch step {
            case 1:
                device.press([0])
                worker.confirm(HoldQuery(generation: 1, revision: 1, key: 0, started: HIDReport.now))
            case 2: device.press([0, 1])
            case 3:
                gated.append(log.entries)
                gatedWrites = device.writes
                worker.present(self.frame(1, 1))
                device.press([])
                device.press([0]) // In the same batch, but after the release.
            case 4: device.press([])
            default: break
            }
        })
        XCTAssertEqual(gated, [["unlocked 1", "ready false"]])
        XCTAssertEqual(gatedWrites, try [Write.wipe, .backlight(50)] + imageWrites())
        XCTAssertEqual(log.entries, ["unlocked 1", "ready false", "ready true", "input [0]", "input []"])
        // From then on it ends like any other connection.
        XCTAssertEqual(device.writes.last, .reset)
        XCTAssertEqual(device.opens, ["matching"])
        XCTAssertEqual(device.closeCount, 1)
        XCTAssertTrue(worker.didConnect)
    }

    func testWithoutAReportTheRecoveryKeepsWaiting() throws {
        let device = FakeDevice(), log = Log()
        XCTAssertNil(run(try recovering(log), device))
        XCTAssertEqual(log.entries, ["unlocked 1", "ready false"])
    }

    func testAChangedFrameNeedsAnotherRelease() throws {
        for revision: UInt64 in [1, 2] {
            let device = FakeDevice(), log = Log()
            let worker = try recovering(log)
            var early = [String]()
            XCTAssertNil(run(worker, device) { step in
                switch step {
                case 1:
                    device.press([])
                    worker.present(self.frame(1, revision, byte: 2))
                case 2:
                    early = log.entries
                    device.press([])
                default: break
                }
            })
            XCTAssertEqual(early, ["unlocked 1", "ready false"], "revision \(revision)")
            XCTAssertEqual(log.entries, early + ["ready true"], "revision \(revision)")
            let images = try imageWrites() + imageWrites(byte: 2)
            XCTAssertEqual(device.writes, [Write.wipe, .backlight(50)] + images + [Write.reset])
        }
    }

    // MARK: Session

    func testLockWhilePaintingShowsOnlyTheLockedScreen() throws {
        let device = FakeDevice(), log = Log()
        let worker = try recovering(log)
        device.afterWrite = { [unowned device] in if $0 == 3 { device.console = .locked } }
        XCTAssertNil(run(worker, device) { step in
            if step == 1 { worker.present(self.frame(2, 2, key: 1, byte: 5)) }
        })
        let first = try XCTUnwrap(imageWrites().first)
        XCTAssertEqual(device.writes, try [Write.wipe, .backlight(50), first, .wipe, .backlight(10)]
            + imageWrites(key: 1, byte: 5) + [Write.reset])
        XCTAssertEqual(log.entries, ["unlocked 1", "locked 2", "ready false"])
    }

    func testLockWhileOpeningUsesTheNewestLockedLevel() throws {
        let device = FakeDevice(), worker = try recovering()
        device.onOpen = { [unowned device] in
            device.console = .locked
            worker.setBrightness(BrightnessSettings(enabled: true, normal: 70, locked: 20))
        }
        XCTAssertNil(run(worker, device))
        XCTAssertEqual(device.writes, try [Write.wipe, .backlight(20)] + imageWrites() + [Write.reset])
    }

    func testLockWhileWaitingNeedsANewScreenAndRelease() throws {
        let device = FakeDevice(), log = Log()
        let worker = try recovering(log)
        XCTAssertNil(run(worker, device) { step in
            switch step {
            case 1:
                device.console = .locked
                device.press([])
            case 2: worker.present(self.frame(2, 2))
            case 3: device.press([])
            default: break
            }
        })
        XCTAssertEqual(log.entries, ["unlocked 1", "ready false", "locked 2", "ready false", "ready true"])
    }

    // MARK: Cut off

    func testStopSleepAndUnknownConsoleEndTheLaunchWithOnlyAResetOnceWiped() throws {
        let changes: [(String, USBError?, (DeckWorker, FakeDevice) -> Void)] = [
            ("stop", nil, { worker, _ in worker.stop() }),
            ("sleep", .interrupted, { worker, _ in worker.suspend(true) }),
            ("short sleep", .interrupted, { worker, _ in worker.suspend(true); worker.suspend(false) }),
            ("unknown", .interrupted, { _, device in device.console = .unknown }),
        ]
        let screen = try [Write.wipe, .backlight(50)] + imageWrites()
        let finished = screen.count
        for (change, expected, apply) in changes {
            // Before and while opening, after the wipe, the backlight and one packet, on the finished screen
            // while waiting for a release, and right after the last packet.
            for (moment, writes) in [0, 0, 1, 2, 3, finished, finished].enumerated() {
                let name = "\(change) at \(moment)"
                let device = FakeDevice(), log = Log()
                let worker = try recovering(log)
                switch moment {
                case 0: apply(worker, device)
                case 1: device.onOpen = { [unowned device] in apply(worker, device) }
                case 5: break
                default: device.afterWrite = { [unowned device] in if $0 == writes { apply(worker, device) } }
                }
                XCTAssertEqual(run(worker, device) { step in
                    if step == 1, moment == 5 {
                        device.press([])
                        apply(worker, device)
                    }
                }, expected, name)
                let cleanup = moment > 1 ? [Write.reset] : []
                XCTAssertEqual(device.writes, Array(screen.prefix(writes)) + cleanup, name)
                XCTAssertEqual(log.entries.filter { $0 == "interrupted" }.count,
                               moment > 1 && expected != nil ? 1 : 0, name)
                XCTAssertEqual(device.opens.count, moment == 0 ? 0 : 1, name)
                XCTAssertEqual(device.closeCount, device.opens.count, name)
                XCTAssertEqual(worker.didConnect, moment > 1, name)
                XCTAssertFalse(worker.acceptingInput, name)
                XCTAssertFalse(worker.removed, name)
                XCTAssertFalse(log.entries.contains("ready true"), name)
            }
        }
    }

    // MARK: Failure

    func testAFailedResetIsTriedOnceAndInterruptsOnce() throws {
        let cases: [(String, USBError, (DeckWorker, FakeDevice) -> Void)] = [
            ("stop", .output, { worker, _ in worker.stop() }),
            ("sleep", .output, { worker, _ in worker.suspend(true) }),
            ("unplugged", .disconnected, { _, device in device.readError = USBError.disconnected }),
        ]
        let screen = try [Write.wipe, .backlight(50)] + imageWrites()
        for (name, expected, apply) in cases {
            let device = FakeDevice(), log = Log()
            let worker = try recovering(log)
            var beforeReset = [String]()
            device.writeError = { write in
                guard write == .reset else { return nil }
                beforeReset = log.entries
                return USBError.occupied
            }
            XCTAssertEqual(run(worker, device) { step in
                if step == 1 { apply(worker, device) }
            }, expected, name)
            XCTAssertEqual(device.writes, screen + [Write.reset], name)
            // An error interrupts before the reset, a plain stop only because the reset failed.
            XCTAssertEqual(beforeReset.contains("interrupted"), name != "stop", name)
            XCTAssertEqual(log.entries, ["unlocked 1", "ready false", "interrupted"], name)
            XCTAssertEqual(device.closeCount, 1, name)
            XCTAssertFalse(worker.acceptingInput, name)
        }
    }

    func testAFailedFirstWipeIsStillReset() throws {
        let device = FakeDevice(), log = Log()
        let worker = try recovering(log)
        device.writeError = { $0 == .wipe ? USBError.output : nil }
        XCTAssertEqual(run(worker, device), .output)
        XCTAssertEqual(device.writes, [Write.wipe, .reset])
        XCTAssertEqual(log.entries, ["interrupted"])
        XCTAssertEqual(device.closeCount, 1)
    }

    func testRemovalWhilePaintingIsKnownBeforeClosing() throws {
        let device = FakeDevice(), worker = try recovering()
        device.writeError = { $0.feature ? nil : USBError.output }
        var drains = 0
        var closing = [Bool]()
        device.onClose = { closing = [worker.removed, worker.acceptingInput] }
        XCTAssertEqual(run(worker, device, drain: {
            drains += 1
            device.removed = drains == 3 // The run loop delivers the removal a little later.
            return true
        }), .output)
        XCTAssertEqual(closing, [true, false])
        XCTAssertEqual(drains, 3)
        XCTAssertEqual(device.writes, try [Write.wipe, .backlight(50), XCTUnwrap(imageWrites().first), .reset])
        XCTAssertEqual(device.closeCount, 1)
    }

    func testOpenErrorsAreReturnedWithoutAWrite() throws {
        for error in [USBError.missing, .multiple, .unidentified, .replacement, .occupied] {
            let device = FakeDevice(), log = Log()
            let worker = try recovering(log)
            device.onOpen = { throw error }
            XCTAssertEqual(run(worker, device), error)
            XCTAssertTrue(device.writes.isEmpty)
            XCTAssertTrue(log.entries.isEmpty)
            XCTAssertFalse(worker.didConnect)
            XCTAssertFalse(worker.acceptingInput)
        }
    }

    func testADeviceThatCannotBeConfirmedIsClosedUntouched() throws {
        let other = try identity("TEST00000002")
        let cases: [(DeckIdentity?, USBError)] = [(other, .replacement), (nil, .unidentified)]
        for (found, expected) in cases {
            let device = FakeDevice(), worker = try recovering()
            device.found = .some(found)
            XCTAssertEqual(run(worker, device), expected)
            XCTAssertTrue(device.writes.isEmpty)
            XCTAssertEqual(device.closeCount, 1)
            XCTAssertFalse(worker.didConnect)
            XCTAssertEqual(worker.identity, try identity())
        }
    }

    // MARK: Ordinary connection

    func testAnOrdinaryConnectionAcceptsInputAtOnceAndReportsRemoval() throws {
        for known in [false, true] {
            let device = FakeDevice(), log = Log()
            let worker = DeckWorker(interrupted: log.interrupted, notify: log.event)
            device.onClose = { XCTAssertEqual(log.entries.last, "interrupted") }
            device.identity = known ? try identity() : nil
            worker.present(frame(1, 1))
            var accepting = [Bool]()
            XCTAssertNil(worker.identity)
            XCTAssertEqual(run(worker, device) { step in
                accepting.append(worker.acceptingInput)
                if step == 1 { return device.press([0]) }
                device.press([])
                device.removed = true
                device.readError = USBError.disconnected
            }, .disconnected)
            XCTAssertEqual(accepting, [true, true])
            XCTAssertEqual(log.entries, ["unlocked 1", "input [0]", "interrupted"])
            XCTAssertEqual(device.opens, ["any"])
            XCTAssertEqual(device.writes.last, .reset)
            XCTAssertEqual(worker.identity, device.identity)
            XCTAssertTrue(worker.didConnect)
            XCTAssertTrue(worker.removed)
            XCTAssertFalse(worker.acceptingInput)
        }
    }
}
