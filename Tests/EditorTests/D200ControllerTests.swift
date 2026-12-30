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

/// Everything around the controller. Time passes only in `run`.
@MainActor
private final class Rig {
    var now: TimeInterval = 1000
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

    init(brokenBoard: Bool = false) {
        page[0] = Self.face("A")
        bus.set(Self.found())
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        controller = D200Controller(environment: environment(), diagnostics: D200Diagnostics(base: directory))
        controller.configure(editor: Self.editor(broken: brokenBoard)) { [weak self] in self?.page ?? [] }
        controller.onPermissionDenied = { [weak self] in
            guard let self else { return }
            denials.append(!controller.busy && !controller.connected && !controller.canDisconnect)
        }
    }

    private func environment() -> D200Controller.Environment {
        let bus = self.bus
        return D200Controller.Environment(
            now: { self.now },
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
                    discardPending: { self.discardQueued })
            },
            render: { faces in faces.map { Data(($0?.tile.title ?? "-").utf8) } },
            archive: { $0.reduce(Data(), +) },
            pause: { seconds in
                let end = self.now + seconds
                while self.now < end { try await Task.sleep(for: .milliseconds(1)) }
            },
            observe: { handler in
                self.notify = handler
                return { self.notify = nil }
            })
    }

    static let black = Data(repeating: UInt8(ascii: "-"), count: D200Controller.keyCount)

    func emit(_ event: D200Transport.Event, link: Int? = nil) { emits[link ?? emits.count - 1](event) }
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

    func open() async {
        let count = links
        controller.connect()
        await until { self.links == count + 1 }
    }

    /// Connected, with the first page shown.
    func start() async {
        await open()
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
