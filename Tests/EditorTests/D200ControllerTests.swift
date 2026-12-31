import DeckCore
import DeckGuardShared
import Foundation
import IOKit
import ServiceManagement
import Testing
@testable import ColaDeck

private struct Refused: Error {}

/// Discovery runs off the main actor, so its answer needs a lock.
private final class FakeBus: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [D200Controller.Found?] = []
    private var current: D200Controller.Found?

    func set(_ found: D200Controller.Found?) { lock.withLock { current = found } }
    /// Used once each, before the current answer.
    func queue(_ found: [D200Controller.Found?]) { lock.withLock { answers = found } }
    func find() throws -> D200Controller.Found {
        let found = lock.withLock { answers.isEmpty ? current : answers.removeFirst() }
        guard let found else { throw Refused() }
        return found
    }
}

/// Everything around the controller. Time passes only in `run` and `emit(_:after:)`.
@MainActor
private final class Rig {
    var now: TimeInterval = 1000
    private var holdsPauses = false
    /// The system uptime before an event of `emit(_:after:)` was sent, until the controller handles that event.
    private var sending: TimeInterval?
    var session = ConsoleSession.unlocked
    var officialApp = false
    var service = SMAppService.Status.enabled
    var statusAfterRegister = SMAppService.Status.enabled
    var registerFails = false
    var acquireFails = false
    var refusal: DeckGuardError?
    /// Runs before the helper answers.
    var whileAcquiring: (@MainActor () async -> Void)?
    var holdsAnswer = false
    /// One entry per permission notice: whether the controller was already idle.
    private(set) var denials: [Bool] = []
    var appAccess: D200Access = .unknown
    var guardAccess: D200Access = .granted
    var keyboardError: D200OpenFailure?
    var renewFails = false
    var closesOnStop = true
    var discardQueued = false
    var failRelease = false
    var page: [DeviceFace?] = Array(repeating: nil, count: D200Controller.keyCount)
    let bus = FakeBus()

    private(set) var log: [String] = []
    private(set) var submitted: [Data] = []
    private(set) var authorizations: [(until: TimeInterval, at: TimeInterval)] = []
    private(set) var links = 0
    /// The IDs of all questions about a held key.
    private(set) var questions: [Int] = []
    private var notify: (@MainActor (D200Controller.Notice) -> Void)?
    private var lose: (@MainActor () -> Void)?
    private var emits: [@Sendable (D200Transport.Event) -> Void] = []
    private(set) var controller: D200Controller!

    static func found(parent: UInt64 = 1, consumer: UInt64 = 2, serial: String = "TEST-D200-A") -> D200Controller.Found {
        D200Controller.Found(parentID: parent, consumerID: consumer, identity: DeckIdentity(serial))
    }

    static func face(_ title: String) -> DeviceFace { DeviceFace(tile: Tile(title: title, symbol: "", colorIndex: 0)) }

    static func editor(broken: Bool = false) -> EditorModel {
        let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString)/board.json")
        return EditorModel(store: BoardStore(url: url, grid: .d200), clipboardSession: { .unknown }, load: {
            if broken { throw Refused() }
            return Board(first: [], grid: .d200)
        })
    }

    init(brokenBoard: Bool = false, defaults: UserDefaults? = nil) {
        page[0] = Self.face("A")
        bus.set(Self.found())
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        controller = D200Controller(environment: environment(), diagnostics: D200Diagnostics(base: directory),
                                    defaults: defaults)
        controller.configure(editor: Self.editor(broken: brokenBoard)) { [weak self] in self?.page ?? [] }
        controller.onPermissionDenied = { [weak self] in
            guard let self else { return }
            denials.append(!controller.busy && !controller.connected && !controller.canDisconnect)
        }
    }

    private func environment() -> D200Controller.Environment {
        let bus = self.bus
        return D200Controller.Environment(
            now: { self.readClock() },
            session: { self.session },
            officialApp: { self.officialApp },
            access: D200Monitoring(appStatus: { self.appAccess }, guardStatus: { self.guardAccess },
                                   request: { Issue.record("A connection must never request permission") }),
            serviceStatus: { self.service },
            register: {
                self.log.append("register")
                self.service = self.statusAfterRegister
                if self.registerFails { throw Refused() }
            },
            unregister: {
                self.log.append("unregister")
                self.service = .notRegistered
            },
            discover: { try bus.find() },
            makeLease: { onLoss in
                self.lose = onLoss
                return D200Controller.Lease(
                    acquire: { _ in
                        self.log.append("acquire")
                        await self.whileAcquiring?()
                        if let failure = self.keyboardError { throw failure }
                        if let refusal = self.refusal { throw refusal }
                        if self.acquireFails { throw Refused() }
                    },
                    renew: { if self.renewFails { throw Refused() } },
                    release: { self.log.append("release"); if self.failRelease { throw Refused() } })
            },
            makeLink: { _, event in
                self.emits.append(event)
                self.links += 1
                return D200Controller.Link(
                    start: { self.log.append("start") },
                    submit: { self.submitted.append($0) },
                    stop: {
                        self.log.append("stop")
                        if self.closesOnStop { event(.closed(0)) }
                    },
                    authorize: { self.authorizations.append((until: $0, at: self.now)) },
                    discardPending: { self.discardQueued },
                    confirm: { self.questions.append($0) })
            },
            render: { faces in
                faces.map { face in
                    guard let face else { return Data("-".utf8) }
                    return Data((face.tile.title + (face.value ?? "") + (face.state ?? "")).utf8)
                }
            },
            archive: { $0.reduce(Data(), +) },
            pause: { seconds in
                let end = self.now + seconds
                while self.holdsPauses || self.now < end { try await Task.sleep(for: .milliseconds(1)) }
            },
            observe: { handler in
                self.notify = handler
                return { self.notify = nil }
            })
    }

    static let black = Data(repeating: UInt8(ascii: "-"), count: D200Controller.keyCount)

    func emit(_ event: D200Transport.Event, link: Int? = nil) { emits[link ?? emits.count - 1](event) }
    /// Sends an event no earlier than `seconds` from now, however long its delivery takes. No pause ends from here
    /// on, so the event always comes before the next poll and renewal.
    func emit(_ event: D200Transport.Event, after seconds: TimeInterval) {
        now += seconds
        holdsPauses = true
        sending = ProcessInfo.processInfo.systemUptime
        emit(event)
    }

    /// The controller subtracts the real delivery time of an event from the clock. The first reading after
    /// `emit(_:after:)` is the one for that event, so it includes this time. All others stand still.
    private func readClock() -> TimeInterval {
        guard let sending else { return now }
        self.sending = nil
        return now + (ProcessInfo.processInfo.systemUptime - sending)
    }

    func send(_ notice: D200Controller.Notice) { notify?(notice) }
    func loseHelper() { lose?() }

    /// Waits in real time for work that does not depend on the fake clock.
    func until(_ condition: () -> Bool, _ location: SourceLocation = #_sourceLocation) async {
        for _ in 0..<3000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("The condition was never met.", sourceLocation: location)
    }

    func settle() async { try? await Task.sleep(for: .milliseconds(30)) }

    func run(_ seconds: TimeInterval) async {
        for _ in 0..<Int(seconds * 2) {
            now += 0.5
            await settle()
        }
    }

    func open(normal: Bool = false) async {
        let count = links
        if normal { controller.connectNormally() } else { controller.connect() }
        await until { self.links == count + 1 }
    }

    /// Connected, with the first page shown.
    func start(normal: Bool = false) async {
        await open(normal: normal)
        await showFirstPage()
    }

    func showFirstPage() async {
        let count = submitted.count
        emit(.open)
        emit(.info)
        await until { self.submitted.count == count + 1 }
        emit(.ready)
        await until { !self.controller.busy }
    }

    func ended() async { await until { !self.controller.connected && !self.controller.busy } }
}

