import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// AC-001, AC-014, AC-015: no SMAppService registration, USB or Keychain access in tests.
struct StartupPolicyTests {
    @Test func independentSettingsAndOccupation() throws {
        let name = "ColaDeck.Tests." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        func policy(_ session: ConsoleSession = .unlocked, busy: Bool = false) -> StartupPolicy {
            StartupPolicy(defaults: store, session: session, elgatoRunning: busy)
        }
        #expect(!policy().restoreHA && policy().usb == .skip)
        for ha in [true, false] {
            for usb in [true, false] {
                store.set(ha, forKey: StartupPolicy.haKey)
                store.set(usb, forKey: StartupPolicy.usbKey)
                #expect(policy().restoreHA == ha)
                #expect(policy().usb == (usb ? .connect : .skip))
                #expect(policy(busy: true).restoreHA == ha)
                #expect(policy(busy: true).usb == (usb ? .occupied : .skip))
                for session in [ConsoleSession.locked, .unknown] {
                    #expect(!policy(session).restoreHA && policy(session).usb == .skip)
                }
            }
        }
        #expect(StartupPolicy.elgatoNotice.contains("Elgato") && StartupPolicy.elgatoNotice.contains("MK.2 연결"))
    }

    // AC-071: the app died after a restore wrote the preferences, and the target board is unreadable at launch.
    @Test(arguments: DeckGrid.allCases)
    func interruptedRestoreStartsNothingItMayHaveChanged(_ grid: DeckGrid) throws {
        let name = "ColaDeck.Tests." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        func policy(_ session: ConsoleSession = .unlocked, busy: Bool = false) -> StartupPolicy {
            StartupPolicy(defaults: store, session: session, elgatoRunning: busy)
        }
        // A D200 restore never writes the USB choice, so the user made this one.
        if grid == .d200 { store.set(true, forKey: StartupPolicy.usbKey) }
        let old = Board(first: [], grid: grid)
        let new = Board(first: [Tile(title: "New", symbol: "", colorIndex: 0)], grid: grid)
        let before = BackupPayload(board: old, settings: BackupGeneral(store, grid: grid))
        var settings = before.settings
        settings.home = true
        settings.discord = true
        settings.obs = true
        if grid == .mk2 { settings.usb = true }
        let key = grid.backupKey("ColaDeck.pendingRestore.v1")
        var captured: Data?
        try BackupTransaction.commit(defaults: store, before: before,
                                     after: BackupPayload(board: new, settings: settings)) {
            captured = store.data(forKey: key)
        }
        let journal = try #require(captured)
        let settled = policy()
        #expect(settled.restoreHA && settled.restoreDiscord && settled.restoreOBS && settled.usb == .connect)

        // The preferences are written, but the journal is still there.
        store.set(journal, forKey: key)
        for session in [ConsoleSession.unlocked, .locked, .unknown] {
            let launch = policy(session)
            #expect(!launch.restoreHA && !launch.restoreDiscord && !launch.restoreOBS)
        }
        #expect(policy().usb == (grid == .d200 ? .connect : .skip))
        #expect(policy(busy: true).usb == (grid == .d200 ? .occupied : .skip))
        #expect(store.data(forKey: key) == journal)

        // Once the board is readable, settling restores the old choices.
        try BackupTransaction.resume(store, board: old)
        let resumed = policy()
        #expect(!resumed.restoreHA && !resumed.restoreDiscord && !resumed.restoreOBS)
        #expect(resumed.usb == (grid == .d200 ? .connect : .skip))
        // The user's own choices work again.
        store.set(true, forKey: StartupPolicy.haKey)
        #expect(policy().restoreHA)
    }

    // MARK: D200

    private func using(_ check: (UserDefaults) throws -> Void) throws {
        let name = "ColaDeck.Tests." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        try check(store)
    }

    @Test func d200IsOffByDefaultAndIndependentOfTheMK2() throws {
        try using { store in
            #expect(StartupPolicy.d200Key == "connectD200OnLaunch" && StartupPolicy.usbKey == "connectUSBOnLaunch")
            func policy(_ session: ConsoleSession = .unlocked, busy: Bool = false) -> StartupPolicy {
                StartupPolicy(defaults: store, session: session, elgatoRunning: busy)
            }
            #expect(!policy().connectD200)
            store.set(true, forKey: D200Controller.autoRecoverKey)
            #expect(!policy().connectD200)
            for d200 in [true, false] {
                for usb in [true, false] {
                    store.set(d200, forKey: StartupPolicy.d200Key)
                    store.set(usb, forKey: StartupPolicy.usbKey)
                    #expect(policy().connectD200 == d200 && policy().usb == (usb ? .connect : .skip))
                    // The Elgato app does not use a D200.
                    #expect(policy(busy: true).connectD200 == d200)
                    #expect(!policy(.locked).connectD200 && !policy(.unknown).connectD200)
                    #expect(!policy().restoreHA && !policy().restoreDiscord && !policy().restoreOBS)
                }
            }
        }
    }

