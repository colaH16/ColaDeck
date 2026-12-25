import Foundation

/// What to connect when ColaDeck opens. Every choice is off until the user turns it on.
/// Login item registration belongs to macOS and is independent of all of them.
struct StartupPolicy {
    static let haKey = "restoreHAOnLaunch"
    static let usbKey = "connectUSBOnLaunch"
    static let discordKey = "restoreDiscordOnLaunch"
    static let obsKey = "restoreOBSOnLaunch"
    static let elgatoNotice = "Elgato 앱을 종료한 후 ‘MK.2 연결’을 다시 누르세요."

    enum USB: Equatable { case skip, occupied, connect }
    let restoreHA: Bool
    let restoreDiscord: Bool
    /// Also set while locked: the client itself waits for the unlock before it reads the keychain.
    let restoreOBS: Bool
    let usb: USB

    init(defaults: UserDefaults, session: ConsoleSession, elgatoRunning: Bool) {
        let unlocked = session == .unlocked
        restoreHA = unlocked && defaults.bool(forKey: Self.haKey)
        restoreDiscord = unlocked && defaults.bool(forKey: Self.discordKey)
        restoreOBS = defaults.bool(forKey: Self.obsKey)
        if !defaults.bool(forKey: Self.usbKey) {
            usb = .skip
        } else if elgatoRunning {
            usb = .occupied
        } else {
            usb = unlocked ? .connect : .skip
        }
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
