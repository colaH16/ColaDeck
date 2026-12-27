import AppKit
import AudioToolbox
import CoreAudio
import DeckCore
import IOKit.hidsystem
import UniformTypeIdentifiers
import os

/// Runs a key's local action once. `true` means macOS accepted the request, not that an app finished opening.
@MainActor
struct LocalExecutor {
    /// Default apps that could run a document instead of showing it.
    private static let runners: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2", "org.python.pythonlauncher", "com.apple.javalauncher",
        "com.apple.installer", "net.kovidgoyal.kitty", "com.mitchellh.ghostty", "dev.warp.warp-stable",
        "org.alacritty", "com.github.wez.wezterm"
    ]
    private static let step: Float = 0.05

    private let session: () -> ConsoleSession
    private let system: any LocalSystem

    init() {
        self.init(session: ConsoleSession.current, system: MacSystem())
    }

    init(session: @escaping () -> ConsoleSession, system: any LocalSystem) {
        self.session = session
        self.system = system
    }

    private var unlocked: Bool { session() == .unlocked }

    /// Checks the console again right before dispatch, since the lookups before it take time.
    /// `onFailure` runs later if macOS accepts the request but then cannot open the target.
    func perform(_ action: LocalAction, onFailure: @escaping @MainActor () -> Void = {}) -> Bool {
        switch request(for: action) {
        case .launch(let app)?:
            system.launch(app, onFailure: onFailure)
            return true
        case .open(let item, with: let app)?:
            system.open(item, with: app, onFailure: onFailure)
            return true
        case .media(let media)?:
            return perform(media)
        case nil:
            return false
        }
    }

    /// Applies every rule of a key press but sends nothing. Nil if the action must not run.
    /// The console was checked last, so the caller has to use the result at once.
    func request(for action: LocalAction) -> LocalRequest? {
        guard unlocked, action.isValid, let request = lookUp(action), unlocked else { return nil }
        return request
    }

    private func lookUp(_ action: LocalAction) -> LocalRequest? {
        switch action {
        case .app(let path):
            return system.resolve(path, as: .app).map { .launch($0) }
        case .openApp(let target):
            return system.resolve(target.path, as: .verified(target)).map { .launch($0) }
        case .quit:
            // Only a single, decided key may use AppQuitDispatch. No launch request exists for quitting.
            return nil
        case .file(let path):
            guard let file = system.resolve(path, as: .file), let handler = system.handler(for: file),
                  let id = handler.id?.lowercased(), !Self.runners.contains(id) else { return nil }
            return .open(file, with: handler.url)
        case .folder(let path):
            guard let folder = system.resolve(path, as: .folder), let finder = system.finder() else { return nil }
            return .open(folder, with: finder)
        case .url(let text):
            guard let url = URL(string: text), let browser = system.browser() else { return nil }
            return .open(url, with: browser)
        case .media(let media):
            return .media(media)
        case .shortcut:
            // Needs the recipient from the key-down, which only `ShortcutKeys` and `MultiLocal` have.
            return nil
        }
    }

    /// A completion handler that only tells that opening failed. The error can name the target,
    /// so it is neither passed on nor logged.
    nonisolated static func completion(
        _ onFailure: @escaping @MainActor () -> Void
    ) -> @Sendable (NSRunningApplication?, (any Error)?) -> Void {
        return { _, error in
            guard error != nil else { return }
            Task { @MainActor in onFailure() }
        }
    }

    private func perform(_ media: MediaAction) -> Bool {
        switch media {
        case .playPause: press(.play)
        case .previous: press(.previous)
        case .next: press(.next)
        case .volumeUp: changeVolume(by: Self.step)
        case .volumeDown: changeVolume(by: -Self.step)
        case .mute: toggleMute()
        }
    }

    private func press(_ key: MediaKey) -> Bool {
        guard system.canPostEvents, unlocked else { return false }
        return system.post(key)
    }

    private func changeVolume(by change: Float) -> Bool {
        guard let output = system.output(), let volume = output.volume, (0...1).contains(volume),
              unlocked else { return false }
        let target = min(1, max(0, volume + change))
        return target == volume || output.setVolume(target)
    }

    private func toggleMute() -> Bool {
        guard let output = system.output(), let muted = output.muted, unlocked else { return false }
        return output.setMuted(!muted)
    }
}

/// A checked action with its real target.
enum LocalRequest: Equatable {
    case launch(URL)
    case open(URL, with: URL)
    case media(MediaAction)
}

/// Everything that touches macOS, replaced by a fake in tests.
@MainActor
protocol LocalSystem {
    func resolve(_ path: String, as kind: LocalPath.Kind) -> URL?
    func handler(for file: URL) -> LocalHandler?
    func finder() -> URL?
    func browser() -> URL?
    func launch(_ app: URL, onFailure: @escaping @MainActor () -> Void)
    func open(_ item: URL, with app: URL, onFailure: @escaping @MainActor () -> Void)
    var canPostEvents: Bool { get }
    func post(_ key: MediaKey) -> Bool
    func output() -> (any LocalOutput)?
}

