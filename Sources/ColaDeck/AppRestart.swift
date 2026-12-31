import AppKit
import Darwin
import DeckGuardShared

/// Reopens ColaDeck after a normal quit that the user started with the restart button.
/// An ordinary quit never schedules a launch. Cancelling a quit leaves the app running.
@MainActor
final class AppRestart {
    /// The app on disk. Two values differ once the app was moved, replaced or updated.
    struct Target: Equatable {
        fileprivate struct Item: Equatable {
            let device: dev_t
            let inode: ino_t
            let size: off_t
            let seconds: Int
            let nanoseconds: Int

            init?(_ path: String, isFolder: Bool) {
                var info = stat()
                guard lstat(path, &info) == 0, info.st_mode & S_IFMT == (isFolder ? S_IFDIR : S_IFREG) else { return nil }
                device = info.st_dev
                inode = info.st_ino
                // macOS itself may touch the folder of an app while it runs.
                size = isFolder ? 0 : info.st_size
                seconds = isFolder ? 0 : info.st_mtimespec.tv_sec
                nanoseconds = isFolder ? 0 : info.st_mtimespec.tv_nsec
            }
        }

        let path: String
        fileprivate let items: [Item]

        /// Compare against the running app's snapshot, including before the child starts waiting.
        var marker: String {
            items.enumerated().map { index, item in
                let id = "\(item.device):\(item.inode)"
                return index == 0 ? id : "\(id):\(item.size):\(item.seconds)"
            }.joined(separator: "\n")
        }

        /// Nil unless this is a complete ColaDeck app that can still be opened from the same place later.
        init?(bundle: URL, identifier: String?) {
            guard identifier == DeckGuard.appID, bundle.isFileURL,
                  let resolved = realpath(bundle.path(percentEncoded: false), nil) else { return nil }
            defer { free(resolved) }
            let path = String(cString: resolved)
            // A translocated copy disappears after the app has quit.
            guard path.hasPrefix("/"), path.hasSuffix(".app"), !path.contains("/AppTranslocation/"),
                  let folder = Item(path, isFolder: true) else { return nil }
            let names = ["Info.plist", "MacOS/ColaDeck", "_CodeSignature/CodeResources"]
            let files = names.compactMap { Item(path + "/Contents/" + $0, isFolder: false) }
            guard files.count == names.count else { return nil }
            self.path = path
            items = [folder] + files
        }
    }

    /// Everything that is visible outside this object. Tests replace all of it.
    struct Effects {
        var target: @MainActor () -> Target?
        /// Returns only if the app goes on, as `NSApplication.terminate` does.
        var quit: @MainActor () -> Void
        var launch: @MainActor (Target) throws -> Void
        var canRestart: @MainActor () -> Bool = { true }
        var reportFailure: @MainActor () -> Void

        @MainActor
        static func live() -> Self {
            Self(target: { Target(bundle: Bundle.main.bundleURL, identifier: Bundle.main.bundleIdentifier) },
                 quit: { NSApp.terminate(nil) },
                 launch: {
                     let rule = try PeerRequirement.forPeer(DeckGuard.appID, ownID: DeckGuard.appID)
                     try AppRestart.opener(path: $0.path, marker: $0.marker, parent: ProcessInfo.processInfo.processIdentifier,
                                           requirement: rule).run()
                 },
                 canRestart: {
                     (try? PeerRequirement.forPeer(DeckGuard.appID, ownID: DeckGuard.appID)) != nil
                 },
                 reportFailure: {
                     let alert = NSAlert()
                     alert.alertStyle = .warning
                     alert.messageText = "ColaDeck을 자동으로 다시 열 수 없습니다"
                     alert.informativeText = "종료된 뒤 Finder에서 ColaDeck을 직접 여세요."
                     alert.addButton(withTitle: "확인").keyEquivalent = ""
                     NSApp.activate(ignoringOtherApps: true)
                     alert.runModal()
                 })
        }
    }

    private enum State { case idle, asking, approved, ended }

    private let effects: Effects
    /// Read at launch, so that an app updated since then is noticed.
    private let original: Target?
    private var state = State.idle

    init(effects: Effects) {
        self.effects = effects
        original = effects.target()
    }

    /// Asks for a normal quit. Call it directly from the click: from a main queue block, the shutdown
    /// that `terminate` waits for could not run. False if the app could not be reopened. It then goes on.
    func request() -> Bool {
        guard state == .idle else { return true }
        guard let original, effects.target() == original, effects.canRestart() else { return false }
        state = .asking
        effects.quit()
        // Still here without an approval: the quit was cancelled, and a later one must not reopen the app.
        if state == .asking { state = .idle }
        return true
    }

    /// Nothing can cancel the quit any more.
    func quitApproved() {
        switch state {
        case .idle: state = .ended
        case .asking: state = .approved
        case .approved, .ended: break
        }
    }

    func appWillTerminate() {
        guard state == .approved else { return }
        state = .ended
        guard let original, effects.target() == original else { return effects.reportFailure() }
        do { try effects.launch(original) } catch { effects.reportFailure() }
    }

    // MARK: - Opener

    /// Given only to the one process that the opener starts, so any later launch is an ordinary one again.
    /// The leading dashes keep AppKit from opening it as a file. `BackupCommand` does not know it.
    nonisolated static let relaunchArgument = "--coladeck-relaunched"

    /// Whether the restart button opened this process.
    nonisolated static func isRelaunch(_ arguments: [String]) -> Bool {
        arguments.dropFirst().contains(relaunchArgument)
    }

    /// `$1` is the process to wait for, at most about a minute, and `$2` the app. Nothing is opened if the app
    /// changes meanwhile or if the user has already opened ColaDeck. $3 pins the running app’s team and ID.
    static let script = """
        app=$2
        mark() {
            /usr/bin/stat -f '%d:%i' "$app" &&
            /usr/bin/stat -f '%d:%i:%z:%m' "$app/Contents/Info.plist" "$app/Contents/MacOS/ColaDeck" \
        "$app/Contents/_CodeSignature/CodeResources"
        }
        before=$4
        [ "$(mark)" = "$before" ] || exit 1
        tries=0
        while kill -0 "$1"; do
            [ "$tries" -lt 60 ] || exit 1
            tries=$((tries + 1))
            /bin/sleep 1
        done
        /bin/sleep 20
        [ "$(mark)" = "$before" ] || exit 1
        /usr/bin/pgrep -x -u "$(/usr/bin/id -u)" ColaDeck && exit 0
        /usr/bin/codesign --verify --strict --deep -R="$3" "$app" || exit 1
        [ "$(mark)" = "$before" ] || exit 1
        exec /usr/bin/open -g "$app" --args \(relaunchArgument)
        """

    /// Not started yet. Runs as the user and ends by itself.
    static func opener(path: String, marker: String, parent: Int32, requirement: String) -> Process {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sh", directoryHint: .notDirectory)
        process.arguments = ["-c", script, "coladeck-restart", String(parent), path, requirement, marker]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        process.currentDirectoryURL = URL(filePath: "/", directoryHint: .isDirectory)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }
}
