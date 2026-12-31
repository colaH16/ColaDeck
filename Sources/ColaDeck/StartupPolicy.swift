import Foundation

/// What to connect when ColaDeck opens. Every choice is off until the user turns it on.
/// Login item registration belongs to macOS and is independent of all of them.
struct StartupPolicy {
    static let haKey = "restoreHAOnLaunch"
    static let usbKey = "connectUSBOnLaunch"
    /// Belongs to this Mac and is not part of a backup.
    static let d200Key = "connectD200OnLaunch"
    static let discordKey = "restoreDiscordOnLaunch"
    static let obsKey = "restoreOBSOnLaunch"
    static let elgatoNotice = "Elgato 앱을 종료한 후 ‘MK.2 연결’을 다시 누르세요."

    enum USB: Equatable { case skip, occupied, connect }
    let restoreHA: Bool
    let restoreDiscord: Bool
    /// Also set while locked: the client itself waits for the unlock before it reads the keychain.
    let restoreOBS: Bool
    let usb: USB
    /// Whether to try the D200 once. Its controller still checks the helper, the board and Ulanzi Studio.
    let connectD200: Bool

    /// `isRelaunch` means that the restart button opened the app. The user then connects a D200 by hand.
    init(defaults: UserDefaults, session: ConsoleSession, elgatoRunning: Bool, isRelaunch: Bool = false) {
        let unlocked = session == .unlocked
        // An interrupted restore may have written these choices without its board. Trust none of them until
        // it is settled, even if its journal is unreadable. Both models share the services, but only a restore
        // to MK.2 can change the USB choice.
        let mk2Pending = BackupTransaction.pending(defaults, grid: .mk2)
        let servicesSettled = !mk2Pending && !BackupTransaction.pending(defaults, grid: .d200)
        restoreHA = servicesSettled && unlocked && defaults.bool(forKey: Self.haKey)
        restoreDiscord = servicesSettled && unlocked && defaults.bool(forKey: Self.discordKey)
        restoreOBS = servicesSettled && defaults.bool(forKey: Self.obsKey)
        // No restore changes this choice, but the D200 can use the profile of either one.
        connectD200 = servicesSettled && unlocked && !isRelaunch && defaults.bool(forKey: Self.d200Key)
        if mk2Pending || !defaults.bool(forKey: Self.usbKey) {
            usb = .skip
        } else if elgatoRunning {
            usb = .occupied
        } else {
            usb = unlocked ? .connect : .skip
        }
    }

    /// Whether a deck has a settled profile to start with. A damaged or conflicting board is refused later,
    /// by the same check as for a connection by hand, which also tells the reason.
    @MainActor
    static func hasSettledProfile(_ deck: DeckID, in workspace: EditorWorkspace, defaults: UserDefaults) -> Bool {
        guard !workspace.needsChoice, let profile = workspace.assignment(on: deck) else { return false }
        return !BackupTransaction.pending(defaults, grid: profile)
    }

    /// Every service restores by itself, so one that fails or waits never holds up another.
    @MainActor
    func restoreServices(home: HomeAssistant, discord: DiscordClient, obs: OBSClient) {
        if restoreOBS { obs.restore() }
        if restoreDiscord { discord.restore() }
        if restoreHA {
            Task {
                // The user may already have connected or disconnected by hand.
                guard home.generation == 0 else { return }
                await home.restore()
            }
        }
    }
}
