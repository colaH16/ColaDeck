import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// The state of the profile window. No window, device or saved preferences.
@MainActor
struct ProfileManagementTests {
    /// Stands in for the workspace and the devices.
    @MainActor
    private final class Fake {
        var snapshot = ProfileSnapshot(profiles: [.mk2, .d200], names: [.mk2: "하나", .d200: "둘"],
                                       assignments: [.mk2: .mk2, .d200: .d200])
        var links: [DeckID: ProfileDeckLink] = [:]
        var console = ConsoleSession.unlocked
        var accepts = true
        var applied = 0
        var stored: [[DeckID: Bool]] = []

        func open() -> ProfileManagementSession {
            ProfileManagementSession(host: .init(
                snapshot: { self.snapshot }, link: { self.links[$0] ?? .off }, console: { self.console },
                apply: { names, assignments in
                    guard self.accepts else { return false }
                    self.applied += 1
                    self.snapshot.names = names
                    self.snapshot.assignments = assignments
                    return true
                },
                storeLaunch: { changes in
                    self.stored.append(changes)
                    for (deck, isOn) in changes {
                        if isOn { self.snapshot.launch.insert(deck) } else { self.snapshot.launch.remove(deck) }
                    }
                }))
        }
    }

    // MARK: Editing

    @Test func aDeckHasOneProfileOrNone() {
        let fake = Fake(), session = fake.open()
        session.toggle(.d200, on: .mk2)
        #expect(session.draft.assignments == [.mk2: .d200, .d200: .d200])
        session.toggle(.d200, on: .mk2)
        #expect(session.draft.assignments == [.d200: .d200] && session.draft.canApply)
        session.toggle(.mk2, on: .mk2)
        #expect(!session.draft.isDirty && !session.draft.canApply)
    }

    @Test func nothingChangesBeforeApplyAndClosingDiscards() {
        let fake = Fake(), session = fake.open()
        session.setName("방송", for: .mk2)
        session.toggle(.d200, on: .d200)
        #expect(session.draft.isDirty && fake.applied == 0)
        #expect(fake.snapshot.names[.mk2] == "하나" && fake.snapshot.assignments[.d200] == .d200)
        session.reload()
        #expect(!session.draft.isDirty && session.draft.names[.mk2] == "하나" && fake.applied == 0)
    }

    @Test func applyingStoresCleanNamesAndLeavesNoDraft() {
        let fake = Fake(), session = fake.open()
        session.setName(" 방송 ", for: .mk2)
        session.toggle(.mk2, on: .d200)
        session.apply()
        #expect(fake.applied == 1 && fake.snapshot.names == [.mk2: "방송", .d200: "둘"])
        #expect(fake.snapshot.assignments == [.mk2: .mk2, .d200: .mk2])
        #expect(!session.draft.isDirty && session.notice?.kind == .success)
        session.apply()
        #expect(fake.applied == 1)
    }

    @Test func namesMustBeUniqueAndNotEmpty() {
        let fake = Fake(), session = fake.open()
        session.setName(" 둘 ", for: .mk2)
        #expect(session.draft.nameIssue(.mk2) != nil && session.draft.nameIssue(.d200) != nil)
        session.apply()
        #expect(fake.applied == 0 && session.notice?.kind == .failure)
        session.setName(" \n", for: .mk2)
        #expect(session.draft.nameIssue(.mk2) != nil && !session.draft.canApply)
        // Two names can be exchanged in one step.
        session.setName("둘", for: .mk2)
        session.setName("하나", for: .d200)
        #expect(session.draft.canApply)
    }

    @Test func theNameOfAHiddenProfileIsTaken() {
        let fake = Fake()
        fake.snapshot = ProfileSnapshot(profiles: [.mk2], names: [.mk2: "하나"], assignments: [:], reserved: ["프로필 2"])
        let session = fake.open()
        session.setName("프로필 2", for: .mk2)
        #expect(session.draft.nameIssue(.mk2) != nil && !session.draft.canApply)
    }

    @Test func anUnusableProfileCanOnlyBeTakenAway() {
        let fake = Fake()
        fake.snapshot.unusable = [.d200]
        let session = fake.open()
        session.toggle(.d200, on: .mk2)
        #expect(!session.draft.isDirty)
        session.toggle(.d200, on: .d200)
        #expect(session.draft.canApply && session.draft.canToggle(.d200, on: .d200))
    }

    // MARK: Changes from elsewhere

