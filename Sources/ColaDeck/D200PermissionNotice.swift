import Accessibility
import AppKit
import Darwin
import DeckGuardShared
import Security

// MARK: - Helper file

/// Shows the helper of the running app in Finder, but only after its place and signature were checked.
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
        guard let file = Self.locate(in: bundle()), let rule = try? requirement() else { return .unverified }
        // Pin the original file while Security evaluates its signature. Finder accepts a path,
        // so check every path component and the file identity again immediately before selecting.
        let path = file.path(percentEncoded: false)
        let original = Darwin.open(path, O_EVTONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard original >= 0 else { return .unverified }
        defer { Darwin.close(original) }
        var first = stat(), last = stat()
        guard fstat(original, &first) == 0, first.st_mode & S_IFMT == S_IFREG, first.st_nlink == 1,
              satisfies(file, rule) else { return .unverified }
        let current = Darwin.open(path, O_EVTONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard current >= 0 else { return .unverified }
        defer { Darwin.close(current) }
        guard fstat(current, &last) == 0, last.st_nlink == 1,
              first.st_dev == last.st_dev, first.st_ino == last.st_ino,
              first.st_ctimespec.tv_sec == last.st_ctimespec.tv_sec,
              first.st_ctimespec.tv_nsec == last.st_ctimespec.tv_nsec else {
            return .unverified
        }
        return select(path) ? .shown : .finderFailed
    }

    /// Nil unless every step below the real bundle folder is a plain folder and the last one a plain file.
    /// Without links on the way, the path cannot lead out of the bundle.
    nonisolated static func locate(in bundle: URL) -> URL? {
        guard bundle.isFileURL, let resolved = realpath(bundle.path(percentEncoded: false), nil) else { return nil }
        defer { free(resolved) }
        var path = String(cString: resolved)
        for name in ["Contents", "Library", "LaunchServices", DeckGuard.helperID] {
            path += "/" + name
            var info = stat()
            let kind = name == DeckGuard.helperID ? S_IFREG : S_IFDIR
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == kind else { return nil }
        }
        return URL(filePath: path, directoryHint: .notDirectory)
    }

    nonisolated static func isSigned(_ file: URL, as rule: String) -> Bool {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(file as CFURL, [], &code) == errSecSuccess, let code else { return false }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        return SecStaticCodeCheckValidity(code, flags, requirement) == errSecSuccess
    }
}

// MARK: - Notice

