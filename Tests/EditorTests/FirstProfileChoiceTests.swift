import DeckCore
import Foundation
import Testing
@testable import ColaDeck

/// Temporary files and preferences only. No window, device or service is used.
@MainActor
struct FirstProfileChoiceTests {
    @MainActor private final class Mac {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let defaults: UserDefaults
        private let suite: String

        init() throws {
            let name = UUID().uuidString
            suite = name
            defaults = try #require(UserDefaults(suiteName: name))
            try FileManager.default.createDirectory(at: root.appending(path: "D200"), withIntermediateDirectories: true)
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

        func launch() -> EditorWorkspace { EditorWorkspace(root: root, preferences: preferences) }

        var decks: [ProfileID?] { [preferences.profile(on: .mk2), preferences.profile(on: .d200)] }
    }

    private func using(_ check: (Mac) throws -> Void) throws {
        let mac = try Mac()
        defer { mac.remove() }
        try check(mac)
    }

    // MARK: Two saved profiles

    @Test func twoProfilesAreAskedForWithoutKeepingAnything() throws {
        try using { mac in
            try mac.save(.mk2)
            try mac.save(.d200)
            let files = try ProfileID.allCases.map { try Data(contentsOf: mac.file($0)) }
            for _ in 0..<2 {
                let workspace = mac.launch()
                #expect(workspace.needsChoice && workspace.profiles == ProfileID.allCases)
                // Not even if a view reported an editor by mistake.
                workspace.editorDidAppear()
                #expect(workspace.needsChoice && mac.preferences.selected == nil && mac.decks == [nil, nil])
            }
            let after = try ProfileID.allCases.map { try Data(contentsOf: mac.file($0)) }
            #expect(after == files)
        }
    }

    @Test func theChoiceIsMadeOnceAndChangesNoDeckOrFile() throws {
        // Includes the placeholder, which has to be chosen like any other.
        for id in ProfileID.allCases {
            try using { mac in
                try mac.save(.mk2)
                try mac.save(.d200)
                let files = try ProfileID.allCases.map { try Data(contentsOf: mac.file($0)) }
                let workspace = mac.launch()
                var activations = 0
                workspace.onActivation = { activations += 1 }
                #expect(workspace.select(id) && !workspace.needsChoice && workspace.current.grid == id)
                #expect(mac.preferences.selected == id && activations == 0)
                #expect(workspace.profile(on: .mk2) == .mk2 && workspace.profile(on: .d200) == .d200)
                let after = try ProfileID.allCases.map { try Data(contentsOf: mac.file($0)) }
                #expect(after == files)

                let next = mac.launch()
                #expect(!next.needsChoice && next.selected == id && next.savedDates.isEmpty)
                #expect(next.profile(on: .mk2) == .mk2 && next.profile(on: .d200) == .d200)
            }
        }
    }

    @Test func aRefusedChoiceStaysOpen() throws {
        try using { mac in
            try mac.save(.mk2)
            try mac.save(.d200)
            let workspace = mac.launch()
            workspace.mk2.navigationInput = { .composing }
            for id in ProfileID.allCases {
                #expect(!workspace.select(id) && workspace.needsChoice && mac.preferences.selected == nil)
            }
            workspace.mk2.navigationInput = { .idle }
            #expect(workspace.select(.d200) && mac.preferences.selected == .d200)

            workspace.d200.navigationInput = { .recording }
            #expect(!workspace.select(.mk2) && workspace.selected == .d200 && mac.preferences.selected == .d200)
        }
    }

    @Test func aBoardReplacedInTheBackgroundIsNoChoice() throws {
        try using { mac in
            try mac.save(.mk2)
            try mac.save(.d200)
            let workspace = mac.launch()
            workspace.mk2.reload()
            workspace.d200.reload()
            #expect(workspace.needsChoice && mac.preferences.selected == nil)

            workspace.select(.mk2)
            workspace.editorDidAppear()
            workspace.d200.reload()
            #expect(workspace.selected == .mk2 && mac.preferences.selected == .mk2)
        }
    }

    @Test func anUnknownStoredChoiceIsAskedAgain() throws {
        try using { mac in
            try mac.save(.mk2)
            try mac.save(.d200)
            mac.defaults.set("unknown", forKey: "profile.selected")
            #expect(mac.launch().needsChoice)
        }
    }

    // MARK: One or none

    @Test func aSingleProfileOpensAndStaysSelected() throws {
        for id in ProfileID.allCases {
            try using { mac in
                try mac.save(id)
                let workspace = mac.launch()
                #expect(!workspace.needsChoice && workspace.selected == id && mac.preferences.selected == nil)
                workspace.editorDidAppear()
                #expect(mac.preferences.selected == id)

                try mac.save(id == .mk2 ? .d200 : .mk2)
                let next = mac.launch()
                #expect(!next.needsChoice && next.selected == id && next.profiles == ProfileID.allCases)
            }
        }
    }

    @Test func anOlderLayoutCountsAsSaved() throws {
        try using { mac in
            let legacy = mac.root.appending(path: "layout.json")
            try LayoutStore(url: legacy).save(.sample)
            let data = try Data(contentsOf: legacy)
            let workspace = mac.launch()
            workspace.editorDidAppear()
            #expect(!workspace.needsChoice && mac.preferences.selected == .mk2)
            let after = try Data(contentsOf: legacy)
            #expect(after == data)
        }
        try using { mac in
            let legacy = mac.root.appending(path: "layout.json")
            try LayoutStore(url: legacy).save(.sample)
            let date = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes([.modificationDate: date],
                                                  ofItemAtPath: legacy.path(percentEncoded: false))
            try mac.save(.d200)
            let workspace = mac.launch()
            // The date from before the conversion.
            #expect(workspace.needsChoice && workspace.savedDates[.mk2] == date)
        }
    }