    @Test func aCleanWindowFollowsAndAnEditIsNeverReplaced() {
        let fake = Fake(), session = fake.open()
        fake.snapshot.names[.d200] = "새 이름"
        session.refresh()
        #expect(session.draft.names[.d200] == "새 이름" && !session.draft.isStale)

        session.setName("방송", for: .mk2)
        fake.snapshot.assignments[.d200] = nil
        // Also noticed without a refresh of the window.
        session.apply()
        #expect(session.draft.isStale && session.draft.names[.mk2] == "방송")
        #expect(fake.applied == 0 && session.notice?.kind == .failure)
        session.reload()
        #expect(!session.draft.isStale && session.draft.assignments == [.mk2: .mk2])
    }

    @Test func aBoardThatBecomesUnusableBlocksOnlyItsNewAssignment() {
        let fake = Fake(), session = fake.open()
        session.toggle(.d200, on: .mk2)
        fake.snapshot.unusable = [.d200]
        session.refresh()
        #expect(!session.draft.isStale && !session.draft.canApply)
        session.apply()
        #expect(fake.applied == 0)
    }

    // MARK: Applying

    @Test(arguments: [ConsoleSession.locked, .unknown])
    func nothingIsAppliedUnlessUnlocked(_ console: ConsoleSession) {
        let fake = Fake(), session = fake.open()
        fake.console = console
        session.setName("방송", for: .mk2)
        session.apply()
        #expect(fake.applied == 0 && session.draft.isDirty && session.notice?.kind == .failure)
    }

    @Test func aRefusedChangeKeepsTheInput() {
        let fake = Fake(), session = fake.open()
        fake.accepts = false
        session.setName("방송", for: .mk2)
        session.apply()
        #expect(session.draft.names[.mk2] == "방송" && session.draft.canApply && session.notice?.kind == .failure)
    }

    @Test func takingTheProfileFromAConnectedD200AsksFirst() {
        let fake = Fake(), session = fake.open()
        fake.links[.d200] = .connected
        session.toggle(.d200, on: .d200)
        session.apply()
        #expect(session.isAsking && session.asked == [.d200] && fake.applied == 0)
        #expect(session.questionMessage.contains(ProfileManagementDraft.macroWarning))
        session.cancelQuestion()
        session.confirm()
        #expect(fake.applied == 0 && session.draft.isDirty)

        session.apply()
        session.confirm()
        #expect(fake.applied == 1 && fake.snapshot.assignments[.d200] == nil && !session.isAsking)
    }

    @Test func theAnswerCountsOnlyForTheDecksAskedAbout() {
        let fake = Fake(), session = fake.open()
        fake.links[.mk2] = .inUse
        session.toggle(.mk2, on: .mk2)
        session.toggle(.d200, on: .d200)
        session.apply()
        #expect(session.asked == [.mk2])
        #expect(!session.questionMessage.contains(ProfileManagementDraft.macroWarning))
        fake.links[.d200] = .connected
        session.confirm()
        #expect(fake.applied == 0 && session.notice?.kind == .failure && session.draft.isDirty)
    }

    @Test func aLockDuringTheQuestionStopsTheChange() {
        let fake = Fake(), session = fake.open()
        fake.links[.d200] = .connecting
        session.toggle(.d200, on: .d200)
        session.apply()
        fake.console = .locked
        session.confirm()
        #expect(fake.applied == 0 && session.draft.isDirty)
    }

    @Test func onlyALostProfileInUseNeedsAQuestion() {
        for link in [ProfileDeckLink.off, .settling] {
            let fake = Fake(), session = fake.open()
            fake.links[.d200] = link
            session.toggle(.d200, on: .d200)
            session.apply()
            #expect(!session.isAsking && fake.applied == 1)
        }
        let fake = Fake(), session = fake.open()
        fake.links[.d200] = .connected
        session.toggle(.mk2, on: .d200)
        session.apply()
        #expect(!session.isAsking && fake.applied == 1)
    }

    @Test func theEffectsWarnOnlyAboutALiveDisconnect() {
        var draft = ProfileManagementDraft(Fake().snapshot)
        let unchanged = draft.effects { _ in .connected }
        draft.toggle(.d200, on: .d200)
        let offline = draft.effects { _ in .off }, live = draft.effects { _ in .connected }
        #expect(unchanged.isEmpty && offline.map(\.isWarning) == [false])
        #expect(live.map(\.isWarning) == [true, true])
        #expect(live.last?.text == ProfileManagementDraft.macroWarning)
    }