/// One output device, so a read and the write after it cannot hit different devices.
@MainActor
protocol LocalOutput {
    var volume: Float? { get }
    var muted: Bool? { get }
    func setVolume(_ value: Float) -> Bool
    func setMuted(_ value: Bool) -> Bool
}

struct LocalHandler {
    let url: URL
    let id: String?
}

enum MediaKey: CaseIterable {
    case play, previous, next

    private var code: Int {
        switch self {
        case .play: Int(NX_KEYTYPE_PLAY)
        case .previous: Int(NX_KEYTYPE_PREVIOUS)
        case .next: Int(NX_KEYTYPE_NEXT)
        }
    }

    /// Key code in the high half, then the down (0xA) or up (0xB) state.
    func data(down: Bool) -> Int { code << 16 | (down ? 0xA : 0xB) << 8 }
}

/// Read-only checks on a target. Opens nothing and never prompts.
enum LocalPath {
    enum Kind: Equatable, Sendable { case app, verified(AppTarget), file, folder }
    enum State: Sendable { case usable, missing, unsupported }

    /// Applies the rules of a key press, and tells a missing target from a refused one.
    /// Can block on a slow volume, so never call it on the main thread.
    static func state(of action: LocalAction) -> State {
        let target: URL?
        switch action {
        case .app(let path): target = resolve(path, as: .app)
        case .openApp(let app), .quit(let app): target = resolve(app.path, as: .verified(app))
        case .file(let path): target = resolve(path, as: .file)
        case .folder(let path): target = resolve(path, as: .folder)
        // A shortcut opens nothing. Whether its app is running only matters at the key press.
        case .url, .media, .shortcut: return .usable
        }
        guard target == nil, let path = action.path else { return .usable }
        return FileManager.default.fileExists(atPath: path) ? .unsupported : .missing
    }

    /// Files that run code, install something or redirect elsewhere, whatever their reported type.
    private static let blocked: Set<String> = [
        "app", "command", "tool", "sh", "bash", "zsh", "csh", "ksh", "fish", "py", "pyw", "pyc", "rb", "pl",
        "php", "js", "jar", "jnlp", "scpt", "scptd", "applescript", "workflow", "action", "shortcut", "terminal",
        "pkg", "mpkg", "mobileconfig", "webloc", "inetloc", "fileloc", "ftploc", "afploc", "url", "exe", "bat",
        "cmd", "ps1", "dylib", "osax", "saver", "prefpane"
    ]
    private static let blockedTypes: [UTType] = [.executable, .script, .internetLocation, .aliasFile, .symbolicLink]

    /// The real location of a readable target of exactly this kind. Links in parent folders are resolved;
    /// a file or folder that is itself a link is refused. An app may be a link, as Safari is on some systems.
    static func resolve(_ path: String, as kind: Kind) -> URL? {
        switch kind {
        case .app:
            // Legacy actions, shortcut receivers and multi steps have no approved web-app identity.
            return AppTarget.ordinaryApplication(at: path)
        case .verified(let app):
            guard app.path == path, app.matchesDisk() else { return nil }
            return URL(fileURLWithPath: app.resolvedPath, isDirectory: true)
        case .file, .folder: break
        }
        var text = path
        while text.count > 1, text.hasSuffix("/") { text.removeLast() }
        guard let leaf = fileMode(text), leaf & S_IFMT != S_IFLNK,
              let real = realPath(text), let mode = fileMode(real), access(real, R_OK) == 0 else { return nil }
        let url = URL(fileURLWithPath: real, isDirectory: kind != .file)
        let suffix = url.pathExtension.lowercased()
        guard let values = try? url.resourceValues(
            forKeys: [.isAliasFileKey, .isPackageKey, .isApplicationKey, .contentTypeKey]
        ), values.isAliasFile != true else { return nil }

        if kind == .file {
            guard mode & S_IFMT == S_IFREG, mode & 0o111 == 0, !blocked.contains(suffix),
                  let type = values.contentType, !blockedTypes.contains(where: type.conforms(to:))
            else { return nil }
        } else {
            guard mode & S_IFMT == S_IFDIR, access(real, X_OK) == 0, suffix != "app",
                  values.isPackage != true, values.isApplication != true else { return nil }
        }
        return url
    }

    private static func fileMode(_ path: String) -> mode_t? {
        var info = stat()
        return lstat(path, &info) == 0 ? info.st_mode : nil
    }

    static func realPath(_ path: String) -> String? {
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        return String(cString: real)
    }
}

/// Keeps a dead network volume from freezing the main thread. A late answer is dropped, never acted on.
final class PathProbe: Sendable {
    static let shared = PathProbe()

