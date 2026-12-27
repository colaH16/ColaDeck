import AppKit
import Combine
import DeckCore
import Testing
import os
@testable import ColaDeck

@MainActor
struct AppArtworkRenderingTests {
    let app = AppTarget(path: "/Apps/Notes.app", bundleID: "org.example.notes", identity: "first",
                        resolvedPath: "/Volumes/Disk/Notes.app")

    let webApp = AppTarget(path: "/Apps/Example.app",
                           bundleID: "com.apple.Safari.WebApp.DA7586C7-30CA-4B91-AFE6-23B0EB50F002",
                           identity: "web2:fixture", resolvedPath: "/Volumes/Disk/Example.app", isWebApp: true)

    private final class Workspace: NSObject {
        @objc dynamic var runningApps: [String] = []
    }

    @Test func silentAppListChangesRefreshWithoutLaunchNotifications() {
        let workspace = Workspace()
        let rule = AppBackground(target: app)
        var colors: [Int?] = []
        let watch = AppRunState.changes(in: workspace, applications: \.runningApps).sink {
            colors.append(AppRunState.color(rule, paths: workspace.runningApps))
        }
        #expect(colors.isEmpty)
        workspace.runningApps = [app.path]
        workspace.runningApps = []
        watch.cancel()
        workspace.runningApps = [app.path]
        #expect(colors == [rule.running, rule.stopped])
    }

    @Test func statusUsesOnlyTheChosenApp() {
        let rule = AppBackground(target: app)
        #expect(AppRunState.color(rule, paths: []) == rule.stopped)
        #expect(AppRunState.color(rule, paths: [nil, app.path]) == rule.running)
        #expect(AppRunState.color(rule, paths: [app.resolvedPath]) == rule.running)
        #expect(AppRunState.color(rule, paths: ["/Other/Notes.app"]) == nil)
        #expect(AppRunState.color(rule, paths: [nil]) == nil)
    }

    @Test func webAppNeedsOneUnambiguousPathForItsOwnIdentifier() {
        let rule = AppBackground(target: webApp)
        #expect(AppRunState.color(rule, paths: []) == rule.stopped)
        #expect(AppRunState.color(rule, paths: [webApp.path]) == rule.running)
        #expect(AppRunState.color(rule, paths: [webApp.resolvedPath]) == rule.running)
        let ambiguous: [[String?]] = [
            [nil], ["/Applications/Safari.app"], ["/Apps/Other.app"], ["/Copy/Example.app"],
            [webApp.path, nil], [webApp.path, webApp.path], [webApp.path, "/Copy/Example.app"]
        ]
        for paths in ambiguous {
            #expect(AppRunState.color(rule, paths: paths) == nil)
        }
        for id in ["com.apple.Safari", "com.apple.Safari.WebApp", "com.apple.Safari.WebApp.invalid"] {
            let invalid = AppTarget(path: webApp.path, bundleID: id, identity: "fixture", isWebApp: true)
            #expect(AppRunState.color(AppBackground(target: invalid), paths: []) == nil)
            #expect(AppRunState.color(AppBackground(target: invalid), paths: [webApp.path]) == nil)
        }
    }

    @Test func webIdentityIsCheckedOffMainAndLateResultsCannotRestoreOldState() async {
        let checks = AppRunState.WebChecks(check: { target in
            !Thread.isMainThread && target.identity == "web2:fixture"
        })
        let signal = AsyncStream<Void>.makeStream()
        let watch = checks.updated.sink { signal.continuation.yield(()) }
        defer { watch.cancel() }
        var events = signal.stream.makeAsyncIterator()
        #expect(!checks.verified(webApp, running: false))
        #expect(checks.invalidate())
        _ = await events.next()
        #expect(!checks.verified(webApp, running: false))
        _ = await events.next()
        #expect(checks.verified(webApp, running: false))
        #expect(!checks.verified(webApp, running: true))
        _ = await events.next()
        #expect(checks.verified(webApp, running: true))
        let other = AppTarget(path: "/Apps/Other.app",
                              bundleID: "com.apple.Safari.WebApp.07A34963-B5FA-4B0D-8D69-71B08C51E6B2",
                              identity: webApp.identity, isWebApp: true)
        #expect(!checks.verified(other, running: false))
        _ = await events.next()
        #expect(checks.verified(other, running: false))
        #expect(checks.invalidate())
        #expect(!checks.verified(other, running: true))
        #expect(checks.verified(webApp, running: true))
        _ = await events.next()
        _ = await events.next()
        #expect(checks.verified(other, running: true))
        #expect(checks.verified(webApp, running: true))
        let replaced = AppTarget(path: webApp.path, bundleID: webApp.bundleID, identity: "web2:replaced",
                                 resolvedPath: webApp.resolvedPath, isWebApp: true)
        #expect(!checks.verified(replaced, running: true))
        _ = await events.next()
        #expect(!checks.verified(replaced, running: true))
    }

