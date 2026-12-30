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
        #expect(AppIcon(rendering: bitmap, limit: DeckGrid.mk2.iconLimit(at: 0)) == artwork)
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

    private func red(_ width: Int, _ height: Int) throws -> AppIcon {
        var bytes = Data(capacity: width * height * 4)
        for _ in 0..<(width * height) { bytes.append(contentsOf: [255, 0, 0, 255]) }
        return try #require(AppIcon(width: width, height: height, rgba: bytes))
    }

    @Test func wideAndTallArtworkIsNotStretched() throws {
        var tile = Tile(title: "", symbol: "app.fill", colorIndex: 2)
        // Without captions, the icon has the 48 points in the middle of the key.
        for (width, height) in [(100, 50), (50, 100)] {
            let icon = try red(width, height)
            #expect(icon.image.size == NSSize(width: width, height: height))
            tile.appIcon = icon
            let frame = try #require(KeyRenderer.bitmap(tile, pressed: false))
            func isRed(_ x: Int, _ y: Int) -> Bool {
                (frame.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 0) > 0.9
            }
            let isWide = width > height
            #expect(isRed(36, 36))
            #expect(isRed(16, 36) == isWide && isRed(55, 36) == isWide)
            #expect(isRed(36, 16) != isWide && isRed(36, 55) != isWide)
        }
    }

    private func representation(_ width: Int, _ height: Int) throws -> NSBitmapImageRep {
        NSBitmapImageRep(cgImage: try #require(red(width, height).bitmap))
    }

    @Test func captureUsesNativePixelsWithinTheLimit() throws {
        func size(_ sides: [Int], _ limit: AppIconLimit, native: Int? = nil) throws -> [Int] {
            let image = NSImage(size: NSSize(width: 32, height: 32))
            for side in sides { image.addRepresentation(try representation(side, side)) }
            let icon = try #require(AppIcon.capture(image, limit: limit, native: native))
            return [icon.width, icon.height]
        }
        let mk2 = DeckGrid.mk2.iconLimit(at: 0), normal = DeckGrid.d200.iconLimit(at: 0)
        let wide = DeckGrid.d200.iconLimit(at: 13)
        #expect(try size([16, 32, 128, 256, 392], mk2) == [144, 144])
        #expect(try size([16, 32, 128, 256, 392], normal) == [392, 392])
        #expect(try size([16, 32, 128, 256, 392], wide) == [392, 392])
        // Smaller originals are never enlarged, even if the system offers more pixels.
        #expect(try size([16, 32], normal) == [32, 32])
        #expect(try size([32, 128, 256], normal, native: 128) == [128, 128])

        let banner = NSImage(size: NSSize(width: 80, height: 20))
        banner.addRepresentation(try representation(800, 200))
        let icon = try #require(AppIcon.capture(banner, limit: wide))
        #expect(icon.width == 800 && icon.height == 200)
        let small = try #require(AppIcon.capture(banner, limit: mk2))
        #expect(small.width == 144 && small.height == 36)
    }

    @Test func nativeSizeComesFromTheIconFile() throws {
        let bundle = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).app")
        let contents = bundle.appending(path: "Contents"), resources = contents.appending(path: "Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: bundle) }
        let png = try #require(representation(128, 128).representation(using: .png, properties: [:]))
        try png.write(to: resources.appending(path: "Site.png"))
        func side(_ info: [String: String]) throws -> Int? {
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: contents.appending(path: "Info.plist"))
            return AppIcon.nativeSide(ofBundle: bundle.path(percentEncoded: false))
        }
        #expect(try side(["CFBundleIconFile": "Site.png"]) == 128)
        #expect(try side(["CFBundleIconFile": "../Resources/Site.png"]) == nil)
        #expect(try side(["CFBundleIconFile": "Missing"]) == nil)
        try FileManager.default.createSymbolicLink(at: resources.appending(path: "Shortcut.png"),
                                                   withDestinationURL: resources.appending(path: "Site.png"))
        #expect(try side(["CFBundleIconFile": "Shortcut.png"]) == nil)
        #expect(try side(["CFBundleIconFile": "Site.png", "CFBundleIconName": "AppIcon"]) == nil)
        #expect(try side([:]) == nil)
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
