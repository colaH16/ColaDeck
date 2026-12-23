import Foundation

/// Login item registration belongs to macOS, independent of both startup options.
struct StartupPolicy {
    static let haKey = "restoreHAOnLaunch"
    static let usbKey = "connectUSBOnLaunch"
    static let elgatoNotice = "Elgato 앱을 종료한 후 ‘MK.2 연결’을 다시 누르세요."

    enum USB: Equatable { case skip, occupied, connect }
    let restoreHA: Bool
    let usb: USB

    init(defaults: UserDefaults, session: ConsoleSession, elgatoRunning: Bool) {
        let unlocked = session == .unlocked
        restoreHA = unlocked && defaults.bool(forKey: Self.haKey)
        if !defaults.bool(forKey: Self.usbKey) {
            usb = .skip
        } else if elgatoRunning {
            usb = .occupied
        } else {
            usb = unlocked ? .connect : .skip
        }
    }
}
