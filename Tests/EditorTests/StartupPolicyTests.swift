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
}