    @Test func devicesHaveTheNamesOfTheDeviceSettings() {
        #expect(ProfileManagementDraft.decks.map(\.kind.managedTitle) == ["Stream Deck MK.2", "D200"])
        var draft = ProfileManagementDraft(Fake().snapshot)
        draft.toggle(.mk2, on: .mk2)
        let effects = draft.effects { _ in .off }
        #expect(effects.count == 1 && effects[0].text.hasPrefix(DeviceSettingsRow.name(.mk2)))
    }

    // MARK: Connecting at launch

    @Test func aLaunchChoiceWaitsForApplyAndLeavesProfilesAlone() {
        let fake = Fake(), session = fake.open()
        fake.links = [.mk2: .inUse, .d200: .connected]
        #expect(session.draft.launch.isEmpty)
        session.toggleLaunch(.d200)
        #expect(session.draft.canApply && fake.stored.isEmpty)
        session.reload()
        #expect(!session.draft.isDirty && session.draft.launch.isEmpty && fake.stored.isEmpty)

        session.toggleLaunch(.d200)
        session.apply()
        // Not even the same profiles are applied again, and nothing is asked.
        #expect(fake.applied == 0 && fake.stored == [[.d200: true]] && !session.isAsking)
        #expect(!session.draft.isDirty && session.draft.launch == [.d200] && session.notice?.kind == .success)
        session.toggleLaunch(.d200)
        session.apply()
        #expect(fake.applied == 0 && fake.stored.last == [.d200: false])
    }

    @Test func onlyAChangedLaunchChoiceIsStored() {
        let fake = Fake()
        fake.snapshot.launch = [.mk2]
        let session = fake.open()
        session.setName("방송", for: .mk2)
        session.apply()
        #expect(fake.applied == 1 && fake.stored.isEmpty)
        session.toggleLaunch(.d200)
        session.toggleLaunch(.mk2)
        session.toggleLaunch(.mk2)
        session.apply()
        #expect(fake.applied == 1 && fake.stored == [[.d200: true]] && fake.snapshot.launch == [.mk2, .d200])
    }

    @Test func aLaunchChoiceStaysWithItsDeck() {
        let fake = Fake()
        fake.snapshot.launch = [.d200]
        let session = fake.open()
        session.toggle(.mk2, on: .d200)
        #expect(session.draft.launch == [.d200])
        session.toggle(.mk2, on: .d200)
        #expect(session.draft.isLaunchPaused(.d200))
        session.apply()
        #expect(fake.snapshot.assignments[.d200] == nil && fake.snapshot.launch == [.d200] && fake.stored.isEmpty)

        // A new profile makes it count again, so the warning does too.
        session.toggle(.d200, on: .d200)
        #expect(!session.draft.isLaunchPaused(.d200))
        #expect(session.draft.effects { _ in .off }.last?.text == ProfileManagementDraft.launchWarning)
    }

    @Test func withoutAProfileALaunchChoiceCanOnlyBeCleared() {
        let fake = Fake()
        fake.snapshot.assignments = [:]
        fake.snapshot.launch = [.d200]
        let session = fake.open()
        session.toggleLaunch(.mk2)
        #expect(!session.draft.isDirty && !session.draft.canToggleLaunch(.mk2))
        session.toggleLaunch(.d200)
        // Restoring the saved choice stays possible.
        #expect(session.draft.launch.isEmpty && session.draft.canToggleLaunch(.d200))
        session.apply()
        #expect(fake.stored == [[.d200: false]] && !session.draft.canToggleLaunch(.d200))
    }

    @Test func aLaunchChoiceChangedElsewhereMakesTheEditStale() {
        let fake = Fake(), session = fake.open()
        fake.snapshot.launch = [.mk2]
        session.refresh()
        #expect(session.draft.launch == [.mk2] && !session.draft.isStale)
        session.toggleLaunch(.d200)
        fake.snapshot.launch = []
        session.apply()
        #expect(session.draft.isStale && fake.stored.isEmpty && session.notice?.kind == .failure)
    }

    @Test func aRefusedOrLockedChangeStoresNoLaunchChoice() {
        let fake = Fake(), session = fake.open()
        fake.accepts = false
        session.setName("방송", for: .mk2)
        session.toggleLaunch(.d200)
        session.apply()
        #expect(fake.stored.isEmpty && session.draft.launch == [.d200] && session.draft.canApply)
        fake.accepts = true
        fake.console = .locked
        session.apply()
        #expect(fake.stored.isEmpty && fake.applied == 0 && session.draft.isDirty)
    }