    @Test func idleWebKeyRechecksMovesAndStopsSchedulingWhenHidden() async throws {
        var timers: [@MainActor @Sendable () -> Void] = []
        let present = OSAllocatedUnfairLock(initialState: true)
        let checks = AppRunState.WebChecks(check: { _ in
            present.withLock { $0 }
        }, schedule: { timers.append($0) })
        let signal = AsyncStream<Void>.makeStream()
        let watch = checks.updated.sink { signal.continuation.yield(()) }
        defer { watch.cancel() }
        var events = signal.stream.makeAsyncIterator()
        #expect(timers.isEmpty)
        #expect(!checks.verified(webApp, running: false))
        _ = await events.next()
        #expect(checks.verified(webApp, running: false))
        try #require(timers.count == 1)
        present.withLock { $0 = false }
        timers.removeFirst()()
        _ = await events.next()
        // Retain the confirmed color only while the new check is in flight.
        #expect(checks.verified(webApp, running: false))
        _ = await events.next()
        #expect(!checks.verified(webApp, running: false))
        present.withLock { $0 = true }
        try #require(timers.count == 1)
        timers.removeFirst()()
        _ = await events.next()
        #expect(!checks.verified(webApp, running: false))
        _ = await events.next()
        #expect(checks.verified(webApp, running: false))
        try #require(timers.count == 1)
        timers.removeFirst()()
        _ = await events.next()
        // With no visible key, nobody asks for the status again.
        #expect(timers.isEmpty)
    }

    @Test func webBackgroundAlsoRequiresBothLockPermissions() {
        var entry = Entry(tile: Tile(title: "표시", symbol: "star", colorIndex: 0), visible: true)
        entry.appBackground = AppBackground(target: webApp)
        #expect(entry.shownAppBackground(locked: true) == nil)
        entry.appBackground?.showLocked = true
        #expect(entry.shownAppBackground(locked: true)?.target == webApp)
        entry.visible = false
        #expect(entry.shownAppBackground(locked: true) == nil)
    }

    @Test func appStatusIsSeparateAndRevocableOnALockedRoute() throws {
        var board = Board(first: [])
        let page = board.pages[0]
        var entry = Entry(tile: Tile(title: "상태", symbol: "star", colorIndex: 0), visible: true)
        entry.appBackground = AppBackground(target: app)
        try board.set(entry, at: 0, on: page)
        try board.setPageLocked(page, enabled: true)
        var screen = DeviceScreen()
        screen.transition(to: .unlocked, board: board)
        #expect(screen.background(at: 0, board: board) == entry.appBackground)
        screen.transition(to: .locked, board: board)
        #expect(screen.background(at: 0, board: board) == nil)
        let permitted = try LockPolicy.plan(.appBackground(page, 0, true), in: board).after
        screen.refresh(permitted)
        #expect(screen.background(at: 0, board: permitted)?.target == app)
        #expect(screen.background(at: 0, board: board) == nil)
        let hidden = try LockPolicy.plan(.visible(page, 0, false), in: permitted).after
        #expect(hidden.slots(page)[0]?.appBackground?.showLocked == false)
        #expect(screen.background(at: 0, board: hidden) == nil)
        screen.transition(to: .unknown, board: permitted)
        #expect(screen.background(at: 0, board: permitted) == nil)
    }

    @Test func coloredArtworkSurvivesRGBARoundTripAndYieldsToWarnings() throws {
        var bytes = Data()
        for pixel in 0..<(AppIcon.side * AppIcon.side) {
            bytes.append(contentsOf: pixel < 2048 ? [255, 0, 0, 255] : [0, 0, 255, 255])
        }
        let artwork = try #require(AppIcon(rgba: bytes))
        let bitmap = try #require(artwork.bitmap)
        #expect(AppIcon(snapshot: bitmap) == artwork)
        var tile = Tile(title: "", symbol: "app.fill", colorIndex: 2)
        tile.appIcon = artwork
        let frame = try #require(KeyRenderer.bitmap(tile, pressed: false))
        let top = try #require(frame.colorAt(x: 36, y: 48)?.usingColorSpace(.sRGB))
        let bottom = try #require(frame.colorAt(x: 36, y: 24)?.usingColorSpace(.sRGB))
        #expect(top.redComponent > 0.9)
        #expect(bottom.blueComponent > 0.9)
        tile.symbol = "lock.fill"
        #expect(tile.staticArtwork == nil)
        let warning = KeyRenderer.jpeg(tile, pressed: false)
        tile.appIcon = nil
        #expect(warning == KeyRenderer.jpeg(tile, pressed: false))
    }

    @Test func backgroundYieldsToFeedbackWithoutInterruptingInput() throws {
        let tile = Tile(title: "이름", symbol: "star.fill", colorIndex: 0)
        let running = 0x167549, stopped = 0x28282b
        let old = DeviceFace(tile: tile, backgroundRGB: stopped)
        let new = DeviceFace(tile: tile, backgroundRGB: running)
        let plan = RepaintPlan(from: [old], to: [new], onlyIfChanged: true, holding: true,
                               deferred: false, screen: DeviceScreen())
        #expect(!plan.valuesOnly)
        #expect(plan.keepsInput && plan.displayOnly && !plan.isDeferred)
        for pressed in [true, false] {
            for phase in [NeighborFeedback.Phase.pressed, .warning, .cancelled] {
                let overlay = try #require(KeyRenderer.jpeg(tile, pressed: pressed, feedback: phase))
                #expect(overlay == KeyRenderer.jpeg(tile, pressed: pressed, feedback: phase, backgroundRGB: running))
            }
        }
        #expect(KeyRenderer.jpeg(tile, pressed: false, backgroundRGB: running)
                != KeyRenderer.jpeg(tile, pressed: false, backgroundRGB: stopped))
        #expect(KeyRenderer.backgroundColor(0xffffff).contrast(with: .white) >= 5)
    }
}
