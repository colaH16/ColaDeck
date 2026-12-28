import DeckCore

/// How an unsaved key came to its service state. Only decides what a later input edit does to it,
/// so it never makes two drafts different.
struct ServiceBasis: Equatable, Sendable {
    enum Origin: Sendable {
        /// Set by the first Discord or OBS action. Follows that action until it is saved or chosen.
        case defaulted
        /// Written down so that an input edit does not change what an older key shows.
        case kept
    }

    /// Nil if the state was saved or chosen by the user, or if there is none.
    var origin: Origin?
    /// `showStatus` from before the key got a state, for when it loses the state again.
    var replacedStatus: Bool?
    /// Whether the key was already static next to a long press with a state. Another long press
    /// is then not its first one, and suggests nothing. Only a tap can still bring a state.
    var staysStatic = false

    static func == (_: ServiceBasis, _: ServiceBasis) -> Bool { true }
}

extension TileDraft {
    /// The Discord or OBS state the key shows. Matches `Entry.effectiveService`.
    var effectiveService: ServiceDisplay? {
        guard display == nil, serviceDisplay != .fixed else { return nil }
        return serviceDisplay ?? inputService
    }

    /// The state that a key without a choice shows because of its action.
    private var inputService: ServiceDisplay? { ServiceDisplay.suggested(for: action ?? longAction) }

    private var tapService: ServiceDisplay? { ServiceDisplay.suggested(for: action) }

    /// The states of both gestures, tap first.
    private var boundServices: [ServiceDisplay] {
        [action, longAction].compactMap { ServiceDisplay.suggested(for: $0) }
    }

    /// The permission needs a chosen state on a key that is itself shown while locked.
    private var canShowServiceLocked: Bool {
        guard display == nil, let serviceDisplay, serviceDisplay != .fixed else { return false }
        return kind != .regular || visible
    }

    /// Whether the state on the key leaves the title and icon to a new action. A state that stays on the
    /// key also keeps its title and icon.
    func followsState(of action: KeyAction) -> Bool {
        guard let service = effectiveService, serviceBasis.origin != .defaulted else { return true }
        return service == ServiceDisplay.suggested(for: action)
    }

    /// Completes an edit of `old`: input edits keep what the key shows, except that the first Discord
    /// or OBS action of a new key also brings its state. Permission to show a state while locked ends
    /// with the state.
    mutating func settleService(replacing old: TileDraft) {
        if battery?.icon == true {
            serviceDisplay = .fixed
            serviceBasis.origin = nil
        } else if display != nil {
            serviceDisplay = nil
            serviceBasis.origin = nil
        } else if serviceDisplay != old.serviceDisplay {
            serviceBasis.origin = nil
        } else if old.display == nil {
            followInputs(replacing: old)
        }
        if effectiveService == nil {
            if let status = serviceBasis.replacedStatus, showStatus == old.showStatus { showStatus = status }
            serviceBasis.replacedStatus = nil
        }
        serviceLocked = serviceLocked && canShowServiceLocked
            && kind == old.kind && serviceDisplay == old.serviceDisplay
        // A permission is given for this very state, which must not follow the action anymore.
        if serviceLocked { serviceBasis.origin = nil }
    }

    private mutating func followInputs(replacing old: TileDraft) {
        switch serviceBasis.origin {
        case .defaulted? where serviceBasis.staysStatic:
            // Only the tap brought the state, so without it the key is static again.
            if let tapService {
                serviceDisplay = tapService
            } else {
                serviceDisplay = inputService == nil ? nil : .fixed
                serviceBasis.origin = inputService == nil ? nil : .kept
            }
        case .defaulted?:
            guard let current = serviceDisplay, !boundServices.contains(current) else { return }
            serviceDisplay = boundServices.first
            if serviceDisplay == nil { serviceBasis.origin = nil }
        case .kept?:
            // Kept static only because of the long press; nobody chose that for a tap with a state.
            if !faceBasis.isSaved, serviceDisplay == .fixed, let tapService {
                serviceBasis.staysStatic = true
                return showByDefault(tapService)
            }
            // Back to an action that shows the same by itself.
            guard serviceDisplay == inputService ?? .fixed else { return }
            serviceDisplay = nil
            serviceBasis.origin = nil
        case nil:
            guard serviceDisplay == nil else { return }
            if faceBasis.isSaved {
                // A saved key goes on showing what it did, also if that was only its static icon.
                guard inputService != old.inputService else { return }
                serviceDisplay = old.inputService ?? .fixed
                serviceBasis.origin = .kept
                return
            }
            guard inputService != old.inputService else { return followLongPress(replacing: old) }
            if old.boundServices.isEmpty || (old.inputService == nil && tapService != nil) {
                serviceBasis.staysStatic = tapService != nil
                    && (serviceBasis.staysStatic || !old.boundServices.isEmpty)
                showByDefault(inputService)
            } else {
                serviceDisplay = old.inputService ?? .fixed
                serviceBasis.origin = .kept
            }
        }
    }

    /// The first long press with a state also brings it next to a tap without one, such as a page.
    /// The tap has to be there already: inputs that arrive together are restored, not assigned.
    private mutating func followLongPress(replacing old: TileDraft) {
        guard inputService == nil else { return }
        if !old.boundServices.isEmpty {
            serviceBasis.staysStatic = true
        } else if let service = boundServices.first, !serviceBasis.staysStatic,
                  action == old.shownAction(longPress: false) {
            showByDefault(service)
        }
    }

    private mutating func showByDefault(_ service: ServiceDisplay?) {
        serviceDisplay = service
        serviceBasis.origin = .defaulted
        serviceBasis.replacedStatus = showStatus
        showStatus = false
    }

    /// Brings back the state of a draft whose inputs are restored.
    mutating func restoreService(of old: TileDraft) {
        serviceDisplay = old.serviceDisplay
        serviceLocked = old.serviceLocked
        // Without its action, a default state was gone, and its status line with it.
        if old.serviceBasis.origin == .defaulted { showStatus = old.showStatus }
        serviceBasis = old.serviceBasis
    }
}

extension EditorModel {
    /// Shows a Discord or OBS state or AI usage, or with `.fixed` always the static icon, whatever the key does.
    /// Replaces a Home Assistant value. A key that gets a state starts without its status line.
    func chooseServiceDisplay(_ source: ServiceDisplay) {
        guard !readOnly else { return }
        let old = draft
        var updated = old
        updated.removeBatteryIcon()
        updated.display = nil
        updated.serviceDisplay = source
        updated.serviceBasis.origin = nil
        if source != .fixed, old.effectiveService == nil {
            if let saved = selectedEntry.map(TileDraft.init(entry:)), saved.effectiveService == source {
                updated.showStatus = saved.showStatus
            } else {
                updated.serviceBasis.replacedStatus = old.showStatus
                updated.showStatus = false
            }
        }
        draft = updated
    }

    /// Whether the chosen state may be shown while locked. Never a permission to control anything.
    /// Has no effect on hidden keys, and on keys that merely follow their action.
    func setServiceLocked(_ allowed: Bool) {
        guard !readOnly, draft.serviceLocked != allowed else { return }
        draft.serviceLocked = allowed
    }
}
