import Foundation

/// The Home Assistant entity whose own state a key tells through its action.
struct HomeTarget: Equatable, Sendable {
    let serverID: UUID
    let entityID: String
    /// A preset tells less about its entity than an ordinary action does.
    let isPreset: Bool
}

extension KeyAction {
    var homeTarget: HomeTarget? {
        switch self {
        case .ha(let binding):
            return HomeTarget(serverID: binding.serverID, entityID: binding.entityID, isPreset: false)
        case .preset(let preset):
            return HomeTarget(serverID: preset.serverID, entityID: preset.item.entityID, isPreset: true)
        case .discord, .obs, .folder, .previousPage, .nextPage, .local, .quota, .multi:
            return nil
        }
    }
}

extension Entry {
    /// Whether the key may tell the state of the device behind this gesture while locked: its label, its
    /// color and its warnings. Says nothing about whether the gesture may run, or whether the page opens.
    /// A value that is hidden while locked also hides the state of the same entity.
    public func homeStatusAllowed(longPress: Bool) -> Bool {
        guard visible, longPress ? longHomeStatusLocked : homeStatusLocked,
              let target = homeTarget(longPress: longPress) else { return false }
        return !hidesValue(of: target)
    }

    private func homeTarget(longPress: Bool) -> HomeTarget? {
        guard kind == .regular else { return nil }
        return (longPress ? longAction : action)?.homeTarget
    }

    private func hidesValue(of target: HomeTarget) -> Bool {
        guard let display, !display.showLocked else { return false }
        return display.serverID == target.serverID && display.entityID == target.entityID
    }

    /// Permissions of a hidden key or a missing action must not come back with the next one.
    mutating func dropUnusedHomeStatus() {
        homeStatusLocked = homeStatusLocked && visible && homeTarget(longPress: false) != nil
        longHomeStatusLocked = longHomeStatusLocked && visible && homeTarget(longPress: true) != nil
    }

    /// For keys from before v6 that a locked route leads to. Before these permissions existed, the lock
    /// screen told the state of the tap action, or of the long one on a key without a tap. The long action
    /// next to a tap could only warn, and only with a chosen state and permission to control its device.
    mutating func grantShownHomeStatus() {
        guard visible else { return }
        let isLongOnly = action == nil
        let followsAction = serviceDisplay == nil
        if let target = homeTarget(longPress: isLongOnly), !hidesValue(of: target) {
            let tellsState: Bool
            if case .ha(let binding)? = action ?? longAction, !binding.canTogglePower {
                // Its label is all there is to tell, and a shown value or a chosen state took its place.
                tellsState = followsAction && display?.showLocked != true
            } else {
                tellsState = true
            }
            if isLongOnly { longHomeStatusLocked = tellsState } else { homeStatusLocked = tellsState }
        }
        guard !isLongOnly, !followsAction, display == nil, case .ha(let binding)? = longAction else { return }
        longHomeStatusLocked = binding.target(preset: nil, locked: true, visible: visible) != nil
    }
}