/// Stands for the owner of the controller, whose page another deck can change.
@MainActor
private final class SharedProfile {
    var token = 1
    var pressed: [Int] = []
}

@MainActor
private final class InputLog {
    var keys: [Bool] = []
    var cancels = 0
    var answers: [Bool] = []
}

@MainActor
@Suite(.serialized)
struct D200ControllerTests {
    // MARK: Pure parts

    @Test func removalIsToldFromOtherErrors() {
        for code in [0x1000_0003, 0xE000_02C0, 0xE000_02D9, Int(Int32(bitPattern: 0xE000_02C0))] {
            #expect(D200Controller.isRemoval(code))
        }
        // Success, a general error, exclusive access, aborted and a timeout.
        for code in [0, -1, 0xE000_02BC, 0xE000_02C5, 0xE000_02EB, 0xE000_02D6] {
            #expect(!D200Controller.isRemoval(code))
        }
    }

    @Test func keysNeedAFreshPair() {
        var pairs = D200Controller.KeyPairs()
        let early = pairs.accept(3, down: true)
        pairs.arm()
        let staleRelease = pairs.accept(3, down: false)
        #expect(!early && !staleRelease)

        let press = pairs.accept(3, down: true)
        let repeated = pairs.accept(3, down: true)
        #expect(press && !repeated)

        pairs.disarm()
        pairs.arm()
        let stillHeld = pairs.accept(3, down: true)
        let release = pairs.accept(3, down: false)
        #expect(!stillHeld && !release)
        let next = pairs.accept(3, down: true)
        let nextRelease = pairs.accept(3, down: false)
        #expect(next && nextRelease)

        let outside = [-1, 14, Int.max].map { pairs.accept($0, down: true) }
        #expect(outside == [false, false, false])
    }

    @Test func officialAppIsRecognized() {
        #expect(D200Controller.isOfficialApp(identifier: "com.ulanzi.studio", name: nil))
        #expect(D200Controller.isOfficialApp(identifier: nil, name: "Ulanzi Studio"))
        #expect(!D200Controller.isOfficialApp(identifier: "com.example.ulanzi", name: "ColaDeck"))
        #expect(!D200Controller.isOfficialApp(identifier: nil, name: nil))
    }

    // MARK: Connecting

    @Test func refusesWithoutTouchingAnything() async {
        let changes: [(Rig) -> Void] = [
            { $0.session = .locked }, { $0.session = .unknown }, { $0.officialApp = true },
            { $0.service = .requiresApproval }, { $0.service = .notRegistered }
        ]
        for change in changes {
            let rig = Rig()
            change(rig)
            rig.controller.connect()
            await rig.settle()
            #expect(rig.log.isEmpty && !rig.controller.busy && !rig.controller.connected)
        }
        let broken = Rig(brokenBoard: true)
        broken.controller.connect()
        await broken.settle()
        #expect(broken.log.isEmpty)
    }

    @Test func showsKeysAndReleasesTheGuardLast() async {
        let rig = Rig()
        await rig.start()
        #expect(rig.controller.connected)
        rig.emit(.key(2, true))
        await rig.until { rig.controller.status.contains("마지막 누름 3번") }
        rig.emit(.key(2, false))
        await rig.until { rig.controller.status.contains("마지막 뗌 3번") }

        rig.controller.disconnect()
        await rig.ended()
        #expect(rig.log == ["acquire", "start", "stop", "release"])
        #expect(!rig.controller.status.contains("3번"))
    }

    @Test func refusesAnotherParentAfterTheGuard() async {
        let rig = Rig()
        rig.bus.queue([Rig.found(), Rig.found(parent: 9)])
        rig.controller.connect()
        await rig.until { rig.log.contains("release") }
        await rig.ended()
        #expect(rig.links == 0)
        #expect(rig.log == ["acquire", "release"])
    }

    @Test(arguments: [D200Access.denied, .unknown, .unavailable])
    func appApprovalAloneNeverAuthorizesTheGuard(_ access: D200Access) async {
        let rig = Rig()
        rig.appAccess = .granted
        rig.guardAccess = access
        rig.controller.connect()
        await rig.ended()
        #expect(rig.log.isEmpty && rig.links == 0)
        #expect(rig.denials == (access == .unavailable ? [] : [true]))
        #expect(rig.controller.diagnostics.preview.isEmpty)
    }

    @Test(arguments: [kIOReturnNotPermitted, kIOReturnNotPrivileged, kIOReturnExclusiveAccess])
    func approvalDoesNotProveSeizure(_ status: Int32) async {
        let rig = Rig()
        rig.appAccess = .granted
        rig.keyboardError = D200OpenFailure(status: status)
        rig.controller.diagnostics.start()
        rig.controller.connect()
        await rig.ended()
        await rig.controller.diagnostics.settle()
        #expect(rig.log == ["acquire"] && rig.links == 0)
        #expect(rig.denials == (status == kIOReturnExclusiveAccess ? [] : [true]))
        let preview = rig.controller.diagnostics.preview
        #expect(preview.contains("app appAccess 2") && preview.contains("helper guardAccess 2"))
        #expect(preview.contains("helper keyboardOpen \(status)"))
        #expect(!preview.contains("helperLost"))
        rig.controller.diagnostics.stop()
        await rig.controller.diagnostics.settle()
    }

    @Test func distinguishesOpeningFromLaterValidationFailure() async {
        let rig = Rig()
        rig.keyboardError = D200OpenFailure(afterOpen: .deviceChanged)
        rig.controller.diagnostics.start()
        rig.controller.connect()
        await rig.ended()
        await rig.controller.diagnostics.settle()
        let preview = rig.controller.diagnostics.preview
        #expect(preview.contains("helper keyboardOpen 0") && preview.contains("helper lease 8"))
        #expect(rig.links == 0 && rig.denials.isEmpty)
        rig.controller.diagnostics.stop()
        await rig.controller.diagnostics.settle()
    }

    @Test func knownRefusalHasNoLeaseToRelease() async {
        let rig = Rig()
        rig.refusal = .notPermitted
        rig.controller.connect()
        await rig.until { rig.log.contains("acquire") }
        await rig.ended()
        #expect(rig.log == ["acquire"] && rig.links == 0)
        #expect(!rig.controller.status.contains("해제 미확인"))
    }

    // MARK: Permission notice

    @Test func denialIsExplainedOncePerDirectAttemptAfterTheCleanup() async {
        let rig = Rig()
        rig.refusal = .notPermitted
        rig.controller.connect()
        await rig.ended()
        await rig.settle()
        #expect(rig.denials == [true])
        #expect(rig.controller.status == D200Controller.End.helperDenied.text)

        // Neither a late callback nor time alone brings it back or tries again.
        rig.loseHelper()
        await rig.run(3)
        #expect(rig.denials == [true] && rig.log == ["acquire"])

        rig.controller.connect()
        await rig.ended()
        await rig.settle()
        #expect(rig.denials == [true, true] && rig.links == 0)
    }

    @Test func menuBarAttemptIsExplainedToo() async {
        let rig = Rig()
        rig.refusal = .notPermitted
        let menuBar = MenuBarController(activate: { true })
        menuBar.followD200({ D200Link(rig.controller) }, connect: { rig.controller.connect() },
                           disconnect: { rig.controller.disconnect() }, confirm: { true })
        menuBar.toggleD200()
        await rig.ended()
        await rig.settle()
        #expect(rig.denials == [true] && rig.log == ["acquire"])
    }

