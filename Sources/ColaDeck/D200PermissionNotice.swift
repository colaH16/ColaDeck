import Accessibility
import AppKit
import Darwin
import DeckGuardShared
import Security

// MARK: - Helper file

/// One open item of the bundle. Staying open keeps its inode from being reused.
private final class PinnedItem {
    struct Identity: Equatable {
        let device: dev_t
        let inode: ino_t
        let seconds: Int
        let nanoseconds: Int
    }

    let identity: Identity
    private let descriptor: Int32

    /// Nil if any part of the path is a link, the kind is wrong or a file has another hard link.
    init?(_ path: String, isFolder: Bool) {
        let descriptor = Darwin.open(path, O_EVTONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == (isFolder ? S_IFDIR : S_IFREG),
              isFolder || info.st_nlink == 1 else {
            Darwin.close(descriptor)
            return nil
        }
        self.descriptor = descriptor
        identity = Identity(device: info.st_dev, inode: info.st_ino,
                            seconds: info.st_ctimespec.tv_sec, nanoseconds: info.st_ctimespec.tv_nsec)
    }

    deinit { Darwin.close(descriptor) }
}

/// Shows the helper app inside the running app in Finder, but only after its place and signature were checked.
/// Never runs it.
@MainActor
struct D200GuardFile {
    enum Outcome { case shown, unverified, finderFailed }

    var bundle: @MainActor () -> URL
    /// Throws unless the running app itself is signed by a Developer ID team.
    var requirement: @MainActor () throws -> String
    var satisfies: @MainActor (URL, String) -> Bool
    var select: @MainActor (String) -> Bool

    static func live() -> Self {
        Self(bundle: { Bundle.main.bundleURL },
             requirement: { try PeerRequirement.forPeer(DeckGuard.helperID, ownID: DeckGuard.appID) },
             satisfies: { D200GuardFile.isSigned($0, as: $1) },
             select: { NSWorkspace.shared.selectFile($0, inFileViewerRootedAtPath: "") })
    }

    func reveal() -> Outcome {
        // Pin the original items while Security evaluates the signature. Finder accepts a path,
        // so check every item again immediately before selecting.
        guard let root = Self.resolve(bundle()), let original = Self.pin(root),
              let rule = try? requirement() else { return .unverified }
        defer { withExtendedLifetime(original) {} }
        let path = root + "/" + DeckGuard.helperBundle
        guard satisfies(URL(filePath: path, directoryHint: .notDirectory), rule),
              let current = Self.pin(root), current.map(\.identity) == original.map(\.identity) else {
            return .unverified
        }
        return select(path) ? .shown : .finderFailed
    }

    nonisolated private static func resolve(_ url: URL) -> String? {
        guard url.isFileURL, let resolved = realpath(url.path(percentEncoded: false), nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Opens every folder from the main app to the helper's executable and the files that identify the helper.
    /// Without links on the way, the path cannot lead out of the bundle.
    nonisolated private static func pin(_ root: String) -> [PinnedItem]? {
        let helper = root + "/" + DeckGuard.helperBundle
        let folders = [root, root + "/Contents", root + "/Contents/Library", root + "/Contents/Library/LaunchServices",
                       helper, helper + "/Contents", helper + "/Contents/MacOS", helper + "/Contents/_CodeSignature"]
        let files = [helper + "/Contents/Info.plist", helper + "/Contents/MacOS/" + DeckGuard.helperExecutable,
                     helper + "/Contents/_CodeSignature/CodeResources"]
        let items = folders.compactMap { PinnedItem($0, isFolder: true) }
            + files.compactMap { PinnedItem($0, isFolder: false) }
        return items.count == folders.count + files.count ? items : nil
    }

    /// The rule names the Developer ID team. The signed Info.plist must also describe the helper app.
    nonisolated static func isSigned(_ app: URL, as rule: String) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return false }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess else { return false }
        // Only after the check above is this more than a claim.
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any] else { return false }
        return describesHelper(values, at: app)
    }

