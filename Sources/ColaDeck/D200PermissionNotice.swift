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
    static let message = """
        현재 상태만으로는 실제 키보드 독점 성공 여부를 확인할 수 없습니다. \
        시스템 설정 > 개인정보 보호 및 보안 > 입력 모니터링에서 직접 확인하세요.

        권한을 바꿔도 자동으로 연결하지 않습니다. 확인한 뒤 D200을 직접 다시 연결하세요.
        """
    static let requestScope = """
        D200은 키보드로도 인식되므로, macOS가 장치를 열 때 입력 모니터링 권한을 요구할 수 있습니다. \
        이 권한은 D200에만 한정되지 않습니다. 허용된 앱은 다른 앱을 사용하는 동안을 포함해 \
        이 Mac의 모든 키보드 입력을 받을 수 있습니다.

        ColaDeck을 허용해도 Guard 권한은 별도로 확인해야 합니다. Guard 상태는 Guard가 직접 조회한 값입니다. \
        ‘허용됨’이어도 실제 키보드 독점은 연결할 때 실패할 수 있습니다.

        ‘Guard 위치 보기’는 Finder에서 ColaDeck Guard.app을 선택만 하고 실행하지 않습니다. \
        이 앱을 설정에 추가할 수 있는지, 추가하면 권한이 적용되는지는 아직 검증 중입니다.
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
        didSet { update(guardLabel, to: "Guard 입력 모니터링(자체 조회): \(guardStatus)") }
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
        guardButton.setAccessibilityHelp("실행 중인 ColaDeck에 포함된 ColaDeck Guard 앱을 Finder에서 선택합니다. 실행하지 않습니다.")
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