    @Test func theInitialBoardIsNoSavedProfile() throws {
        try using { mac in
            let workspace = mac.launch()
            workspace.editorDidAppear()
            #expect(!workspace.needsChoice && workspace.selected == .mk2 && workspace.profiles == [.mk2])
            #expect(mac.preferences.selected == nil && mac.decks == [nil, nil])
            #expect(!workspace.mk2.store.hasStoredFile)

            workspace.mk2.addPage()
            #expect(workspace.mk2.store.hasStoredFile && mac.preferences.selected == .mk2)
            try mac.save(.d200)
            let next = mac.launch()
            #expect(!next.needsChoice && next.selected == .mk2)
        }
    }

    @Test func twoProfilesMadeInTheFirstSessionLeaveTheDecksAlone() throws {
        try using { mac in
            let workspace = mac.launch()
            workspace.editorDidAppear()
            workspace.mk2.addPage()
            #expect(mac.decks == [.mk2, .mk2])
            #expect(workspace.select(.d200))
            workspace.d200.addPage()
            #expect(workspace.d200.store.hasStoredFile && mac.decks == [.mk2, .mk2])

            let next = mac.launch()
            #expect(!next.needsChoice && next.selected == .d200 && next.profiles == ProfileID.allCases)
            #expect(next.profile(on: .mk2) == .mk2 && next.profile(on: .d200) == .mk2)
        }
        // Only the added profile was saved, so it is used everywhere.
        try using { mac in
            let workspace = mac.launch()
            #expect(workspace.select(.d200))
            workspace.d200.addPage()
            let next = mac.launch()
            #expect(next.profiles == [.d200] && next.profile(on: .mk2) == .d200 && next.profile(on: .d200) == .d200)
        }
    }

    // MARK: Damaged files

    @Test func aDamagedProfileIsKeptOnlyOnceItCanBeShown() throws {
        try using { mac in
            let damaged = Data("broken".utf8)
            try damaged.write(to: mac.file(.mk2))
            let workspace = mac.launch()
            workspace.editorDidAppear()
            #expect(!workspace.needsChoice && workspace.mk2.isProtected && mac.preferences.selected == nil)
            let after = try Data(contentsOf: mac.file(.mk2))
            #expect(after == damaged)

            try FileManager.default.removeItem(at: mac.file(.mk2))
            try mac.save(.mk2)
            workspace.mk2.reload()
            #expect(!workspace.mk2.isProtected && mac.preferences.selected == .mk2)
        }
    }

    @Test func aDamagedProfileIsOfferedWithoutItsContents() throws {
        try using { mac in
            try mac.save(.mk2)
            let damaged = Data("broken".utf8)
            try damaged.write(to: mac.file(.d200))
            let workspace = mac.launch()
            #expect(workspace.needsChoice && workspace.profiles == ProfileID.allCases)
            let summary = ProfileSummary(workspace.d200, updated: workspace.savedDates[.d200])
            #expect(summary.contents == nil && summary.name == workspace.d200.profileName)
            #expect(!summary.details.contains("페이지") && !summary.details.contains("마지막 수정"))
            #expect(workspace.select(.d200) && workspace.current.isProtected)
            let after = try Data(contentsOf: mac.file(.d200))
            #expect(after == damaged)
        }
    }

    // MARK: Hints

    @Test func theHintsCountWithoutNamingAnything() throws {
        try using { mac in
            var board = Board(first: [Tile(title: "비밀 키", symbol: "star", colorIndex: 0)])
            _ = try board.addPage()
            _ = try board.createFolder(name: "비밀 폴더")
            try BoardStore(url: mac.file(.mk2)).save(board)
            try mac.save(.d200)
            let date = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes([.modificationDate: date],
                                                  ofItemAtPath: mac.file(.mk2).path(percentEncoded: false))
            mac.preferences.setName("업무", for: .mk2)

            let workspace = mac.launch()
            let summary = ProfileSummary(workspace.mk2, updated: workspace.savedDates[.mk2])
            #expect(summary.name == "업무")
            #expect(summary.contents == ProfileSummary.Contents(pages: 2, folders: 1, keys: 1, updated: date))
            #expect(summary.details.hasPrefix("페이지 2개 · 폴더 1개 · 키 1개 · 마지막 수정 "))
            #expect(!summary.details.contains("비밀"))
        }
    }

    @Test func datesNeverComeFromALink() throws {
        try using { mac in
            try mac.save(.mk2)
            let link = mac.root.appending(path: "link.json")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: mac.file(.mk2))
            #expect(ProfileSummary.modificationDate(of: [link, mac.file(.mk2)]) == nil)
            let missing = mac.root.appending(path: "missing.json")
            #expect(ProfileSummary.modificationDate(of: [missing, mac.file(.mk2)]) != nil)
            #expect(ProfileSummary.modificationDate(of: [missing]) == nil)
        }
    }

    // MARK: Decks

    @Test func oneProfileCanBeUsedOnAllDecksAtOnce() throws {
        try using { mac in
            try mac.save(.mk2)
            try mac.save(.d200)
            let workspace = mac.launch()
            workspace.select(.d200)
            var activations = 0
            workspace.onActivation = { activations += 1 }
            #expect(workspace.activate(.d200, on: [.mk2, .d200]) && activations == 1)
            let next = mac.launch()
            #expect(next.profile(on: .mk2) == .d200 && next.profile(on: .d200) == .d200)
        }
    }
}