    @Test(arguments: [DeckGuardError.busy, .wrongSession, .deviceNotFound, .exclusiveAccess, .openFailed,
                      .closeFailed, .untrustedSignature, .untrustedPeer, .notEnabled, .connectionLost, .timedOut])
    func otherRefusalsAreNotAboutPermission(_ refusal: DeckGuardError) async {
        let rig = Rig()
        rig.refusal = refusal
        rig.controller.connect()
        await rig.ended()
        await rig.settle()
        #expect(rig.denials.isEmpty)
        let end: D200Controller.End = refusal == .exclusiveAccess ? .keyboardBusy : .helperRefused
        #expect(rig.controller.status.hasPrefix(end.text))
    }

    @Test func denialAfterAnotherEndIsNotExplained() async {
        let changes: [@MainActor (Rig) -> Void] = [
            { $0.controller.disconnect() }, { $0.session = .locked }, { $0.send(.locked) },
            { $0.send(.locked); $0.send(.unlocked) },
            { $0.session = .unknown }, { $0.send(.leaving) }, { $0.send(.sleeping) },
            { $0.service = .requiresApproval }, { $0.controller.removeHelper() }
        ]
        for change in changes {
            let rig = Rig()
            rig.refusal = .notPermitted
            rig.whileAcquiring = { change(rig) }
            rig.controller.connect()
            await rig.ended()
            await rig.settle()
            #expect(rig.denials.isEmpty && rig.links == 0)
        }
    }

    @Test func denialWhileQuittingIsNotExplained() async {
        let rig = Rig()
        rig.refusal = .notPermitted
        rig.whileAcquiring = {
            Task { await rig.controller.shutdown() }
            await rig.settle()
        }
        rig.controller.connect()
        await rig.ended()
        await rig.settle()
        #expect(rig.denials.isEmpty)
    }

    @Test func denialAfterTheTimeLimitIsIgnored() async {
        let rig = Rig()
        rig.holdsAnswer = true
        rig.refusal = .notPermitted
        rig.whileAcquiring = {
            // In its own task, because the cancelled one could no longer wait.
            while rig.holdsAnswer { await Task { await rig.settle() }.value }
        }
        rig.controller.connect()
        await rig.until { rig.log.contains("acquire") }
        await rig.settle()
        await rig.run(D200Controller.acquireLimit + 1)
        await rig.ended()
        rig.holdsAnswer = false
        await rig.settle()
        await rig.settle()
        #expect(rig.denials.isEmpty)
        #expect(rig.controller.status == D200Controller.End.helperRefused.text)
    }

    @Test func denialDuringRecoveryIsNotExplained() async {
        let rig = Rig()
        rig.controller.autoRecover = true
        await rig.start()
        rig.refusal = .notPermitted
        rig.emit(.failed(0x1000_0003))
        await rig.until { rig.log.last == "release" }
        await rig.run(4)
        await rig.until { rig.log.filter { $0 == "acquire" }.count == 2 }
        await rig.ended()
        await rig.settle()
        #expect(rig.denials.isEmpty && rig.links == 1)
        #expect(rig.controller.status == D200Controller.End.helperDenied.text)
    }

    @Test func denialKeepsTheMeaningOfTheDiagnostics() async {
        // Older numbers must not move.
        #expect(D200Controller.End.helperRefused.rawValue == 10 && D200Controller.End.helperLost.rawValue == 11)
        #expect(D200Controller.End.unclosed.rawValue == 18 && D200Controller.End.helperDenied.rawValue == 19)

        let rig = Rig()
        rig.refusal = .notPermitted
        rig.controller.diagnostics.start()
        rig.controller.connect()
        await rig.ended()
        await rig.controller.diagnostics.settle()
        let lines = rig.controller.diagnostics.preview
        #expect(lines.contains("helper lease 10"))
        #expect(lines.contains("link ending 19") && lines.contains("link rejected 0"))
        #expect(!lines.contains("helperLost"))
        rig.controller.diagnostics.stop()
        await rig.controller.diagnostics.settle()
    }

    @Test func failedGuardOpensNothing() async {
        let rig = Rig()
        rig.acquireFails = true
        rig.controller.connect()
        await rig.until { rig.log.contains("release") }
        await rig.ended()
        #expect(rig.links == 0)
    }

    @Test func disconnectDuringPreparationWins() async {
        let rig = Rig()
        rig.controller.connect()
        rig.controller.disconnect()
        await rig.ended()
        #expect(rig.links == 0 && !rig.log.contains("start"))
    }

    // MARK: Connecting at launch

    @Test func launchConnectsOnceForNormalUse() async {
        let rig = Rig()
        rig.controller.connectAtLaunch()
        rig.controller.connectAtLaunch()
        await rig.until { rig.links == 1 }
        #expect(rig.controller.normalMode)
        await rig.showFirstPage()
        rig.controller.connectAtLaunch()
        await rig.settle()
        #expect(rig.controller.connected && rig.controller.normalInputReady && rig.links == 1)
        #expect(rig.log == ["acquire", "start"] && rig.denials.isEmpty)
        await rig.controller.shutdown()
    }

    @Test func launchNeverExplainsADenialButTheUserStillGetsIt() async {
        let changes: [(D200Controller.End, @MainActor (Rig) -> Void)] = [
            (.helperDenied, { $0.refusal = .notPermitted }),
            (.helperDenied, { $0.keyboardError = D200OpenFailure(status: kIOReturnNotPrivileged) }),
            (.monitoringRequired, { $0.refusal = .monitoringRequired }),
            (.monitoringRequired, { $0.guardAccess = .denied }),
            (.monitoringRequired, { $0.guardAccess = .unknown })
        ]
        for (end, change) in changes {
            let rig = Rig()
            rig.controller.autoRecover = true
            change(rig)
            rig.controller.connectAtLaunch()
            await rig.ended()
            let log = rig.log
            await rig.run(3)
            #expect(rig.denials.isEmpty && rig.links == 0 && rig.controller.status == end.text)
            // Not tried again, neither by itself nor in the other mode.
            #expect(rig.log == log && !rig.controller.isActive)

            rig.controller.connectNormally()
            await rig.ended()
            await rig.settle()
            #expect(rig.denials == [true])
        }
    }

    @Test func refusedLaunchDoesNotWaitForBetterConditions() async {
        let changes: [@MainActor (Rig) -> Void] = [
            { $0.session = .locked }, { $0.session = .unknown }, { $0.officialApp = true },
            { $0.service = .requiresApproval }, { $0.service = .notRegistered }, { $0.bus.set(nil) },
            { $0.controller.isAssigned = false }, { $0.send(.sleeping) }
        ]
        for change in changes {
            let rig = Rig()
            rig.controller.autoRecover = true
            change(rig)
            rig.controller.connectAtLaunch()
            await rig.ended()
            rig.session = .unlocked
            rig.officialApp = false
            rig.service = .enabled
            rig.bus.set(Rig.found())
            rig.controller.isAssigned = true
            rig.send(.waking)
            rig.send(.unlocked)
            await rig.run(3)
            // No lease, no device and no registration of the helper.
            #expect(rig.log.isEmpty && rig.links == 0 && rig.denials.isEmpty && !rig.controller.isActive)
        }
        let broken = Rig(brokenBoard: true)
        broken.controller.connectAtLaunch()
        await broken.settle()
        #expect(broken.log.isEmpty && broken.controller.status == D200Controller.End.board.text)
    }

