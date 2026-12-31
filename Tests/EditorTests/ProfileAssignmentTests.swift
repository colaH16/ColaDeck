import DeckCore
import Foundation
import Testing
@testable import ColaDeck

// Which profile each deck uses, including none. Temporary files and preferences only. No device, window or service.
@MainActor
struct ProfileAssignmentTests {
    @MainActor private final class Mac {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let defaults: UserDefaults
        private let suite: String

        init(_ saved: [ProfileID]) throws {
            let name = "ColaDeck.Tests." + UUID().uuidString
            suite = name
            defaults = try #require(UserDefaults(suiteName: name))
            try FileManager.default.createDirectory(at: root.appending(path: "D200"), withIntermediateDirectories: true)
            for id in saved { try save(id) }
        }

        func remove() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        var preferences: ProfilePreferences { ProfilePreferences(defaults) }

        func file(_ id: ProfileID) -> URL { root.appending(path: id == .mk2 ? "board.json" : "D200/board.json") }

        func save(_ id: ProfileID) throws {
            try BoardStore(url: file(id), grid: id).save(Board(first: [], grid: id))
        }

        func damage(_ id: ProfileID) throws { try Data("broken".utf8).write(to: file(id)) }

        func contents() -> [Data?] { ProfileID.allCases.map { try? Data(contentsOf: file($0)) } }

        func launch() -> EditorWorkspace { EditorWorkspace(root: root, preferences: preferences) }
    }

    private func using(_ saved: [ProfileID] = [], _ check: (Mac) throws -> Void) throws {
        let mac = try Mac(saved)
        defer { mac.remove() }
        try check(mac)
    }

    private func names(_ workspace: EditorWorkspace) -> [ProfileID: String] {
        Dictionary(uniqueKeysWithValues: workspace.profiles.map { ($0, workspace.model($0).profileName) })
    }

    private func assign(_ assignments: [DeckID: ProfileID], in workspace: EditorWorkspace) -> Bool {
        workspace.applyManagement(names: names(workspace), assignments: assignments)
    }

    private func decks(_ workspace: EditorWorkspace) -> [ProfileID?] {
        [workspace.assignment(on: .mk2), workspace.assignment(on: .d200)]
    }

    // MARK: No profile

    @Test func anUnassignedDeckStaysWithoutAProfile() throws {
        try using([.mk2, .d200]) { mac in
            let before = mac.contents()
            let workspace = mac.launch()
            #expect(assign([.d200: .d200], in: workspace))
            #expect(decks(workspace) == [nil, .d200])
            #expect(workspace.assignedKinds(to: .mk2).isEmpty && workspace.assignedKinds(to: .d200) == [.d200])
            // Still has a model for whatever needs one.
            #expect(workspace.model(on: .mk2) === workspace.mk2)

            // Neither a launch, a save nor a reload brings a default back.
            let next = mac.launch()
            #expect(decks(next) == [nil, .d200] && mac.contents() == before)
            #expect(next.select(.mk2))
            next.mk2.addPage()
            next.mk2.reload()
            #expect(decks(next) == [nil, .d200])
            #expect(decks(mac.launch()) == [nil, .d200])
        }
    }

    @Test func allDecksCanBeUnassignedWhileProfilesStayEditable() throws {
        try using([.mk2, .d200]) { mac in
            let workspace = mac.launch()
            #expect(assign([:], in: workspace) && decks(workspace) == [nil, nil])
            let next = mac.launch()
            #expect(decks(next) == [nil, nil] && next.profiles == ProfileID.allCases)
            #expect(next.mk2.geometry == .mk2 && next.d200.geometry == .d200)
            #expect(next.select(.d200))
            next.d200.draft.title = "새 키"
            next.d200.saveDraft()
            #expect(next.d200.tile(at: 0)?.title == "새 키" && decks(next) == [nil, nil])
        }
    }

    @Test func unassignmentOutlivesTheFirstSaves() throws {
        try using { mac in
            let workspace = mac.launch()
            #expect(assign([.mk2: .mk2], in: workspace) && !workspace.mk2.store.hasStoredFile)
            #expect(decks(mac.launch()) == [.mk2, nil])

            workspace.mk2.addPage()
            #expect(workspace.select(.d200))
            workspace.d200.addPage()
            #expect(decks(workspace) == [.mk2, nil])
            #expect(decks(mac.launch()) == [.mk2, nil])
        }
    }

    @Test func aRestoreIntoANewSlotAssignsNothing() throws {
        try using([.mk2]) { mac in
            let workspace = mac.launch()
            #expect(assign([.mk2: .mk2], in: workspace))
            var restored = workspace.d200.layout
            _ = try restored.addPage()
            try workspace.d200.restoreBoard(restored, replacing: workspace.d200.layout)
            #expect(workspace.d200.store.hasStoredFile && workspace.profiles == ProfileID.allCases)
            #expect(decks(workspace) == [.mk2, nil] && decks(mac.launch()) == [.mk2, nil])
        }
    }

