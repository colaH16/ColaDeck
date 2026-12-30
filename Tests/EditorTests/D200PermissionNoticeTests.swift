import AppKit
import DeckGuardShared
import Foundation
import Security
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
    var restarts = true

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
                                       request: { self.requests += 1 }),
            restart: { self.log.append("restart"); return self.restarts }))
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
        let buttons = [view.settingsButton, view.guardButton, view.closeButton, view.requestButton, view.restartButton]
        #expect(buttons.map(\.title) == ["설정 열기", "헬퍼 위치 보기", "닫기", "ColaDeck 권한 요청…", "ColaDeck 재시작"])
        #expect(buttons.allSatisfy { $0.keyEquivalent.isEmpty })
        #expect(view.restartButton.bezelColor == .systemBlue)
        #expect(view.acceptsFirstResponder)
        #expect(view.fittingSize.width <= 440)
    }

    @Test func restartsOnlyAfterAClickAndExplainsAFailure() async throws {
        let desk = Desk(), notice = desk.notice()
        notice.restart()
        notice.present()
        desk.app = .granted
        desk.guardAccess = .granted
        notice.appBecameActive()
        await notice.guardCheck?.value
        #expect(desk.log == ["show"])

        try desk.click(notice.view.restartButton)
        #expect(desk.log == ["show", "restart"])
        #expect(notice.view.problem.isEmpty)
        desk.restarts = false
        try desk.click(notice.view.restartButton)
        #expect(notice.view.problem == D200PermissionNotice.restartFailure)
        #expect(desk.announced.last == D200PermissionNotice.restartFailure)

        notice.close()
        try desk.click(notice.view.restartButton)
        #expect(desk.log == ["show", "restart", "restart", "close"])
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

    @Test func namesTheStepsTheScopeAndTheLimits() {
        #expect(D200PermissionNotice.steps == ["1. 설정 열기 (입력 모니터링)",
                                               "2. ColaDeck과 헬퍼(ColaDeck Guard) 추가·허용",
                                               "3. 권한을 바꿨다면 ColaDeck 재시작"])
        for text in ["다른 앱", "이 Mac의 모든 키보드 입력", "각각 확인", "독점은 실패할 수 있습니다"] {
            #expect(D200PermissionNotice.requestScope.contains(text), "\(text)")
        }
        for text in ["정상 종료", "약 20초", "D200을 직접 연결"] {
            #expect(D200PermissionNotice.restartNote.contains(text), "\(text)")
        }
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
    private static let helper = "Contents/Library/LaunchServices/ColaDeck Guard.app"
    nonisolated private static let folderSteps = [
        "Contents", "Contents/Library", "Contents/Library/LaunchServices",
        "Contents/Library/LaunchServices/ColaDeck Guard.app",
        "Contents/Library/LaunchServices/ColaDeck Guard.app/Contents",
        "Contents/Library/LaunchServices/ColaDeck Guard.app/Contents/MacOS",
        "Contents/Library/LaunchServices/ColaDeck Guard.app/Contents/_CodeSignature"
    ]
    nonisolated private static let fileSteps = [
        "Contents/Library/LaunchServices/ColaDeck Guard.app/Contents/Info.plist",
        "Contents/Library/LaunchServices/ColaDeck Guard.app/Contents/MacOS/ColaDeck Guard",
        "Contents/Library/LaunchServices/ColaDeck Guard.app/Contents/_CodeSignature/CodeResources"
    ]
    private let files = FileManager.default

    /// Calls the body with an app folder that contains a helper app, inside a folder of its own.
    private func withApp(_ body: (_ app: URL, _ root: URL) throws -> Void) throws {
        let root = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? files.removeItem(at: root) }
        let app = root.appending(path: "ColaDeck.app", directoryHint: .isDirectory)
        for step in Self.folderSteps {
            try files.createDirectory(at: app.appending(path: step), withIntermediateDirectories: true)
        }
        for step in Self.fileSteps { try Data("helper".utf8).write(to: app.appending(path: step)) }
        try body(app, root)
    }

    /// Everything but the place counts as valid.
    private func reveal(_ app: URL, _ finder: FakeFinder,
                        whileChecking change: @escaping @MainActor () throws -> Void = {}) -> D200GuardFile.Outcome {
        D200GuardFile(bundle: { app }, requirement: { "rule" }, satisfies: { url, _ in
            finder.checked.append(url.path(percentEncoded: false))
            do { try change() } catch { Issue.record("Could not change the fixture: \(error)") }
            return true
        }, select: { finder.select($0) }).reveal()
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
            #expect(finder.selected.first?.hasSuffix("/ColaDeck.app/\(Self.helper)") == true)
            finder.works = false
            #expect(file.reveal() == .finderFailed)
        }
    }

    @Test(arguments: fileSteps, [true, false])
    func refusesAChangedFileDuringSignatureCheck(_ step: String, _ replaced: Bool) throws {
        try withApp { app, _ in
            let finder = FakeFinder()
            let outcome = reveal(app, finder) {
                try Data("replacement".utf8).write(to: app.appending(path: step), options: replaced ? .atomic : [])
            }
            #expect(outcome == .unverified)
            #expect(finder.checked.count == 1 && finder.selected.isEmpty)
        }
    }

    @Test(arguments: folderSteps)
    func refusesAReplacedFolderDuringSignatureCheck(_ step: String) throws {
        try withApp { app, root in
            let finder = FakeFinder()
            let outcome = reveal(app, finder) {
                let original = app.appending(path: step), moved = root.appending(path: "moved")
                try files.moveItem(at: original, to: moved)
                try files.copyItem(at: moved, to: original)
            }
            #expect(outcome == .unverified)
            #expect(finder.checked.count == 1 && finder.selected.isEmpty)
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

    @Test func realCheckRefusesAnUnsignedApp() throws {
        let rule = try #require(PeerRequirement.text(identifier: DeckGuard.helperID, team: "ABCDE12345"))
        try withApp { app, _ in
            let helper = app.appending(path: Self.helper)
            #expect(!D200GuardFile.isSigned(helper, as: rule))
            #expect(!D200GuardFile.isSigned(helper, as: "not a requirement"))
        }
    }

    @Test func signedInformationMustDescribeTheHelper() throws {
        try withApp { app, _ in
            let helper = app.appending(path: Self.helper)
            let main = app.appending(path: Self.fileSteps[1])
            func describes(identifier: String = DeckGuard.helperID, bundle: String? = DeckGuard.helperID,
                           executable: String? = DeckGuard.helperExecutable, at file: URL? = nil) -> Bool {
                var plist: [String: Any] = [:]
                plist["CFBundleIdentifier"] = bundle
                plist["CFBundleExecutable"] = executable
                return D200GuardFile.describesHelper([
                    kSecCodeInfoIdentifier as String: identifier,
                    kSecCodeInfoPList as String: plist,
                    kSecCodeInfoMainExecutable as String: file ?? main
                ], at: helper)
            }
            #expect(describes())
            #expect(!describes(identifier: DeckGuard.appID))
            #expect(!describes(bundle: DeckGuard.appID) && !describes(bundle: nil))
            #expect(!describes(executable: "DeckGuard") && !describes(executable: nil))
            #expect(!describes(at: app.appending(path: Self.fileSteps[0])))
            #expect(!D200GuardFile.describesHelper([:], at: helper))
        }
    }

    @Test(arguments: folderSteps + fileSteps)
    func refusesAMissingItemOrALinkAtEveryStep(_ step: String) throws {
        try withApp { app, root in
            let finder = FakeFinder()
            #expect(reveal(app, finder) == .shown)
            finder.checked = []
            finder.selected = []
            let original = app.appending(path: step), moved = root.appending(path: "moved")
            try files.moveItem(at: original, to: moved)
            #expect(reveal(app, finder) == .unverified)
            try files.createSymbolicLink(at: original, withDestinationURL: moved)
            #expect(reveal(app, finder) == .unverified)
            #expect(finder.checked.isEmpty && finder.selected.isEmpty)
        }
    }

    @Test(arguments: fileSteps)
    func refusesHardLinksAndFoldersInPlaceOfFiles(_ step: String) throws {
        try withApp { app, root in
            let finder = FakeFinder()
            let file = app.appending(path: step), other = root.appending(path: "other")
            // macOS can refuse to link a file inside an app, so link outside and move one in.
            let linked = root.appending(path: "linked")
            try Data("helper".utf8).write(to: linked)
            try files.linkItem(at: linked, to: other)
            try files.removeItem(at: file)
            try files.moveItem(at: linked, to: file)
            #expect(reveal(app, finder) == .unverified)
            try files.removeItem(at: other)
            #expect(reveal(app, finder) == .shown)
            finder.selected = []
            try files.removeItem(at: file)
            try files.createDirectory(at: file, withIntermediateDirectories: false)
            #expect(reveal(app, finder) == .unverified)
            #expect(finder.selected.isEmpty)
        }
    }

    /// The raw helper of builds before 29.
    @Test func refusesTheOldLayout() throws {
        try withApp { app, _ in
            let finder = FakeFinder()
            try files.removeItem(at: app.appending(path: Self.helper))
            try Data("helper".utf8).write(
                to: app.appending(path: "Contents/Library/LaunchServices/\(DeckGuard.helperID)"))
            #expect(reveal(app, finder) == .unverified)
            #expect(finder.checked.isEmpty && finder.selected.isEmpty)
        }
    }
}