    @Test func launchFailingBeforeTheFirstPageIsNotRecovered() async {
        let rig = Rig()
        rig.controller.autoRecover = true
        rig.controller.connectAtLaunch()
        await rig.until { rig.links == 1 }
        rig.emit(.failed(0x1000_0003))
        await rig.ended()
        await rig.run(4)
        #expect(rig.links == 1 && rig.log == ["acquire", "start", "stop", "release"])
        #expect(!rig.controller.isActive && rig.denials.isEmpty)
    }

    @Test func launchDoesNotOutliveTheProfile() async {
        let rig = Rig()
        rig.whileAcquiring = {
            rig.controller.isAssigned = false
            rig.controller.isAssigned = true
        }
        rig.controller.connectAtLaunch()
        await rig.until { rig.log.contains("release") }
        await rig.ended()
        await rig.run(2)
        #expect(rig.links == 0 && rig.log == ["acquire", "release"] && rig.denials.isEmpty)
    }

    // MARK: Without a profile

    @Test func deckWithoutAProfileOpensNothing() async {
        let rig = Rig()
        rig.controller.isAssigned = false
        rig.controller.connect()
        rig.controller.connectNormally()
        await rig.settle()
        #expect(rig.log.isEmpty && !rig.controller.busy && !rig.controller.isActive)
        #expect(rig.controller.status == D200Controller.End.unassigned.text)
        rig.controller.isAssigned = true
        await rig.settle()
        #expect(rig.log.isEmpty && rig.controller.status == D200Controller.End.user.text)
    }

    @Test func losingTheProfileEndsInputAtOnceAndStaysDisconnected() async {
        let rig = Rig(), input = InputLog()
        rig.controller.onNormalInput = { _, down, _, time in
            input.keys.append(down)
            rig.controller.confirmHeld(key: 2, started: time) { input.answers.append($0) }
        }
        rig.controller.onNormalCancel = { input.cancels += 1 }
        await rig.start(normal: true)
        rig.emit(.key(2, true))
        await rig.until { input.keys == [true] }
        rig.controller.isAssigned = false
        #expect(input.cancels == 1 && input.answers == [false] && rig.log.last == "stop")
        #expect(!rig.controller.normalInputReady && !rig.controller.isShowing)
        // Assigned again while USB is still being returned.
        rig.controller.isAssigned = true
        rig.emit(.key(2, false))
        await rig.ended()
        await rig.run(2)
        #expect(input.keys == [true] && input.cancels == 1 && rig.links == 1)
        #expect(rig.log == ["acquire", "start", "stop", "release"])
    }

    @Test func attemptDoesNotOutliveTheProfile() async {
        let rig = Rig()
        rig.whileAcquiring = {
            rig.controller.isAssigned = false
            rig.controller.isAssigned = true
        }
        rig.controller.connectNormally()
        await rig.until { rig.log.contains("release") }
        await rig.ended()
        #expect(rig.links == 0 && rig.log == ["acquire", "release"])
    }

    @Test(arguments: [false, true])
    func recoveryDoesNotOutliveTheProfile(isWaiting: Bool) async {
        let rig = Rig()
        rig.controller.autoRecover = true
        await rig.start(normal: true)
        rig.emit(.failed(0x1000_0003))
        // Either the guard is just being released, or the recovery already waits for the device.
        await rig.until { rig.log.last == "release" }
        if isWaiting {
            await rig.settle()
            #expect(rig.controller.isActive)
        }
        rig.controller.isAssigned = false
        rig.controller.isAssigned = true
        await rig.run(4)
        #expect(!rig.controller.isActive && rig.links == 1)
        #expect(rig.log.filter { $0 == "acquire" }.count == 1)
    }

    @Test func silentDeviceTimesOut() async {
        let rig = Rig()
        await rig.open()
        await rig.run(8)
        #expect(!rig.log.contains("stop"))
        await rig.run(4)
        await rig.ended()
        #expect(rig.log.suffix(2) == ["stop", "release"])
    }

    // MARK: Guard

    @Test func authorizationIsShortAndRenewed() async {
        let rig = Rig()
        await rig.start()
        await rig.run(4)
        #expect(rig.authorizations.count >= 3)
        #expect(rig.authorizations.allSatisfy { $0.until > $0.at && $0.until - $0.at <= 4 })
        await rig.controller.shutdown()
    }

    @Test func failedRenewalStops() async {
        let rig = Rig()
        await rig.start()
        rig.renewFails = true
        await rig.run(2)
        await rig.ended()
        #expect(rig.log.contains("stop"))
        #expect(rig.controller.status == D200Controller.End.helperLost.text)
    }

    @Test func helperLossStopsAtOnce() async {
        let rig = Rig()
        await rig.start()
        rig.loseHelper()
        #expect(rig.log.last == "stop" && !rig.controller.connected)
        await rig.ended()
    }

    @Test func unconfirmedCloseKeepsTheGuardAndBlocksConnecting() async {
        let rig = Rig()
        await rig.start()
        rig.closesOnStop = false
        rig.controller.disconnect()
        await rig.run(D200Controller.closeLimit + 1)
        await rig.ended()
        #expect(!rig.log.contains("release"))
        rig.controller.connect()
        await rig.settle()
        #expect(rig.links == 1)

        rig.emit(.closed(0))
        await rig.until { rig.log.contains("release") }
        await rig.settle()
        rig.closesOnStop = true
        await rig.open()
        #expect(rig.links == 2)
        await rig.controller.shutdown()
    }

    // MARK: Screen and lock

    @Test func sendsOnlyChangesAndOnlyTheLatest() async {
        let rig = Rig()
        await rig.start()
        await rig.run(2)
        #expect(rig.submitted.count == 1)

        rig.page[0] = Rig.face("B")
        await rig.run(1)
        #expect(rig.submitted.count == 2)
        rig.page[0] = Rig.face("C")
        await rig.run(1)
        rig.page[0] = Rig.face("D")
        await rig.run(1)
        #expect(rig.submitted.count == 2)
        rig.emit(.ready)
        await rig.until { rig.submitted.count == 3 }
        #expect(rig.submitted.last?.first == UInt8(ascii: "D"))
        await rig.controller.shutdown()
    }

    @Test func clearedRejectionDoesNotBlockAnotherPage() async {
        let rig = Rig()
        await rig.start()
        let good = rig.page
        rig.page = []
        await rig.run(1)
        #expect(rig.controller.status.contains("만들지 못해"))
        rig.page = good
        await rig.run(1)
        #expect(!rig.controller.status.contains("만들지 못해"))
        await rig.controller.shutdown()
    }

    @Test func releaseDuringUploadAllowsNextFreshPress() async {
        let rig = Rig()
        await rig.start()
        rig.emit(.key(3, true))
        await rig.until { rig.controller.status.contains("누름 4번") }
        rig.page[0] = Rig.face("B")
        await rig.run(1)
        rig.emit(.key(3, false))
        rig.emit(.ready)
        rig.emit(.key(3, true))
        rig.emit(.key(3, false))
        await rig.until { rig.controller.status.contains("마지막 뗌 4번") }
        await rig.controller.shutdown()
    }