    /// Checks what Security reports about the signed code.
    nonisolated static func describesHelper(_ values: [String: Any], at app: URL) -> Bool {
        guard values[kSecCodeInfoIdentifier as String] as? String == DeckGuard.helperID,
              let plist = values[kSecCodeInfoPList as String] as? [String: Any],
              plist["CFBundleIdentifier"] as? String == DeckGuard.helperID,
              plist["CFBundleExecutable"] as? String == DeckGuard.helperExecutable,
              let main = values[kSecCodeInfoMainExecutable as String] as? URL,
              let executable = resolve(main), let folder = resolve(app) else { return false }
        return executable == folder + "/Contents/MacOS/" + DeckGuard.helperExecutable
    }
}

// MARK: - Notice

/// Shows two independent preflight results. Only a click can request access or open a shortcut.
@MainActor
final class D200PermissionNotice: NSObject {
    static let link = "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
    static let windowTitle = "D200 키보드 접근 안내"
    static let heading = "D200 키보드 접근 권한을 확인하세요"
    static let steps = [
        "1. 설정 열기 (입력 모니터링)",
        "2. ColaDeck과 헬퍼(ColaDeck Guard) 추가·허용",
        "3. 권한을 바꿨다면 ColaDeck 재시작"
    ]
    static let restartNote = """
        정상 종료 후 약 20초 뒤 다시 열립니다. 열리지 않으면 직접 실행하세요. D200을 직접 연결하세요.
        """
    static let requestScope = """
        허용하면 다른 앱을 쓸 때도 이 Mac의 모든 키보드 입력을 받을 수 있습니다.
        본체와 헬퍼의 상태를 각각 확인합니다. 둘 다 허용해도 키보드 독점은 실패할 수 있습니다.
        """
    static let requestUnavailable = "지금은 요청할 수 없습니다. ‘설정 열기’에서 직접 확인하세요."
    static let restartFailure = """
        실행한 뒤 ColaDeck이 옮겨지거나 바뀌었거나 개발용 빌드여서 자동으로 다시 열 수 없습니다. \
        ColaDeck을 직접 종료한 뒤 다시 여세요.
        """
    static let checking = "확인 중…"
    static let settingsFailure = """
        입력 모니터링 설정을 열지 못했습니다. 시스템 설정을 직접 열고 \
        개인정보 보호 및 보안 > 입력 모니터링으로 이동하세요.
        """
    static let guardUnverified = """
        현재 실행 중인 ColaDeck에 포함된 헬퍼의 위치와 서명을 확인하지 못해 Finder를 열지 않았습니다. \
        개발용 빌드이거나 실행한 뒤 앱이 옮겨지거나 바뀌었을 수 있습니다.
        """
    static let finderFailure = """
        헬퍼는 확인했지만 Finder에 표시하지 못했습니다. Finder에서 ColaDeck을 Control-클릭해 \
        ‘패키지 내용 보기’를 고른 뒤 Contents > Library > LaunchServices에서 ColaDeck Guard를 찾으세요.
        """

    /// Everything that is visible outside this object. Tests replace all of it.
    struct Effects {
        var open: @MainActor (URL) -> Bool
        var reveal: @MainActor () -> D200GuardFile.Outcome
        /// Whoever shows the notice also reports `appBecameActive` and `windowClosed` to it.
        var show: @MainActor (D200PermissionNotice) -> Void
        var close: @MainActor () -> Void
        var announce: @MainActor (String) -> Void
        var monitoring: D200Monitoring
        /// False if ColaDeck could not be reopened, so it did not quit either.
        var restart: @MainActor () -> Bool

        @MainActor
        static func live(restart: @escaping @MainActor () -> Bool) -> Self {
            let window = D200PermissionWindow()
            return Self(open: { NSWorkspace.shared.open($0) },
                        reveal: { D200GuardFile.live().reveal() },
                        show: { window.show($0) },
                        close: { window.close() },
                        announce: { AccessibilityNotification.Announcement($0).post() },
                        monitoring: .live(),
                        restart: restart)
        }
    }

    private let effects: Effects
    private(set) lazy var view = D200PermissionView(notice: self)
    /// Kept apart, so using one button does not remove what the other one explained.
    private var settingsProblem: String?
    private var guardProblem: String?
    private var restartProblem: String?
    private var isVisible = false
    /// macOS is asked at most once per run, even if the status stays unknown.
    private var requested = false
    /// Identifies the latest check, so that late answers of an earlier one are ignored.
    private var check: UInt64 = 0
    private(set) var guardCheck: Task<Void, Never>?