    @Test func onlyTheD200WarnsAboutConnectingAtLaunch() {
        var mk2 = ProfileManagementDraft(Fake().snapshot), d200 = mk2
        mk2.toggleLaunch(.mk2)
        d200.toggleLaunch(.d200)
        #expect(mk2.effects { _ in .off }.map(\.isWarning) == [false])
        let effects = d200.effects { _ in .off }
        #expect(effects.map(\.isWarning) == [false, true])
        #expect(effects.last?.text == ProfileManagementDraft.launchWarning)
        for part in ["일반 연결", "기본 키보드 매크로", "실패"] {
            #expect(ProfileManagementDraft.launchWarning.contains(part))
        }
    }

    @Test func launchChoicesAreSavedApart() throws {
        let suite = "ColaDeck.Tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(ProfileLaunch.read(defaults).isEmpty)
        #expect(ProfileLaunch.key(.mk2) == "connectUSBOnLaunch" && ProfileLaunch.key(.d200) == "connectD200OnLaunch")
        ProfileLaunch.store([.d200: true], in: defaults)
        #expect(ProfileLaunch.read(defaults) == [.d200])
        #expect(defaults.object(forKey: StartupPolicy.usbKey) == nil)
        ProfileLaunch.store([.mk2: true, .d200: false], in: defaults)
        #expect(ProfileLaunch.read(defaults) == [.mk2])
    }

    // MARK: Workspace

    /// A profile for a D200 only, as after a restart with no device attached.
    @Test func aProfileForAD200OnlyKeepsItsLookOffline() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "ColaDeck.Tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try BoardStore(url: root.appending(path: "board.json")).save(Board(first: [], grid: .mk2))
        let workspace = EditorWorkspace(root: root, preferences: ProfilePreferences(defaults))
        let session = ProfileManagementSession(host: .init(
            snapshot: { ProfileSnapshot(workspace) }, link: { _ in .off }, console: { .unlocked },
            apply: { workspace.applyManagement(names: $0, assignments: $1) }, storeLaunch: { _ in }))
        // The second click on a checked box.
        session.toggle(.mk2, on: .mk2)
        session.apply()

        for current in [workspace, EditorWorkspace(root: root, preferences: ProfilePreferences(defaults))] {
            let controls = EditorDeviceControls(assigned: current.assignedKinds(to: .mk2))
            #expect(current.assignment(on: .mk2) == nil && current.assignment(on: .d200) == .mk2)
            #expect(current.mk2.showsStorage && current.mk2.isStorage(14) && !current.mk2.isStorage(13))
            #expect(!controls.showsMK2 && controls.showsD200Row(isInUse: false))
        }
    }

    @Test func theWorkspaceChangesOnceAndKeepsItsSelection() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try BoardStore(url: root.appending(path: "board.json")).save(Board(first: [], grid: .mk2))
        try BoardStore(url: root.appending(path: "D200/board.json"), grid: .d200).save(Board(first: [], grid: .d200))
        let workspace = EditorWorkspace(root: root)
        #expect(workspace.select(.mk2))
        var changes = 0
        workspace.onActivation = { changes += 1 }
        let session = ProfileManagementSession(host: .init(
            snapshot: { ProfileSnapshot(workspace) }, link: { _ in .off }, console: { .unlocked },
            apply: { workspace.applyManagement(names: $0, assignments: $1) }, storeLaunch: { _ in }))
        session.setName("방송", for: .d200)
        session.toggle(.d200, on: .mk2)
        session.toggle(.d200, on: .d200)
        #expect(changes == 0 && workspace.assignment(on: .d200) == .d200)
        session.apply()
        #expect(changes == 1 && workspace.selected == .mk2 && workspace.d200.profileName == "방송")
        #expect(workspace.assignment(on: .mk2) == .d200 && workspace.assignment(on: .d200) == nil)
        #expect(!session.draft.isDirty)
    }

    @Test func openingTheWindowAddsNoProfile() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let workspace = EditorWorkspace(root: root)
        let snapshot = ProfileSnapshot(workspace)
        #expect(snapshot.profiles == [.mk2] && workspace.profiles == [.mk2])
        #expect(snapshot.reserved == [workspace.d200.profileName])
    }
}