    @Test func keysCountOnlyOnAFrameForTheCurrentPage() async {
        let rig = Rig()
        let profile = SharedProfile()
        rig.controller.configure(editor: Rig.editor(), faces: { rig.page }, token: { profile.token },
                                 press: { key, down, _ in if down { profile.pressed.append(key) } })
        await rig.start()
        rig.emit(.key(2, true))
        rig.emit(.key(2, false))
        await rig.until { rig.controller.status.contains("마지막 뗌 3번") }
        #expect(profile.pressed == [2])

        // Another deck moves the profile. The old page is still on this one.
        profile.token = 2
        rig.page[0] = Rig.face("B")
        rig.emit(.key(4, true))
        rig.emit(.key(4, false))
        await rig.until { rig.submitted.count == 2 }
        #expect(profile.pressed == [2])
        rig.emit(.ready)
        await rig.settle()
        rig.emit(.key(5, true))
        await rig.until { rig.controller.status.contains("마지막 누름 6번") }
        #expect(profile.pressed == [2, 5])

        // A page that looks the same is not sent again, and its keys count at once.
        profile.token = 3
        rig.controller.refresh()
        rig.emit(.key(5, false))
        rig.emit(.key(6, true))
        await rig.until { rig.controller.status.contains("마지막 누름 7번") }
        #expect(profile.pressed == [2, 5, 6] && rig.submitted.count == 2)
        await rig.controller.shutdown()
    }

    @Test func anotherProfileKeepsTheConnection() async {
        let rig = Rig()
        await rig.start()
        rig.page[0] = Rig.face("B")
        rig.controller.use(Rig.editor())
        await rig.until { rig.submitted.count == 2 }
        #expect(rig.controller.connected && rig.links == 1 && !rig.log.contains("stop"))
        await rig.controller.shutdown()
    }

    @Test func lockBlanksAndDiscardsKeysUntilANewFrame() async {
        let rig = Rig()
        await rig.start()
        rig.emit(.key(4, true))
        await rig.until { rig.controller.status.contains("5번") }

        rig.session = .locked
        rig.send(.locked)
        #expect(rig.submitted.last == Rig.black)
        #expect(rig.controller.connected && !rig.controller.status.contains("5번"))
        rig.emit(.ready)
        rig.emit(.key(6, true))
        await rig.settle()
        #expect(!rig.log.contains("stop") && !rig.controller.status.contains("7번"))

        rig.session = .unlocked
        rig.send(.unlocked)
        await rig.until { rig.submitted.count == 3 }
        // Not shown yet, and both keys were pressed before.
        rig.emit(.key(5, true))
        rig.emit(.ready)
        for key in 4...6 { rig.emit(.key(key, false)) }
        await rig.settle()
        #expect(rig.controller.status.contains("마지막 누름 없음 · 마지막 뗌 없음"))
        rig.emit(.key(6, true))
        await rig.until { rig.controller.status.contains("마지막 누름 7번") }
        await rig.controller.shutdown()
    }

    @Test func lockNoticeCountsBeforeTheRegistryFollows() async {
        let rig = Rig()
        await rig.start()
        rig.send(.locked)
        #expect(rig.submitted.last == Rig.black)
        await rig.controller.shutdown()
    }

    @Test func lockReplacesAnUnclaimedPageWithoutWaitingForAReply() async {
        let rig = Rig()
        await rig.open()
        rig.emit(.info)
        await rig.until { rig.submitted.count == 1 }
        rig.discardQueued = true
        rig.session = .locked
        rig.send(.locked)
        #expect(rig.submitted.count == 2 && rig.submitted.last == Rig.black)
        await rig.controller.shutdown()
    }

    @Test func unconfirmedGuardReleasePreventsRecovery() async {
        let rig = Rig()
        rig.controller.autoRecover = true
        rig.failRelease = true
        await rig.start()
        rig.emit(.failed(0x1000_0003))
        await rig.ended()
        await rig.run(4)
        #expect(rig.links == 1 && rig.controller.status.contains("해제 미확인"))
    }

    @Test func lockDuringATransferStillBlanks() async {
        let rig = Rig()
        await rig.open()
        rig.emit(.info)
        await rig.until { rig.submitted.count == 1 }
        rig.session = .locked
        rig.send(.locked)
        #expect(rig.submitted.count == 1)
        rig.emit(.ready)
        await rig.until { rig.submitted.count == 2 }
        #expect(rig.submitted.last == Rig.black)
        await rig.controller.shutdown()
    }

    @Test func unsafeConditionsEndTheConnection() async {
        let changes: [(Rig) -> Void] = [
            { $0.session = .unknown }, { $0.officialApp = true }, { $0.service = .requiresApproval },
            { $0.controller.configure(editor: Rig.editor(broken: true)) { [] } },
            { $0.send(.leaving) }, { $0.send(.sleeping) }
        ]
        for change in changes {
            let rig = Rig()
            await rig.start()
            change(rig)
            await rig.run(3)
            await rig.ended()
            #expect(rig.log.suffix(2) == ["stop", "release"])
        }
    }

    // MARK: Recovery

    @Test func removalWithoutOptInIsFinal() async {
        let rig = Rig()
        await rig.start()
        rig.emit(.failed(0x1000_0003))
        await rig.ended()
        #expect(rig.controller.status == D200Controller.End.unplugged.text)
        await rig.run(4)
        #expect(rig.links == 1)
    }

    @Test func reopensTheSameDeviceAndIgnoresOldEvents() async {
        let rig = Rig()
        rig.controller.autoRecover = true
        await rig.start()
        rig.bus.set(nil)
        rig.emit(.failed(0x1000_0003))
        await rig.until { !rig.controller.connected && rig.log.last == "release" }
        await rig.run(3)
        #expect(rig.links == 1 && rig.controller.busy)

        rig.bus.set(Rig.found(parent: 5, consumer: 6))
        await rig.run(4)
        await rig.until { rig.links == 2 }
        await rig.showFirstPage()
        rig.emit(.failed(0xE000_02C0), link: 0)
        rig.emit(.closed(0), link: 0)
        await rig.settle()
        #expect(rig.controller.connected)
        await rig.controller.shutdown()
    }

    @Test func anotherDeviceIsNeverOpened() async {
        let rig = Rig()
        rig.controller.autoRecover = true
        await rig.start()
        rig.bus.set(Rig.found(parent: 5, serial: "TEST-D200-B"))
        rig.emit(.failed(0xE000_02C0))
        await rig.until { rig.log.last == "release" }
        await rig.run(4)
        await rig.ended()
        #expect(rig.links == 1)
        #expect(rig.controller.status == D200Controller.End.replaced.text)
    }

    @Test func ordinaryErrorsAndManualStopsDoNotRecover() async {
        let failed = Rig()
        failed.controller.autoRecover = true
        await failed.start()
        failed.emit(.failed(0xE000_02BC))
        await failed.ended()
        await failed.run(4)
        #expect(failed.links == 1)

        let stopped = Rig()
        stopped.controller.autoRecover = true
        await stopped.start()
        stopped.bus.set(nil)
        stopped.emit(.failed(0xE000_02C0))
        await stopped.until { stopped.log.last == "release" }
        await stopped.settle()
        stopped.controller.disconnect()
        stopped.bus.set(Rig.found())
        await stopped.run(4)
        #expect(stopped.links == 1 && !stopped.controller.busy)
    }

    @Test func sleepRecoversOnlyAfterUnlocking() async {
        let rig = Rig()
        rig.controller.autoRecover = true
        await rig.start()
        rig.send(.sleeping)
        await rig.until { rig.log.last == "release" }
        await rig.run(3)
        rig.session = .locked
        rig.send(.waking)
        await rig.run(3)
        #expect(rig.links == 1)
        rig.session = .unlocked
        await rig.run(4)
        await rig.until { rig.links == 2 }
        await rig.controller.shutdown()
    }

    private func withDefaults(_ check: @MainActor (UserDefaults) async throws -> Void) async throws {
        let name = "ColaDeck.Tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try await check(defaults)
    }

