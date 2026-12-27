import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// AC-055. No real processes, timers, workspace events, launches or termination requests.
@MainActor
private final class QuitRig {
    var target = AppTarget(path: "/Apps/Demo.app", bundleID: "test.demo", identity: "fixture")
    var session = ConsoleSession.unlocked
    var count = 1
    var process: ShortcutSnapshot? = ShortcutSnapshot(pid: 123456, launched: Date(timeIntervalSince1970: 1))
    var bundleID: String? = "test.demo"
    var path: String? = "/Apps/Demo.app"
    var changedOnDisk = false
    var duringVerification: (QuitRig) -> Void = { _ in }
    var current = true
    var accepts = true
    var exited = false
    var exitAfter: Int?
    var requests = 0
    var checks = 0
    var pauses = 0

    func run(screen: ConsoleSession = .unlocked,
             report: @escaping @MainActor (AppQuitDispatch.Result) -> Void = { _ in Issue.record("Unexpected result") })
        -> AppQuitDispatch.Outcome {
        let dispatch = AppQuitDispatch(session: { self.session }, running: { id in
            #expect(id == self.target.bundleID)
            self.checks += 1
            let app = QuitRecipient(process: self.process, bundleID: self.bundleID, path: self.path,
                                    isTerminated: { self.exited }, terminate: {
                self.requests += 1
                return self.accepts
            })
            return Array(repeating: app, count: self.count)
        }, verify: { target, path in
            #expect(target == self.target)
            self.duringVerification(self)
            return self.changedOnDisk ? nil : path
        }, pause: {
            self.pauses += 1
            if self.exitAfter == self.pauses { self.exited = true }
        })
        return dispatch.run(target, screen: screen, isCurrent: { self.current }, report: report)
    }
}

@MainActor
struct AppQuitDispatchTests {
    // AC-029, AC-055. Acceptance alone never means that an application actually quit.
    @Test(arguments: [true, false]) func observesOnlyAcceptedRequests(_ exits: Bool) async {
        let rig = QuitRig()
        rig.exitAfter = exits ? 2 : nil
        let result = await withCheckedContinuation { continuation in
            let outcome = rig.run { continuation.resume(returning: $0) }
            #expect(outcome == .requested)
            #expect(rig.requests == 1 && rig.pauses == 0)
            if outcome != .requested { continuation.resume(returning: .unconfirmed) }
        }
        #expect(result == (exits ? .terminated : .unconfirmed))
        #expect(rig.pauses == (exits ? 2 : 20))
        #expect(rig.requests == 1 && rig.checks == 2)
    }

    // AC-055. A refused request is never retried or observed as a pending quit.
    @Test func refused() {
        let rig = QuitRig()
        rig.accepts = false
        #expect(rig.run() == .failed(.refused))
        #expect(rig.requests == 1 && rig.pauses == 0)
    }

    // AC-055. Same ID at another path, same path under another ID, ambiguity and self all fail closed.
    @Test func unverifiedRecipientsAreNeverAsked() {
        let cases: [(QuitRig) -> Void] = [
            { $0.count = 0 }, { $0.count = 2 }, { $0.process = nil }, { $0.path = nil }, { $0.bundleID = nil },
            { $0.exited = true }, { $0.changedOnDisk = true }, { $0.path = "/Applications/Safari.app" },
            { $0.bundleID = "com.apple.Safari" }, { $0.process = ShortcutSnapshot(pid: getpid(), launched: Date()) },
            { $0.duringVerification = { $0.count = 2 } }, { $0.duringVerification = { $0.exited = true } },
            { $0.duringVerification = { $0.process = ShortcutSnapshot(pid: 123456, launched: Date()) } },
            { $0.duringVerification = { $0.path = "/Moved.app" } }
        ]
        for setup in cases {
            let rig = QuitRig()
            setup(rig)
            guard case .failed = rig.run() else {
                Issue.record("Expected refusal")
                continue
            }
            #expect(rig.requests == 0 && rig.pauses == 0)
        }
    }

    // AC-055. Neither Safari nor its generic template can stand in for an individual web app.
    @Test func webAppNeverQuitsTheBrowser() {
        let rig = QuitRig()
        rig.target = AppTarget(path: "/Apps/Demo.app", bundleID: "com.apple.Safari.WebApp." + UUID().uuidString,
                               identity: "fixture", isWebApp: true)
        rig.bundleID = "com.apple.Safari"
        #expect(rig.run() == .failed(.changed))
        rig.bundleID = "com.apple.Safari.WebApp"
        #expect(rig.run() == .failed(.changed))
        rig.bundleID = rig.target.bundleID
        rig.path = "/Applications/Safari.app"
        #expect(rig.run() == .failed(.changed))
        #expect(rig.requests == 0)
    }

    // AC-029, AC-055. Both the rendered screen and the live console must allow the request.
    @Test(arguments: [ConsoleSession.locked, .unknown]) func sessionAndCancellation(_ session: ConsoleSession) {
        let rig = QuitRig()
        #expect(rig.run(screen: session) == .ignored)
        rig.session = session
        #expect(rig.run() == .ignored)
        #expect(rig.checks == 0)
        rig.session = .unlocked
        rig.duringVerification = { $0.session = session }
        #expect(rig.run() == .ignored)
        rig.session = .unlocked
        rig.duringVerification = { $0.current = false }
        #expect(rig.run() == .ignored)
        #expect(rig.requests == 0)
    }
}