    @Test func theFirstChoiceKeepsAnUnassignedDeck() throws {
        try using([.mk2, .d200]) { mac in
            mac.preferences.setUnassigned(.d200)
            let workspace = mac.launch()
            #expect(workspace.needsChoice && decks(workspace) == [.mk2, nil])
            #expect(workspace.select(.d200) && decks(workspace) == [.mk2, nil])
            let next = mac.launch()
            #expect(!next.needsChoice && next.selected == .d200 && decks(next) == [.mk2, nil])
        }
    }

    @Test func anUnknownLegacyValueStillGetsADefault() throws {
        try using([.mk2]) { mac in
            mac.defaults.set("unknown", forKey: "profile.deck.d200")
            #expect(decks(mac.launch()) == [.mk2, .mk2])
            #expect(mac.preferences.choice(on: .d200) == .profile(.mk2))
        }
    }

    @Test func aProfileThatIsNotSavedYetKeepsItsDeck() throws {
        try using([.mk2]) { mac in
            let workspace = mac.launch()
            #expect(workspace.select(.d200) && assign([.mk2: .mk2, .d200: .d200], in: workspace))
            let before = mac.contents()
            #expect(before[1] == nil)
            let next = mac.launch()
            #expect(next.profiles == ProfileID.allCases && decks(next) == [.mk2, .d200])
            #expect(mac.contents() == before)
        }
    }

    // MARK: Applying