    @Test func recoveryChoiceIsKeptOnAndOff() async throws {
        try await withDefaults { defaults in
            let key = D200Controller.autoRecoverKey
            let first = Rig(defaults: defaults)
            #expect(!first.controller.autoRecover)
            // Only a choice of the user is stored.
            #expect(defaults.object(forKey: key) == nil)
            first.controller.autoRecover = true

            let second = Rig(defaults: defaults)
            #expect(second.controller.autoRecover)
            second.controller.autoRecover = false
            #expect(defaults.object(forKey: key) as? Bool == false)
            #expect(!Rig(defaults: defaults).controller.autoRecover)
        }
    }

    @Test func unreadableRecoveryChoiceIsOff() async throws {
        try await withDefaults { defaults in
            defaults.set("on", forKey: D200Controller.autoRecoverKey)
            #expect(!Rig(defaults: defaults).controller.autoRecover)
        }
    }

    @Test func keptRecoveryChoiceNeverConnectsByItself() async throws {
        try await withDefaults { defaults in
            defaults.set(true, forKey: D200Controller.autoRecoverKey)
            let rig = Rig(defaults: defaults)
            await rig.run(4)
            rig.send(.sleeping)
            rig.send(.waking)
            await rig.run(4)
            rig.controller.autoRecover = false
            rig.controller.autoRecover = true
            await rig.run(4)
            #expect(rig.links == 0 && rig.log.isEmpty)
            #expect(!rig.controller.isActive && !rig.controller.busy)
            await rig.controller.shutdown()
        }
    }

    @Test func keptRecoveryChoiceReopensOnlyTheSameDevice() async throws {
        try await withDefaults { defaults in
            defaults.set(true, forKey: D200Controller.autoRecoverKey)
            for (serial, links) in [("TEST-D200-A", 2), ("TEST-D200-B", 1)] {
                let rig = Rig(defaults: defaults)
                await rig.start()
                rig.bus.set(Rig.found(parent: 5, consumer: 6, serial: serial))
                rig.emit(.failed(0x1000_0003))
                await rig.until { rig.log.last == "release" }
                await rig.run(4)
                if links == 2 {
                    await rig.until { rig.links == 2 }
                } else {
                    await rig.ended()
                    #expect(rig.controller.status == D200Controller.End.replaced.text)
                }
                #expect(rig.links == links)
                await rig.controller.shutdown()
            }
        }
    }

    @Test func switchingOffAKeptRecoveryChoiceEndsTheWait() async throws {
        try await withDefaults { defaults in
            defaults.set(true, forKey: D200Controller.autoRecoverKey)
            let rig = Rig(defaults: defaults)
            await rig.start()
            rig.bus.set(nil)
            rig.emit(.failed(0x1000_0003))
            await rig.until { rig.controller.status.contains("기다리는 중") }
            rig.controller.autoRecover = false
            #expect(!rig.controller.isActive)
            rig.bus.set(Rig.found())
            await rig.run(4)
            #expect(rig.links == 1 && !defaults.bool(forKey: D200Controller.autoRecoverKey))
        }
    }

    @Test func recoveryChoiceIsIsolated() async throws {
        try await withDefaults { defaults in
            let settings = BackupGeneral(defaults), deckSettings = BackupGeneral(defaults, grid: .d200)
            let primary = Rig(defaults: defaults), peer = Rig()
            primary.controller.companion = peer.controller
            primary.controller.autoRecover = true
            #expect(!peer.controller.autoRecover && !Rig().controller.autoRecover)
            peer.controller.autoRecover = true
            peer.controller.autoRecover = false
            #expect(primary.controller.autoRecover && defaults.bool(forKey: D200Controller.autoRecoverKey))

            // Neither the MK.2 recovery, nor connecting at launch, nor a backup knows about it.
            #expect(defaults.object(forKey: USBRecovery.enabledKey) == nil)
            #expect(defaults.object(forKey: StartupPolicy.usbKey) == nil)
            #expect(BackupGeneral(defaults) == settings && BackupGeneral(defaults, grid: .d200) == deckSettings)
            try await withDefaults { other in
                #expect(!Rig(defaults: other).controller.autoRecover)
            }
        }
    }

    // MARK: Helper and shutdown

    @Test func missingApprovalIsNotAnError() async {
        let rig = Rig()
        rig.service = .notRegistered
        rig.statusAfterRegister = .requiresApproval
        rig.registerFails = true
        rig.controller.registerHelper()
        #expect(rig.controller.busy)
        await rig.ended()
        #expect(rig.controller.serviceStatus == .requiresApproval)
        #expect(rig.controller.status == D200Controller.End.serviceApproval.text)
    }

    @Test func removingTheHelperReturnsUSBFirst() async {
        let rig = Rig()
        await rig.start()
        rig.controller.removeHelper()
        await rig.until { rig.log.last == "unregister" }
        await rig.ended()
        #expect(rig.log.suffix(3) == ["stop", "release", "unregister"])
    }

    @Test func shutdownWaitsAndStaysClosed() async {
        let rig = Rig()
        await rig.start()
        await rig.controller.shutdown()
        #expect(rig.log.suffix(2) == ["stop", "release"])
        rig.controller.connect()
        await rig.settle()
        #expect(rig.links == 1)
    }
}

// MARK: - Normal use

/// Stands for the owner of a controller in normal use.
@MainActor
private final class NormalOwner {
    var token = 1
    var lockedPage: [DeviceFace?]?
    /// Of `confirmHeld`.
    var answers: [Bool] = []
    private(set) var keys: [String] = []
    private(set) var times: [TimeInterval] = []
    private(set) var cancels = 0
    /// How often the press callback for diagnosis was called.
    private(set) var diagnosed = 0

    init(_ rig: Rig) {
        rig.controller.configure(editor: Rig.editor(), faces: { rig.page }, token: { self.token },
                                 press: { _, _, _ in self.diagnosed += 1 })
        rig.controller.onNormalInput = { key, down, held, time in
            self.keys.append("\(key)\(down ? "+" : "-")\(held.sorted())")
            self.times.append(time)
        }
        rig.controller.onNormalCancel = { self.cancels += 1 }
        rig.controller.normalLockedFaces = { self.lockedPage ?? Array(repeating: nil, count: D200Controller.keyCount) }
        rig.controller.normalLockedToken = { 100 }
    }
}

@MainActor
@Suite(.serialized)
struct D200NormalTests {
    private func start() async -> (Rig, NormalOwner) {
        let rig = Rig(), owner = NormalOwner(rig)
        await rig.start(normal: true)
        return (rig, owner)
    }

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    @Test func firstPressCountsRightAfterTheFirstPage() async {
        let rig = Rig(), owner = NormalOwner(rig)
        await rig.open(normal: true)
        rig.emit(.info)
        await rig.until { rig.submitted.count == 1 }
        // The meaning changes during the transfer, but the page looks the same.
        owner.token = 2
        #expect(rig.controller.normalMode && !rig.controller.normalInputReady)
        rig.emit(.ready)
        let time = now
        rig.emit(.key(2, true, at: time))
        rig.emit(.key(2, false))
        await rig.until { owner.keys.count == 2 }
        #expect(owner.keys == ["2+[2]", "2-[]"] && owner.times.first == time)
        #expect(owner.diagnosed == 0 && owner.cancels == 0 && rig.submitted.count == 1)
        #expect(rig.controller.normalInputReady)
        await rig.controller.shutdown()
        #expect(!rig.controller.normalMode && !rig.controller.normalInputReady)
    }

