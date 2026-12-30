import AppKit
import DeckGuardShared
import Foundation
import Testing
@testable import ColaDeck

/// Records what the notice would do. No window, System Settings or Finder.
@MainActor
private final class Desk {
    var opens = true
    var outcome = D200GuardFile.Outcome.shown
    private(set) var log: [String] = []
    private(set) var announced: [String] = []
    var app = D200Access.unknown
    var guardAccess = D200Access.unknown
    /// Keeps the questions for Guard open until the test answers them.
    var holdsGuard = false
    var waiting: [CheckedContinuation<D200Access, Never>] = []
    private(set) var guardChecks = 0
    private(set) var requests = 0

    private func askGuard() async -> D200Access {
        guardChecks += 1
        guard holdsGuard else { return guardAccess }
        return await withCheckedContinuation { waiting.append($0) }
    }

    func waitForQuestions(_ count: Int) async {
        while waiting.count < count { await Task.yield() }
    }

    func notice() -> D200PermissionNotice {
        D200PermissionNotice(effects: .init(
            open: { self.log.append($0.absoluteString); return self.opens },
            reveal: { self.log.append("guard"); return self.outcome },
            show: { _ in self.log.append("show") },
            close: { self.log.append("close") },
            announce: { self.announced.append($0) },
            monitoring: D200Monitoring(appStatus: { self.app },
                                       guardStatus: { await self.askGuard() },
                                       request: { self.requests += 1 })))
    }

    func click(_ button: NSButton) throws {
        let target = try #require(button.target as? NSObject)
        _ = target.perform(try #require(button.action), with: button)
    }
}

@MainActor
struct D200PermissionNoticeTests {
    private static let link = "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"

    @Test func opensNothingBeforeAClickAndStaysForBothButtons() throws {
        let desk = Desk(), notice = desk.notice()
        #expect(desk.log.isEmpty)
        notice.present()
        #expect(desk.log == ["show"])
        #expect(desk.announced == [D200PermissionNotice.heading])

        try desk.click(notice.view.settingsButton)
        try desk.click(notice.view.guardButton)
        try desk.click(notice.view.settingsButton)
        #expect(desk.log == ["show", Self.link, "guard", Self.link])
        #expect(notice.view.problem.isEmpty)

        try desk.click(notice.view.closeButton)
        #expect(desk.log.last == "close")
    }

    @Test func noButtonAnswersToAKey() {
        let desk = Desk(), view = desk.notice().view
        let buttons = [view.settingsButton, view.guardButton, view.closeButton, view.requestButton]
        #expect(buttons.map(\.title) == ["설정 열기", "Guard 위치 보기", "닫기", "ColaDeck 권한 요청…"])
        #expect(buttons.allSatisfy { $0.keyEquivalent.isEmpty })
        #expect(view.acceptsFirstResponder)
    }

    @Test func failuresAreExplainedTogetherAndClearedNextTime() throws {
        let desk = Desk(), notice = desk.notice()
        desk.opens = false
        desk.outcome = .unverified
        notice.present()
        try desk.click(notice.view.settingsButton)
        #expect(notice.view.problem.contains("개인정보 보호 및 보안 > 입력 모니터링"))
        try desk.click(notice.view.guardButton)
        #expect(notice.view.problem.contains(D200PermissionNotice.settingsFailure))
        #expect(notice.view.problem.contains(D200PermissionNotice.guardUnverified))

        desk.outcome = .finderFailed
        try desk.click(notice.view.guardButton)
        #expect(notice.view.problem.contains(D200PermissionNotice.finderFailure))
        #expect(!notice.view.problem.contains(D200PermissionNotice.guardUnverified))
        #expect(!desk.log.contains("close"))

        notice.present()
        #expect(notice.view.problem.isEmpty)
    }

    @Test func doesNotClaimToKnowWhoNeedsAccess() {
        #expect(D200PermissionNotice.message.contains("확인할 수 없습니다"))
        #expect(!D200PermissionNotice.message.contains("Guard"))
        #expect(!D200PermissionNotice.message.contains("ColaDeck"))
        #expect(D200PermissionNotice.message.contains("직접 다시 연결"))
        #expect(D200PermissionNotice.requestScope.contains("모든 키보드 입력"))
    }