    init(effects: Effects) {
        self.effects = effects
        super.init()
    }

    /// Brings the same window back if it is still open.
    func present() {
        settingsProblem = nil
        guardProblem = nil
        restartProblem = nil
        refresh()
        isVisible = true
        checkAccess()
        effects.show(self)
        effects.announce(Self.heading)
    }

    /// The user may have changed the access in System Settings.
    func appBecameActive() {
        if isVisible { checkAccess() }
    }

    /// Also called when the window was closed with its own button.
    func windowClosed() {
        isVisible = false
        check &+= 1
        guardCheck?.cancel()
        guardCheck = nil
    }

    /// Asks for the app only. Reads the status again, because it may have changed since it was shown.
    @objc func requestAccess() {
        guard isVisible, !requested else { return }
        if effects.monitoring.appStatus() == .unknown {
            requested = true
            effects.monitoring.request()
        }
        checkAccess()
    }

    private func checkAccess() {
        showAppStatus()
        view.guardStatus = Self.checking
        check &+= 1
        let current = check, guardStatus = effects.monitoring.guardStatus
        guardCheck?.cancel()
        guardCheck = Task { [weak self] in
            let access = await guardStatus()
            guard let self, isVisible, check == current else { return }
            view.guardStatus = access.label
        }
    }

    private func showAppStatus() {
        let access = effects.monitoring.appStatus()
        view.appStatus = access.label
        let canRequest = access == .unknown && !requested
        view.requestButton.isEnabled = canRequest
        view.requestHint = canRequest || access == .granted ? "" : Self.requestUnavailable
    }

    @objc func openSettings() {
        let opened = URL(string: Self.link).map { effects.open($0) } ?? false
        settingsProblem = opened ? nil : Self.settingsFailure
        refresh()
        if let settingsProblem { effects.announce(settingsProblem) }
    }

    @objc func revealGuard() {
        switch effects.reveal() {
        case .shown: guardProblem = nil
        case .unverified: guardProblem = Self.guardUnverified
        case .finderFailed: guardProblem = Self.finderFailure
        }
        refresh()
        if let guardProblem { effects.announce(guardProblem) }
    }

    /// Stays open, because the user can still cancel the quit.
    @objc func restart() {
        guard isVisible else { return }
        restartProblem = effects.restart() ? nil : Self.restartFailure
        refresh()
        if let restartProblem { effects.announce(restartProblem) }
    }

    @objc func close() {
        windowClosed()
        effects.close()
    }

    private func refresh() {
        view.problem = [settingsProblem, guardProblem, restartProblem].compactMap { $0 }.joined(separator: "\n\n")
    }
}

// MARK: - View

@MainActor
final class D200PermissionView: NSView {
    let settingsButton: NSButton
    let guardButton: NSButton
    let closeButton: NSButton
    let requestButton: NSButton
    let restartButton: NSButton
    private static let width: CGFloat = 400
    private let appLabel = NSTextField(wrappingLabelWithString: "")
    private let guardLabel = NSTextField(wrappingLabelWithString: "")
    private let hintLabel = NSTextField(wrappingLabelWithString: "")
    private let problemLabel = NSTextField(wrappingLabelWithString: "")

    var appStatus = "" {
        didSet { update(appLabel, to: "ColaDeck 권한: \(appStatus)") }
    }

    var guardStatus = "" {
        didSet { update(guardLabel, to: "헬퍼 권한: \(guardStatus)") }
    }

    var requestHint: String {
        get { hintLabel.stringValue }
        set { update(hintLabel, to: newValue) }
    }

    var problem: String {
        get { problemLabel.stringValue }
        set { update(problemLabel, to: newValue) }
    }

    private func update(_ label: NSTextField, to text: String) {
        label.stringValue = text
        label.isHidden = text.isEmpty
        if let window { window.setContentSize(fittingSize) }
    }

    /// Takes the initial focus, so that no key can press a button the user did not choose.
    override var acceptsFirstResponder: Bool { true }