    @Test func diagnosisNeverReportsNormalInputOrShowsALockedPage() async {
        let rig = Rig(), owner = NormalOwner(rig)
        owner.lockedPage = rig.page
        await rig.start()
        rig.emit(.key(2, true))
        await rig.until { owner.diagnosed == 1 }
        #expect(!rig.controller.normalMode && !rig.controller.normalInputReady)
        rig.controller.confirmHeld(key: 2, started: 0) { owner.answers.append($0) }
        #expect(owner.answers == [false] && rig.questions.isEmpty)

        rig.session = .locked
        rig.send(.locked)
        rig.emit(.ready)
        await rig.run(2)
        #expect(rig.submitted.count == 2 && rig.submitted.last == Rig.black)
        #expect(!rig.controller.normalIsLocked)
        #expect(owner.keys.isEmpty && owner.cancels == 0)
        await rig.controller.shutdown()
        #expect(owner.cancels == 0)
    }

    @Test func redrawWaitsForTheRelease() async {
        let (rig, owner) = await start()
        rig.emit(.key(2, true))
        await rig.until { owner.keys.count == 1 }
        rig.page[0] = Rig.face("B")
        rig.controller.refresh()
        await rig.run(1)
        #expect(rig.submitted.count == 1 && owner.cancels == 0 && rig.controller.normalInputReady)
        rig.emit(.key(2, false))
        await rig.until { rig.submitted.count == 2 }
        #expect(owner.keys == ["2+[2]", "2-[]"] && owner.cancels == 0)
        #expect(!rig.controller.normalInputReady)
        await rig.controller.shutdown()
    }

    @Test func pressDuringEncodingKeepsItsRelease() async {
        let (rig, owner) = await start()
        rig.page[0] = Rig.face("B")
        // Queued before the page is encoded, so either the press or the transfer comes first.
        rig.emit(.key(2, true))
        rig.controller.refresh()
        await rig.settle()
        rig.emit(.key(2, false))
        await rig.until { rig.submitted.count == 2 }
        // Never a press without its release or a cancellation.
        #expect(owner.keys.isEmpty || owner.keys == ["2+[2]", "2-[]"])
        await rig.controller.shutdown()
    }

    @Test func newMeaningCancelsAHeldKey() async {
        let (rig, owner) = await start()
        rig.emit(.key(2, true))
        await rig.until { owner.keys.count == 1 }
        owner.token = 2
        #expect(!rig.controller.normalInputReady)
        rig.controller.refresh()
        #expect(owner.cancels == 1)
        rig.emit(.key(2, false))
        await rig.settle()
        #expect(owner.keys == ["2+[2]"])
        rig.emit(.key(2, true))
        await rig.until { owner.keys.count == 2 }
        #expect(owner.cancels == 1)

        // A release that finds a new meaning is not reported, either.
        owner.token = 3
        rig.emit(.key(2, false))
        await rig.until { owner.cancels == 2 }
        #expect(owner.keys.count == 2)
        await rig.controller.shutdown()
    }

    @Test func pressOnAStalePageIsDropped() async {
        let (rig, owner) = await start()
        owner.token = 2
        rig.page[0] = Rig.face("B")
        rig.emit(.key(2, true))
        rig.emit(.key(2, false))
        await rig.until { rig.submitted.count == 2 }
        #expect(owner.keys.isEmpty)
        rig.emit(.ready)
        rig.emit(.key(2, true))
        await rig.until { owner.keys == ["2+[2]"] }
        await rig.controller.shutdown()
    }

    @Test func lateReportsRunNothing() async {
        let (rig, owner) = await start()
        rig.emit(.key(2, true, at: now - 1))
        rig.emit(.key(2, false))
        await rig.until { owner.cancels == 1 }
        await rig.settle()
        #expect(owner.keys.isEmpty)

        rig.emit(.key(3, true))
        await rig.until { owner.keys == ["3+[3]"] }
        rig.emit(.key(3, false, at: now - 1))
        await rig.until { owner.cancels == 2 }
        #expect(owner.keys.count == 1)
        rig.emit(.key(3, true))
        await rig.until { owner.keys.count == 2 }
        await rig.controller.shutdown()
    }

    @Test func lockCancelsBlanksAndThenShowsOnlyTheLockedPage() async {
        let (rig, owner) = await start()
        owner.lockedPage = Array(repeating: nil, count: D200Controller.keyCount)
        owner.lockedPage?[1] = Rig.face("L")
        rig.emit(.key(2, true))
        await rig.until { owner.keys.count == 1 }

        rig.session = .locked
        rig.send(.locked)
        #expect(owner.cancels == 1 && rig.submitted.last == Rig.black && rig.submitted.count == 2)
        #expect(rig.controller.normalIsLocked && !rig.controller.normalInputReady)
        rig.emit(.key(2, false))
        await rig.run(1)
        // The black page comes first, and nothing follows before the answer.
        #expect(rig.submitted.count == 2 && owner.keys.count == 1)
        rig.emit(.ready)
        await rig.until { rig.submitted.count == 3 }
        #expect(rig.submitted.last == Data("-L------------".utf8))
        rig.emit(.ready)
        rig.emit(.key(1, true))
        rig.emit(.key(1, false))
        await rig.until { owner.keys.count == 3 }
        #expect(owner.keys.suffix(2) == ["1+[1]", "1-[]"] && rig.controller.normalInputReady)

        rig.session = .unlocked
        rig.send(.unlocked)
        #expect(owner.cancels == 2 && !rig.controller.normalIsLocked && !rig.controller.normalInputReady)
        rig.emit(.key(1, true))
        rig.emit(.key(1, false))
        await rig.until { rig.submitted.count == 4 }
        #expect(rig.submitted.last?.first == UInt8(ascii: "A") && owner.keys.count == 3)
        rig.emit(.ready)
        rig.emit(.key(2, true))
        await rig.until { owner.keys.count == 4 }
        await rig.controller.shutdown()
    }

    @Test func samePageWorksAgainAfterUnlocking() async {
        let (rig, owner) = await start()
        owner.lockedPage = rig.page
        rig.session = .locked
        rig.send(.locked)
        rig.emit(.ready)
        await rig.until { rig.submitted.count == 3 }
        rig.emit(.ready)
        await rig.until { rig.controller.normalInputReady }
        rig.session = .unlocked
        rig.send(.unlocked)
        await rig.until { rig.submitted.count == 4 }
        rig.emit(.ready)
        rig.emit(.key(2, true))
        await rig.until { owner.keys == ["2+[2]"] }
        await rig.controller.shutdown()
    }

    @Test func lockedScreenStaysBlackWithoutPermission() async {
        let (rig, owner) = await start()
        rig.session = .locked
        rig.send(.locked)
        rig.emit(.ready)
        await rig.run(1)
        owner.lockedPage = Array(repeating: nil, count: D200Controller.keyCount)
        await rig.run(1)
        rig.emit(.key(1, true))
        await rig.settle()
        #expect(rig.submitted.count == 2 && rig.submitted.last == Rig.black)
        #expect(owner.keys.isEmpty && rig.controller.connected)
        await rig.controller.shutdown()
    }

    @Test func registryLockCountsBeforeAnyNotice() async {
        let (rig, owner) = await start()
        rig.emit(.key(2, true))
        await rig.until { owner.keys.count == 1 }
        rig.session = .locked
        #expect(!rig.controller.normalInputReady)
        rig.emit(.key(2, false))
        await rig.until { owner.cancels == 1 }
        #expect(owner.keys.count == 1 && rig.submitted.last == Rig.black)
        await rig.controller.shutdown()
    }

