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