    @Test func onlyAChangedDeckIsReportedAndOnlyAfterwards() throws {
        try using([.mk2, .d200]) { mac in
            let workspace = mac.launch()
            var seen: [[ProfileID?]] = [], seenNames: [String] = []
            workspace.onActivation = {
                seen.append(decks(workspace))
                seenNames.append(workspace.mk2.profileName)
            }
            #expect(assign([.mk2: .mk2, .d200: .d200], in: workspace) && seen.isEmpty)
            #expect(workspace.applyManagement(names: [.mk2: "업무", .d200: "방송"],
                                              assignments: [.mk2: .mk2, .d200: .d200]) && seen.isEmpty)
            #expect(workspace.applyManagement(names: [.mk2: "집", .d200: "방송"], assignments: [.mk2: .d200]))
            #expect(seen == [[.d200, nil]] && seenNames == ["집"])
            let next = mac.launch()
            #expect(next.mk2.profileName == "집" && next.d200.profileName == "방송" && decks(next) == [.d200, nil])
        }
    }

    @Test func namesCanBeExchanged() throws {
        try using([.mk2, .d200]) { mac in
            let workspace = mac.launch()
            #expect(workspace.applyManagement(names: [.mk2: "프로필 2", .d200: " 프로필 1\n"],
                                              assignments: [.mk2: .mk2, .d200: .d200]))
            #expect(workspace.mk2.profileName == "프로필 2" && workspace.d200.profileName == "프로필 1")
        }
    }

    @Test func anInvalidChangeAppliesNothing() throws {
        try using([.mk2, .d200]) { mac in
            let workspace = mac.launch()
            var changes = 0
            workspace.onActivation = { changes += 1 }
            let second = DeckID(kind: .mk2, instance: "second")
            let refused: [(names: [ProfileID: String], decks: [DeckID: ProfileID])] = [
                ([.mk2: "새 이름", .d200: " \n"], [:]),
                ([.mk2: "같음", .d200: " 같음 "], [:]),
                ([.mk2: "새 이름"], [:]),
                ([:], [:]),
                ([.mk2: "새 이름", .d200: "방송"], [second: .d200])
            ]
            for change in refused {
                #expect(!workspace.applyManagement(names: change.names, assignments: change.decks))
            }
            #expect(changes == 0 && decks(workspace) == [.mk2, .d200])
            #expect(names(workspace) == [.mk2: "프로필 1", .d200: "프로필 2"])
            #expect(mac.preferences.choice(on: .mk2) == nil && !mac.preferences.isManaged)
            #expect(mac.preferences.name(.mk2) == "프로필 1")
        }
        // A profile that is not visible can neither be named nor assigned, and keeps its name.
        try using([.mk2]) { mac in
            let workspace = mac.launch()
            #expect(!workspace.applyManagement(names: [.mk2: "하나"], assignments: [.mk2: .d200]))
            #expect(!workspace.applyManagement(names: [.mk2: "하나", .d200: "둘"], assignments: [.mk2: .mk2]))
            #expect(!workspace.applyManagement(names: [.mk2: "프로필 2"], assignments: [.mk2: .mk2]))
            #expect(workspace.mk2.profileName == "프로필 1" && decks(workspace) == [.mk2, .mk2])
        }
    }

    @Test func aDamagedProfileCanBeTakenOffButNotAssigned() throws {
        try using([.mk2]) { mac in
            try mac.damage(.d200)
            let before = mac.contents()
            let workspace = mac.launch()
            #expect(workspace.d200.isProtected && decks(workspace) == [.mk2, .d200])
            #expect(!assign([.mk2: .d200, .d200: .d200], in: workspace))
            #expect(decks(workspace) == [.mk2, .d200])

            // What it already has does not get in the way of another change.
            #expect(assign([.d200: .d200], in: workspace) && decks(workspace) == [nil, .d200])
            #expect(assign([:], in: workspace) && decks(workspace) == [nil, nil])
            #expect(!assign([.d200: .d200], in: workspace) && decks(workspace) == [nil, nil])
            #expect(!workspace.activate(.d200, on: .d200) && decks(workspace) == [nil, nil])
            #expect(assign([.d200: .mk2], in: workspace) && decks(workspace) == [nil, .mk2])
            #expect(mac.contents() == before && workspace.d200.isProtected)
        }
    }

    @Test func unsavedInputAndLocksStay() throws {
        try using([.mk2, .d200]) { mac in
            let workspace = mac.launch(), model = workspace.mk2
            model.select(14)
            model.draft.title = "초안"
            let before = mac.contents(), layout = model.layout, page = model.page, selected = workspace.selected
            #expect(assign([.d200: .mk2], in: workspace))
            #expect(model.draft.title == "초안" && model.isDirty && model.selection == 14 && model.page == page)
            #expect(model.layout == layout && !model.isNeverLocked(14) && workspace.selected == selected)
            #expect(assign([:], in: workspace) && model.draft.title == "초안")
            #expect(mac.contents() == before)
        }
    }

    // MARK: Single decks

    @Test func activatingEndsAnUnassignment() throws {
        try using([.mk2, .d200]) { mac in
            let workspace = mac.launch()
            #expect(assign([.d200: .d200], in: workspace))
            var changes = 0
            workspace.onActivation = { changes += 1 }
            // Also if the profile is the one that the deck fell back to.
            #expect(workspace.activate(workspace.profile(on: .mk2), on: .mk2) && changes == 1)
            #expect(decks(workspace) == [.mk2, .d200] && decks(mac.launch()) == [.mk2, .d200])
        }
    }

    @Test func decksOfAKindShareAnAssignment() throws {
        try using([.mk2, .d200]) { mac in
            let second = DeckID(kind: .mk2, instance: "second")
            #expect(mac.launch().activate(.d200, on: second))

            // Never looked up in this session, but it must not return either.
            let workspace = mac.launch()
            #expect(assign([.d200: .d200], in: workspace))
            #expect(workspace.assignment(on: second) == nil && workspace.profile(on: second) == .mk2)
            #expect(mac.launch().assignment(on: second) == nil)
            #expect(assign([.mk2: .mk2, .d200: .d200], in: workspace) && workspace.assignment(on: second) == .mk2)
            #expect(mac.launch().assignment(on: second) == .mk2)
        }
        try using([.mk2, .d200]) { mac in
            let second = DeckID(kind: .mk2, instance: "second")
            mac.preferences.setProfile(.d200, on: second)
            mac.preferences.setUnassigned(.mk2)
            let workspace = mac.launch()
            #expect(workspace.assignment(on: second) == nil)
            #expect(workspace.activate(.mk2, on: second) && workspace.assignment(on: .mk2) == .mk2)
            #expect(workspace.assignment(on: second) == .mk2 && mac.launch().assignment(on: second) == .mk2)
        }
    }

    // MARK: Geometry

    @Test func aProfileOnlyForTheD200LooksLikeItOffline() throws {
        try using([.mk2, .d200]) { mac in
            let workspace = mac.launch(), model = workspace.mk2
            #expect(model.geometry == .mk2)
            var seen: DeckGrid?
            workspace.onActivation = { seen = model.geometry }
            #expect(assign([.d200: .mk2], in: workspace) && seen == .d200)
            #expect(model.displayGrid == .d200 && model.showsStorage && model.isStorage(14))

            let next = mac.launch()
            #expect(next.mk2.geometry == .d200 && next.mk2.showsStorage)
            next.showGeometry(of: [])
            #expect(next.mk2.geometry == .d200)

            #expect(next.activate(.d200, on: .d200) && next.mk2.geometry == .mk2)
        }
    }

    @Test func aProfileOnlyForTheStreamDeckLooksLikeItOffline() throws {
        try using([.mk2, .d200]) { mac in
            #expect(assign([.mk2: .d200], in: mac.launch()))
            let model = mac.launch().d200
            #expect(model.geometry == .mk2 && !model.showsStorage && model.isNeverLocked(14))
        }
    }

    @Test func theStreamDeckWinsWhileBothAreConnected() throws {
        try using([.mk2, .d200]) { mac in
            let workspace = mac.launch(), model = workspace.mk2
            #expect(assign([.mk2: .mk2, .d200: .mk2], in: workspace))
            workspace.showGeometry(of: [.d200])
            #expect(model.geometry == .d200)
            workspace.showGeometry(of: [.d200, .mk2])
            #expect(model.geometry == .mk2)
            // A connected deck without a profile does not count.
            #expect(assign([.d200: .mk2], in: workspace) && model.geometry == .d200)
            workspace.showGeometry(of: [.mk2])
            #expect(model.geometry == .d200)
        }
    }
}