    @Test func everyEndCancelsAtOnce() async {
        let ends: [@MainActor (Rig) -> Void] = [
            { $0.loseHelper() }, { $0.controller.disconnect() }, { $0.send(.sleeping) }, { $0.send(.leaving) }
        ]
        for end in ends {
            let (rig, owner) = await start()
            rig.emit(.key(2, true))
            await rig.until { owner.keys.count == 1 }
            end(rig)
            #expect(owner.cancels == 1 && !rig.controller.normalInputReady)
            rig.emit(.key(2, false))
            await rig.ended()
            #expect(owner.keys.count == 1 && owner.cancels == 1)
        }
    }

    @Test func releaseAfterTheLeaseRunsNothing() async {
        let (rig, owner) = await start()
        rig.emit(.key(2, true))
        await rig.until { owner.keys.count == 1 }
        rig.now += D200Controller.authorization
        #expect(!rig.controller.normalInputReady)
        rig.emit(.key(2, false))
        await rig.ended()
        #expect(owner.keys.count == 1 && owner.cancels == 1)
    }

    @Test func longHoldLastsWhileTheTransportIsHeard() async {
        let (rig, owner) = await start()
        rig.emit(.key(2, true))
        await rig.until { owner.keys.count == 1 }
        for _ in 0..<4 {
            await rig.run(2)
            rig.emit(.keepalive(0))
            await rig.settle()
        }
        #expect(owner.cancels == 0 && rig.controller.normalInputReady)
        rig.emit(.key(2, false))
        await rig.until { owner.keys == ["2+[2]", "2-[]"] }
        #expect(owner.cancels == 0)
        await rig.controller.shutdown()
    }

    @Test func silentTransportCancelsAHeldKeyWhileTheLeaseGoesOn() async {
        let (rig, owner) = await start()
        rig.emit(.key(2, true))
        await rig.until { owner.keys.count == 1 }
        rig.controller.confirmHeld(key: 2, started: owner.times[0]) { owner.answers.append($0) }
        let renewed = rig.authorizations.count
        await rig.run(D200Controller.silenceLimit + 1)
        #expect(owner.cancels == 1 && owner.answers == [false])
        #expect(rig.authorizations.count > renewed && rig.controller.connected && !rig.log.contains("stop"))

        // The release was only late. It runs nothing, but the next press counts.
        rig.emit(.key(2, false))
        await rig.settle()
        #expect(owner.keys == ["2+[2]"])
        rig.emit(.key(2, true))
        rig.emit(.key(2, false))
        await rig.until { owner.keys.count == 3 }
        #expect(owner.cancels == 1)
        await rig.controller.shutdown()
    }

    @Test func firstEventAfterASilenceDoesNotHideIt() async {
        // Made only when sent. An old release would be cancelled for its age, not for the silence.
        let events: [() -> D200Transport.Event] = [{ .key(2, false) }, { .keepalive(0) }]
        for event in events {
            let (rig, owner) = await start()
            rig.emit(.key(2, true))
            await rig.until { owner.keys.count == 1 }
            // Before the next poll, and while the lease is still valid.
            rig.emit(event(), after: D200Controller.silenceLimit)
            await rig.until { owner.cancels == 1 }
            await rig.settle()
            #expect(owner.keys == ["2+[2]"] && owner.cancels == 1 && rig.controller.connected)
            await rig.controller.shutdown()
        }
    }

    @Test func holdIsConfirmedOnlyWhileTheKeyIsDownAlone() async throws {
        let (rig, owner) = await start()
        func ask(_ key: Int, _ started: TimeInterval) {
            rig.controller.confirmHeld(key: key, started: started) { owner.answers.append($0) }
        }
        rig.emit(.key(2, true))
        await rig.until { owner.times.count == 1 }
        let started = try #require(owner.times.last)
        ask(3, started)
        ask(2, started - 1)
        #expect(owner.answers == [false, false] && rig.questions.isEmpty)

        // The IDs count up from 1.
        ask(2, started)
        #expect(owner.answers.count == 2 && rig.questions == [1])
        rig.emit(.holding(1, true))
        await rig.until { owner.answers.count == 3 }
        #expect(owner.answers.last == true)

        // The reports may not have been read completely.
        ask(2, started)
        rig.emit(.holding(2, false))
        await rig.until { owner.answers.count == 4 }
        #expect(owner.answers.last == false)

        // Released before the answer.
        ask(2, started)
        rig.emit(.key(2, false))
        rig.emit(.holding(3, true))
        await rig.until { owner.answers.count == 5 }
        #expect(owner.answers.last == false && owner.keys.last == "2-[]")

        // A lock answers at once, and a late answer changes nothing.
        rig.emit(.key(2, true))
        await rig.until { owner.times.count == 3 }
        let again = try #require(owner.times.last)
        ask(2, again)
        rig.session = .locked
        rig.send(.locked)
        #expect(owner.answers.count == 6 && owner.answers.last == false)
        rig.emit(.holding(4, true))
        await rig.settle()
        #expect(owner.answers.count == 6 && rig.questions == [1, 2, 3, 4])
        await rig.controller.shutdown()
    }

    @Test func recoveryKeepsThePurpose() async {
        let (rig, owner) = await start()
        rig.controller.autoRecover = true
        rig.emit(.failed(0x1000_0003))
        await rig.until { rig.log.last == "release" }
        #expect(owner.cancels == 1)
        await rig.until { rig.controller.status.contains("기다리는 중") }
        #expect(rig.controller.normalMode && !rig.controller.normalInputReady && !rig.controller.normalIsLocked)
        await rig.run(4)
        await rig.until { rig.links == 2 }
        #expect(rig.controller.normalMode)
        await rig.controller.shutdown()
    }

    @Test(arguments: [true, false])
    func waitingRecoveryTellsItsPurposeUntilItEnds(_ normal: Bool) async {
        let rig = Rig()
        rig.controller.autoRecover = true
        await rig.start(normal: normal)
        rig.bus.set(nil)
        rig.emit(.failed(0x1000_0003))
        await rig.until { rig.controller.status.contains("기다리는 중") }
        #expect(rig.controller.isActive && rig.controller.normalMode == normal)
        rig.controller.disconnect()
        #expect(!rig.controller.isActive && !rig.controller.normalMode)
    }

    @Test func changingValuesLeaveTimeForKeys() async {
        let rig = Rig(), owner = NormalOwner(rig)
        rig.page[0]?.value = "1"
        await rig.start(normal: true)
        rig.page[0]?.value = "2"
        await rig.run(D200Controller.valueSpacing - 2)
        #expect(rig.submitted.count == 1 && rig.controller.normalInputReady)
        rig.emit(.key(2, true))
        rig.emit(.key(2, false))
        await rig.until { owner.keys == ["2+[2]", "2-[]"] }
        #expect(rig.submitted.count == 1)
        // The poll alone brings the value to the screen.
        await rig.run(3)
        await rig.until { rig.submitted.count == 2 }
        rig.emit(.ready)
        await rig.until { rig.controller.normalInputReady }
        await rig.controller.shutdown()
    }

    @Test func otherChangesDoNotWaitForTheValues() async {
        let changes: [@MainActor (Rig, NormalOwner) -> Void] = [
            { rig, _ in rig.page[0]?.state = "꺼짐" },
            // The value may no longer be shown.
            { rig, _ in rig.page[0]?.value = nil },
            { rig, _ in rig.page[1] = Rig.face("B") },
            { rig, owner in
                rig.page[0]?.value = "2"
                owner.token = 2
            }
        ]
        for change in changes {
            let rig = Rig(), owner = NormalOwner(rig)
            rig.page[0]?.value = "1"
            await rig.start(normal: true)
            change(rig, owner)
            rig.controller.refresh()
            await rig.until { rig.submitted.count == 2 }
            await rig.controller.shutdown()
        }
    }
}