    private let queue = DispatchQueue(label: "ColaDeck.PathProbe", qos: .userInteractive, attributes: .concurrent)
    private let pending = OSAllocatedUnfairLock(initialState: Set<String>())

    /// A path whose earlier check is still stuck fails at once, so repeated presses add no threads.
    func check(_ path: String, as kind: LocalPath.Kind, limit: DispatchTimeInterval = .milliseconds(250),
               using resolve: @escaping @Sendable (String, LocalPath.Kind) -> URL? = {
                   LocalPath.resolve($0, as: $1)
               }) -> URL? {
        guard pending.withLock({ $0.insert(path).inserted }) else { return nil }
        let result = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        queue.async { [pending] in
            let url = resolve(path, kind)
            result.withLock { $0 = url }
            pending.withLock { _ = $0.remove(path) }
            done.signal()
        }
        guard done.wait(timeout: .now() + limit) == .success else { return nil }
        return result.withLock { $0 }
    }
}

struct MacSystem: LocalSystem {
    /// What macOS calls on a background queue once opening has ended.
    typealias Completion = @Sendable (NSRunningApplication?, (any Error)?) -> Void

    func resolve(_ path: String, as kind: LocalPath.Kind) -> URL? {
        PathProbe.shared.check(path, as: kind)
    }

    func handler(for file: URL) -> LocalHandler? {
        NSWorkspace.shared.urlForApplication(toOpen: file).map {
            LocalHandler(url: $0, id: Bundle(url: $0)?.bundleIdentifier)
        }
    }

    func finder() -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.finder")
    }

    /// Asks with a neutral address, so an app that claims certain sites is not chosen.
    func browser() -> URL? {
        URL(string: "https://example.com").flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }
    }

    func launch(_ app: URL, onFailure: @escaping @MainActor () -> Void) {
        start(app, handler: LocalExecutor.completion(onFailure))
    }

    func open(_ item: URL, with app: URL, onFailure: @escaping @MainActor () -> Void) {
        start(item, with: app, handler: LocalExecutor.completion(onFailure))
    }

    func start(_ app: URL, handler: @escaping Completion) {
        let config = NSWorkspace.OpenConfiguration()
        config.createsNewApplicationInstance = false
        // Only the chosen app, not another copy with the same identifier.
        config.allowsRunningApplicationSubstitution = false
        NSWorkspace.shared.openApplication(at: app, configuration: config, completionHandler: handler)
    }

    func start(_ item: URL, with app: URL, handler: @escaping Completion) {
        NSWorkspace.shared.open([item], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration(),
                                completionHandler: handler)
    }

    /// Only reads the permission. Never prompts for it.
    var canPostEvents: Bool { CGPreflightPostEventAccess() }

    /// Builds both halves first, so a failure cannot leave the key down.
    func post(_ key: MediaKey) -> Bool {
        guard let down = event(key, down: true), let up = event(key, down: false) else { return false }
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        return true
    }

    private func event(_ key: MediaKey, down: Bool) -> CGEvent? {
        NSEvent.otherEvent(with: .systemDefined, location: .zero,
                           modifierFlags: NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00),
                           timestamp: 0, windowNumber: 0, context: nil,
                           subtype: Int16(NX_SUBTYPE_AUX_CONTROL_BUTTONS),
                           data1: key.data(down: down), data2: -1)?.cgEvent
    }

    func output() -> (any LocalOutput)? { DefaultOutput() }
}

private struct DefaultOutput: LocalOutput {
    private let device: AudioObjectID

    init?() {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                         &size, &id) == noErr,
              id != AudioObjectID(kAudioObjectUnknown) else { return nil }
        device = id
    }

    var volume: Float? {
        var address = Self.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectHasProperty(device, &address),
              AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    var muted: Bool? {
        var address = Self.address(kAudioDevicePropertyMute)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectHasProperty(device, &address),
              AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value != 0
    }

    func setVolume(_ value: Float) -> Bool {
        var address = Self.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume)
        var value: Float32 = value
        return settable(address) && AudioObjectSetPropertyData(
            device, &address, 0, nil, UInt32(MemoryLayout<Float32>.size), &value) == noErr
    }

    func setMuted(_ value: Bool) -> Bool {
        var address = Self.address(kAudioDevicePropertyMute)
        var value: UInt32 = value ? 1 : 0
        return settable(address) && AudioObjectSetPropertyData(
            device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value) == noErr
    }

    private func settable(_ property: AudioObjectPropertyAddress) -> Bool {
        var address = property
        var flag = DarwinBoolean(false)
        return AudioObjectIsPropertySettable(device, &address, &flag) == noErr && flag.boolValue
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeOutput,
                                   mElement: kAudioObjectPropertyElementMain)
    }
}