    @Test func showsBothStatusesApartWithoutRequesting() async {
        let desk = Desk(), notice = desk.notice()
        desk.app = .granted
        desk.guardAccess = .denied
        notice.present()
        #expect(notice.view.appStatus == D200Access.granted.label)
        #expect(notice.view.guardStatus == D200PermissionNotice.checking)
        await notice.guardCheck?.value
        #expect(notice.view.appStatus == D200Access.granted.label)
        #expect(notice.view.guardStatus == D200Access.denied.label)
        #expect(desk.requests == 0)
    }

    @Test func requestsOnceEvenIfTheStatusStaysUnknown() throws {
        let desk = Desk(), notice = desk.notice()
        notice.present()
        #expect(notice.view.requestButton.isEnabled)
        #expect(notice.view.requestHint.isEmpty)
        try desk.click(notice.view.requestButton)
        try desk.click(notice.view.requestButton)
        #expect(desk.requests == 1)
        #expect(!notice.view.requestButton.isEnabled)
        #expect(notice.view.requestHint == D200PermissionNotice.requestUnavailable)

        notice.close()
        notice.present()
        try desk.click(notice.view.requestButton)
        #expect(desk.requests == 1)
        #expect(!notice.view.requestButton.isEnabled)
        #expect(desk.log == ["show", "close", "show"])
    }

    @Test(arguments: [D200Access.denied, .granted, .unavailable])
    func requestsOnlyWhileUnknown(_ access: D200Access) throws {
        let desk = Desk(), notice = desk.notice()
        // Changed after the button was shown as available.
        notice.present()
        desk.app = access
        try desk.click(notice.view.requestButton)
        #expect(desk.requests == 0)
        #expect(!notice.view.requestButton.isEnabled)
        #expect(notice.view.appStatus == access.label)
        #expect(notice.view.requestHint.isEmpty == (access == .granted))
    }

    @Test func returningToTheAppChecksAgainOnlyWhileVisible() async {
        let desk = Desk(), notice = desk.notice()
        notice.appBecameActive()
        #expect(notice.guardCheck == nil)
        notice.present()
        await notice.guardCheck?.value
        desk.app = .granted
        desk.guardAccess = .granted
        notice.appBecameActive()
        await notice.guardCheck?.value
        #expect(notice.view.appStatus == D200Access.granted.label)
        #expect(notice.view.guardStatus == D200Access.granted.label)
        #expect(desk.guardChecks == 2)

        notice.windowClosed()
        notice.appBecameActive()
        #expect(notice.guardCheck == nil)
        #expect(desk.guardChecks == 2)
        #expect(desk.requests == 0)
    }

    @Test func ignoresAnswersOfAnEarlierCheck() async {
        let desk = Desk(), notice = desk.notice()
        desk.holdsGuard = true
        notice.present()
        let first = notice.guardCheck
        await desk.waitForQuestions(1)
        notice.appBecameActive()
        let second = notice.guardCheck
        await desk.waitForQuestions(2)
        desk.waiting[1].resume(returning: .denied)
        await second?.value
        desk.waiting[0].resume(returning: .granted)
        await first?.value
        #expect(notice.view.guardStatus == D200Access.denied.label)
    }

    @Test(arguments: [true, false])
    func ignoresAnswersAfterClosing(_ withWindowButton: Bool) async {
        let desk = Desk(), notice = desk.notice()
        desk.holdsGuard = true
        notice.present()
        let pending = notice.guardCheck
        await desk.waitForQuestions(1)
        if withWindowButton { notice.windowClosed() } else { notice.close() }
        desk.waiting[0].resume(returning: .granted)
        await pending?.value
        #expect(notice.view.guardStatus == D200PermissionNotice.checking)
    }
}

@MainActor
private final class FakeFinder {
    var works = true
    var checked: [String] = []
    var selected: [String] = []

