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

/// Explains that macOS refused to open the D200 keyboard. The refusal does not tell who needs access, so
/// neither does this. Opens something only when clicked; it changes no permission and never connects.
@MainActor
final class D200PermissionNotice: NSObject {
    static let link = "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
    static let windowTitle = "D200 키보드 접근 안내"
    static let heading = "macOS가 D200 키보드 열기를 거부했습니다"
    static let message = """
        이 응답만으로는 어떤 항목에 권한이 필요한지, 지금 무엇이 허용되어 있는지 확인할 수 없습니다. \
        시스템 설정 > 개인정보 보호 및 보안 > 입력 모니터링에서 직접 확인하세요.

        아래 버튼은 설정 화면이나 Finder만 엽니다. 권한을 바꾸거나 다시 연결하지 않으므로, \
        확인한 뒤 D200을 직접 다시 연결하세요.
        """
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
        var show: @MainActor (NSView) -> Void
        var close: @MainActor () -> Void
        var announce: @MainActor (String) -> Void

        @MainActor
        static func live() -> Self {
            let window = D200PermissionWindow()
            return Self(open: { NSWorkspace.shared.open($0) },
                        reveal: { D200GuardFile.live().reveal() },
                        show: { window.show($0) },
                        close: { window.close() },
                        announce: { AccessibilityNotification.Announcement($0).post() })
        }
    }

    private let effects: Effects
    private(set) lazy var view = D200PermissionView(notice: self)
    /// Kept apart, so using one button does not remove what the other one explained.
    private var settingsProblem: String?
    private var guardProblem: String?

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
        effects.show(view)
        effects.announce(Self.heading)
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

    @objc func close() { effects.close() }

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
    private let problemLabel = NSTextField(wrappingLabelWithString: "")

    var problem: String {
        get { problemLabel.stringValue }
        set {
            problemLabel.stringValue = newValue
            problemLabel.isHidden = newValue.isEmpty
            if let window { window.setContentSize(fittingSize) }
        }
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
        super.init(frame: .zero)

        settingsButton.setAccessibilityHelp("시스템 설정의 입력 모니터링 화면을 엽니다.")
        guardButton.setAccessibilityHelp("실행 중인 ColaDeck에 포함된 D200 도우미 파일을 Finder에서 선택합니다.")
        settingsButton.setAccessibilityIdentifier("d200.permission.settings")
        guardButton.setAccessibilityIdentifier("d200.permission.guard")
        closeButton.setAccessibilityIdentifier("d200.permission.close")

        let heading = NSTextField(wrappingLabelWithString: D200PermissionNotice.heading)
        heading.font = .boldSystemFont(ofSize: 15)
        let message = NSTextField(wrappingLabelWithString: D200PermissionNotice.message)
        problemLabel.textColor = .systemRed
        problemLabel.isHidden = true
        let labels = [heading, message, problemLabel]
        for label in labels {
            label.isSelectable = false
            label.preferredMaxLayoutWidth = 440
        }

        let buttons = NSStackView(views: [settingsButton, guardButton, closeButton])
        buttons.spacing = 10
        let stack = NSStackView(views: labels + [buttons])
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
private final class D200PermissionWindow {
    private var window: NSWindow?

    func show(_ content: NSView) {
        let window = window ?? make(content)
        self.window = window
        // Neither activates the app nor takes the keyboard away from what the user is doing.
        window.orderFrontRegardless()
    }

    func close() { window?.close() }

    private func make(_ content: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: content.fittingSize),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = D200PermissionNotice.windowTitle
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