    @Test func relaunchSkipsOnlyTheD200() throws {
        try using { store in
            for key in [StartupPolicy.d200Key, StartupPolicy.usbKey, StartupPolicy.haKey, StartupPolicy.discordKey,
                        StartupPolicy.obsKey] { store.set(true, forKey: key) }
            let relaunch = StartupPolicy(defaults: store, session: .unlocked, elgatoRunning: false, isRelaunch: true)
            #expect(!relaunch.connectD200 && relaunch.usb == .connect)
            #expect(relaunch.restoreHA && relaunch.restoreDiscord && relaunch.restoreOBS)
            // The choice is kept for the next ordinary launch.
            #expect(StartupPolicy(defaults: store, session: .unlocked, elgatoRunning: false).connectD200)
        }
    }

    @Test func d200ChoiceIsNoPartOfABackup() throws {
        try using { store in
            let before = DeckGrid.allCases.map { BackupGeneral(store, grid: $0) }
            store.set(true, forKey: StartupPolicy.d200Key)
            #expect(DeckGrid.allCases.map { BackupGeneral(store, grid: $0) } == before)
        }
    }

    @Test(arguments: DeckGrid.allCases)
    func anyPendingRestoreSkipsTheD200(_ grid: DeckGrid) throws {
        try using { store in
            store.set(true, forKey: StartupPolicy.d200Key)
            let key = grid.backupKey("ColaDeck.pendingRestore.v1")
            store.set(Data("damaged".utf8), forKey: key)
            #expect(!StartupPolicy(defaults: store, session: .unlocked, elgatoRunning: false).connectD200)
            store.removeObject(forKey: key)
            #expect(StartupPolicy(defaults: store, session: .unlocked, elgatoRunning: false).connectD200)
        }
    }

    @MainActor
    @Test func decksNeedAChosenAssignedAndSettledProfile() throws {
        try using { store in
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            try FileManager.default.createDirectory(at: root.appending(path: "D200"), withIntermediateDirectories: true)
            try BoardStore(url: root.appending(path: "board.json")).save(Board(first: []))
            try BoardStore(url: root.appending(path: "D200/board.json"), grid: .d200).save(Board(first: [], grid: .d200))
            let workspace = EditorWorkspace(root: root, preferences: ProfilePreferences(store))
            @MainActor func ready() -> [Bool] {
                [DeckID.mk2, .d200].map { StartupPolicy.hasSettledProfile($0, in: workspace, defaults: store) }
            }
            #expect(workspace.needsChoice && ready() == [false, false])
            #expect(workspace.select(.mk2) && ready() == [true, true])

            // What counts is the profile that a deck uses, not its own kind.
            let key = DeckGrid.d200.backupKey("ColaDeck.pendingRestore.v1")
            store.set(Data("damaged".utf8), forKey: key)
            #expect(ready() == [true, false])
            #expect(workspace.activate(.d200, on: .mk2) && ready() == [false, false])
            store.removeObject(forKey: key)
            #expect(ready() == [true, true])

            let names = Dictionary(uniqueKeysWithValues: workspace.models.map { ($0.grid, $0.profileName) })
            #expect(workspace.applyManagement(names: names, assignments: [.mk2: .mk2]) && ready() == [true, false])
            #expect(workspace.applyManagement(names: names, assignments: [.d200: .mk2]) && ready() == [false, true])
        }
    }

    @Test func damagedOrDualJournalsStartNothingTheyMayHaveChanged() throws {
        let name = "ColaDeck.Tests." + UUID().uuidString
        let store = try #require(UserDefaults(suiteName: name))
        defer { store.removePersistentDomain(forName: name) }
        for key in [StartupPolicy.haKey, StartupPolicy.discordKey, StartupPolicy.obsKey, StartupPolicy.usbKey] {
            store.set(true, forKey: key)
        }
        let journals: [Any] = [Data("damaged".utf8), "not data"]
        for journal in journals {
            for grids in [[DeckGrid.mk2], [.d200], [.mk2, .d200]] {
                let keys = grids.map { $0.backupKey("ColaDeck.pendingRestore.v1") }
                for key in keys { store.set(journal, forKey: key) }
                for grid in grids {
                    #expect(throws: (any Error).self) {
                        try BackupTransaction.resume(store, board: Board(first: [], grid: grid))
                    }
                }
                let launch = StartupPolicy(defaults: store, session: .unlocked, elgatoRunning: false)
                #expect(!launch.restoreHA && !launch.restoreDiscord && !launch.restoreOBS)
                #expect(launch.usb == (grids.contains(.mk2) ? .skip : .connect))
                #expect(keys.allSatisfy { store.object(forKey: $0) != nil })
                for key in keys { store.removeObject(forKey: key) }
            }
        }
    }
}