    func select(_ path: String) -> Bool {
        selected.append(path)
        return works
    }
}

/// Uses throwaway folders. Finder and the signature check are replaced.
@MainActor
struct D200GuardFileTests {
    private struct Unsigned: Error {}
    private static let folder = "Contents/Library/LaunchServices"
    private let files = FileManager.default

    /// Calls the body with an app folder that contains a helper, inside a folder of its own.
    private func withApp(_ body: (_ app: URL, _ root: URL) throws -> Void) throws {
        let root = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? files.removeItem(at: root) }
        let app = root.appending(path: "ColaDeck.app", directoryHint: .isDirectory)
        let services = app.appending(path: Self.folder, directoryHint: .isDirectory)
        try files.createDirectory(at: services, withIntermediateDirectories: true)
        try Data("helper".utf8).write(to: services.appending(path: DeckGuard.helperID))
        try body(app, root)
    }

    @Test func selectsOnlyTheCheckedHelper() throws {
        try withApp { app, _ in
            let finder = FakeFinder()
            let file = D200GuardFile(bundle: { app }, requirement: { "rule" }, satisfies: { url, rule in
                finder.checked.append(url.path(percentEncoded: false))
                return rule == "rule"
            }, select: { finder.select($0) })
            #expect(file.reveal() == .shown)
            #expect(finder.selected.count == 1 && finder.selected == finder.checked)
            let end = "/ColaDeck.app/\(Self.folder)/\(DeckGuard.helperID)"
            #expect(finder.selected.first?.hasSuffix(end) == true)
            finder.works = false
            #expect(file.reveal() == .finderFailed)
        }
    }

    @Test func refusesReplacementDuringSignatureCheck() throws {
        try withApp { app, _ in
            let finder = FakeFinder()
            let file = D200GuardFile(bundle: { app }, requirement: { "rule" }, satisfies: { url, _ in
                do {
                    try Data("replacement".utf8).write(to: url, options: .atomic)
                } catch { Issue.record("Could not replace fixture: \(error)") }
                return true
            }, select: finder.select)
            #expect(file.reveal() == .unverified)
            #expect(finder.selected.isEmpty)
        }
    }

    @Test func refusesWithoutAValidSignature() throws {
        try withApp { app, _ in
            let finder = FakeFinder()
            var file = D200GuardFile(bundle: { app }, requirement: { "rule" }, satisfies: { _, _ in false },
                                     select: { finder.select($0) })
            #expect(file.reveal() == .unverified)
            file.satisfies = { _, _ in true }
            file.requirement = { throw Unsigned() }
            #expect(file.reveal() == .unverified)
            #expect(finder.selected.isEmpty)
        }
    }

    @Test func realCheckRefusesAnUnsignedFile() throws {
        let rule = try #require(PeerRequirement.text(identifier: DeckGuard.helperID, team: "ABCDE12345"))
        try withApp { app, _ in
            let helper = try #require(D200GuardFile.locate(in: app))
            #expect(!D200GuardFile.isSigned(helper, as: rule))
            #expect(!D200GuardFile.isSigned(helper, as: "not a requirement"))
        }
    }

    @Test(arguments: ["Contents", "Contents/Library", "Contents/Library/LaunchServices",
                      "Contents/Library/LaunchServices/\(DeckGuard.helperID)"])
    func refusesALinkAtEveryStep(_ step: String) throws {
        try withApp { app, root in
            #expect(D200GuardFile.locate(in: app) != nil)
            let original = app.appending(path: step), moved = root.appending(path: "moved")
            try files.moveItem(at: original, to: moved)
            #expect(D200GuardFile.locate(in: app) == nil)
            try files.createSymbolicLink(at: original, withDestinationURL: moved)
            #expect(D200GuardFile.locate(in: app) == nil)
        }
    }

    @Test func refusesAFolderInPlaceOfTheHelper() throws {
        try withApp { app, _ in
            let helper = app.appending(path: "\(Self.folder)/\(DeckGuard.helperID)")
            try files.removeItem(at: helper)
            try files.createDirectory(at: helper, withIntermediateDirectories: false)
            #expect(D200GuardFile.locate(in: app) == nil)
        }
    }
}