    init(notice: D200PermissionNotice) {
        // None has a key equivalent: Return could come from a macro of the D200 itself.
        settingsButton = NSButton(title: "설정 열기", target: notice,
                                  action: #selector(D200PermissionNotice.openSettings))
        guardButton = NSButton(title: "헬퍼 위치 보기", target: notice,
                               action: #selector(D200PermissionNotice.revealGuard))
        closeButton = NSButton(title: "닫기", target: notice, action: #selector(D200PermissionNotice.close))
        requestButton = NSButton(title: "ColaDeck 권한 요청…", target: notice,
                                 action: #selector(D200PermissionNotice.requestAccess))
        restartButton = NSButton(title: "ColaDeck 재시작", target: notice,
                                 action: #selector(D200PermissionNotice.restart))
        super.init(frame: .zero)

        // Blue by color only. A default button would also answer to Return.
        restartButton.bezelColor = .systemBlue
        restartButton.controlSize = .large
        restartButton.setAccessibilityHelp(D200PermissionNotice.restartNote)
        restartButton.setAccessibilityIdentifier("d200.permission.restart")

        requestButton.isEnabled = false
        requestButton.setAccessibilityHelp("macOS에 ColaDeck의 입력 모니터링 권한을 요청합니다. 헬퍼에는 요청하지 않습니다.")
        requestButton.setAccessibilityIdentifier("d200.permission.request")
        appLabel.setAccessibilityIdentifier("d200.permission.status.app")
        guardLabel.setAccessibilityIdentifier("d200.permission.status.guard")

        settingsButton.setAccessibilityHelp("시스템 설정의 입력 모니터링 화면을 엽니다.")
        guardButton.setAccessibilityHelp("실행 중인 ColaDeck에 포함된 헬퍼(ColaDeck Guard)를 Finder에서 선택합니다. 실행하지 않습니다.")
        settingsButton.setAccessibilityIdentifier("d200.permission.settings")
        guardButton.setAccessibilityIdentifier("d200.permission.guard")
        closeButton.setAccessibilityIdentifier("d200.permission.close")

        let heading = NSTextField(wrappingLabelWithString: D200PermissionNotice.heading)
        heading.font = .boldSystemFont(ofSize: 15)
        let steps = D200PermissionNotice.steps.map { NSTextField(wrappingLabelWithString: $0) }
        steps.forEach { $0.font = .boldSystemFont(ofSize: 13) }
        let restartNote = NSTextField(wrappingLabelWithString: D200PermissionNotice.restartNote)
        let scope = NSTextField(wrappingLabelWithString: D200PermissionNotice.requestScope)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.isHidden = true
        problemLabel.textColor = .systemRed
        problemLabel.isHidden = true
        for label in [heading, appLabel, guardLabel, restartNote, scope, hintLabel, problemLabel] + steps {
            label.isSelectable = false
            label.preferredMaxLayoutWidth = Self.width
        }

        let accessButtons = NSStackView(views: [requestButton, guardButton])
        accessButtons.spacing = 10
        let stack = NSStackView(views: [
            heading,
            Self.column([steps[0], settingsButton]),
            Self.column([steps[1], appLabel, guardLabel, accessButtons, hintLabel]),
            Self.column([steps[2], restartButton, restartNote]),
            scope, problemLabel, closeButton
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.widthAnchor.constraint(equalToConstant: Self.width),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -20)
        ])
    }

    private static func column(_ views: [NSView]) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        return stack
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Not used from a nib.") }
}

// MARK: - Window

/// One ordinary window, neither modal nor hidden when another app comes forward.
/// Not a panel, because Escape would close that.
@MainActor
private final class D200PermissionWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private weak var notice: D200PermissionNotice?

    func show(_ notice: D200PermissionNotice) {
        self.notice = notice
        let window = window ?? make(notice.view)
        self.window = window
        let center = NotificationCenter.default, name = NSApplication.didBecomeActiveNotification
        center.removeObserver(self, name: name, object: nil)
        center.addObserver(self, selector: #selector(appBecameActive(_:)), name: name, object: nil)
        // Neither activates the app nor takes the keyboard away from what the user is doing.
        window.orderFrontRegardless()
    }

    func close() { window?.close() }

    @objc private func appBecameActive(_ notification: Notification) { notice?.appBecameActive() }

    func windowWillClose(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: nil)
        notice?.windowClosed()
    }

    private func make(_ content: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: content.fittingSize),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = D200PermissionNotice.windowTitle
        window.delegate = self
        window.level = .floating
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.moveToActiveSpace]
        window.contentView = content
        window.initialFirstResponder = content
        window.center()
        return window
    }
}
