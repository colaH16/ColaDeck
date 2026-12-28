import Foundation
import Testing
@testable import ColaDeck

// AC-041: all external operations are fake, including the clock and the installed app.
@MainActor
struct ElgatoHandoffTests {
    @MainActor private final class Rig {
        var trace = [String]()
        var target: URL? = URL(filePath: "/Test.app")
        var trusted = true
        var clock = ContinuousClock.now
        var unlocked = true
        var busy = false
        var running = false
        var broken = false
        var onPause: () -> Void = {}
        var onVerify: () -> Void = {}
        var failure: String?
        var handoff: ElgatoHandoff {
            ElgatoHandoff(unlocked: { self.unlocked }, release: { self.trace.append("release") },
                readiness: {
                    if let failure = self.failure { return .failed(failure) }
                    return self.busy ? .waiting : .ready
                }, locate: { self.target }, verify: { _ in
                    self.trace.append("verify")
                    self.onVerify()
                    return self.trusted
                }, running: { self.running }, launch: { _ in
                    self.trace.append("launch")
                    if self.broken { throw CocoaError(.fileReadUnknown) }
                }, now: { self.clock }, pause: {
                    self.trace.append("wait")
                    self.clock += .seconds(1)
                    self.onPause()
                })
        }
    }

    @Test func failedCloseNeedsAFreshConnectionAndConfirmedClose() {
        var usb = ElgatoHandoff.USBRelease()
        #expect(usb.readiness(workerActive: false) == .ready)
        usb.ended(.close, didConnect: true)
        #expect(usb.readiness(workerActive: false) == .failed(USBError.close.message))
        usb.ended(.missing, didConnect: false)
        #expect(usb.readiness(workerActive: false) == .failed(USBError.close.message))
        #expect(usb.readiness(workerActive: true) == .waiting)
        usb.ended(nil, didConnect: true)
        #expect(usb.readiness(workerActive: false) == .ready)
    }

    @Test func freeAndConnected() async {
        let free = Rig()
        #expect(await free.handoff.perform() == .opened)
        #expect(free.trace == ["verify", "release", "verify", "launch"])
        let connected = Rig()
        connected.busy = true
        connected.onPause = { [unowned connected] in connected.busy = false }
        #expect(await connected.handoff.perform() == .opened)
        #expect(connected.trace == ["verify", "release", "wait", "verify", "launch"])
    }

    @Test func absentUntrustedOrLockedKeepsUSB() async {
        let missing = Rig()
        missing.target = nil
        #expect(await missing.handoff.perform() == .missing)
        #expect(missing.trace.isEmpty)
        let untrusted = Rig()
        untrusted.trusted = false
        #expect(await untrusted.handoff.perform() == .missing)
        #expect(untrusted.trace == ["verify"])
        let locked = Rig()
        locked.unlocked = false
        #expect(await locked.handoff.perform() == .cancelled)
        #expect(locked.trace.isEmpty)
    }

    @Test func slowOrInterruptedInitialVerificationKeepsConnection() async {
        let slow = Rig()
        slow.onVerify = { [unowned slow] in slow.clock += .seconds(11) }
        #expect(await slow.handoff.perform() == .timedOut)
        #expect(slow.trace == ["verify"])
        let locked = Rig()
        locked.onVerify = { [unowned locked] in locked.unlocked = false }
        #expect(await locked.handoff.perform() == .cancelled)
        #expect(locked.trace == ["verify"])
    }

    @Test func noLaunchAfterTimeoutOrFailure() async {
        let slow = Rig()
        slow.busy = true
        #expect(await slow.handoff.perform() == .timedOut)
        slow.busy = false
        #expect(slow.trace.count == 12 && !slow.trace.contains("launch"))
        for reason in ["cleanup", "close"] {
            let failed = Rig()
            failed.failure = reason
            #expect(await failed.handoff.perform() == .blocked(reason))
            #expect(failed.trace == ["verify", "release"])
        }
    }

    @Test func sessionTargetAndVerificationAreCheckedAgain() async {
        for mode in 0..<4 {
            let rig = Rig()
            rig.busy = true
            rig.onPause = { [unowned rig] in
                rig.busy = false
                switch mode {
                case 0: rig.unlocked = false
                case 1: rig.target = URL(filePath: "/Changed.app")
                case 2: rig.trusted = false
                default: rig.onVerify = { [unowned rig] in rig.unlocked = false }
                }
            }
            let result = await rig.handoff.perform()
            #expect(result == .cancelled || result == .missing)
            #expect(!rig.trace.contains("launch"))
        }
    }

    @Test func cancellationSurvivesUnlock() async {
        let rig = Rig()
        rig.busy = true
        rig.onPause = { [unowned rig] in
            withUnsafeCurrentTask { $0?.cancel() }
            rig.busy = false
        }
        let task = Task { await rig.handoff.perform() }
        #expect(await task.value == .cancelled)
        #expect(!rig.trace.contains("launch"))
    }

    @Test func noDuplicateOrRetry() async {
        let running = Rig()
        running.running = true
        #expect(await running.handoff.perform() == .alreadyRunning)
        #expect(!running.trace.contains("launch"))
        let broken = Rig()
        broken.broken = true
        #expect(await broken.handoff.perform() == .launchFailed)
        #expect(broken.trace == ["verify", "release", "verify", "launch"])
    }
}