/// Shows two independent preflight results. Only a click can request access or open a shortcut.
@MainActor
final class D200PermissionNotice: NSObject {
    static let link = "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
    static let windowTitle = "D200 키보드 접근 안내"
    static let heading = "D200 키보드 접근 권한을 확인하세요"
    static let message = """
        현재 상태만으로는 실제 키보드 독점 성공 여부를 확인할 수 없습니다. \
        시스템 설정 > 개인정보 보호 및 보안 > 입력 모니터링에서 직접 확인하세요.

        권한을 바꿔도 자동으로 연결하지 않습니다. 확인한 뒤 D200을 직접 다시 연결하세요.
        """
    static let requestScope = """
        D200은 키보드로도 인식되므로, macOS가 장치를 열 때 입력 모니터링 권한을 요구할 수 있습니다. \
        이 권한은 D200에만 한정되지 않습니다. 허용된 앱은 다른 앱을 사용하는 동안을 포함해 \
        이 Mac의 모든 키보드 입력을 받을 수 있습니다.

        ColaDeck을 허용해도 Guard 권한은 별도로 확인해야 합니다. \
        ‘Guard 위치 보기’는 Finder에서 파일을 선택합니다. 설정에서 회색으로 보일 수 있습니다.
        """
    static let requestUnavailable = """
        지금은 권한을 요청할 수 없습니다. 바꾸려면 ‘설정 열기’를 눌러 직접 확인하세요.
        """
    static let checking = "확인 중…"
    static let settingsFailure = """
        입력 모니터링 설정을 열지 못했습니다. 시스템 설정을 직접 열고 \
        개인정보 보호 및 보안 > 입력 모니터링으로 이동하세요.
        """
    static let guardUnverified = """
        현재 실행 중인 ColaDeck에 포함된 Guard의 위치와 서명을 확인하지 못해 Finder를 열지 않았습니다. \
        개발용 빌드이거나 실행한 뒤 앱이 옮겨지거나 바뀌었을 수 있습니다.
        """
    static let finderFailure = """
        Guard는 확인했지만 Finder에 표시하지 못했습니다. Finder에서 ColaDeck을 Control-클릭해 \
        ‘패키지 내용 보기’를 고른 뒤 Contents > Library > LaunchServices로 이동하세요.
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

        @MainActor
        static func live() -> Self {
            let window = D200PermissionWindow()
            return Self(open: { NSWorkspace.shared.open($0) },
                        reveal: { D200GuardFile.live().reveal() },
                        show: { window.show($0) },
                        close: { window.close() },
                        announce: { AccessibilityNotification.Announcement($0).post() },
                        monitoring: .live())
        }
    }

    private let effects: Effects
    private(set) lazy var view = D200PermissionView(notice: self)
    /// Kept apart, so using one button does not remove what the other one explained.
    private var settingsProblem: String?
    private var guardProblem: String?
    private var isVisible = false
    /// macOS is asked at most once per run, even if the status stays unknown.
    private var requested = false
    /// Identifies the latest check, so that late answers of an earlier one are ignored.
    private var check: UInt64 = 0
    private(set) var guardCheck: Task<Void, Never>?

    convenience override init() { self.init(effects: .live()) }

    init(effects: Effects) {
        self.effects = effects
        super.init()
    }

    /// Brings the same window back if it is still open.
    func present() {
        settingsProblem = nil
        guardProblem = nil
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

    @objc func close() {
        windowClosed()
        effects.close()
    }

    private func refresh() {
        view.problem = [settingsProblem, guardProblem].compactMap { $0 }.joined(separator: "\n\n")
    }
}

// MARK: - View

@MainActor
final class D200PermissionView: NSView {
    let settingsButton: NSButton
    let guardButton: NSButton
    let closeButton: NSButton
    let requestButton: NSButton
    private let appLabel = NSTextField(wrappingLabelWithString: "")
    private let guardLabel = NSTextField(wrappingLabelWithString: "")
    private let hintLabel = NSTextField(wrappingLabelWithString: "")
    private let problemLabel = NSTextField(wrappingLabelWithString: "")

    var appStatus = "" {
        didSet { update(appLabel, to: "ColaDeck 입력 모니터링: \(appStatus)") }
    }

    var guardStatus = "" {
        didSet { update(guardLabel, to: "Guard 입력 모니터링: \(guardStatus)") }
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
        guardButton = NSButton(title: "Guard 위치 보기", target: notice,
                               action: #selector(D200PermissionNotice.revealGuard))
        closeButton = NSButton(title: "닫기", target: notice, action: #selector(D200PermissionNotice.close))
        requestButton = NSButton(title: "ColaDeck 권한 요청…", target: notice,
                                 action: #selector(D200PermissionNotice.requestAccess))
        super.init(frame: .zero)

        requestButton.isEnabled = false
        requestButton.setAccessibilityHelp("macOS에 ColaDeck의 입력 모니터링 권한을 요청합니다. Guard에는 요청하지 않습니다.")
        requestButton.setAccessibilityIdentifier("d200.permission.request")
        appLabel.setAccessibilityIdentifier("d200.permission.status.app")
        guardLabel.setAccessibilityIdentifier("d200.permission.status.guard")

        settingsButton.setAccessibilityHelp("시스템 설정의 입력 모니터링 화면을 엽니다.")
        guardButton.setAccessibilityHelp("실행 중인 ColaDeck에 포함된 D200 도우미 파일을 Finder에서 선택합니다.")
        settingsButton.setAccessibilityIdentifier("d200.permission.settings")
        guardButton.setAccessibilityIdentifier("d200.permission.guard")
        closeButton.setAccessibilityIdentifier("d200.permission.close")

        let heading = NSTextField(wrappingLabelWithString: D200PermissionNotice.heading)
        heading.font = .boldSystemFont(ofSize: 15)
        let message = NSTextField(wrappingLabelWithString: D200PermissionNotice.message)
        let scope = NSTextField(wrappingLabelWithString: D200PermissionNotice.requestScope)
        hintLabel.textColor = .secondaryLabelColor
        hintLabel.isHidden = true
        problemLabel.textColor = .systemRed
        problemLabel.isHidden = true
        for label in [heading, message, appLabel, guardLabel, scope, hintLabel, problemLabel] {
            label.isSelectable = false
            label.preferredMaxLayoutWidth = 440
        }

        let buttons = NSStackView(views: [settingsButton, guardButton, closeButton])
        buttons.spacing = 10
        let stack = NSStackView(views: [heading, message, appLabel, guardLabel, scope, requestButton,
                                        hintLabel, problemLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.widthAnchor.constraint(equalToConstant: 440),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -20)
        ])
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
